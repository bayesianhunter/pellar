import PellarASC
import PellarCLI
import PellarCore
import Foundation
import Testing

/// Answers GETs from a fixed path table; any write fails the test.
private final class PageWire: ASCTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ASCRequest] = []
    private let table: [String: String]
    init(_ table: [String: String] = [:]) { self.table = table }
    var requests: [ASCRequest] { lock.withLock { storage } }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        lock.withLock { storage.append(request) }
        guard request.method == "GET", let body = table[request.path] else {
            throw OpsError(code: .internalError, message: "Unexpected \(request.method) \(request.path)")
        }
        return .init(statusCode: 200, body: Data(body.utf8))
    }
}
private struct PageResult {
    let exitCode: Int32
    let stdout: [String]
    func data() throws -> [String: JSONValue] {
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(stdout.joined().utf8))
        guard case .object(let value)? = envelope.data else { throw NSError(domain: "page-cli", code: 1) }
        return value
    }
}
private func runPage(_ arguments: [String], wire: PageWire? = nil) async -> PageResult {
    let out = OutputLines(), err = OutputLines()
    let exit = await ASCOverrides.$environment.withValue([:]) {
        await ASCOverrides.$transport.withValue(wire) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                arguments: arguments + ["--json", "--non-interactive"],
                channels: .init(out: { out.append($0) }, err: { err.append($0) }))
        }
    }
    return .init(exitCode: exit, stdout: out.lines)
}
private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("page-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return url
}
private let draftJSON = #"""
{"schemaVersion":"pellar/1.0.0","createdAt":"2026-10-10T00:00:00Z","appID":"1234567890","operations":[
 {"id":"page","action":"create_custom_product_page","name":"Hydration","deepLink":"sample://hydration",
  "localizations":[{"locale":"en-US","promotionalText":"Drink on time."},{"locale":"zh-Hans","promotionalText":"按时喝水。"}]},
 {"id":"submit","action":"submit_custom_product_page_version","version":{"operation":"page"}}]}
