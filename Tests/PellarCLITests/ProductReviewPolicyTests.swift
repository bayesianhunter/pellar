import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarCLI

private actor HeldProductReviewWire: ASCTransporting {
    private var writes = 0
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        if request.method != "GET" { writes += 1 }
        let data: JSONValue
        switch request.path {
        case "/v1/apps/101": data = ["type": "apps", "id": "101", "attributes": ["bundleId": "com.example.app"]]
        case "/v1/apps/101/inAppPurchasesV2": data = [["type": "inAppPurchases", "id": "parent", "attributes": ["name": "Held Product", "productId": "example.product", "inAppPurchaseType": "CONSUMABLE"]]]
        case "/v1/apps/101/subscriptionGroups", "/v2/inAppPurchases/parent/versions": data = []
        default: throw OpsError(code: .internalError, message: "Submission policy should have stopped before this request")
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: ["data": data]))
    }
    func writeCount() -> Int { writes }
}

private struct ProductPolicyFixture {
    let home: URL
    let registry: URL
    init() throws {
        home = try productReviewTestRoot("review-policy-\(UUID())")
        registry = home.appendingPathComponent("registry")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let config = home.appendingPathComponent(".config/pellar/config.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["schemaVersion": "pellar/1.0.0", "registryDirectories": [registry.path]]).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        try write(enabled: false)
    }
    var environment: [String: String] { ["HOME": home.path, "PELLAR_RECORDS_DIRECTORY": home.appendingPathComponent("records").path] }
    func write(enabled: Bool, id: String = "held") throws {
        let fields: [String: Any] = ["schemaVersion": "pellar/1.0.0", "id": id,
            "repository": ["host": "github.com", "path": "example/app"],
            "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "App", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.app", "expectedTeamID": "EXAMPLE123", "sourcePolicy": "AGENTS.md", "releaseEnabled": enabled]
        let url = registry.appendingPathComponent(id + ".json")
        try JSONSerialization.data(withJSONObject: fields).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func remove() { try? FileManager.default.removeItem(at: home) }
    func invoke(_ args: [String], wire: HeldProductReviewWire) async throws -> (Int32, Envelope) {
        let output = OutputLines()
        let code = await ASCOverrides.$environment.withValue(environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: ProductReviewCommand.self, toolName: "pellar",
                    arguments: args + ["--key-kind", "individual", "--key-id", "synthetic", "--json", "--non-interactive"],
                    channels: .init(out: output.append, err: { _ in }))
            }
        }
        return (code, try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8)))
    }
    func plan(project: String? = nil, policy: String? = nil) throws -> ProductPagePlan {
        let target = ProductReviewTarget(kind: .inAppPurchase, parentID: "parent", versionID: "draft", productType: "CONSUMABLE")
        let snapshot = ProductReviewSnapshot(appID: "101", bundleID: "com.example.app", platform: "IOS", identity: .individual(keyID: "synthetic"),
            projectID: project, projectPolicySHA256: policy, targets: [target], facts: ["app": ["id": "101"], "approvedApp": ["id": "live"],
                "approvedTypes": ["CONSUMABLE": ["id": "approved"]], "targets": .object([target.key: ["sealed": true]])])
        return try ProductPagePlan.create(.init(createdAt: "2026-11-17T00:00:00Z", appID: "101", operations: ProductReviewOperation.operations(snapshot)))
    }
}

