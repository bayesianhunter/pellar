import PellarASC
import PellarCore
import Foundation

public struct BetaGroupExecution: Sendable {
    private let client: ASCClient
    private let now: @Sendable () -> Date
    public init(client: ASCClient, now: @escaping @Sendable () -> Date = { Date() }) { self.client = client; self.now = now }
    private func blocked(_ message: String) -> OpsError { .init(code: .remoteStateError, message: message) }
    public func verifyApp(_ plan: BetaGroupPlan) async throws {
        let app = try await client.getApp(id: plan.draft.appID)
        guard app.id == plan.draft.appID, app.attributes?.bundleId == plan.draft.bundleID else { throw blocked("The beta-group plan does not match ASC app/bundle identity.") }
    }
    public static func validateGroup(_ group: ASCBetaGroupResource, appID: String, id: String) throws {
        guard group.type == "betaGroups", group.id == id, group.relationships?.app?.data?.type == "apps",
              group.relationships?.app?.data?.id == appID else {
            throw OpsError(code: .remoteStateError, message: "Beta-group response identity/app relationship does not match the sealed plan.")
        }
    }
    public func execute(plan: BetaGroupPlan, store: BetaGroupJournalStore, authorization: BetaGroupAuthorization?, observeOnly: Bool) async throws -> BetaJournal {
        try plan.validate()
        var journal = try store.load(plan: plan)
        guard journal.status != "complete", journal.status != "cancelled" else { return journal }
        if journal.intent != nil { return try await reconcile(plan: plan, store: store) }
        guard !observeOnly, let authorization else { return journal }
        try authorization.authorize(plan: plan, journal: journal, at: now())
        try await verifyApp(plan)
        if plan.draft.action == .create {
            let result = try await client.listBetaGroups(appID: plan.draft.appID, limit: 1000, cursor: nil)
            guard result.items.allSatisfy({ $0.attributes?.name != nil }),
                  Set(result.items.map(\.id)).count == result.items.count, !result.pagination.hasMore else { throw blocked("Cannot prove a unique group name from a partial group listing.") }
            guard !result.items.contains(where: { $0.attributes?.name.map(JSONValue.string) == plan.draft.attributes["name"] }) else {
                throw blocked("A group with this name already exists; select its exact ID and prepare an update, never adopt it by name.")
            }
        } else {
            let group = try await client.getBetaGroup(id: plan.draft.groupID!)
            try Self.validateGroup(group, appID: plan.draft.appID, id: plan.draft.groupID!)
            guard group.configuration == plan.draft.baseline else { throw blocked("Beta-group baseline changed; prepare a new exact plan and confirmation.") }
        }
        let current = try store.load(plan: plan)
        guard current.head == journal.head else { throw blocked("Beta-group run changed during preflight; reconcile first.") }
        try authorization.authorize(plan: plan, journal: current, at: now())
        let attempt = UUID().uuidString.lowercased()
        var evidence: [String: JSONValue] = ["authorization_id": .string(authorization.authorizationID),
            "authorization_sha256": .string(try CanonicalJSON.sha256(of: authorization))]
        if let id = plan.draft.groupID { evidence["resource_id"] = .string(id) }
        journal = try store.append(plan: plan, expectedHead: current.head, at: now(), kind: .intent, attemptID: attempt, evidence: evidence)
        let intentHead = journal.head
        do {
            let gate = try store.load(plan: plan)
            guard gate.head == intentHead else { throw blocked("Beta-group journal changed before dispatch.") }
            try authorization.authorize(plan: plan, journal: gate, at: now())
        } catch {
            evidence["first_write_dispatched"] = .bool(false)
            _ = try? store.append(plan: plan, expectedHead: intentHead, at: now(), kind: .abortedNoWrite, attemptID: attempt, evidence: evidence)
            throw error
        }
        do {
            let response: ASCBetaGroupResource
            if plan.draft.action == .create {
                response = try await client.createBetaGroup(appID: plan.draft.appID, attributes: plan.requestAttributes)
            } else {
                response = try await client.updateBetaGroup(id: plan.draft.groupID!, attributes: plan.requestAttributes)
            }
            guard response.type == "betaGroups", AssetLibraryPlan.validID(response.id),
                  plan.draft.groupID == nil || response.id == plan.draft.groupID else { throw blocked("Mutation returned a mismatched beta-group resource.") }
            _ = try store.append(plan: plan, expectedHead: intentHead, at: now(), kind: .progress, attemptID: attempt,
                evidence: ["resource_id": .string(response.id)])
            return try await reconcile(plan: plan, store: store)
        } catch {
            // Even a 4xx or malformed response is never automatically re-sent.
            let latest = try store.load(plan: plan)
            if latest.status == "unknown" {
                _ = try? store.append(plan: plan, expectedHead: latest.head, at: now(), kind: .unknown, attemptID: attempt,
                    evidence: ["reason": .string("write_or_readback_unresolved")])
            }
            throw error
        }
    }
    public func reconcile(plan: BetaGroupPlan, store: BetaGroupJournalStore) async throws -> BetaJournal {
        let journal = try store.load(plan: plan)
        guard journal.status == "unknown", let intent = journal.intent, let id = journal.resourceID else { return journal }
        try await verifyApp(plan)
        let group = try await client.getBetaGroup(id: id)
        try Self.validateGroup(group, appID: plan.draft.appID, id: id)
        let observed = group.configuration
        let matches = plan.desired.allSatisfy { key, expected in
            if key == "hasAccessToAllBuilds", plan.desired["isInternalGroup"] == .bool(false), [JSONValue.bool(false), .null].contains(expected),
               [JSONValue.bool(false), .null].contains(observed[key] ?? .null) { return true }
            return observed[key] == expected
        }
        guard matches else { return journal }
        var evidence: [String: JSONValue] = ["resource_id": .string(id), "app_id": .string(plan.draft.appID),
            "configuration_sha256": .string(try CanonicalJSON.sha256(of: plan.desired))]
        if let link = group.attributes?.publicLink { evidence["public_link"] = .string(link) }
        return try store.append(plan: plan, expectedHead: journal.head, at: now(), kind: .completed, attemptID: intent.attemptID, evidence: evidence)
    }
}
