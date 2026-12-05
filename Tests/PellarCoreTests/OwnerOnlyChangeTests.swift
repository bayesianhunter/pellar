import PellarCore
import Foundation
import Testing

@Suite("Owner-only changes stay out of the generic API lane")
struct OwnerOnlyChangeTests {
    /// Pinned so a specification update that adds an operation under these
    /// resources shows up here for review.
    static let refused: Set<String> = [
        "users_deleteInstance", "users_updateInstance",
        "users_visibleApps_createToManyRelationship", "users_visibleApps_deleteToManyRelationship",
        "users_visibleApps_replaceToManyRelationship",
        "userInvitations_createInstance", "userInvitations_deleteInstance",
        "certificates_createInstance", "certificates_deleteInstance", "certificates_updateInstance",
        "profiles_createInstance", "profiles_deleteInstance",
        "bundleIds_createInstance", "bundleIds_deleteInstance", "bundleIds_updateInstance",
        "bundleIdCapabilities_createInstance", "bundleIdCapabilities_deleteInstance", "bundleIdCapabilities_updateInstance",
        "appPriceSchedules_createInstance", "appAvailabilitiesV2_createInstance",
        "territoryAvailabilities_updateInstance", "endAppAvailabilityPreOrders_createInstance",
        "inAppPurchasePriceSchedules_createInstance", "inAppPurchaseAvailabilities_createInstance",
        "subscriptionPrices_createInstance", "subscriptionPrices_deleteInstance",
        "subscriptions_prices_deleteToManyRelationship",
        "subscriptionAvailabilities_createInstance",
        "subscriptionPlanAvailabilities_createInstance", "subscriptionPlanAvailabilities_updateInstance",
        "subscriptionPlanAvailabilities_availableTerritories_replaceToManyRelationship",
        "devices_createInstance", "devices_updateInstance",
        "merchantIds_createInstance", "merchantIds_updateInstance", "merchantIds_deleteInstance",
        "passTypeIds_createInstance", "passTypeIds_updateInstance", "passTypeIds_deleteInstance",
        "alternativeDistributionKeys_createInstance", "alternativeDistributionKeys_deleteInstance",
        "subscriptionIntroductoryOffers_createInstance", "subscriptionIntroductoryOffers_updateInstance",
        "subscriptionIntroductoryOffers_deleteInstance", "subscriptions_introductoryOffers_deleteToManyRelationship",
        "subscriptionPromotionalOffers_createInstance", "subscriptionPromotionalOffers_updateInstance",
        "subscriptionPromotionalOffers_deleteInstance",
        "subscriptionOfferCodes_createInstance", "subscriptionOfferCodes_updateInstance",
        "subscriptionOfferCodeCustomCodes_createInstance", "subscriptionOfferCodeCustomCodes_updateInstance",
        "subscriptionOfferCodeOneTimeUseCodes_createInstance", "subscriptionOfferCodeOneTimeUseCodes_updateInstance",
        "inAppPurchaseOfferCodes_createInstance", "inAppPurchaseOfferCodes_updateInstance",
        "inAppPurchaseOfferCodeCustomCodes_createInstance", "inAppPurchaseOfferCodeCustomCodes_updateInstance",
        "inAppPurchaseOfferCodeOneTimeUseCodes_createInstance", "inAppPurchaseOfferCodeOneTimeUseCodes_updateInstance",
        "winBackOffers_createInstance", "winBackOffers_updateInstance", "winBackOffers_deleteInstance",
    ]

    @Test("team access, signing assets, and pricing and availability refuse every grant; their reads stay open")
    func refusedExactly() throws {
        let catalog = try OfficialAPICatalog.bundled()
        let ownerOnly = try catalog.filtered(access: "owner_action_required")
        #expect(Set(ownerOnly.map(\.operationID)) == Self.refused)
        for operation in ownerOnly {
            let input = APIOperationInput(operationID: operation.operationID)
            let error = try #require(throws: OpsError.self) {
                try OfficialAPIMutationPolicy.requireGenericExecution(input: input, catalog: catalog)
            }
            #expect(error.details?["executionRoute"] == "owner_action_required", "\(operation.operationID)")
        }
        let roots = Set(OwnerOnlyChange.resources.keys)
        let reads = catalog.operations.filter { $0.method == "GET" && roots.contains($0.resource) }
        #expect(!reads.isEmpty)
        #expect(reads.allSatisfy { $0.universalAccess == "read_cli" })
    }

    @Test("a subscription update may not carry inline prices or offers, even an empty or null list", arguments:
        ["prices", "introductoryOffers", "promotionalOffers"].flatMap { name in [
            (name, JSONValue.array([["type": "subscriptionPrices", "id": "${new-price}"]])), (name, .array([])), (name, .null),
        ] } + [("prices", nil)])
    func inlineSubscriptionPricing(relationship: String, prices: JSONValue?) throws {
        let catalog = try OfficialAPICatalog.bundled()
        var relationships: [String: JSONValue] = [:]
        if let prices { relationships[relationship] = ["data": prices] }
        let input = APIOperationInput(operationID: "subscriptions_updateInstance", path: ["id": "subscription-1"], body: [
            "data": ["type": "subscriptions", "id": "subscription-1", "attributes": ["name": "Monthly"],
                     "relationships": .object(relationships)],
        ])
        let route = try OfficialAPIMutationPolicy.route(input: input, catalog: catalog)
        #expect(route.kind == (prices == nil ? "exact_plan" : "owner_action_required"))
    }
}