@Suite("Product review release hold")
struct ProductReviewPolicyTests {
    @Test("held apps cannot prepare submission with an explicit project or by omitting its bundle-matched project", arguments: [true, false])
    func heldPrepare(explicit: Bool) async throws {
        let fixture = try ProductPolicyFixture(); defer { fixture.remove() }
        let wire = HeldProductReviewWire()
        let args = ["prepare", "--app", "101", "--platform", "IOS", "--target", "inAppPurchase:parent:draft"] + (explicit ? ["--project", "held"] : [])
        let (code, envelope) = try await fixture.invoke(args, wire: wire)
        #expect(code == 78 && envelope.error?.code == "configuration_error")
        #expect(envelope.error?.message.contains("release hold") == true)
        #expect(await wire.writeCount() == 0)
    }
    @Test("an existing grant cannot resume a held app with or without an explicit project", arguments: [true, false])
    func heldResume(explicit: Bool) async throws {
        let fixture = try ProductPolicyFixture(); defer { fixture.remove() }
        let policy = try ASCOverrides.$environment.withValue(fixture.environment) {
            try ProductReviewPolicy.resolve(projectID: "held", registryDirectory: nil, appID: "101", bundleID: "com.example.app", requiresSubmission: false).1
        }
        let plan = try fixture.plan(project: explicit ? "held" : nil, policy: explicit ? policy : nil)
        let path = fixture.home.appendingPathComponent("plan.json"), journalPath = fixture.home.appendingPathComponent("journal.jsonl")
        try ProductPageFiles.write(plan, to: path)
        let journal = try ProductPageJournalStore(url: journalPath).start(plan: plan, at: Date())
        let now = Date(), formatter = ISO8601DateFormatter()
        let grant = ProductPageAuthorization(planHash: plan.planHash, runID: journal.runID, entries: [.init(authorizationID: "held-grant", action: .submitProductVersions,
            confirmationText: "Submit only these exact versions", authorizedAt: formatter.string(from: now.addingTimeInterval(-1)), expiresAt: formatter.string(from: now.addingTimeInterval(3600)),
            scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: .submitProductVersions))])
        let grantPath = fixture.home.appendingPathComponent("grant.json")
        try ProductPageFiles.write(grant, to: grantPath)
        let wire = HeldProductReviewWire()
        let args = ["run", "--stage", "resume", "--plan", path.path, "--journal", journalPath.path, "--authorization", grantPath.path] + (explicit ? ["--project", "held"] : [])
        let (code, envelope) = try await fixture.invoke(args, wire: wire)
        #expect(code == 78 && envelope.error?.message.contains("release hold") == true)
        #expect(await wire.writeCount() == 0)
        #expect(try ProductPageJournalStore(url: journalPath).load(plan: plan).events.count == 1)
    }
    @Test("dispatch rereads a changed hold rather than trusting the enabled hash sealed earlier")
    func freshDispatchHold() async throws {
        let fixture = try ProductPolicyFixture(); defer { fixture.remove() }
        try fixture.write(enabled: true)
        let initial = try ASCOverrides.$environment.withValue(fixture.environment) {
            try ProductReviewPolicy.resolve(projectID: nil, registryDirectory: nil, appID: "101", bundleID: "com.example.app", requiresSubmission: true)
        }
        let wire = HeldProductReviewWire()
        let transport = ProductReviewPolicyTransport(base: wire, binding: .init(projectID: initial.0, registryDirectory: nil,
            appID: "101", bundleID: "com.example.app", policySHA256: initial.1))
        try fixture.write(enabled: false)
        await ASCOverrides.$environment.withValue(fixture.environment) {
            await #expect(throws: OpsError.self) { _ = try await transport.send(.init(method: "PATCH", path: "/v1/reviewSubmissions/original", body: Data())) }
        }
        #expect(await wire.writeCount() == 0)
    }
    @Test("implicit project ambiguity is blocked while a genuinely unconfigured registry needs no fake project")
    func ambiguityAndNoRegistry() throws {
        let fixture = try ProductPolicyFixture(); defer { fixture.remove() }
        try fixture.write(enabled: true)
        try fixture.write(enabled: true, id: "second")
        ASCOverrides.$environment.withValue(fixture.environment) {
            #expect(throws: OpsError.self) { _ = try ProductReviewPolicy.resolve(projectID: nil, registryDirectory: nil,
                appID: "101", bundleID: "com.example.app", requiresSubmission: true) }
        }
        let emptyHome = fixture.home.appendingPathComponent("unconfigured")
        try FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        let noProject = try ASCOverrides.$environment.withValue(["HOME": emptyHome.path]) {
            try ProductReviewPolicy.resolve(projectID: nil, registryDirectory: nil, appID: "101", bundleID: "com.example.app", requiresSubmission: true)
        }
        #expect(noProject.0 == nil && noProject.1 == nil)
    }
    @Test("held projects remain readable and do not prohibit independent metadata preparation")
    func diagnosticAndMetadata() async throws {
        let fixture = try ProductPolicyFixture(); defer { fixture.remove() }
        let wire = HeldProductReviewWire()
        let (inspect, inspection) = try await fixture.invoke(["inspect", "--app", "101", "--project", "held"], wire: wire)
        let (metadata, preparation) = try await fixture.invoke(["metadata-prepare", "--app", "101", "--kind", "inAppPurchase", "--parent", "parent", "--project", "held"], wire: wire)
        #expect(inspect == 0, "Held-project inspection failed: \(String(describing: inspection.error))")
        #expect(metadata == 0, "Held-project metadata preparation failed: \(String(describing: preparation.error))")
        #expect(await wire.writeCount() == 0)
    }
}
