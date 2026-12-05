import Foundation
import Testing
@testable import PellarCore

@Suite("Standalone asset review intent")
struct StandaloneAssetReviewPlanTests {
    private func draft(_ assets: [[String: Any]], extra: [String: Any] = [:]) throws -> ProductPagePlan.Draft {
        var operation: [String: Any] = ["id": "review", "action": "submit_asset_library_assets",
            "platform": "IOS", "libraryID": "library", "reviewVersionID": "live-version", "reviewAssets": assets]
        operation.merge(extra) { _, new in new }
        return try JSONDecoder().decode(ProductPagePlan.Draft.self, from: JSONSerialization.data(withJSONObject: [
            "schemaVersion": "pellar/1.0.0", "createdAt": "2026-11-06T00:00:00Z", "appID": "app", "operations": [operation],
        ]))
    }
    private func asset(_ id: String = "image", name: String = "header.png") -> [String: Any] {
        ["id": id, "mediaType": "IMAGE", "fileName": name, "fileSize": 100,
         "category": "CREATIVE_ASSETS", "specID": "header-spec"]
    }
    @Test("review seals exact asset metadata and separates its authorization scope")
    func exactIntent() throws {
        let first = try ProductPagePlan.create(draft([asset()]))
        let changed = try ProductPagePlan.create(draft([asset(name: "other.png")]))
        #expect(first.planHash != changed.planHash)
        let action = try #require(ProductPageAction(rawValue: "submit_asset_library_assets"))
        #expect(try ProductPageAuthorization.scope(plan: first, action: action)
            != ProductPageAuthorization.scope(plan: changed, action: action))
        let bytes = try CanonicalJSON.data(for: first)
        #expect(try JSONDecoder().decode(ProductPagePlan.self, from: bytes) == first)
    }
    @Test("empty or duplicate asset batches and unrelated page writes are refused")
    func invalidBatches() throws {
        for values in [[], [asset(), asset()]] {
            #expect(throws: OpsError.self) { try ProductPagePlan.create(draft(values)) }
        }
        #expect(throws: OpsError.self) {
            try ProductPagePlan.create(draft([asset()], extra: ["name": "unplanned page"]))
        }
    }

    @Test("existing store-page draft canonical bytes and hashes remain unchanged")
    func legacyDraft() throws {
        let original = Data(#"{"appID":"app","createdAt":"2026-11-06T00:00:00Z","operations":[{"action":"create_custom_product_page","id":"page","localizations":[{"locale":"en-US"}],"name":"Page"}],"schemaVersion":"pellar/1.0.0"}"#.utf8)
        let value = try JSONDecoder().decode(ProductPagePlan.Draft.self, from: original)
        let plan = try ProductPagePlan.create(value)
        #expect(try CanonicalJSON.data(for: value) == original)
        #expect(try CanonicalJSON.sha256(of: CanonicalJSON.value(from: original)) == plan.planHash)
    }

    @Test("asset journal correlations cannot be swapped, shrunk or completed with incomplete evidence",
        arguments: ["swap", "shrink", "duplicate", "foreign", "submission", "missingSubmission", "partial", "draftState"])
    func journalEvidence(reason: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("asset-review-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try ProductPagePlan.create(draft([asset("one"), asset("two")]))
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal"))
        var journal = try store.start(plan: plan, at: Date())
        let effect = plan.effects[0].id, attempt = UUID().uuidString.lowercased()
        journal = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .intent,
            effectID: effect, attemptID: attempt, evidence: ["authorization_id": "grant", "authorization_sha256": .string(String(repeating: "a", count: 64))])
        let initial: [String: JSONValue] = ["resource_id": "submission", "submission_id": "submission",
            "asset_item_ids": .object(["IMAGE:one": "item-one"])]
        journal = try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .progress,
            effectID: effect, attemptID: attempt, evidence: initial)
        var evidence = initial
        var kind = EffectJournalEvent.Kind.progress
        switch reason {
        case "swap": evidence["asset_item_ids"] = .object(["IMAGE:one": "different"])
        case "shrink": evidence["asset_item_ids"] = .object([:])
        case "duplicate": evidence["asset_item_ids"] = .object(["IMAGE:one": "item-one", "IMAGE:two": "item-one"])
        case "foreign": evidence["asset_item_ids"] = .object(["IMAGE:one": "item-one", "IMAGE:other": "item-two"])
        case "submission": kind = .unknown; evidence["resource_id"] = "different"; evidence["submission_id"] = "different"
        default:
            kind = .completed
            evidence["observation"] = "matched"
            evidence["submission_state"] = "WAITING_FOR_REVIEW"
            if reason != "partial" { evidence["asset_item_ids"] = .object(["IMAGE:one": "item-one", "IMAGE:two": "item-two"]) }
            if reason == "missingSubmission" { evidence.removeValue(forKey: "submission_id") }
            if reason == "draftState" { evidence["submission_state"] = "READY_FOR_REVIEW" }
        }
        #expect(throws: OpsError.self) {
            try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: kind,
                effectID: effect, attemptID: attempt, evidence: evidence)
        }
        #expect(try store.load(plan: plan).head == journal.head)
    }
}