"""#

/// Closes the next effect's first write with a 429 that recorded no retry deadline.
func closeWithUndatedRateLimit(plan: ProductPagePlan, journal url: URL) throws {
    let store = ProductPageJournalStore(url: url)
    let journal = try store.load(plan: plan)
    let effect = journal.pending(plan: plan)!
    let grant = ProductPageGrant(authorizationID: UUID().uuidString.lowercased(), action: effect.action, confirmationText: "Confirmed",
        authorizedAt: "2026-10-10T00:00:00Z", expiresAt: "2026-10-11T00:00:00Z",
        scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: effect.action))
    let binding: [String: JSONValue] = ["authorization_id": .string(grant.authorizationID),
        "authorization_sha256": .string(try CanonicalJSON.sha256(of: grant))]
    let attemptID = UUID().uuidString.lowercased()
    let intent = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .intent,
        effectID: effect.id, attemptID: attemptID, evidence: binding)
    _ = try store.append(plan: plan, expectedHead: intent.head, at: Date(), kind: .abortedNoWrite, effectID: effect.id,
        attemptID: attemptID, evidence: binding.merging(["reason": "first_write_rejected", "write_attempt_count": 1,
            "first_write_dispatched": true, "http_status": 429, "error_code": "rate_limited"]) { first, _ in first })
}

func argv(_ command: [JSONValue]) -> [String] { command.dropFirst().map { if case .string(let arg) = $0 { arg } else { "" } } }

@Suite("store-page CLI: offline sealing, per-action templates and read surfaces")
struct ProductPageCommandTests {
    @Test("joint review discloses customer impact for every release policy and preserves product-only scope",
          arguments: ["AFTER_APPROVAL", "SCHEDULED", "MANUAL", "PRODUCT_ONLY"])
    func reviewVisibility(_ release: String) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let target = ProductReviewTarget(kind: .inAppPurchase, parentID: "parent", versionID: "draft", productType: "CONSUMABLE")
        let joint = release != "PRODUCT_ONLY"
        var facts: [String: JSONValue] = ["app": ["id": "101"], "approvedTypes": ["CONSUMABLE": ["id": "approved"]],
            "targets": .object([target.key: ["sealed": true]])]
        if joint {
            var version: [String: JSONValue] = ["id": "version", "appID": "101", "platform": "IOS",
                "versionString": "1.1", "buildID": "build", "buildNumber": "11", "releaseType": .string(release),
                "listingSHA256": .string(String(repeating: "a", count: 64)),
                "phasedRelease": release == "AFTER_APPROVAL" ? ["id": "phase-1", "state": "INACTIVE"] : .null]
            if release == "SCHEDULED" { version["earliestReleaseDate"] = "2030-01-01T00:00:00Z" }
            facts["appStoreVersion"] = .object(version)
        } else {
            facts["approvedApp"] = ["id": "live"]
        }
        let snapshot = ProductReviewSnapshot(appID: "101", bundleID: "com.example.app", platform: "IOS",
            identity: .individual(keyID: "synthetic"), targets: [target], facts: facts,
            appVersion: joint ? .init(versionID: "version", buildID: "build") : nil)
        let plan = try ProductPagePlan.create(.init(createdAt: "2026-10-10T00:00:00Z", appID: "101",
            operations: ProductReviewOperation.operations(snapshot)))
        let url = root.appendingPathComponent("plan.json"), journal = root.appendingPathComponent("journal.jsonl")
        try ProductPageFiles.write(plan, to: url)
        _ = try ProductPageJournalStore(url: journal).start(plan: plan, at: Date())
        let wire = PageWire(), base = ["--plan", url.path, "--journal", journal.path]
        let show = await runPage(["product-pages", "plan", "show"] + base, wire: wire)
        #expect(try show.data()["customerVisible"] == .bool(joint))
        let result = await runPage(["product-pages", "plan", "authorization-template",
            "--action", ProductPageAction.submitProductVersions.rawValue] + base, wire: wire)
        let data = try result.data()
        #expect(data["customerVisible"] == .bool(joint))
        #expect(data["requiresDirectConfirmation"] == true && data["liveVerified"] == nil)
        let preview = try #require(data["preview"]?.adsArray?.first?.adsString)
        if joint {
            #expect(preview.contains(release == "AFTER_APPROVAL" ? "Phased release phase-1 is INACTIVE" : "No phased release"))
        }
        switch release {
        case "MANUAL": #expect(preview.contains("separate manual release"))
        case "AFTER_APPROVAL": #expect(preview.contains("automatically after approval"))
        case "SCHEDULED": #expect(preview.contains("automatically after approval from 2030-01-01T00:00:00Z"))
        default: #expect(preview.contains("Product versions only"))
        }
        #expect(wire.requests.isEmpty)
    }

    @Test("retention CLI discovers exact versions, seals copy and resumes an unsubmitted run without Apple writes")
    func retentionReviewPlanFlow() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("review.json"), journal = root.appendingPathComponent("review.jsonl")
        let message = #"{"type":"retentionMessages","id":"message","attributes":{"referenceName":"Value"}}"#
        let version = #"{"type":"retentionMessageVersions","id":"version","attributes":{"state":"PREPARE_FOR_SUBMISSION"},"relationships":{"retentionMessage":{"data":{"type":"retentionMessages","id":"message"}}}}"#
        let wire = PageWire([
            "/v1/apps/app/retentionMessages": "{\"data\":[\(message)]}",
            "/v1/retentionMessages/message/versions": "{\"data\":[\(version)]}",
            "/v1/retentionMessageVersions/version": "{\"data\":\(version)}",
            "/v1/retentionMessageVersions/version/localizations": #"{"data":[{"type":"retentionMessageLocalizations","id":"copy","attributes":{"locale":"en-US","header":"Keep your progress","body":"Your saved history remains available."},"relationships":{"retentionMessageVersion":{"data":{"type":"retentionMessageVersions","id":"version"}}}}]}"#,
            "/v1/retentionMessages/message/subscriptions": #"{"data":[]}"#,
            "/v1/retentionMessageVersions/version/relationships/placement": #"{"data":null}"#,
            "/v1/apps/app/reviewSubmissions": #"{"data":[]}"#,
        ])
        #expect(await runPage(["retention-messages", "list", "--app", "app"], wire: wire).exitCode == 0)
        let shown = await runPage(["retention-messages", "show", "--app", "app", "--message", "message"], wire: wire)
        #expect(shown.exitCode == 0)
        #expect(shown.stdout.joined().contains("Keep your progress"))
        #expect(await runPage(["retention-messages", "show", "--app", "app", "--message", "foreign"], wire: wire).exitCode != 0)
        let prepare = ["retention-messages", "review-prepare", "--app", "app", "--message-version", "version", "--platform", "IOS", "--output", output.path]
        #expect(await runPage(prepare, wire: wire).exitCode == 0)
        let plan = try ProductPageFiles.readPlan(output)
        #expect(plan.draft.operations[0].retentionReview?.versionID == "version")
        let original = try Data(contentsOf: output)
        _ = await runPage(prepare, wire: wire)
        #expect(try Data(contentsOf: output) == original)
        let base = ["--plan", output.path, "--journal", journal.path]
        #expect(await runPage(["product-pages", "run", "start"] + base, wire: wire).exitCode == 0)
        let template = await runPage(["product-pages", "plan", "authorization-template"] + base + ["--action", "submit_retention_message_version"], wire: wire)
        #expect(template.exitCode == 0)
        #expect(try template.data()["customerVisible"] == true)
        let status = await runPage(["retention-messages", "review-status"] + base, wire: wire)
        #expect(status.exitCode == 0)
        #expect(try status.data()["status"] == "unknown")
        #expect(wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("asset review prepares a private immutable plan and reuses the exact-grant CLI without hand-authored JSON")
    func assetReviewPlanFlow() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("review.json"), journal = root.appendingPathComponent("review.jsonl")
        let image = #"{"type":"appAssetLibraryImages","id":"image","attributes":{"state":"PREPARE_FOR_SUBMISSION","fileName":"header.png","fileSize":100,"category":"CREATIVE_ASSETS","specId":"header-spec"}}"#
        let wire = PageWire([
            "/v1/apps/app/assetLibrary": #"{"data":{"type":"appAssetLibraries","id":"library"}}"#,
            "/v1/appStoreVersions/live": #"{"data":{"type":"appStoreVersions","id":"live","attributes":{"appVersionState":"READY_FOR_DISTRIBUTION","platform":"IOS"},"relationships":{"app":{"data":{"type":"apps","id":"app"}}}}}"#,
            "/v1/appAssetLibraryImages/image": "{\"data\":\(image)}",
            "/v1/appAssetLibraries/library/images": "{\"data\":[\(image)]}",
            "/v1/appAssetLibraryImages/image/placements": #"{"data":[]}"#,
            "/v1/apps/app/reviewSubmissions": #"{"data":[]}"#,
        ])
        let prepare = ["asset-library", "review-prepare", "--app", "app", "--platform", "IOS",
            "--review-version", "live", "--image", "image", "--output", output.path]
        let result = await runPage(prepare, wire: wire)
        #expect(result.exitCode == 0)
        #expect(try result.data()["networkWrites"] == false)
        let plan = try ProductPageFiles.readPlan(output)
        #expect(plan.draft.operations[0].reviewAssets?.first?.id == "image")
        let bytes = try Data(contentsOf: output)
        _ = await runPage(prepare, wire: wire)
        #expect(try Data(contentsOf: output) == bytes)
        let base = ["--plan", output.path, "--journal", journal.path]
        #expect(await runPage(["product-pages", "run", "start"] + base, wire: wire).exitCode == 0)
        let template = await runPage(["product-pages", "plan", "authorization-template"] + base
            + ["--action", "submit_asset_library_assets"], wire: wire)
        #expect(template.exitCode == 0)
        #expect(try template.data()["requiresDirectConfirmation"] == true)
        #expect(try template.data()["customerVisible"] == false)
        let unsubmitted = await runPage(["asset-library", "review-status"] + base, wire: wire)
        #expect(unsubmitted.exitCode != 0)
        #expect(wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("plan create/show/template and run start/status never contact ASC")
    func offlinePlanFlow() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("draft.json"), plan = root.appendingPathComponent("plan.json")
        let journal = root.appendingPathComponent("run/journal.jsonl")
        try Data(draftJSON.utf8).write(to: input)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let wire = PageWire()
        let created = await runPage(["product-pages", "plan", "create", "--input", input.path, "--output", plan.path], wire: wire)
        #expect(created.exitCode == 0)
        guard case .array(let preview)? = try created.data()["preview"] else { Issue.record("no preview"); return }
        #expect(preview.count == 3)
        #expect(preview.contains { $0 == .string("[submit] submit_custom_product_page_version: SUBMIT result of page to App Review (new review submission; customer-visible after approval)") })
        #expect((await runPage(["product-pages", "plan", "create", "--input", input.path, "--output", plan.path])).exitCode == 0)
        let shown = await runPage(["product-pages", "plan", "show", "--plan", plan.path], wire: wire)
        #expect(try shown.data()["actions"] == .array(["create_custom_product_page", "submit_custom_product_page_version"]))
        let base = ["--plan", plan.path, "--journal", journal.path]
        #expect((await runPage(["product-pages", "run", "start"] + base, wire: wire)).exitCode == 0)
        let wrong = await runPage(["product-pages", "plan", "authorization-template"] + base + ["--action", "submit_custom_product_page_version"], wire: wire)
        #expect(wrong.exitCode != 0)
        let template = await runPage(["product-pages", "plan", "authorization-template"] + base + ["--action", "create_custom_product_page"], wire: wire)
        #expect(template.exitCode == 0)
        let templateData = try template.data()
        #expect(templateData["customerVisible"] == .bool(false) && templateData["requiresDirectConfirmation"] == .bool(true))
        let status = await runPage(["product-pages", "run", "status"] + base, wire: wire)
        #expect(try status.data()["status"] == .string("awaiting_authorization"))
        #expect(wire.requests.isEmpty)
    }

    @Test("a 429 without a retry deadline offers only the exact cancel command, and a template refuses with it")
    func undatedRateLimitExit() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("draft.json"), planURL = root.appendingPathComponent("plan.json")
        let journal = root.appendingPathComponent("run/journal.jsonl")
        try Data(draftJSON.utf8).write(to: input)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let wire = PageWire(), base = ["--plan", planURL.path, "--journal", journal.path]
        #expect(await runPage(["product-pages", "plan", "create", "--input", input.path, "--output", planURL.path], wire: wire).exitCode == 0)
        #expect(await runPage(["product-pages", "run", "start"] + base, wire: wire).exitCode == 0)
        try closeWithUndatedRateLimit(plan: try ProductPageFiles.readPlan(planURL), journal: journal)

        let status = try await runPage(["product-pages", "run", "status"] + base, wire: wire).data()
        #expect(status["status"] == "rate_limited")
        guard case .object(let next)? = status["nextAction"], case .array(let cancel)? = next["command"] else {
            Issue.record("Missing cancel exit"); return
        }
        #expect(next["kind"] == "blocked" && next["action"] == "inspect_rate_limit")
        #expect(cancel == (["pellar", "product-pages", "run", "cancel"] + base).map(JSONValue.string))
        let template = await runPage(["product-pages", "plan", "authorization-template"] + base + ["--action", "create_custom_product_page"], wire: wire)
        #expect(template.exitCode == OpsErrorCode.rateLimited.exitCode)
        let refusal = try JSONDecoder().decode(Envelope.self, from: Data(template.stdout.joined().utf8)).error
        #expect(refusal?.details == .object(["nextAction": .object(next)]))
        #expect(try await runPage(argv(cancel), wire: wire).data()["status"] == "cancelled")
        #expect(wire.requests.isEmpty)
    }

    @Test("an unknown draft key is rejected rather than ignored")
    func strictDraft() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("draft.json")
        try Data(draftJSON.replacingOccurrences(of: #""name":"Hydration""#, with: #""name":"Hydration","visible":true"#).utf8).write(to: input)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let result = await runPage(["product-pages", "plan", "create", "--input", input.path, "--output", root.appendingPathComponent("p.json").path])
        #expect(result.exitCode != 0)
    }

    @Test("read commands use only GETs and expose url, state and traffic")
    func reads() async throws {
        let wire = PageWire([
            "/v1/apps/1234567890/appCustomProductPages": #"{"data":[{"type":"appCustomProductPages","id":"p1","attributes":{"name":"Hydration","url":"https://apps.apple.com/app/id1234567890?ppid=p1","visible":true}}]}"#,
            "/v1/apps/1234567890/appStoreVersionExperimentsV2": #"{"data":[{"type":"appStoreVersionExperiments","id":"e1","attributes":{"name":"A/B","state":"APPROVED","trafficProportion":30,"platform":"IOS"}}]}"#,
            "/v1/appCustomProductPageLocalizations/l1": #"{"data":{"type":"appCustomProductPageLocalizations","id":"l1","attributes":{"locale":"en-US","promotionalText":"Drink."}}}"#,
            "/v1/appCustomProductPageLocalizations/l1/placements": #"{"data":[]}"#,
            "/v1/appCustomProductPageLocalizations/l1/appScreenshotSets": #"{"data":[]}"#,
        ])
        let pages = await runPage(["custom-product-pages", "list", "--app", "1234567890"], wire: wire)
        #expect(pages.exitCode == 0)
        #expect(String(describing: try pages.data()["items"]).contains("ppid=p1"))
        let experiments = await runPage(["experiments", "list", "--app", "1234567890"], wire: wire)
        #expect(String(describing: try experiments.data()["items"]).contains("trafficProportion"))
        let localization = await runPage(["custom-product-pages", "localization", "--localization-id", "l1"], wire: wire)
        #expect(try localization.data()["feature"] == .string("CUSTOM_PRODUCT_PAGES"))
        #expect(wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("the product-pages guide topic resolves")
    func guide() async throws {
        let result = await runPage(["guide", "--topic", "product-pages"])
        #expect(result.exitCode == 0)
        #expect(try result.data()["topic"] == .string("product-pages"))
    }
}
