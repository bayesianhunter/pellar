import PellarASC
import PellarCore
import Foundation

public struct BetaDescriptionExecution: Sendable {
    private let client: ASCClient
    private let now: @Sendable () -> Date
    public init(client: ASCClient, now: @escaping @Sendable () -> Date = { Date() }) { self.client = client; self.now = now }
    private func blocked(_ message: String) -> OpsError { .init(code: .remoteStateError, message: message) }
    private func verifyApp(appID: String, bundleID: String) async throws {
        let app = try await client.getApp(id: appID)
        guard app.id == appID, app.attributes?.bundleId == bundleID else { throw blocked("Description plan does not match ASC app/bundle identity.") }
    }
    public static func validateResource(_ resource: ASCBetaDescriptionResource, appID: String, id: String) throws {
        guard resource.type == "betaAppLocalizations", resource.id == id, AssetLibraryPlan.validID(id),
              resource.relationships?.app?.data?.type == "apps", resource.relationships?.app?.data?.id == appID,
              let locale = resource.attributes?.locale, AssetLibraryPlan.validID(locale) else {
            throw OpsError(code: .remoteStateError, message: "Beta description resource ID, locale or app relationship is missing or mismatched.")
        }
    }
    private func localizations(appID: String) async throws -> [ASCBetaDescriptionResource] {
        let items = try await client.listBetaDescriptions(appID: appID)
        for item in items { try Self.validateResource(item, appID: appID, id: item.id) }
        guard Set(items.map(\.id)).count == items.count, Set(items.compactMap { $0.attributes?.locale }).count == items.count else {
            throw blocked("Duplicate localization IDs or locales prevent proving an exact description target.")
        }
        return items
    }
    public func prepare(appID: String, bundleID: String, attributes: [String: JSONValue]) async throws -> BetaDescriptionPlan.Draft {
        let at = ISO8601DateFormatter().string(from: now())
        _ = try BetaDescriptionPlan.create(.init(createdAt: at, appID: appID, bundleID: bundleID, action: .create, attributes: attributes))
        try await verifyApp(appID: appID, bundleID: bundleID)
        let items = try await localizations(appID: appID)
        let match = items.first { $0.configuration["locale"] == attributes["locale"] }
        let draft = BetaDescriptionPlan.Draft(createdAt: at, appID: appID, bundleID: bundleID, action: match == nil ? .create : .update,
            localizationID: match?.id, baseline: match?.configuration, attributes: attributes)
        _ = try BetaDescriptionPlan.create(draft)
        return draft
    }
    public func execute(plan: BetaDescriptionPlan, store: BetaDescriptionJournalStore, authorization: BetaDescriptionAuthorization?, observeOnly: Bool) async throws -> BetaJournal {
        try plan.validate()
        var journal = try store.load(plan: plan)
        guard journal.status != "complete", journal.status != "cancelled" else { return journal }
        if journal.intent != nil { return try await reconcile(plan: plan, store: store) }
        guard !observeOnly, let authorization else { return journal }
        try authorization.authorize(plan: plan, journal: journal, at: now())
        try await verifyApp(appID: plan.draft.appID, bundleID: plan.draft.bundleID)
        let items = try await localizations(appID: plan.draft.appID)
        if plan.draft.action == .create {
            guard !items.contains(where: { $0.configuration["locale"] == plan.desired["locale"] }) else {
                throw blocked("This locale already exists; prepare its exact ID and baseline, never adopt it after a write.")
            }
        } else {
            guard let item = items.first(where: { $0.id == plan.draft.localizationID }), item.configuration == plan.draft.baseline else {
                throw blocked("Description ID, locale or baseline changed; prepare a new plan and confirmation.")
            }
        }
        let current = try store.load(plan: plan)
        guard current.head == journal.head else { throw blocked("Description run changed during preflight; reconcile first.") }
        try authorization.authorize(plan: plan, journal: current, at: now())
        let attempt = UUID().uuidString.lowercased()
        var evidence: [String: JSONValue] = ["authorization_id": .string(authorization.authorizationID),
            "authorization_sha256": .string(try CanonicalJSON.sha256(of: authorization))]
        if let id = plan.draft.localizationID { evidence["resource_id"] = .string(id) }
        journal = try store.append(plan: plan, expectedHead: current.head, at: now(), kind: .intent, attemptID: attempt, evidence: evidence)
        let intentHead = journal.head
        do {
            let gate = try store.load(plan: plan)
            guard gate.head == intentHead else { throw blocked("Description journal changed before dispatch.") }
            try authorization.authorize(plan: plan, journal: gate, at: now())
        } catch {
            evidence["first_write_dispatched"] = false
            _ = try? store.append(plan: plan, expectedHead: intentHead, at: now(), kind: .abortedNoWrite, attemptID: attempt, evidence: evidence)
            throw error
        }
        do {
            let response: ASCBetaDescriptionResource
            if plan.draft.action == .create { response = try await client.createBetaDescription(appID: plan.draft.appID, attributes: plan.desired) }
            else { response = try await client.updateBetaDescription(id: plan.draft.localizationID!, description: plan.desired["description"]!) }
            guard response.type == "betaAppLocalizations", AssetLibraryPlan.validID(response.id),
                  plan.draft.localizationID == nil || response.id == plan.draft.localizationID else { throw blocked("Mutation returned a mismatched description resource.") }
            _ = try store.append(plan: plan, expectedHead: intentHead, at: now(), kind: .progress, attemptID: attempt, evidence: ["resource_id": .string(response.id)])
            return try await reconcile(plan: plan, store: store)
        } catch {
            // Post-dispatch failures are observe-only, including HTTP errors and malformed responses.
            let latest = try store.load(plan: plan)
            if latest.status == "unknown" {
                _ = try? store.append(plan: plan, expectedHead: latest.head, at: now(), kind: .unknown, attemptID: attempt,
                    evidence: ["reason": "write_or_readback_unresolved"])
            }
            throw error
        }
    }
    public func reconcile(plan: BetaDescriptionPlan, store: BetaDescriptionJournalStore) async throws -> BetaJournal {
        let journal = try store.load(plan: plan)
        guard journal.status == "unknown", let intent = journal.intent, let id = journal.resourceID else { return journal }
        try await verifyApp(appID: plan.draft.appID, bundleID: plan.draft.bundleID)
        let resource = try await client.getBetaDescription(id: id)
        try Self.validateResource(resource, appID: plan.draft.appID, id: id)
        guard resource.configuration == plan.desired else { return journal }
        return try store.append(plan: plan, expectedHead: journal.head, at: now(), kind: .completed, attemptID: intent.attemptID,
            evidence: ["resource_id": .string(id), "app_id": .string(plan.draft.appID), "configuration_sha256": .string(try CanonicalJSON.sha256(of: plan.desired))])
    }
}
