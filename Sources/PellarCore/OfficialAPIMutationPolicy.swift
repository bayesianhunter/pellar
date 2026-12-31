import Foundation

/// Shared by every public mutation entry point. A raw grant cannot replace
/// existing release/readiness/deletion proofs or a separately gated workflow.
public enum OfficialAPIMutationPolicy {
    public struct Route: Encodable, Equatable, Sendable {
        public let kind: String
        public let commands: [String]
        public let reason: String
        public let guardedBodyPointers: [String]
        init(kind: String, commands: [String], reason: String, guardedBodyPointers: [String] = []) {
            self.kind = kind; self.commands = commands; self.reason = reason; self.guardedBodyPointers = guardedBodyPointers
        }
    }
    public static func route(operationID: String, catalog: OfficialAPICatalog) throws -> Route {
        guard let operation = catalog.operations.first(where: { $0.operationID == operationID }) else {
            throw OpsError(code: .usageError, message: "Unknown official operationID.")
        }
        return route(for: operation)
    }
    public static func route(for operation: OfficialAPICatalog.Operation) -> Route {
        guard operation.method != "GET" else { return .init(kind: "read", commands: ["pellar api read"], reason: "Official read operation.") }
        if let configuration = ProductConfiguration(rawValue: operation.operationID) {
            return .init(kind: "exact_plan", commands: ["pellar api plan", "pellar api run"],
                reason: configuration.preview)
        }
        if let change = KeyAuthorizedChange.operations[operation.operationID] {
            return .init(kind: "exact_plan", commands: ["pellar api plan", "pellar api run"], reason: change.preview)
        }
        let parts = operation.path.split(separator: "/")
        let root = parts.count > 1 ? String(parts[1]) : ""
        if let change = OwnerOnlyChange(root: root, path: operation.path) {
            return change.route
        }
        if root == "appStoreVersionPromotions" {
            return .init(kind: "native_workflow_required", commands: ["pellar ppo-promotions prepare", "pellar ppo-promotions status", "pellar api run"],
                reason: "PPO promotion requires exact non-running experiment, treatment, version and complete media-effect proofs with independent irreversible-effect authorization.")
        }
        if ["gameCenterAchievementReleases", "gameCenterLeaderboardReleases", "gameCenterLeaderboardSetReleases",
            "gameCenterActivityVersionReleases", "gameCenterChallengeVersionReleases"].contains(root) {
            return .init(kind: "native_workflow_required", commands: ["pellar api show", "pellar api list --access native_workflow_required --integration not_integrated"],
                reason: "Deprecated Game Center release operations have no integrated lifecycle or authorization gate.")
        }
        if operation.operationID == "appStoreVersions_createInstance" {
            return .init(kind: "native_workflow_required", commands: ["pellar app-store-versions prepare-draft", "pellar release", "pellar api run"],
                reason: "Standalone drafts require explicit app/version/platform, current project policy and fresh version absence proofs. Build binding, review submission and release retain separate native authorization.")
        }
        if operation.operationID == ProtectedAPIAction.createInternalTester.operationID {
            return .init(kind: "native_workflow_required", commands: ["pellar api plan prepare"],
                reason: "Use api plan prepare with the registered project, one team email and one internal group. Creation without a group, external enrollment at creation and inline build access are unsupported.")
        }
        if (try? ProtectedAPIAction(operationID: operation.operationID)) != nil {
            return .init(kind: "native_workflow_required", commands: ["pellar api plan prepare", "pellar api run"],
                reason: "Exact protected preparation and fresh project/resource proofs are required; an ordinary raw API grant cannot enable this action.")
        }
        if root == "appStoreVersionPhasedReleases" {
            return .init(kind: "native_workflow_required", commands: ["pellar phased-releases prepare", "pellar api run"],
                reason: "Phased operations require independent preparation and live project/version/build/rollout gates; never use them for initial public release.")
        }
        if ["reviewSubmissions", "reviewSubmissionItems"].contains(root) {
            return .init(kind: "native_workflow_required", commands: ["pellar release", "pellar product-pages", "pellar asset-library review-prepare", "pellar retention-messages review-prepare"],
                reason: "App versions, store pages and standalone assets require their distinct native readiness, ownership, exact-content and authorization gates; raw review grants cannot substitute for them.")
        }
        if ["buildUploads", "buildUploadFiles", "betaAppReviewSubmissions", "appStoreVersions", "appStoreVersionSubmissions",
            "appStoreVersionReleaseRequests", "reviewSubmissions", "reviewSubmissionItems"].contains(root)
            || (operation.method == "POST" && ((root == "builds" && (operation.path.contains("/relationships/betaGroups") || operation.path.contains("/relationships/individualTesters")))
                || (root == "betaGroups" && (operation.path.contains("/relationships/builds") || operation.path.contains("/relationships/betaTesters")))
                || (root == "betaTesters" && (operation.path.contains("/relationships/builds") || operation.path.contains("/relationships/betaGroups"))))) {
            return .init(kind: "native_workflow_required", commands: ["pellar release", "pellar plan", "pellar run"],
                reason: "Release, submission and build delivery retain the native rollout, readiness, artifact and authorization gates.")
        }
        if root == "betaGroups" && !operation.path.contains("/relationships/") && ["POST", "PATCH"].contains(operation.method) {
            return .init(kind: "native_workflow_required", commands: ["pellar beta-groups"],
                reason: "Group audience and public-link policy require the native exact baseline and explicit enrollment policy.")
        }
        if root == "appStoreVersionExperiments" {
            return .init(kind: "native_workflow_required", commands: ["pellar product-pages", "pellar experiments"],
                reason: "Use experiments stop-prepare for an irreversible stop and the native workflow for starting. Name and traffic-only edits accept exact plans.")
        }
        if operation.method == "DELETE" && ["appAssetLibraryImages", "appAssetLibraryVideos", "appAssetLibraryPlacements"].contains(root) {
            return .init(kind: "native_workflow_required", commands: ["pellar asset-library"],
                reason: "Material deletion retains placement proofs and independent irreversible confirmation.")
        }
        if root == "appClipDefaultExperiences", ["POST", "PATCH"].contains(operation.method) {
            return .init(kind: "exact_plan", commands: ["pellar api plan", "pellar api run"],
                reason: "App Clip metadata authoring is available; version binding must use the fixed protected preparation lane.",
                guardedBodyPointers: ["/data/relationships/releaseWithAppStoreVersion/data"])
        }
        return .init(kind: "exact_plan", commands: ["pellar api plan", "pellar api run"],
            reason: "One specification-bound operation, public credential identity, exact grant and single-dispatch journal.")
    }
    public static func route(input: APIOperationInput, catalog: OfficialAPICatalog) throws -> Route {
        let candidate = try route(operationID: input.operationID, catalog: catalog)
        if let body = input.body {
            if input.operationID == "appStoreVersionExperimentsV2_updateInstance",
               case .object(let root) = body, Set(root.keys) == ["data"],
               case .object(let data)? = root["data"], Set(data.keys) == ["type", "id", "attributes"],
               case .object(let attributes)? = data["attributes"], !attributes.isEmpty,
               Set(attributes.keys).isSubset(of: ["name", "trafficProportion"]) {
                return .init(kind: "exact_plan", commands: ["pellar api plan", "pellar api run"],
                    reason: "Verify the exact experiment name or traffic split. Starting and stopping require separate authorization.")
            }
            for pointer in candidate.guardedBodyPointers {
                guard let value = try? APIJSONPointer.value(in: body, at: pointer) else { continue }
                if input.operationID.hasPrefix("appClipDefaultExperiences_") || (value != .null && value != .array([])) {
                    return .init(kind: "native_workflow_required", commands: ["pellar api plan prepare", "pellar release"],
                        reason: "Inline protected relationship changes require their separate native preparation workflow.")
                }
            }
        }
        return candidate
    }
    public static func requireGenericExecution(input: APIOperationInput, catalog: OfficialAPICatalog) throws {
        let route = try route(input: input, catalog: catalog)
        guard route.kind == "exact_plan" else {
            throw OpsError(code: .interactionRequired, message: route.reason,
                details: ["executionRoute": .string(route.kind), "commands": .array(route.commands.map(JSONValue.string))])
        }
    }
    public static func route(plan: APIMutationPlan, catalog: OfficialAPICatalog) throws -> Route {
        if let context = plan.draft.policyContext {
            try context.validate(input: plan.draft.input)
            let kind: String
            switch context { case .phasedRelease: kind = "guarded_phased_plan"; case .protectedOperation: kind = "guarded_operation_plan"; case .ppoPromotion: kind = "guarded_ppo_promotion_plan" }
            return .init(kind: kind, commands: ["pellar api run"],
                reason: "Exact policy context is sealed; dispatch still requires current registry policy and fresh ASC facts.")
        }
        return try route(input: plan.draft.input, catalog: catalog)
    }
    public static func requireJournalStart(plan: APIMutationPlan, catalog: OfficialAPICatalog) throws {
        let route = try route(plan: plan, catalog: catalog)
        guard ["exact_plan", "guarded_phased_plan", "guarded_operation_plan", "guarded_ppo_promotion_plan"].contains(route.kind) else {
            throw OpsError(code: .interactionRequired, message: route.reason,
                details: ["executionRoute": .string(route.kind), "commands": .array(route.commands.map(JSONValue.string))])
        }
    }
}

