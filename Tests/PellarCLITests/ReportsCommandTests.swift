import PellarASC
import PellarCLI
import PellarCore
import PellarExecution
import Foundation
import Testing

private struct ReportCLIDownloader: SignedSegmentDownloading {
    let data: Data
    func download(url: URL, rangeStart: Int64?) async throws -> SignedSegmentResponse {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(
            "reports-cli-\(UUID().uuidString)"
        )
        try data.write(to: file)
        return .init(statusCode: 200, headers: ["content-type": "text/csv"], temporaryFile: file)
    }
}

private func runReportsCLI(
    _ arguments: [String],
    transport: any ASCTransporting,
    downloader: (any SignedSegmentDownloading)? = nil
) async -> (Int32, Envelope, [String]) {
    let out = OutputLines(), err = OutputLines()
    let code = await ReportsCLIOverrides.$signedSegmentDownloader.withValue(downloader) {
        await ASCOverrides.$transport.withValue(transport) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: ["reports"] + arguments, channels: .init(out: { out.append($0) }, err: { err.append($0) }))
        }
    }
    let envelope = try! JSONDecoder().decode(Envelope.self, from: Data(out.lines.joined().utf8))
    return (code, envelope, err.lines)
}

@Suite("pellar reports discovery JSON contract")
struct ReportsCommandTests {
    @Test("empty request discovery keeps explicit app ID and pagination")
    func emptyRequests() async {
        let transport = ScriptedTransport(bodies: [#"{"data":[]}"#])
        let result = await runReportsCLI(["requests", "list", "--app", "app-1", "--json"], transport: transport)
        #expect(result.0 == 0 && result.1.command == "pellar reports requests list")
        guard case .object(let data)? = result.1.data else { Issue.record("missing data"); return }
        #expect(data["appId"] == "app-1")
        #expect(data["items"] == .array([]))
    }

    @Test("every collection exposes the explicit parent ID needed for the next discovery hop")
    func hierarchyParentIDs() async {
        let cases: [([String], String, String)] = [
            (["list", "--request", "request-1", "--json"], "requestId", "request-1"),
            (["instances", "list", "--report", "report-1", "--json"], "reportId", "report-1"),
            (["segments", "list", "--instance", "instance-1", "--json"], "instanceId", "instance-1"),
        ]
        for (arguments, key, expected) in cases {
            let result = await runReportsCLI(arguments, transport: ScriptedTransport(bodies: [#"{"data":[]}"#]))
            guard case .object(let data)? = result.1.data else { Issue.record("missing data"); continue }
            #expect(data[key] == .string(expected))
        }
    }

    @Test("segment discovery labels Apple checksum MD5 and never emits signed URL")
    func segmentRedaction() async {
        let body = #"{"data":[{"id":"segment-1","attributes":{"checksum":"d41d8cd98f00b204e9800998ecf8427e","sizeInBytes":0,"url":"https://secret.example/file?token=TOPSECRET"}}]}"#
        let result = await runReportsCLI(["segments", "list", "--instance", "instance-1", "--json"], transport: ScriptedTransport(bodies: [body]))
        let encoded = EnvelopeEncoding.encode(result.1)
        #expect(encoded.contains(#""algorithm":"MD5""#))
        #expect(encoded.contains(#""responseOrdinal":1"#))
        #expect(encoded.contains(#""hasDownloadUrl":true"#))
        #expect(!encoded.contains("secret.example") && !encoded.contains("TOPSECRET"))
    }

    @Test("duplicate IDs fail closed with one failure envelope")
    func duplicateIDs() async {
        let body = #"{"data":[{"id":"dup","attributes":{"name":"A"}},{"id":"dup","attributes":{"name":"B"}}]}"#
        let result = await runReportsCLI(["list", "--request", "request-1", "--json"], transport: ScriptedTransport(bodies: [body]))
        #expect(result.0 == 80 && result.1.error?.code == "remote_state_error")
    }

    @Test("download command emits a completed manifest through the CLI boundary")
    func downloadCommand() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(
            "reports-cli-output-\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: output) }
        let transport = ScriptedTransport(bodies: [
            #"{"data":{"id":"request-1","attributes":{"accessType":"ONGOING","stoppedDueToInactivity":false}}}"#,
            #"{"data":[{"id":"report-1","attributes":{"name":"App Usage Detailed","category":"APP_USAGE"}}]}"#,
            #"{"data":{"id":"report-1","attributes":{"name":"App Usage Detailed","category":"APP_USAGE"}}}"#,
            #"{"data":[{"id":"instance-1","attributes":{"granularity":"DAILY","processingDate":"2026-08-08"}}]}"#,
            #"{"data":{"id":"instance-1","attributes":{"granularity":"DAILY","processingDate":"2026-08-08"}}}"#,
            #"{"data":[{"id":"segment-1","attributes":{"checksum":"9dd4e461268c8034f5c8564e155c67a6","sizeInBytes":1,"url":"https://secret.example/file?token=TOPSECRET"}}]}"#,
        ])
        let result = await runReportsCLI(
            [
                "download", "--request", "request-1", "--report", "report-1",
                "--instance", "instance-1", "--output", output.path, "--json",
            ],
            transport: transport,
            downloader: ReportCLIDownloader(data: Data("x".utf8))
        )
        #expect(result.0 == 0)
        #expect(result.1.command == "pellar reports download")
        guard case .object(let data)? = result.1.data,
              case .object(let manifest)? = data["manifest"]
        else { Issue.record("missing download manifest"); return }
        #expect(manifest["completionState"] == .string("completed"))
        #expect(!EnvelopeEncoding.encode(result.1).contains("TOPSECRET"))
    }

    @Test("download defaults bind the exact selected identity and chain and repeat without network")
    func managedDownload() async throws {
        let root = "/private/tmp/pellar-report-default-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let environment = ["HOME": root, "PELLAR_RECORDS_DIRECTORY": root + "/records", "ASC_KEY_KIND": "individual",
            "ASC_KEY_ID": "SYNTHKEY01", "ASC_PRIVATE_KEY_PATH": "/never-read-synthetic.p8"]
        let bodies = [
            #"{"data":{"id":"request-1","attributes":{"accessType":"ONGOING","stoppedDueToInactivity":false}}}"#,
            #"{"data":[{"id":"report-1","attributes":{"name":"App Usage Detailed","category":"APP_USAGE"}}]}"#,
            #"{"data":{"id":"report-1","attributes":{"name":"App Usage Detailed","category":"APP_USAGE"}}}"#,
            #"{"data":[{"id":"instance-1","attributes":{"granularity":"DAILY","processingDate":"2026-08-08"}}]}"#,
            #"{"data":{"id":"instance-1","attributes":{"granularity":"DAILY","processingDate":"2026-08-08"}}}"#,
            #"{"data":[{"id":"segment-1","attributes":{"checksum":"9dd4e461268c8034f5c8564e155c67a6","sizeInBytes":1,"url":"https://secret.example/file?token=TOPSECRET"}}]}"#,
        ]
        let first = await ASCOverrides.$environment.withValue(environment) {
            await runReportsCLI(["download", "--request", "request-1", "--report", "report-1", "--instance", "instance-1", "--json"],
                transport: ScriptedTransport(bodies: bodies), downloader: ReportCLIDownloader(data: Data("x".utf8)))
        }
        #expect(first.0 == 0)
        guard case .object(let data)? = first.1.data, case .object(let artifacts)? = data["artifacts"],
              case .string(let path)? = artifacts["manifestPath"], case .object(let continuations)? = data["continuations"],
              case .array(let command)? = continuations["download"] else { Issue.record("Missing managed report artifacts"); return }
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(artifacts["planHash"] == nil && artifacts["runID"] == nil)
        let argv = command.compactMap { if case .string(let value) = $0 { value } else { nil } }
        let wire = ScriptedTransport(bodies: [])
        let repeated = await ASCOverrides.$environment.withValue(environment) {
            await runReportsCLI(Array(argv.dropFirst(2)) + ["--json"], transport: wire)
        }
        #expect(repeated.0 == 0 && wire.requests.isEmpty)
        guard case .object(let again)? = repeated.1.data else { Issue.record("Missing repeated report result"); return }
        #expect(again["idempotent"] == true)
        #expect(!EnvelopeEncoding.encode(first.1).contains("TOPSECRET"))
    }

    @Test("show refuses a detail resource whose ID differs from the explicit argument")
    func showIDMismatch() async {
        let body = #"{"data":{"id":"other","attributes":{"name":"A","category":"APP_USAGE"}}}"#
        let result = await runReportsCLI(["show", "report-1", "--json"], transport: ScriptedTransport(bodies: [body]))
        #expect(result.0 == 80 && result.1.error?.code == "remote_state_error")
    }
}
