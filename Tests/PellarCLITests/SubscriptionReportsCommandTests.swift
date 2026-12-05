import PellarASC
import PellarCLI
import PellarCore
import PellarExecution
import Foundation
import Testing

private extension ScriptedTransport {
    var calls: [ASCRequest] { requests }
}

private struct SubscriptionReportsDownloader: SignedSegmentDownloading {
    func download(url: URL, rangeStart: Int64?) async throws -> SignedSegmentResponse {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("subscription-reports-\(UUID().uuidString)")
        try Data("x".utf8).write(to: file)
        return .init(statusCode: 200, headers: ["content-type": "text/tab-separated-values"], temporaryFile: file)
    }
}

private func runSubscriptionReports(
    _ arguments: [String], transport: ScriptedTransport,
    downloader: (any SignedSegmentDownloading)? = nil
) async -> (Int32, Envelope) {
    let out = OutputLines(), err = OutputLines()
    let code = await ReportsCLIOverrides.$signedSegmentDownloader.withValue(downloader) {
        await ASCOverrides.$transport.withValue(transport) {
            await CLIRunner.run(
                root: PellarCommand.self, toolName: "pellar", arguments: arguments,
                channels: .init(out: { out.append($0) }, err: { err.append($0) })
            )
        }
    }
    return (code, try! JSONDecoder().decode(Envelope.self, from: Data(out.lines.joined().utf8)))
}

@Suite("Subscription report discovery and explicit raw download CLI")
struct SubscriptionReportsCommandTests {
    @Test("catalog is offline and distinguishes docs from account availability")
    func catalog() async {
        let transport = ScriptedTransport(bodies: [])
        let (code, envelope) = await runSubscriptionReports(["reports", "subscriptions", "catalog", "--json"], transport: transport)
        #expect(code == 0)
        #expect(envelope.command == "pellar reports subscriptions catalog")
        if case .object(let data)? = envelope.data, case .object(let selection)? = data["selection"] {
            #expect(selection["instancesCommand"] == "reports instances list --report <reportId>")
        } else { Issue.record("Missing report command selection") }
        #expect(transport.calls.isEmpty)
        guard case .object(let data)? = envelope.data,
              case .array(let catalog)? = data["catalog"]
        else { Issue.record("missing catalog"); return }
        #expect(data["accountAvailabilityObserved"] == false)
        #expect(data["source"] == "apple_documentation")
        #expect(catalog.count == 2)
        #expect(EnvelopeEncoding.encode(envelope).contains("observed_asc_name"))
        #expect(!EnvelopeEncoding.encode(envelope).contains("State Standard"))
    }

