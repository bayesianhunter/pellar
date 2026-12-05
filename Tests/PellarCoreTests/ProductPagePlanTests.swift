import PellarCore
import Foundation
import Testing

private func draft(_ operations: [ProductPagePlan.Operation]) -> ProductPagePlan.Draft {
    .init(createdAt: "2026-10-10T00:00:00Z", appID: "1234567890", operations: operations)
}
private let page = ProductPagePlan.Operation(id: "page", action: .createPage, name: "Hydration",
    localizations: [.init(locale: "en-US", promotionalText: "Drink on time.")])

@Suite("store-page plan validation and authorization scope")
struct ProductPagePlanTests {
    @Test("retention review is a sole content-bound action and nested unknown keys are rejected")
    func retentionShape() throws {
        let snapshot = RetentionReviewSnapshot(messageID: "message", versionID: "version", facts: ["app": "1234567890", "message": ["id": "message"], "localizations": [["locale": "en-US", "header": "Value", "body": "History"]], "subscriptions": [], "placement": .null])
        let op = ProductPagePlan.Operation(id: "retention", action: .submitRetentionMessage, platform: "IOS", retentionReview: snapshot)
        let plan = try ProductPagePlan.create(draft([op]))
        #expect(try JSONDecoder().decode(ProductPagePlan.self, from: JSONEncoder().encode(plan)) == plan)
        #expect(throws: OpsError.self) { try ProductPagePlan.create(draft([op, page])) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("plan.json")
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        var rawDraft = try #require(object["draft"] as? [String: Any]), ops = try #require(rawDraft["operations"] as? [[String: Any]])
        var retention = try #require(ops[0]["retentionReview"] as? [String: Any]); retention["unsealedConsent"] = true
        ops[0]["retentionReview"] = retention; rawDraft["operations"] = ops; object["draft"] = rawDraft
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(throws: OpsError.self) { try ProductPageFiles.readPlan(file) }
    }

    @Test("a sealed plan is hash-stable and yields one ordered effect per operation")
    func sealing() throws {
        let plan = try ProductPagePlan.create(draft([page, .init(id: "submit", action: .submitPageVersion, version: .init(operation: "page"))]))
        try plan.validate()
        #expect(plan.planHash == (try ProductPagePlan.create(plan.draft)).planHash)
        #expect(plan.effects.map(\.action) == [.createPage, .submitPageVersion])
        #expect(plan.effects.map(\.id) == ["create_custom_product_page:page", "submit_custom_product_page_version:submit"])
    }

