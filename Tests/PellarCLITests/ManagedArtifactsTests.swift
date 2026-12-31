import CryptoKit
import ArgumentParser
import Darwin
import Foundation
import PellarASC
import PellarCore
@testable import PellarCLI
import Testing

private struct ManagedFixture {
    let root = "/private/tmp/pellar-managed-" + UUID().uuidString.lowercased()
    func cleanup() { try? FileManager.default.removeItem(atPath: root) }
    func page() throws -> ProductPagePlan {
        let draft = #"{"schemaVersion":"pellar/1.0.0","createdAt":"2026-10-10T00:00:00Z","appID":"1234567890","operations":[{"id":"page","action":"create_custom_product_page","name":"Hydration","deepLink":"sample://hydration","localizations":[{"locale":"en-US","promotionalText":"Drink on time."}]}]}"#
        return try ProductPagePlan.create(JSONDecoder().decode(ProductPagePlan.Draft.self, from: Data(draft.utf8)))
    }
    func api() throws -> APIMutationPlan {
        let catalog = try OfficialAPICatalog.bundled()
        let operation = try #require(catalog.operations.first { $0.method == "PATCH" && $0.path == "/v1/webhooks/{id}" })
        let input = APIOperationInput(operationID: operation.operationID, path: ["id": "hook-1"],
            body: ["data": ["type": "webhooks", "id": "hook-1", "attributes": ["name": "Synthetic rename"]]])
        return try APIMutationPlan.create(input: input,
            account: .team(issuerID: "11111111-2222-4333-8444-555555555555", keyID: "SYNTHKEY01"),
            at: Date(timeIntervalSince1970: 1_790_000_000), builder: catalog.requestBuilder())
    }
}

