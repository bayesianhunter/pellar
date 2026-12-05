import Foundation
import Darwin
import PellarASC
import PellarCore
import Testing
@testable import PellarCLI

func productReviewTestRoot(_ component: String) throws -> URL {
    guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
        throw OpsError(code: .configurationError, message: "Cannot resolve the product-review test temporary directory with POSIX realpath.")
    }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved), isDirectory: true).appendingPathComponent(component)
}

private actor ProductReviewCommandWire: ASCTransporting {
    private var requests: [ASCRequest] = []
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        let value: JSONValue
        switch request.path {
        case "/v1/apps/101": value = ["type": "apps", "id": "101", "attributes": ["bundleId": "com.example.app"]]
        case "/v1/apps/101/inAppPurchasesV2": value = [["type": "inAppPurchases", "id": "parent", "attributes": ["name": "Readable Product", "productId": "example.product", "inAppPurchaseType": "CONSUMABLE"]]]
        case "/v1/apps/101/subscriptionGroups", "/v2/inAppPurchases/parent/versions": value = []
        case "/v2/inAppPurchases/parent/appStoreReviewScreenshot": return .init(statusCode: 404, body: Data())
        default: throw OpsError(code: .internalError, message: "Unexpected CLI fixture request")
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: ["data": value]))
    }
    func recorded() -> [ASCRequest] { requests }
}