package enum ProductConfiguration: String, CaseIterable, Sendable {
    case appPriceSchedule = "appPriceSchedules_createInstance"
    case iapOffer = "inAppPurchaseOfferCodes_createInstance"
    case subscriptionOffer = "subscriptionOfferCodes_createInstance"
    case iapCustomCode = "inAppPurchaseOfferCodeCustomCodes_createInstance"
    case subscriptionCustomCode = "subscriptionOfferCodeCustomCodes_createInstance"
    case iapBatch = "inAppPurchaseOfferCodeOneTimeUseCodes_createInstance"
    case subscriptionBatch = "subscriptionOfferCodeOneTimeUseCodes_createInstance"
    case updateIAPOffer = "inAppPurchaseOfferCodes_updateInstance"
    case updateSubscriptionOffer = "subscriptionOfferCodes_updateInstance"
    case updateIAPCustomCode = "inAppPurchaseOfferCodeCustomCodes_updateInstance"
    case updateSubscriptionCustomCode = "subscriptionOfferCodeCustomCodes_updateInstance"
    case updateIAPBatch = "inAppPurchaseOfferCodeOneTimeUseCodes_updateInstance"
    case updateSubscriptionBatch = "subscriptionOfferCodeOneTimeUseCodes_updateInstance"
    case iapPriceSchedule = "inAppPurchasePriceSchedules_createInstance"
    case iapAvailability = "inAppPurchaseAvailabilities_createInstance"
    case subscriptionPrice = "subscriptionPrices_createInstance"
    case introductoryOffer = "subscriptionIntroductoryOffers_createInstance"
    case subscriptionUpdate = "subscriptions_updateInstance"
    case legacyAvailability = "subscriptionAvailabilities_createInstance"
    case planAvailability = "subscriptionPlanAvailabilities_createInstance"
    case updatePlanAvailability = "subscriptionPlanAvailabilities_updateInstance"
    case replaceTerritories = "subscriptionPlanAvailabilities_availableTerritories_replaceToManyRelationship"

    static let promotionalOffers = "/data/relationships/promotionalOffers/data"
    static let inlineRelationships = ["/data/relationships/prices/data",
        "/data/relationships/introductoryOffers/data", promotionalOffers]

    package var createdOfferType: String? {
        switch self {
        case .iapOffer, .subscriptionOffer, .iapCustomCode, .subscriptionCustomCode, .iapBatch, .subscriptionBatch:
            String(rawValue.prefix(while: { $0 != "_" }))
        default: nil
        }
    }

    var requiresIssuanceReceipt: Bool {
        switch self {
        case .iapBatch, .subscriptionBatch, .iapCustomCode, .subscriptionCustomCode: true
        default: false
        }
    }

    var preview: String {
        switch self {
        case .subscriptionUpdate:
            "Review every subscription term, promotion and cleared relationship. An empty list may remove existing terms. Apple checks eligibility."
        case .iapOffer, .subscriptionOffer, .iapCustomCode, .subscriptionCustomCode, .iapBatch, .subscriptionBatch:
            "Check the product, offer, eligibility, prices, environment, expiration and quantity. Authorize creation once. Read one-time values separately into a private file."
        case .updateIAPOffer, .updateSubscriptionOffer, .updateIAPCustomCode, .updateSubscriptionCustomCode, .updateIAPBatch, .updateSubscriptionBatch:
            "Check the exact offer or code ID and active status. Deactivation can permanently prevent redemption."
        default:
            "Preview the exact product, prices, territories and terms. Empty price lists may remove existing prices. App Store Connect checks the signing key. Verify the result with api run observe."
        }
    }

    package init?(input: APIOperationInput) {
        guard let operation = Self(rawValue: input.operationID) else { return nil }
        if operation == .subscriptionUpdate {
            guard let body = input.body, Self.inlineRelationships.contains(where: {
                (try? APIJSONPointer.value(in: body, at: $0)) != nil
            }) else { return nil }
        }
        self = operation
    }
}