@Suite("Managed artifact locations and typed run discovery")
struct ManagedArtifactsTests {
    @Test("a run error naming only inspect_rate_limit gains the run's cancel exit; other errors pass through")
    func rateLimitExitInRunErrors() throws {
        let location = ManagedArtifacts.Location(lane: .assetLibrary, planHash: String(repeating: "a", count: 64),
            planPath: "/synthetic/plan.json", journalPath: "/synthetic/journal.jsonl", runID: "run")
        let closed = OpsError(code: .rateLimited, message: "Closed.",
            details: ["recovery_evidence": ["http_status": 429], "nextAction": ZeroWriteClosure.inspectionAction])
        let named = try #require(ManagedArtifacts.withRateLimitExit(closed, location: location) as? OpsError)
        #expect(named.code == .rateLimited && named.message == "Closed.")
        #expect(named.details?["recovery_evidence"] == closed.details?["recovery_evidence"])
        guard case .object(let exit)? = named.details?["nextAction"] else { Issue.record("Missing exit"); return }
        #expect(exit["kind"] == "blocked" && exit["action"] == ZeroWriteClosure.inspectionAction)
        #expect(exit["command"] == .array(["pellar", "asset-library", "run", "cancel",
            "--plan", "/synthetic/plan.json", "--journal", "/synthetic/journal.jsonl"]))
        let waiting = OpsError(code: .rateLimited, message: "Wait.", details: ["retryAfterSeconds": 30])
        #expect(ManagedArtifacts.withRateLimitExit(waiting, location: location) as? OpsError == waiting)
    }
    @Test("publication and repeated start keep one exact plan and original run without grants")
    func stablePlanAndRun() throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        try ReleaseRecordArchive.$root.withValue(fixture.root) {
            let plan = try fixture.page()
            let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash)
            #expect(location.planPath == fixture.root + "/artifacts/product-pages/" + plan.planHash + "/plan.json")
            let before = try Data(contentsOf: URL(fileURLWithPath: location.planPath))
            _ = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash)
            #expect(try Data(contentsOf: URL(fileURLWithPath: location.planPath)) == before)
            let store = ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath))
            let first = try store.start(plan: plan, at: Date())
            let second = try store.start(plan: plan, at: Date())
            #expect(first.runID == second.runID)
            let resolved = try ManagedArtifacts.resolve(lane: .productPages, runID: first.runID)
            #expect(resolved.planHash == plan.planHash && resolved.journalPath == location.journalPath)
            let record = try ManagedArtifacts.inspect(resolved)
            guard case .object(let next)? = record["nextAction"], case .array(let argv)? = next["command"] else { Issue.record("Missing safe continuation"); return }
            #expect(argv.contains("authorization-template") && !argv.contains("resume"))
            #expect(try ManagedArtifacts.records(lane: .productPages).count == 1)
            let mode = try FileManager.default.attributesOfItem(atPath: location.planPath)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
            #expect(!FileManager.default.fileExists(atPath: fixture.root + "/artifacts/product-pages/" + plan.planHash + "/authorization.json"))
        }
    }

    @Test("the review-draft ledger fails closed on an unreadable run and names its directory", arguments: ["plan", "journal"])
    func draftLedgerNamesUnreadableRun(_ broken: String) throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        try ReleaseRecordArchive.$root.withValue(fixture.root) {
            let plan = try fixture.page()
            let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash)
            _ = try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).start(plan: plan, at: Date())
            #expect(try ProductPageRunSupport.managedDraftLedger("draft").isEmpty)
            let directory: String
            if broken == "plan" {
                directory = fixture.root + "/artifacts/product-pages/" + String(repeating: "a", count: 64)
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: URL(fileURLWithPath: directory + "/plan.json"))
            } else {
                directory = URL(fileURLWithPath: location.planPath).deletingLastPathComponent().path
                let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: location.journalPath))
                try handle.seekToEnd(); try handle.write(contentsOf: Data("not json\n".utf8)); try handle.close()
            }
            do {
                _ = try ProductPageRunSupport.managedDraftLedger("draft")
                Issue.record("An unreadable run must fail the scan")
            } catch let error as OpsError {
                #expect(error.details?["unreadableRunDirectory"] == .string(directory))
            }
        }
    }

    @Test("tampered plans and selector conflicts are rejected instead of choosing another run")
    func tamperedAndAmbiguous() throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        try ReleaseRecordArchive.$root.withValue(fixture.root) {
            let plan = try fixture.page()
            let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash)
            #expect(throws: OpsError.self) { try ManagedArtifacts.resolve(lane: .productPages, planPath: location.planPath, planHash: plan.planHash) }
            #expect(throws: OpsError.self) { try ManagedArtifacts.resolve(lane: .productPages) }
            #expect(throws: OpsError.self) { try ManagedArtifacts.resolve(lane: .productPages, planHash: "../outside") }
            try Data("{}".utf8).write(to: URL(fileURLWithPath: location.planPath))
            #expect(throws: (any Error).self) { try ManagedArtifacts.records(lane: .productPages) }
            #expect(throws: (any Error).self) { try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash) }
            #expect(try Data(contentsOf: URL(fileURLWithPath: location.planPath)) == Data("{}".utf8))
        }
    }

    @Test("an unknown API intent can only be observed or blocked and repeated start retains its history", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func unknownIsNotAContinuationToApply() throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        try ReleaseRecordArchive.$root.withValue(fixture.root) {
            let plan = try fixture.api()
            let location = try ManagedArtifacts.publishPlan(plan, lane: .api, planHash: plan.planHash)
            let builder = try OfficialAPICatalog.bundled().requestBuilder()
            let store = APIMutationJournalStore(url: URL(fileURLWithPath: location.journalPath), builder: builder)
            let journal = try store.start(plan: plan, at: Date())
            let now = Date(), formatter = ISO8601DateFormatter()
            let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID,
                authorizationID: "synthetic-consent", confirmationText: "Rename the synthetic webhook",
                authorizedAt: formatter.string(from: now.addingTimeInterval(-1)), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
            let claimed = try store.claim(plan: plan, authorization: grant, at: now)
            let unknown = try store.markUnknown(plan: plan, expectedHead: claimed.head, at: now)
            let again = try store.start(plan: plan, at: now)
            #expect(again.runID == unknown.runID && again.head == unknown.head)
            let record = try ManagedArtifacts.inspect(ManagedArtifacts.resolve(lane: .api, runID: unknown.runID))
            let encoded = String(decoding: try CanonicalJSON.data(for: JSONValue.object(record)), as: UTF8.self)
            #expect(!encoded.contains("\"apply\"") && !encoded.contains("\"start\""))
        }
    }

    @Test("report directories bind canonical credential kind and the exact selected chain")
    func reportIdentityAndChain() throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        try ReleaseRecordArchive.$root.withValue(fixture.root) {
            let a = try ManagedArtifacts.reportDirectory(identity: .individual(keyID: "SYNTHKEY01"), request: "request", report: "report", instance: "instance")
            let same = try ManagedArtifacts.reportDirectory(identity: .individual(keyID: "SYNTHKEY01"), request: "request", report: "report", instance: "instance")
            let other = try ManagedArtifacts.reportDirectory(identity: .team(issuerID: "11111111-2222-4333-8444-555555555555", keyID: "SYNTHKEY01"), request: "request", report: "report", instance: "instance")
            let otherChain = try ManagedArtifacts.reportDirectory(identity: .individual(keyID: "SYNTHKEY01"), request: "request", report: "report", instance: "another")
            #expect(a == same && a != other && a != otherChain)
        }
    }

    @Test("bounded stdin uses the original typed validator and removes only its own staging file")
    func structuredInput() throws {
        let bytes = Data(#"{"schemaVersion":"pellar/1.0.0","createdAt":"2026-10-10T00:00:00Z","appID":"app","operations":[]}"#.utf8)
        ManagedArtifacts.$inputData.withValue({ _ in bytes }) {
            #expect(throws: (any Error).self) {
                try ManagedArtifacts.withInputFile("-", read: { url in
                    try ProductPagePlan.create(ProductPageFiles.readDraft(url))
                })
            }
        }
        var staged: URL?
        try ManagedArtifacts.$inputData.withValue({ _ in Data("{}".utf8) }) {
            _ = try ManagedArtifacts.withInputFile("-", read: { url in
                staged = url
                let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
                #expect(mode?.intValue == 0o600)
                return try Data(contentsOf: url)
            })
        }
        #expect(staged.map { !FileManager.default.fileExists(atPath: $0.path) } == true)
        ManagedArtifacts.$inputData.withValue({ _ in Data(repeating: 0, count: 9) }) {
            #expect(throws: OpsError.self) { try ManagedArtifacts.withInputFile("-", maximumBytes: 8, read: { _ in () }) }
        }
    }

    @Test("API stdin to default plan and journal follows returned CLI argv and never auto-applies", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func apiCLIReentry() async throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        let original = try fixture.api()
        let input = try CanonicalJSON.data(for: original.draft.input)
        let wire = ManagedAPIWire()
        var configuration = LocalConfiguration.empty
        configuration.profiles = [
            "default": .inline(identity: .individual(keyID: "OTHERKEY01"), privateKeyPath: "/never-read-default.p8"),
            "selected": .inline(identity: original.draft.account, privateKeyPath: "/never-read-selected.p8"),
        ]
        configuration.defaultProfile = "default"
        _ = try configuration.commit(replacing: nil, at: fixture.root + "/.config/pellar/config.json")
        let environment = ["HOME": fixture.root, "PELLAR_RECORDS_DIRECTORY": fixture.root + "/records"]
        func invoke(_ argv: [String]) async throws -> Envelope {
            let lines = OutputLines()
            _ = await ASCOverrides.$environment.withValue(environment) {
                await ASCOverrides.$transport.withValue(wire) {
                    await ManagedArtifacts.$inputData.withValue({ _ in input }) {
                        await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                            arguments: (argv.first == "pellar" ? Array(argv.dropFirst()) : argv) + ["--json", "--non-interactive"],
                            channels: .init(out: lines.append, err: { _ in }))
                    }
                }
            }
            return try JSONDecoder().decode(Envelope.self, from: Data(lines.text.utf8))
        }
        func data(_ result: Envelope) throws -> [String: JSONValue] {
            guard case .object(let fields)? = result.data else { throw CocoaError(.fileReadCorruptFile) }
            return fields
        }
        func next(_ result: Envelope) throws -> [String] {
            guard case .object(let action)? = try data(result)["nextAction"], case .array(let argv)? = action["command"] else { throw CocoaError(.fileReadCorruptFile) }
            let command = argv.compactMap { if case .string(let value) = $0 { value } else { nil } }
            #expect(command.contains("--profile") && command.contains("selected"))
            return command
        }
        let created = try await invoke(["api", "plan", "create", "--input", "-", "--profile", "selected"])
        #expect(created.ok)
        let shown = try await invoke(next(created))
        #expect(shown.ok)
        let start = try next(shown)
        let started = try await invoke(start)
        let repeated = try await invoke(start)
        #expect(started.ok && repeated.ok)
        guard case .object(let artifacts)? = try data(started)["artifacts"], case .string(let runID)? = artifacts["runID"],
              case .string(let planPath)? = artifacts["planPath"], case .string(let journalPath)? = artifacts["journalPath"] else { Issue.record("Missing managed API artifacts"); return }
        #expect(try data(started)["runID"] == data(repeated)["runID"])
        let template = try await invoke(next(started))
        #expect(template.ok)
        guard case .object(let authorization)? = try data(template)["authorization"] else { Issue.record("Missing scoped template"); return }
        #expect(authorization["confirmationText"] == .null && authorization["authorizedAt"] == .null)
        #expect(wire.calls == 0)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: planPath), builder: builder)
        ASCOverrides.$environment.withValue(environment) {
            var location = ManagedArtifacts.Location(lane: .api, planHash: plan.planHash, planPath: planPath,
                journalPath: journalPath, runID: runID, context: ["--profile", "selected"])
            let command = ["pellar", "api", "run", "observe", "--run-id", runID, "--profile", "selected"]
            let ready = ManagedArtifacts.networkContinuation(command, location: location, identity: plan.draft.account,
                project: nil, operation: plan.draft.input.operationID)
            #expect(ready == ManagedArtifacts.next(command))
            location.context = ["--profile", "default"]
            let blocked = ManagedArtifacts.networkContinuation(command, location: location, identity: plan.draft.account,
                project: nil, operation: plan.draft.input.operationID)
            if case .object(let fields) = blocked { #expect(fields["kind"] == "blocked") }
            else { Issue.record("A mismatched context must stay blocked") }
        }
        #expect(wire.calls == 0)
        let formatter = ISO8601DateFormatter(), now = Date()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: runID, authorizationID: "synthetic-explicit-consent",
            confirmationText: "Rename the exact synthetic webhook", authorizedAt: formatter.string(from: now.addingTimeInterval(-1)),
            expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        let grantPath = fixture.root + "/explicit-grant.json"
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: runID, at: now, to: URL(fileURLWithPath: grantPath))
        let apply = ["api", "run", "apply", "--run-id", runID, "--authorization", grantPath, "--profile", "selected"]
        let applied = try await invoke(apply)
        #expect(applied.ok)
        guard case .object(let completed)? = try data(applied)["artifacts"] else { Issue.record("Missing artifacts"); return }
        #expect(completed["outputPath"] == nil)
        let parent = URL(fileURLWithPath: planPath).deletingLastPathComponent()
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("responses").path))
        #expect(!EnvelopeEncoding.encode(applied).contains("private-synthetic-response"))
        #expect(!(try await invoke(apply)).ok)
        #expect(wire.calls == 2)
        let journal = try APIMutationJournalStore(url: URL(fileURLWithPath: journalPath), builder: builder).load(plan: plan)
        #expect(journal.runID == runID && journal.businessReadbackVerified)
    }

    @Test("concurrent identical publication never replaces a sealed plan")
    func concurrentPublication() async throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        let plan = try fixture.page()
        try await ReleaseRecordArchive.$root.withValue(fixture.root) {
            let paths = try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<2 { group.addTask { try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash).planPath } }
                var result: [String] = []
                for try await path in group { result.append(path) }
                return result
            }
            #expect(paths.count == 2 && Set(paths).count == 1)
        }
    }
    @Test("artifact discovery is an offline CLI with explicit selection even when only one run exists")
    func discoveryCLI() async throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        let runID = try ReleaseRecordArchive.$root.withValue(fixture.root) {
            let plan = try fixture.page()
            let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash)
            return try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).start(plan: plan, at: Date()).runID
        }
        let output = OutputLines()
        let listed = await ASCOverrides.$environment.withValue(["PELLAR_RECORDS_DIRECTORY": fixture.root]) {
            await CLIRunner.run(root: ArtifactsCommand.self, toolName: "pellar artifacts",
                arguments: ["list", "--lane", "product-pages", "--json", "--non-interactive"],
                channels: .init(out: output.append, err: { _ in }))
        }
        #expect(listed == 0)
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8))
        guard case .object(let data)? = envelope.data, case .array(let items)? = data["items"] else { Issue.record("Missing discovered records"); return }
        #expect(items.count == 1)
        let shown = OutputLines()
        let code = await ASCOverrides.$environment.withValue(["PELLAR_RECORDS_DIRECTORY": fixture.root]) {
            await CLIRunner.run(root: ArtifactsCommand.self, toolName: "pellar artifacts",
                arguments: ["show", "--lane", "product-pages", "--run-id", runID, "--json", "--non-interactive"],
                channels: .init(out: shown.append, err: { _ in }))
        }
        #expect(code == 0 && shown.text.contains(runID))
        let noSelection = await ASCOverrides.$environment.withValue(["PELLAR_RECORDS_DIRECTORY": fixture.root]) {
            await CLIRunner.run(root: ArtifactsCommand.self, toolName: "pellar artifacts",
                arguments: ["show", "--lane", "product-pages", "--json", "--non-interactive"],
                channels: .init(out: { _ in }, err: { _ in }))
        }
        #expect(noSelection == 64)
    }

    @Test("a blocked API lane cannot hide native artifacts or trigger a download", arguments: [false, true])
    func mixedDiscoveryIsLocal(invalidOverride: Bool) async throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        let apiHash = String(repeating: "a", count: 64)
        try ReleaseRecordArchive.$root.withValue(fixture.root) {
            let plan = try fixture.page()
            _ = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash)
            try ReleaseRecordArchive.directory(fixture.root + "/artifacts/api/" + apiHash)
        }
        var specificationEnvironment = ["HOME": fixture.root]
        if invalidOverride { specificationEnvironment["PELLAR_OPENAPI_SPEC_PATH"] = fixture.root + "/absent.json" }

        func invoke(_ arguments: [String]) async throws -> (Int32, Envelope) {
            let output = OutputLines()
            let code = await OfficialAPIOverrides.$environment.withValue(specificationEnvironment) {
                await OfficialSpecificationDownload.$fetch.withValue({ _ in
                    Issue.record("Local artifact discovery attempted a download")
                    throw URLError(.notConnectedToInternet)
                }) {
                    await ASCOverrides.$environment.withValue(["PELLAR_RECORDS_DIRECTORY": fixture.root]) {
                        await CLIRunner.run(root: ArtifactsCommand.self, toolName: "pellar artifacts",
                            arguments: arguments + ["--json", "--non-interactive"], channels: .init(out: output.append, err: { _ in }))
                    }
                }
            }
            return (code, try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8)))
        }

        let (listCode, listed) = try await invoke(["list"])
        #expect(listCode == 0)
        guard case .object(let data)? = listed.data, case .array(let items)? = data["items"],
              case .array(let issues)? = data["laneErrors"], case .object(let issue)? = issues.first,
              case .object(let item)? = items.first, case .object(let artifacts)? = item["artifacts"]
        else { Issue.record("Missing native record or API blocker"); return }
        #expect(items.count == 1 && artifacts["lane"] == "product-pages")
        #expect(issues.count == 1 && issue["lane"] == "api" && issue["code"] == "configuration_error")

        for arguments in [["list", "--lane", "api"], ["show", "--lane", "api", "--plan-hash", apiHash]] {
            let (code, envelope) = try await invoke(arguments)
            #expect(code == 78 && envelope.error?.code == "configuration_error")
        }
    }

    @Test("an unreadable API record under a fingerprint-verified specification is reported alone, without hiding native artifacts")
    func fingerprintModeIsolatesAPILane() async throws {
        let fixture = ManagedFixture(); defer { fixture.cleanup() }
        try ReleaseRecordArchive.$root.withValue(fixture.root) {
            let plan = try fixture.page()
            _ = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash)
            try ReleaseRecordArchive.directory(fixture.root + "/artifacts/api/" + String(repeating: "b", count: 64))
        }
        guard case .string(let pinned)? = try OfficialAPICatalog.bundled().metadata["specSHA256"] else { Issue.record("missing pin"); return }
        let newer = Data(#"{"openapi":"3.0.1","info":{"version":"99.0"},"paths":{}}"#.utf8)
        let hash = SHA256.hash(data: newer).map { String(format: "%02x", $0) }.joined()
        let cache = fixture.root + "/Library/Caches/Pellar/OfficialAPI"
        try ReleaseRecordArchive.directory(cache)
        try SecureLocalFile.publishPrivate(newer, at: cache + "/" + hash + ".json", replacingExisting: false)
        try SecureLocalFile.publishPrivate(Data(hash.utf8), at: cache + "/" + pinned + ".compatible", replacingExisting: false)

        let output = OutputLines()
        let code = await OfficialAPIOverrides.$environment.withValue(["HOME": fixture.root]) {
            await OfficialSpecificationDownload.$fetch.withValue({ _ in
                Issue.record("Local artifact discovery attempted a download")
                throw URLError(.notConnectedToInternet)
            }) {
                await ASCOverrides.$environment.withValue(["PELLAR_RECORDS_DIRECTORY": fixture.root]) {
                    await CLIRunner.run(root: ArtifactsCommand.self, toolName: "pellar artifacts",
                        arguments: ["list", "--json", "--non-interactive"], channels: .init(out: output.append, err: { _ in }))
                }
            }
        }
        let listed = try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8))
        #expect(code == 0)
        guard case .object(let data)? = listed.data, case .array(let items)? = data["items"],
              case .array(let issues)? = data["laneErrors"], case .object(let issue)? = issues.first else { Issue.record("Missing native record or API blocker"); return }
        #expect(items.count == 1 && issues.count == 1)
        #expect(issue["lane"] == "api" && issue["planHash"] == .string(String(repeating: "b", count: 64)))
    }

}



private final class ManagedAPIWire: ASCTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        lock.withLock { count += 1 }
        if request.method == "GET" {
            #expect(request.path == "/v1/webhooks/hook-1")
            return .init(statusCode: 200, body: Data(#"{"data":{"id":"hook-1","type":"webhooks","attributes":{"name":"Synthetic rename"}}}"#.utf8))
        }
        #expect(request.method == "PATCH")
        return .init(statusCode: 200, body: Data(#"{"data":{"id":"hook-1"},"secret":"private-synthetic-response"}"#.utf8))
    }
}
