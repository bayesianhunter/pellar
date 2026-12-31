import Foundation

/// Only catalogued reads may be selected. An observation parent never changes the wire request.
public struct APIMutationReadback: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case instance, relationship, parentList, parentResource, embeddedRelationship, collection, inverse, responseOnly
    }
    public let kind: Kind
    public let path: String?
    public let parentID: String?
    public let leaderboardID: String?
    public let resourceType: String
    public let method: String

    // An existing seal covers the exact original text. Recovery instructions always come from the current route.
    private var sealedGuidance: String?
    private enum CodingKeys: String, CodingKey {
        case kind, path, parentID, leaderboardID, resourceType, method
        case sealedGuidance = "guidance"
    }

    var binding: Self {
        var result = self
        result.sealedGuidance = nil
        return result
    }

    public var guidance: String {
        switch kind {
        case .instance:
            return method == "DELETE"
                ? "Confirm an explicit NOT_FOUND for this resource. A permission error cannot establish deletion."
                : "Read the exact resource and compare requested fields. Record the private response for jobs, uploads and effects beyond the resource."
        case .relationship:
            return "Compare exact linkage after the change. For replacements check order and membership across every page."
        case .embeddedRelationship:
            return "Compare the included relationship under the exact Game Center resource. Partial linkage is inconclusive."
        case .inverse:
            return "Verify the reverse relationship for every affected member."
        case .collection:
            return "Check the selected sandbox tester in the complete account list. Never disclose other tester identities."
        case .parentList where resourceType == "gameCenterLeaderboardSetMemberLocalizations":
            return "Supply the leaderboard set as --parent-id and its leaderboard as --leaderboard-id. Verify both before changing the child."
        case .parentList, .parentResource:
            return "Pass --parent-id to api plan create. Check the original parent before dispatch and verify the exact child after dispatch."
        case .responseOnly:
            return Self.recovery[resourceType] ??
                "Save the private response using api run apply --output. Inspect the affected parent or service before any new request. No independent direct read is available."
        }
    }

    public var needsParent: Bool { kind == .parentList || kind == .parentResource }

    public static func resolve(_ input: APIOperationInput, catalog: OfficialAPICatalog,
                               parentID: String? = nil, leaderboardID: String? = nil) throws -> Self? {
        guard let operation = catalog.operations.first(where: { $0.operationID == input.operationID }),
              !operation.deprecated, operation.method != "GET",
              try OfficialAPIMutationPolicy.route(input: input, catalog: catalog).kind == "exact_plan",
              !APIMutationPlan.observedCreationOperations.contains(input.operationID),
              ProductConfiguration(input: input) == nil,
              input.keyAuthorizedChange == nil || (parents[operation.resource] != nil && (operation.method != "POST" || operation.resource == "endAppAvailabilityPreOrders")) else {
            if parentID != nil || leaderboardID != nil { throw invalidParent }
            return nil
        }
        return try route(operation, catalog: catalog, parentID: parentID, leaderboardID: leaderboardID)
    }

    package static func route(_ operation: OfficialAPICatalog.Operation, catalog: OfficialAPICatalog,
                              parentID: String? = nil, leaderboardID: String? = nil) throws -> Self {
        let path = operation.path
        let type = String(path.split(separator: "/")[1])
        func read(_ path: String) -> Bool {
            catalog.operations.contains { $0.path == path && $0.method == "GET" && !$0.deprecated }
        }
        func route(_ kind: Kind, _ target: String?, type override: String? = nil) throws -> Self {
            if let parentID {
                guard kind == .parentResource || kind == .parentList,
                      APIMutationJournal.validCreatedID(parentID) else { throw invalidParent }
            }
            if let leaderboardID {
                guard type == "gameCenterLeaderboardSetMemberLocalizations", parentID != nil,
                      APIMutationJournal.validCreatedID(leaderboardID) else { throw invalidParent }
            } else if type == "gameCenterLeaderboardSetMemberLocalizations", parentID != nil { throw invalidParent }
            return .init(kind: kind, path: target, parentID: parentID, leaderboardID: leaderboardID, resourceType: override ?? type,
                         method: operation.method)
        }
        if path.contains("/relationships/") {
            if read(path) {
                return try route(.relationship, path)
            }
            let parent = String(path.prefix { $0 != "{" }) + "{id}"
            if type.hasPrefix("gameCenter"), read(parent) {
                return try route(.embeddedRelationship, parent)
            }
            let inverse = ["/v1/apps/{id}/relationships/betaTesters": "/v1/betaTesters/{id}/relationships/apps",
                           "/v1/builds/{id}/relationships/betaGroups": "/v1/betaGroups/{id}/relationships/builds"]
            if let reverse = inverse[path], read(reverse) {
                return try route(.inverse, reverse)
            }
        } else {
            let target = operation.method == "POST" ? path + "/{id}" : path
            if read(target), target.hasSuffix("/{id}") {
                return try route(.instance, target)
            }
            if type == "sandboxTesters", read("/v2/sandboxTesters") {
                return try route(.collection, "/v2/sandboxTesters")
            }
            if type == "gameCenterLeaderboardSetMemberLocalizations" {
                return try route(.parentList, "/v1/gameCenterLeaderboardSetMemberLocalizations")
            }
            if let parent = parents[type], read(parent.path) {
                return try route(parent.single ? .parentResource : .parentList, parent.path,
                    type: type == "endAppAvailabilityPreOrders" ? "territoryAvailabilities" : type)
            }
        }
        return try route(.responseOnly, nil)
    }

    private static var invalidParent: OpsError {
        .init(code: .usageError, message: "Use --parent-id only for parent reads. Leaderboard member localizations require both --parent-id and --leaderboard-id.")
    }

    private static let parents: [String: (path: String, single: Bool)] = [
        "bundleIdCapabilities": ("/v1/bundleIds/{id}/bundleIdCapabilities", false),
        "territoryAvailabilities": ("/v2/appAvailabilities/{id}/territoryAvailabilities", false),
        "endAppAvailabilityPreOrders": ("/v2/appAvailabilities/{id}/territoryAvailabilities", false),
        "subscriptionIntroductoryOffers": ("/v1/subscriptions/{id}/introductoryOffers", false),
        "subscriptionPrices": ("/v1/subscriptions/{id}/prices", false),
        "ageRatingDeclarations": ("/v1/appInfos/{id}/ageRatingDeclaration", true),
        "gameCenterDetailPlayers": ("/v1/gameCenterDetails/{id}/blockedPlayers", false),
        "betaAppClipInvocationLocalizations": ("/v1/betaAppClipInvocations/{id}", false),
        "appTags": ("/v1/apps/{id}/appTags", false),
        "betaRecruitmentCriteria": ("/v1/betaGroups/{id}/betaRecruitmentCriteria", true),
        "marketplaceSearchDetails": ("/v1/apps/{id}/marketplaceSearchDetail", true),
        "gameCenterMatchmakingRules": ("/v1/gameCenterMatchmakingRuleSets/{id}/rules", false),
        "gameCenterMatchmakingTeams": ("/v1/gameCenterMatchmakingRuleSets/{id}/teams", false),
        "gameCenterScoreModerations": ("/v2/gameCenterLeaderboards/{id}/gameCenterScoreModerations", false),
    ]

    private static let recovery = [
        "gameCenterLeaderboardEntrySubmissions": "Check the player, board and recorded score in Game Center. Never repeat a submission to recover a receipt.",
        "gameCenterPlayerAchievementSubmissions": "Verify the player's progress in Game Center. A successful response alone cannot prove it is visible.",
        "gameCenterMatchmakingRuleSetTests": "Save the private test response with --output and inspect the rule results separately from deployed matchmaking behavior.",
        "betaTesterInvitations": "Check tester enrollment and delivery separately. Do not send a second invitation based on a missing receipt.",
        "buildBetaNotifications": "Check build access and notification delivery with the intended audience. Do not notify again automatically.",
        "webhookPings": "Compare webhooks_deliveries_getToManyRelated with the receiver's event log. A ping receipt cannot establish delivery.",
        "webhookDeliveries": "Check the original webhook delivery history and receiver event before requesting any redelivery.",
        "subscriptionPriceChangePreviews": "Save and inspect the private preview with --output. The preview does not change subscription prices.",
        "subscriptionPriceTierEqualizations": "Save and check the private equalization table with --output before a separate pricing plan.",
        "sandboxTestersClearPurchaseHistoryRequest": "Verify the sandbox tester purchase history separately before repeating any reset.",
    ]
}

extension APIMutationPlan {
    package var creationReceipt: (type: String, key: String, schema: String, required: Bool)? {
        if let existing = draft.input.creationReceipt { return existing }
        guard let readback = draft.readback, readback.method == "POST",
              [.instance, .parentList, .parentResource].contains(readback.kind),
              let body = draft.input.body, (try? APIJSONPointer.value(in: body, at: "/data/type")) == .string(readback.resourceType) else { return nil }
        return (readback.resourceType, "created_resource_id", "pellar/api-mutations/1.3.0", true)
    }
}