    @Test("invalid drafts are rejected before any artifact exists", arguments: [
        "empty", "duplicateID", "forwardRef", "wrongKindRef", "bothRef", "extraField", "missingField",
        "longPromo", "traffic0", "traffic101", "badPlatform", "duplicateLocale", "noChange", "promoWithoutIdentity", "relativeLink",
    ])
    func rejects(caseName: String) {
        let ops: [ProductPagePlan.Operation]
        switch caseName {
        case "empty": ops = []
        case "duplicateID": ops = [page, page]
        case "forwardRef": ops = [.init(id: "submit", action: .submitPageVersion, version: .init(operation: "page")), page]
        case "wrongKindRef": ops = [page, .init(id: "t", action: .createTreatment, name: "B", experiment: .init(operation: "page"))]
        case "bothRef":
            let ref = try! JSONDecoder().decode(ProductPagePlan.Ref.self, from: Data(#"{"id":"v","operation":"page"}"#.utf8))
            ops = [page, .init(id: "submit", action: .submitPageVersion, version: ref)]
        case "extraField": ops = [.init(id: "start", action: .startExperiment, name: "unexpected", experiment: .init(id: "e"))]
        case "missingField": ops = [.init(id: "exp", action: .createExperiment, name: "A", platform: "IOS")]
        case "longPromo": ops = [.init(id: "page", action: .createPage, name: "P", localizations: [.init(locale: "en-US", promotionalText: String(repeating: "x", count: 171))])]
        case "traffic0": ops = [.init(id: "exp", action: .createExperiment, name: "A", platform: "IOS", trafficProportion: 0)]
        case "traffic101": ops = [.init(id: "exp", action: .createExperiment, name: "A", platform: "IOS", trafficProportion: 101)]
        case "badPlatform": ops = [.init(id: "exp", action: .createExperiment, name: "A", platform: "WATCH_OS", trafficProportion: 10)]
        case "duplicateLocale": ops = [.init(id: "page", action: .createPage, name: "P", localizations: [.init(locale: "en-US"), .init(locale: "en-US")])]
        case "noChange": ops = [.init(id: "promo", action: .updatePageLocalization, page: .init(id: "p"), version: .init(id: "v"),
            localizationID: "l", locale: "en-US", promotionalText: "Same", baselinePromotionalText: "Same")]
        case "promoWithoutIdentity": ops = [.init(id: "promo", action: .updatePageLocalization, localizationID: "l", promotionalText: "New", baselinePromotionalText: "Old")]
        default: ops = [.init(id: "page", action: .createPage, name: "P", deepLink: "hydration", localizations: [.init(locale: "en-US")])]
        }
        #expect(throws: OpsError.self) { _ = try ProductPagePlan.create(draft(ops)) }
    }

    @Test("a created page's version can be referenced by a later localization or submit")
    func pageProducesVersion() throws {
        let plan = try ProductPagePlan.create(draft([page,
            .init(id: "fr", action: .createPageLocalization, version: .init(operation: "page"), locale: "fr-FR"),
            .init(id: "submit", action: .submitPageVersion, version: .init(operation: "page"))]))
        #expect(plan.effects.count == 3)
    }

    @Test("each action's scope is distinct and bound to its own operations")
    func scopes() throws {
        let plan = try ProductPagePlan.create(draft([page, .init(id: "submit", action: .submitPageVersion, version: .init(operation: "page"))]))
        let create = try ProductPageAuthorization.scope(plan: plan, action: .createPage)
        let submit = try ProductPageAuthorization.scope(plan: plan, action: .submitPageVersion)
        #expect(create != submit && create.count == 64)
        let other = try ProductPagePlan.create(draft([.init(id: "page", action: .createPage, name: "Hydration 2",
            localizations: [.init(locale: "en-US", promotionalText: "Drink on time.")]),
            .init(id: "submit", action: .submitPageVersion, version: .init(operation: "page"))]))
        #expect(try ProductPageAuthorization.scope(plan: other, action: .createPage) != create)
    }

    @Test("grants must be exact, bounded and directly confirmed")
    func grantValidation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ppa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try ProductPagePlan.create(draft([page]))
        let journal = try ProductPageJournalStore(url: directory.appendingPathComponent("j.jsonl")).start(plan: plan, at: Date())
        func grant(scope: String? = nil, text: String = "确认创建这个自定产品页。", hours: Double = 1) throws -> ProductPageAuthorization {
            let formatter = ISO8601DateFormatter(), start = Date().addingTimeInterval(-60)
            return .init(planHash: plan.planHash, runID: journal.runID, entries: [.init(authorizationID: "g1", action: .createPage,
                confirmationText: text, authorizedAt: formatter.string(from: start),
                expiresAt: formatter.string(from: start.addingTimeInterval(hours * 3600)),
                scopeSHA256: try scope ?? ProductPageAuthorization.scope(plan: plan, action: .createPage))])
        }
        try grant().validate(plan: plan, journal: journal)
        #expect(throws: OpsError.self) { try grant(scope: String(repeating: "0", count: 64)).validate(plan: plan, journal: journal) }
        #expect(throws: OpsError.self) { try grant(text: "  ").validate(plan: plan, journal: journal) }
        #expect(throws: OpsError.self) { try grant(hours: 24 * 8).validate(plan: plan, journal: journal) }
    }
}