public enum OwnerOnlyChange: String, CaseIterable, Sendable {
    case teamAccess = "team access"
    case signingAssets = "signing assets"
    case pricingAndAvailability = "pricing and availability"

    /// Default for mutations under these path roots, including relationship endpoints.
    public static let resources: [String: OwnerOnlyChange] = [
        "users": .teamAccess, "userInvitations": .teamAccess,
        "certificates": .signingAssets, "profiles": .signingAssets,
        "bundleIds": .signingAssets, "bundleIdCapabilities": .signingAssets, "devices": .signingAssets,
        "merchantIds": .signingAssets, "passTypeIds": .signingAssets, "alternativeDistributionKeys": .signingAssets,
        "appPriceSchedules": .pricingAndAvailability, "appAvailabilities": .pricingAndAvailability,
        "territoryAvailabilities": .pricingAndAvailability, "endAppAvailabilityPreOrders": .pricingAndAvailability,
        "inAppPurchasePriceSchedules": .pricingAndAvailability, "inAppPurchaseAvailabilities": .pricingAndAvailability,
        "subscriptionPrices": .pricingAndAvailability, "subscriptionAvailabilities": .pricingAndAvailability,
        "subscriptionPlanAvailabilities": .pricingAndAvailability,
        "subscriptionIntroductoryOffers": .pricingAndAvailability, "subscriptionPromotionalOffers": .pricingAndAvailability,
        "subscriptionOfferCodes": .pricingAndAvailability, "subscriptionOfferCodeCustomCodes": .pricingAndAvailability,
        "subscriptionOfferCodeOneTimeUseCodes": .pricingAndAvailability, "inAppPurchaseOfferCodes": .pricingAndAvailability,
        "inAppPurchaseOfferCodeCustomCodes": .pricingAndAvailability,
        "inAppPurchaseOfferCodeOneTimeUseCodes": .pricingAndAvailability, "winBackOffers": .pricingAndAvailability,
    ]

    /// Relationship endpoints under other roots that change the same things.
    public static let relationshipPaths: [String: OwnerOnlyChange] = [
        "/v1/subscriptions/{id}/relationships/prices": .pricingAndAvailability,
        "/v1/subscriptions/{id}/relationships/introductoryOffers": .pricingAndAvailability,
    ]

    init?(root: String, path: String) {
        guard let change = Self.resources[root] ?? Self.relationshipPaths[path] else { return nil }
        self = change
    }

    var route: OfficialAPIMutationPolicy.Route {
        .init(kind: "owner_action_required", commands: ["pellar api read", "pellar api show"],
              reason: "Pellar reserves this \(rawValue) change for the account owner in App Store Connect. Reads stay available.")
    }
}
