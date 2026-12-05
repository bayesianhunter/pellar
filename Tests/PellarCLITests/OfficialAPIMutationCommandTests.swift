import PellarASC
@testable import PellarCLI
import PellarCore
import Foundation
import Testing

private final class SpecificationDownloads: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func record() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
private actor MutationCLIWire: ASCTransporting {
    var calls = 0
    var callsByMethod: [String: Int] = [:]
    var observation: Data?
    func observe(_ body: String) { observation = Data(body.utf8) }
    var denial = false
    func deny() { denial = true }
    func send(_ request: ASCRequest) -> ASCResponse {
        calls += 1
        callsByMethod[request.method, default: 0] += 1
        if request.method == "GET", let observation { return .init(statusCode: 200, body: observation) }
        if denial { return .init(statusCode: 403, body: Data(#"{"errors":[{"status":"403","code":"FORBIDDEN_ERROR"}]}"#.utf8)) }
        return .init(statusCode: 200, body: Data(#"{"data":{"id":"hook-1"},"secret":"private-synthetic-response"}"#.utf8))
    }
}
@Suite("Exact API CLI authorization entry points", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct OfficialAPIMutationCommandTests {
    private func run(_ arguments: [String], wire: MutationCLIWire, nonInteractive: Bool = true) async throws -> Envelope {
        let lines = OutputLines()
        _ = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_ISSUER_ID": "synthetic-issuer", "ASC_KEY_ID": "SYNTHKEY01", "ASC_PRIVATE_KEY_PATH": "/cannot-read-this.p8"]) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments + ["--json"] + (nonInteractive ? ["--non-interactive"] : []), channels: .init(out: lines.append, err: { _ in }))
            }
        }
        return try lines.envelope()
    }
    private func setup(_ directory: URL, wire: MutationCLIWire) async throws -> (String, String) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let catalog = try OfficialAPICatalog.bundled()
        let op = try #require(catalog.operations.first { $0.method == "PATCH" && $0.path == "/v1/webhooks/{id}" })
        let input = APIOperationInput(operationID: op.operationID, path: ["id": "hook-1"], body: ["data": ["id": "hook-1", "type": "webhooks", "attributes": ["name": "Exact synthetic webhook"]]])
        let inputPath = directory.appendingPathComponent("input.json").path, planPath = directory.appendingPathComponent("plan.json").path, journalPath = directory.appendingPathComponent("journal.jsonl").path
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: input), at: inputPath, replacingExisting: false)
        #expect(try await run(["api", "plan", "create", "--input", inputPath, "--output", planPath], wire: wire).ok)
        #expect(try await run(["api", "run", "start", "--plan", planPath, "--journal", journalPath], wire: wire).ok)
        #expect(await wire.calls == 0)
        return (planPath, journalPath)
    }
    @Test("external exact grant executes non-interactively once and persists only a private response")
    func externalGrant() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wire = MutationCLIWire(), (planPath, journalPath) = try await setup(directory, wire: wire)
        let builder = try OfficialAPICatalog.bundled().requestBuilder(), plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: planPath), builder: builder)
        let journal = try APIMutationJournalStore(url: URL(fileURLWithPath: journalPath), builder: builder).load(plan: plan)
        let now = Date(), formatter = ISO8601DateFormatter(), grantURL = directory.appendingPathComponent("grant.json")
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "external-consent", confirmationText: "Rename the exact synthetic webhook", authorizedAt: formatter.string(from: now.addingTimeInterval(-1)), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: journal.runID, at: now, to: grantURL)
        let output = directory.appendingPathComponent("response.json").path
        let arguments = ["api", "run", "apply", "--plan", planPath, "--journal", journalPath, "--authorization", grantURL.path, "--output", output]
        let first = try await run(arguments, wire: wire), second = try await run(arguments, wire: wire)
        let callCount = await wire.calls
        #expect(first.ok && !second.ok && callCount == 1)
        #expect(!EnvelopeEncoding.encode(first).contains("private-synthetic-response"))
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: output)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
    }
    @Test("status and pre-intent cancel read the local journal without downloading or verifying Apple's current specification",
          arguments: [true, false])
    func localRecordWithoutSpecification(incompatibleSpecification: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wire = MutationCLIWire(), (planPath, journalPath) = try await setup(directory, wire: wire)
        let home = directory.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var environment = ["HOME": home.resolvingSymlinksInPath().path]
        if incompatibleSpecification {
            let newer = directory.appendingPathComponent("newer.json")
            try Data(#"{"openapi":"3.1.0","info":{"version":"99.0"},"paths":{},"components":{"schemas":{}}}"#.utf8).write(to: newer)
            environment["PELLAR_OPENAPI_SPEC_PATH"] = newer.path
        }
        let downloads = SpecificationDownloads()
        for verb in ["status", "cancel"] {
            let envelope = try await OfficialAPIOverrides.$environment.withValue(environment) {
                try await OfficialSpecificationDownload.$fetch.withValue({ _ in downloads.record(); throw OpsError(code: .transportError, message: "offline") }) {
                    try await run(["api", "run", verb, "--plan", planPath, "--journal", journalPath], wire: wire)
                }
            }
            #expect(envelope.ok, "\(verb): \(envelope.error?.message ?? "")")
        }
        #expect(downloads.count == 0)
        #expect(await wire.calls == 0)
    }

    @Test("only a concrete denial removes this write from discovery, scoped to the app and signer")
    func scopedWriteDenial() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let op = "analyticsReportRequests_createInstance"
        let wire = MutationCLIWire()
        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        func invoke(_ args: [String], key: String = "KEYONE0001") async throws -> Envelope {
            let lines = OutputLines()
            _ = await ASCOverrides.$environment.withValue(["HOME": root.path, "ASC_ISSUER_ID": "test-issuer",
                "ASC_KEY_ID": key, "ASC_PRIVATE_KEY_PATH": "/unreadable.p8"]) {
                await ASCOverrides.$transport.withValue(wire) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: args + ["--json", "--non-interactive"],
                        channels: .init(out: lines.append, err: { _ in }))
                }
            }
            return try lines.envelope()
        }
        func count(_ app: String, key: String = "KEYONE0001") async throws -> JSONValue? {
            let env = try await invoke(["api", "list", "--app", app, "--search", op], key: key)
            guard case .object(let data)? = env.data else { return nil }
            return data["total"]
        }
        #expect(try await count("111") == 1)
        let input = APIOperationInput(operationID: op, body: ["data": ["type": "analyticsReportRequests",
            "attributes": ["accessType": "ONGOING"], "relationships": ["app": ["data": ["type": "apps", "id": "111"]]]]])
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: input), at: path("input"), replacingExisting: false)
        let options = ["--plan", path("plan"), "--journal", path("journal")]
        #expect(try await invoke(["api", "plan", "create", "--input", path("input"), "--output", path("plan")]).ok)
        #expect(try await invoke(["api", "run", "start"] + options).ok)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: path("plan")), builder: builder)
        let journal = try APIMutationJournalStore(url: URL(fileURLWithPath: path("journal")), builder: builder).load(plan: plan)
        let now = Date(), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "report-grant",
            confirmationText: "Create this report request", authorizedAt: formatter.string(from: now.addingTimeInterval(-10)),
            expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        try APIMutationFiles.writeAuthorization(grant, plan: plan, runID: journal.runID, at: now, to: URL(fileURLWithPath: path("grant")))
        await wire.deny()
        let denied = try await invoke(["api", "run", "apply", "--authorization", path("grant"), "--output", path("result")] + options)
        #expect(!denied.ok)
        #expect(await wire.calls == 1)
        #expect(try await count("111") == 0)
        #expect(try await count("222") == 1)
        #expect(try await count("111", key: "KEYTWO0002") == 1)
        #expect(await wire.calls == 1)
    }

    @Test("observe uses a GET for the sealed app or review and keeps a pending reply distinct from publication", arguments: [false, true])
    func readBackPlannedResult(reply: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = MutationCLIWire(), builder = try OfficialAPICatalog.bundled().requestBuilder()
        let input = reply
            ? APIOperationInput(operationID: "customerReviewResponses_createInstance", body: ["data": ["type": "customerReviewResponses",
                "attributes": ["responseBody": "Planned reply"], "relationships": ["review": ["data": ["type": "customerReviews", "id": "review-1"]]]]])
            : APIOperationInput(operationID: "analyticsReportRequests_createInstance", body: ["data": ["type": "analyticsReportRequests",
                "attributes": ["accessType": "ONGOING"], "relationships": ["app": ["data": ["type": "apps", "id": "app-1"]]]]])
        let now = Date(), formatter = ISO8601DateFormatter()
        let plan = try APIMutationPlan.create(input: input, account: .team(issuerID: "synthetic-issuer", keyID: "SYNTHKEY01"),
            runtimeBindings: [], at: now, builder: builder)
        let planURL = root.appendingPathComponent("plan"), journalURL = root.appendingPathComponent("journal")
        try APIMutationFiles.writePlan(plan, builder: builder, to: planURL)
        let store = APIMutationJournalStore(url: journalURL, builder: builder)
        let initial = try store.start(plan: plan, at: now)
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: initial.runID, authorizationID: "approved",
            confirmationText: "Apply the exact operation", authorizedAt: formatter.string(from: now.addingTimeInterval(-3)),
            expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        _ = try store.claim(plan: plan, authorization: grant, at: now)
        await wire.observe(reply
            ? #"{"data":{"type":"customerReviewResponses","id":"response-1","attributes":{"responseBody":"Planned reply","state":"PENDING_PUBLISH"}}}"#
            : #"{"data":[{"type":"analyticsReportRequests","id":"request-1","attributes":{"accessType":"ONGOING","stoppedDueToInactivity":false}}],"links":{"self":"https://example.invalid"}}"#)
        let args = ["api", "run", "observe", "--plan", planURL.path, "--journal", journalURL.path]
        let seen = try await run(args, wire: wire)
        guard case .object(let data)? = seen.data, case .object(let facts)? = data["businessObservation"] else {
            Issue.record("Missing business observation"); return
        }
        #expect(facts["state"] == "matched")
        #expect(facts["publicationState"] == (reply ? "PENDING_PUBLISH" : nil))
        await wire.observe(reply
            ? #"{"data":{"type":"customerReviewResponses","id":"response-2","attributes":{"responseBody":"Other","state":"PUBLISHED"}}}"#
            : #"{"data":[],"links":{"self":"https://example.invalid"}}"#)
        let ambiguous = try await run(args, wire: wire)
        guard case .object(let other)? = ambiguous.data, case .object(let observation)? = other["businessObservation"] else {
            Issue.record("Missing inconclusive observation"); return
        }
        #expect(observation["state"] == "unknown")
        #expect(await wire.callsByMethod == ["GET": 2])
        #expect(try store.load(plan: plan).status == "unknown")
    }

    @Test("terminal confirmation fails in non-interactive mode, then exact preview can authorize one run")
    func terminalConsent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wire = MutationCLIWire(), (planPath, journalPath) = try await setup(directory, wire: wire)
        let output = directory.appendingPathComponent("response.json").path
        let arguments = ["api", "run", "apply", "--plan", planPath, "--journal", journalPath, "--confirm", "--output", output]
        let blocked = try await APITerminalConfirmation.$prompt.withValue({ _, _ in Issue.record("Non-interactive mode must never prompt"); return "" }) {
            try await run(arguments, wire: wire)
        }
        let blockedCalls = await wire.calls
        #expect(!blocked.ok && blocked.error?.code == "interaction_required" && blockedCalls == 0)
        let refused = try await APITerminalConfirmation.$prompt.withValue({ _, _ in "no" }) { try await run(arguments, wire: wire, nonInteractive: false) }
        let refusedCalls = await wire.calls
        #expect(!refused.ok && refusedCalls == 0)
        let consentDirectory = directory.appendingPathComponent("authorizations")
        #expect(!FileManager.default.fileExists(atPath: consentDirectory.path))
        let accepted = try await APITerminalConfirmation.$prompt.withValue({ preview, phrase in
            #expect(preview.contains("Exact synthetic webhook") && preview.contains("synthetic-issuer")); return phrase
        }) { try await run(arguments, wire: wire, nonInteractive: false) }
        let acceptedCalls = await wire.calls
        #expect(accepted.ok && acceptedCalls == 1)
        let consentFiles = try FileManager.default.contentsOfDirectory(atPath: consentDirectory.path).filter { $0.hasSuffix(".authorization.json") }
        #expect(consentFiles.count == 1)
        let consentFile = consentDirectory.appendingPathComponent(try #require(consentFiles.first))
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: consentFile.path)[.posixPermissions] as? NSNumber)
        let directoryMode = try #require(try FileManager.default.attributesOfItem(atPath: consentDirectory.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600 && directoryMode.intValue & 0o777 == 0o700)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: planPath), builder: builder)
        let journal = try APIMutationJournalStore(url: URL(fileURLWithPath: journalPath), builder: builder).load(plan: plan)
        let grant = try APIMutationFiles.readAuthorization(at: consentFile)
        #expect(consentFile.lastPathComponent == grant.authorizationID + ".authorization.json")
        #expect(grant.planHash == plan.planHash && grant.runID == journal.runID)
        #expect(grant.confirmationText == "APPLY \(plan.planHash) \(journal.runID)")
        try grant.validate(plan: plan, runID: journal.runID, at: Date())
        #expect(throws: OpsError.self) { try grant.validate(plan: plan, runID: UUID().uuidString.lowercased(), at: Date()) }
    }
}