    @Test("exact observed name is forwarded unchanged and emitted with explicit filters")
    func exactName() async {
        let name = "Observed Subscription Event Label"
        let transport = ScriptedTransport(bodies: [#"{"data":[{"id":"event-report","attributes":{"name":"Observed Subscription Event Label","category":"COMMERCE"}}]}"#])
        let (code, envelope) = await runSubscriptionReports([
            "reports", "list", "--request", "req", "--name", name, "--category", "COMMERCE", "--json",
        ], transport: transport)
        #expect(code == 0)
        #expect(transport.calls[0].query["filter[name]"] == name)
        #expect(transport.calls[0].query["filter[category]"] == "COMMERCE")
        guard case .object(let data)? = envelope.data,
              case .object(let filters)? = data["filters"]
        else { Issue.record("missing filters"); return }
        #expect(filters["name"] == .string(name))
        #expect(filters["category"] == "COMMERCE")
    }

    @Test("empty filtered discovery is not an account availability claim")
    func emptySelection() async {
        let transport = ScriptedTransport(bodies: [#"{"data":[]}"#])
        let (code, envelope) = await runSubscriptionReports([
            "reports", "list", "--request", "req", "--category", "COMMERCE", "--json",
        ], transport: transport)
        #expect(code == 0)
        guard case .object(let data)? = envelope.data else { Issue.record("missing data"); return }
        #expect(data["items"] == .array([]))
        #expect(data["requestId"] == "req")
        #expect(!EnvelopeEncoding.encode(envelope).contains("production_verified"))
    }

    @Test("invalid name/category fails before any ASC access", arguments: [
        ["--name", ""], ["--name", "  "], ["--name", "A,B"],
        ["--category", "SUBSCRIPTION"], ["--category", "commerce"],
    ])
    func invalidSelection(extra: [String]) async {
        let transport = ScriptedTransport(bodies: [])
        let (code, envelope) = await runSubscriptionReports(["reports", "list", "--request", "req", "--json"] + extra, transport: transport)
        #expect(code != 0 && envelope.error?.code == "usage_error")
        #expect(transport.calls.isEmpty)
    }

    @Test("server ignoring exact name or category filters fails closed", arguments: [
        #"{"data":[{"id":"r","attributes":{"name":"Other Label","category":"COMMERCE"}}]}"#,
        #"{"data":[{"id":"r","attributes":{"name":"Observed State Label","category":"APP_USAGE"}}]}"#,
        #"{"data":[{"id":"r"}]}"#,
    ])
    func mismatch(body: String) async {
        let (code, envelope) = await runSubscriptionReports([
            "reports", "list", "--request", "req", "--name", "Observed State Label", "--category", "COMMERCE", "--json",
        ], transport: ScriptedTransport(bodies: [body]))
        #expect(code == 80 && envelope.error?.code == "remote_state_error")
    }

    @Test("duplicate reports remain invalid under exact name filters")
    func duplicates() async {
        let body = #"{"data":[{"id":"r","attributes":{"name":"Observed State Label","category":"COMMERCE"}},{"id":"r","attributes":{"name":"Observed State Label","category":"COMMERCE"}}]}"#
        let (code, envelope) = await runSubscriptionReports([
            "reports", "list", "--request", "req", "--name", "Observed State Label", "--json",
        ], transport: ScriptedTransport(bodies: [body]))
        #expect(code == 80 && envelope.error?.code == "remote_state_error")
    }

    @Test("state and event selections reuse exact-ID raw download without analysis", arguments: ["Observed State Report", "Observed Event Report"])
    func rawDownload(name: String) async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("subscription-reports-output-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let report = "{\"id\":\"report\",\"attributes\":{\"name\":\"\(name)\",\"category\":\"COMMERCE\"}}"
        let transport = ScriptedTransport(bodies: [
            #"{"data":{"id":"request","attributes":{"accessType":"ONGOING","stoppedDueToInactivity":false}}}"#,
            "{\"data\":[\(report)]}", "{\"data\":\(report)}",
            #"{"data":[{"id":"instance","attributes":{"granularity":"DAILY","processingDate":"2026-10-06"}}]}"#,
            #"{"data":{"id":"instance","attributes":{"granularity":"DAILY","processingDate":"2026-10-06"}}}"#,
            #"{"data":[{"id":"segment","attributes":{"checksum":"9dd4e461268c8034f5c8564e155c67a6","sizeInBytes":1,"url":"https://example.invalid/file?token=PRIVATE_SIGNED_URL"}}]}"#,
        ])
        let (code, envelope) = await runSubscriptionReports([
            "reports", "download", "--request", "request", "--report", "report", "--instance", "instance", "--output", output.path, "--json",
        ], transport: transport, downloader: SubscriptionReportsDownloader())
        #expect(code == 0)
        #expect(transport.calls.count == 6)
        #expect(transport.calls.allSatisfy { $0.method == "GET" && $0.body == nil })
        guard case .object(let data)? = envelope.data,
              case .object(let manifest)? = data["manifest"],
              case .array(let segments)? = manifest["segments"],
              case .object(let segment) = segments[0],
              case .string(let path)? = segment["finalRelativePath"]
        else { Issue.record("missing raw manifest"); return }
        #expect(manifest["reportName"] == .string(name))
        #expect(manifest["completionState"] == "completed")
        #expect(path.hasSuffix(".raw"))
        #expect(try Data(contentsOf: output.appendingPathComponent(path)) == Data("x".utf8))
        #expect(!EnvelopeEncoding.encode(envelope).contains("PRIVATE_SIGNED_URL"))
    }
}
