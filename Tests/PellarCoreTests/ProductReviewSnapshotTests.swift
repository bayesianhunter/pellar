import Foundation
import PellarCore
import Testing

@Suite("Typed product review plans")
struct ProductReviewSnapshotTests {
    func snapshot(identity: APICredentialIdentity = .individual(keyID: "synthetic")) -> ProductReviewSnapshot {
        let target = ProductReviewTarget(kind: .inAppPurchase, parentID: "parent", versionID: "draft", productType: "CONSUMABLE")
        return .init(appID: "101", bundleID: "com.example.app", platform: "IOS", identity: identity, targets: [target],
            facts: ["app": ["id": "101"], "approvedApp": ["id": "live"], "approvedTypes": ["CONSUMABLE": ["id": "approved"]], "targets": .object([target.key: ["sealed": true]])])
    }
    @Test("one action scope seals every ordered submission, item and submit operation")
    func sealedOrder() throws {
        let value = snapshot()
        let plan = try ProductPagePlan.create(.init(createdAt: "2026-11-17T00:00:00Z", appID: "101", operations: ProductReviewOperation.operations(value)))
        #expect(plan.effects.count == 3)
        #expect(Set(plan.effects.map(\.action)) == [.submitProductVersions])
        let changed = try ProductPagePlan.create(.init(createdAt: "2026-11-17T00:00:00Z", appID: "101", operations: ProductReviewOperation.operations(snapshot(identity: .team(issuerID: "issuer", keyID: "synthetic")))))
        #expect(plan.planHash != changed.planHash)
        #expect(try ProductPageAuthorization.scope(plan: plan, action: .submitProductVersions) != ProductPageAuthorization.scope(plan: changed, action: .submitProductVersions))
    }
    @Test("missing, duplicate, reordered or unrelated effects cannot be sealed")
    func exactExpansion() throws {
        let operations = ProductReviewOperation.operations(snapshot())
        let bad: [[ProductPagePlan.Operation]] = [Array(operations.dropFirst()), Array(operations.reversed()), operations + [operations[1]],
            operations + [.init(id: "other", action: .createExperiment, name: "Not authorized", platform: "IOS", trafficProportion: 10)]]
        for operations in bad {
            #expect(throws: OpsError.self) { _ = try ProductPagePlan.create(.init(createdAt: "2026-11-17T00:00:00Z", appID: "101", operations: operations)) }
        }
    }
    @Test("typed product review files reject unknown nested operation keys")
    func unknownShape() throws {
        let plan = try ProductPagePlan.create(.init(createdAt: "2026-11-17T00:00:00Z", appID: "101", operations: ProductReviewOperation.operations(snapshot())))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-shape-\(UUID())")
        try AssetLibraryFiles.prepareDirectory(root); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("plan.json")
        try ProductPageFiles.write(plan, to: url)
        #expect(try ProductPageFiles.readPlan(url) == plan)
        var object = try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: plan)) as! [String: Any]
        var draft = object["draft"] as! [String: Any], operations = draft["operations"] as! [[String: Any]]
        var product = operations[0]["productReview"] as! [String: Any]
        product["unplanned"] = true; operations[0]["productReview"] = product; draft["operations"] = operations; object["draft"] = draft
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        #expect(throws: OpsError.self) { _ = try ProductPageFiles.readPlan(url) }
    }
}