@Suite("Product review frontend")
struct ProductReviewCommandTests {
    @Test("a 429 without a retry deadline offers only the exact product-pages cancel command")
    func undatedRateLimitExit() async throws {
        let home = try productReviewTestRoot("review-rate-limit-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let target = ProductReviewTarget(kind: .inAppPurchase, parentID: "parent", versionID: "draft", productType: "CONSUMABLE")
        let snapshot = ProductReviewSnapshot(appID: "101", bundleID: "com.example.app", platform: "IOS", identity: .individual(keyID: "synthetic"),
            projectID: nil, projectPolicySHA256: nil, targets: [target], facts: ["app": ["id": "101"], "approvedApp": ["id": "live"],
                "approvedTypes": ["CONSUMABLE": ["id": "approved"]], "targets": .object([target.key: ["sealed": true]])])
        let plan = try ProductPagePlan.create(.init(createdAt: "2026-11-17T00:00:00Z", appID: "101", operations: ProductReviewOperation.operations(snapshot)))
        let planURL = home.appendingPathComponent("plan.json"), journal = home.appendingPathComponent("journal.jsonl")
        try ProductPageFiles.write(plan, to: planURL)
        _ = try ProductPageJournalStore(url: journal).start(plan: plan, at: Date())
        try closeWithUndatedRateLimit(plan: plan, journal: journal)

        let base = ["--plan", planURL.path, "--journal", journal.path], credentials = ["--key-kind", "individual", "--key-id", "synthetic"]
        let wire = ProductReviewCommandWire(), output = OutputLines(), cancelOutput = OutputLines()
        let environment = ["HOME": home.path, "PELLAR_RECORDS_DIRECTORY": home.appendingPathComponent("records").path]
        _ = await ASCOverrides.$environment.withValue(environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: ProductReviewCommand.self, toolName: "pellar", arguments: ["run", "--stage", "status"] + base + credentials
                    + ["--json", "--non-interactive"], channels: .init(out: output.append, err: { _ in }))
            }
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8))
        guard case .object(let data)? = envelope.data, case .object(let next)? = data["nextAction"], case .array(let cancel)? = next["command"] else {
            Issue.record("Missing cancel exit: \(output.text)"); return
        }
        #expect(data["status"] == "rate_limited" && next["kind"] == "blocked" && next["action"] == "inspect_rate_limit")
        #expect(cancel == (["pellar", "product-pages", "run", "cancel"] + base + credentials).map(JSONValue.string))
        _ = await ASCOverrides.$environment.withValue(environment) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: argv(cancel) + ["--json", "--non-interactive"],
                channels: .init(out: cancelOutput.append, err: { _ in }))
        }
        #expect(try ProductPageJournalStore(url: journal).load(plan: plan).cancelled, "Cancel failed: \(cancelOutput.text)")
        #expect(await wire.recorded().isEmpty)
    }
    @Test("metadata version uses version-id rather than the global version flag")
    func versionOption() throws {
        let command = try ProductReviewMetadataPrepareCommand.parse(["--app", "101", "--kind", "inAppPurchase", "--parent", "parent", "--version-id", "draft", "--locale", "en-US", "--name", "Name", "--description", "Description"])
        #expect(command.version == "draft")
    }
    @Test("conflicting operation routes block the full review identity before dispatch; explicit matching profile resolves the conflict")
    func routeConflict() throws {
        let home = try productReviewTestRoot("review-routes-\(UUID())")
        let config = home.appendingPathComponent(".config/pellar/config.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let object: [String: Any] = ["schemaVersion": "pellar/1.0.0", "defaultProfile": "main",
            "profiles": ["main": ["identity": ["kind": "individual", "keyID": "main-key"], "privateKeyPath": "/synthetic/main.p8"],
                         "other": ["identity": ["kind": "individual", "keyID": "other-key"], "privateKeyPath": "/synthetic/other.p8"]],
            "capabilityProfiles": ["reviewSubmissionItems_createInstance": "other"]]
        try JSONSerialization.data(withJSONObject: object).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        try ASCOverrides.$environment.withValue(["HOME": home.path, "PELLAR_RECORDS_DIRECTORY": home.appendingPathComponent("records").path]) {
            let expected = APICredentialIdentity.individual(keyID: "main-key")
            let credentials = try ASCCredentialOptions.parse([])
            let route = try NativeOperationRouting(credentials: credentials, project: nil, app: "101", lockedIdentity: expected)
            let error = #expect(throws: OpsError.self) { try route.validateProductReviewRoutes(action: .submitProductVersions, identity: expected) }
            #expect(error?.details?["operationID"] == .string("reviewSubmissionItems_createInstance"))
            let explicit = try NativeOperationRouting(credentials: ASCCredentialOptions.parse(["--profile", "main"]), project: nil, app: "101", lockedIdentity: expected)
            try explicit.validateProductReviewRoutes(action: .submitProductVersions, identity: expected)
        }
    }
    @Test("metadata draft creation publishes an existing generic API plan without Apple writes or user-named files", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func metadataGenericPlan() async throws {
        let home = try productReviewTestRoot("review-command-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let wire = ProductReviewCommandWire(), output = OutputLines()
        let code = await ASCOverrides.$environment.withValue(["HOME": home.path, "PELLAR_RECORDS_DIRECTORY": home.appendingPathComponent("records").path]) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: ProductReviewCommand.self, toolName: "pellar", arguments: ["metadata-prepare", "--app", "101", "--kind", "inAppPurchase", "--parent", "parent", "--key-kind", "individual", "--key-id", "synthetic", "--json", "--non-interactive"], channels: .init(out: output.append, err: { _ in }))
            }
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8))
        #expect(code == 0, "Metadata preparation failed: \(output.text)")
        guard case .object(let data)? = envelope.data, case .object(let artifacts)? = data["artifacts"], case .string(let path)? = artifacts["planPath"] else {
            Issue.record("Missing managed API plan: \(output.text)"); return
        }
        #expect(path.hasPrefix(home.appendingPathComponent("records").path + "/"))
        let catalog = try OfficialAPICatalog.bundled()
        let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: path), builder: catalog.requestBuilder())
        #expect(plan.draft.input.operationID == "inAppPurchaseVersions_createInstance")
        #expect(plan.draft.account == .individual(keyID: "synthetic"))
        #expect(data["remoteWrites"] == .bool(false))
        #expect(await wire.recorded().allSatisfy { $0.method == "GET" })
    }
    @Test("inspect exposes business names and exact version-creation continuation without silently selecting a target")
    func inspectChoices() async throws {
        let home = try productReviewTestRoot("review-choices-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let wire = ProductReviewCommandWire(), output = OutputLines()
        let code = await ASCOverrides.$environment.withValue(["HOME": home.path, "PELLAR_RECORDS_DIRECTORY": home.appendingPathComponent("records").path]) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: ProductReviewCommand.self, toolName: "pellar", arguments: ["inspect", "--app", "101", "--key-kind", "individual", "--key-id", "synthetic", "--json", "--non-interactive"], channels: .init(out: output.append, err: { _ in }))
            }
        }
        #expect(code == 0)
        #expect(output.text.contains("Readable Product"))
        #expect(output.text.contains("inAppPurchaseVersions_createInstance"))
        try assertContinuation(output.text, startsWith: ["pellar", "product-review", "prepare", "--app", "101"])
        #expect(await wire.recorded().allSatisfy { $0.method == "GET" })
    }

    @Test("a missing screenshot leads to preparation using the original credential")
    func screenshotContinuation() async throws {
        let home = try productReviewTestRoot("review-screenshot-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let wire = ProductReviewCommandWire(), output = OutputLines()
        let code = await ASCOverrides.$environment.withValue(["HOME": home.path, "PELLAR_RECORDS_DIRECTORY": home.appendingPathComponent("records").path]) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: ProductReviewCommand.self, toolName: "pellar",
                    arguments: ["screenshot-inspect", "--app", "101", "--kind", "inAppPurchase", "--parent", "parent",
                        "--key-kind", "individual", "--key-id", "synthetic", "--json", "--non-interactive"],
                    channels: .init(out: output.append, err: { _ in }))
            }
        }
        #expect(code == 0, "Screenshot inspection failed: \(output.text)")
        try assertContinuation(output.text, startsWith: ["pellar", "product-review", "screenshot-prepare", "--app", "101",
            "--kind", "inAppPurchase", "--parent", "parent"])
        #expect(await wire.recorded().allSatisfy { $0.method == "GET" })
    }

    private func assertContinuation(_ output: String, startsWith command: [String]) throws {
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(output.utf8))
        guard case .object(let data)? = envelope.data, case .object(let next)? = data["nextAction"] else {
            Issue.record("Missing continuation: \(output)"); return
        }
        #expect(next["command"] == .array((command + ["--key-kind", "individual", "--key-id", "synthetic"]).map(JSONValue.string)))
    }
}
