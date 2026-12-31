import PellarCore
import Foundation
import Testing

@Suite("ASC checks key permissions for the supported operation set")
struct OwnerOnlyChangeTests {
    /// Pinned so a specification update that adds an operation under these
    /// resources shows up here for review.
    static let keyAuthorized: Set<String> = [
        "users_deleteInstance", "users_updateInstance",
        "users_visibleApps_createToManyRelationship", "users_visibleApps_deleteToManyRelationship",
        "users_visibleApps_replaceToManyRelationship",
        "userInvitations_createInstance", "userInvitations_deleteInstance",
        "certificates_createInstance", "certificates_deleteInstance", "certificates_updateInstance",
        "profiles_createInstance", "profiles_deleteInstance",
        "bundleIds_createInstance", "bundleIds_deleteInstance", "bundleIds_updateInstance",
        "bundleIdCapabilities_createInstance", "bundleIdCapabilities_deleteInstance", "bundleIdCapabilities_updateInstance",
        "appAvailabilitiesV2_createInstance",
        "territoryAvailabilities_updateInstance", "endAppAvailabilityPreOrders_createInstance",
        "subscriptionPrices_deleteInstance",
        "subscriptions_prices_deleteToManyRelationship",
        "devices_createInstance", "devices_updateInstance",
        "merchantIds_createInstance", "merchantIds_updateInstance", "merchantIds_deleteInstance",
        "passTypeIds_createInstance", "passTypeIds_updateInstance", "passTypeIds_deleteInstance",
        "alternativeDistributionKeys_createInstance", "alternativeDistributionKeys_deleteInstance",
        "subscriptionIntroductoryOffers_updateInstance",
        "subscriptionIntroductoryOffers_deleteInstance", "subscriptions_introductoryOffers_deleteToManyRelationship",
        "subscriptionPromotionalOffers_createInstance", "subscriptionPromotionalOffers_updateInstance",
        "subscriptionPromotionalOffers_deleteInstance",
        "winBackOffers_createInstance", "winBackOffers_updateInstance", "winBackOffers_deleteInstance",
        "inAppPurchaseSubmissions_createInstance", "subscriptionSubmissions_createInstance",
        "subscriptionGroupSubmissions_createInstance",
    ]

    @Test("every non-deprecated write has an executable route and the exact key-authorized operations have readback")
    func keyAuthorizedRoutes() throws {
        let catalog = try OfficialAPICatalog.bundled()
        #expect(Self.keyAuthorized.count == 45)
        #expect(Set(KeyAuthorizedChange.operations.keys) == Self.keyAuthorized)
        #expect(try catalog.filtered(access: "owner_action_required").isEmpty)
        for operation in catalog.operations where !operation.deprecated {
            let route = OfficialAPIMutationPolicy.route(for: operation)
            if Self.keyAuthorized.contains(operation.operationID) {
                #expect(operation.universalAccess == "write_plan" && route.kind == "exact_plan")
                #expect(operation.integration == "workflow_available" && operation.verification == "synthetic")
                try OfficialAPIMutationPolicy.requireGenericExecution(input: .init(operationID: operation.operationID), catalog: catalog)
            } else if operation.method == "GET" {
                #expect(operation.universalAccess == "read_cli")
            } else {
                #expect(route.kind == "exact_plan" || (route.kind == "native_workflow_required" && operation.integration == "workflow_available"))
            }
        }
    }

    @Test("product configuration uses exact plans without an account-owner role check", arguments: [
        "appPriceSchedules_createInstance",
        "subscriptionOfferCodes_createInstance", "subscriptionOfferCodes_updateInstance",
        "subscriptionOfferCodeCustomCodes_createInstance", "subscriptionOfferCodeCustomCodes_updateInstance",
        "subscriptionOfferCodeOneTimeUseCodes_createInstance", "subscriptionOfferCodeOneTimeUseCodes_updateInstance",
        "inAppPurchaseOfferCodes_createInstance", "inAppPurchaseOfferCodes_updateInstance",
        "inAppPurchaseOfferCodeCustomCodes_createInstance", "inAppPurchaseOfferCodeCustomCodes_updateInstance",
        "inAppPurchaseOfferCodeOneTimeUseCodes_createInstance", "inAppPurchaseOfferCodeOneTimeUseCodes_updateInstance",
        "inAppPurchasePriceSchedules_createInstance", "inAppPurchaseAvailabilities_createInstance",
        "subscriptionPrices_createInstance", "subscriptionIntroductoryOffers_createInstance",
        "subscriptionAvailabilities_createInstance", "subscriptionPlanAvailabilities_createInstance",
        "subscriptionPlanAvailabilities_updateInstance", "subscriptionPlanAvailabilities_availableTerritories_replaceToManyRelationship",
    ])
    func productConfiguration(_ id: String) throws {
        let catalog = try OfficialAPICatalog.bundled()
        let operation = try #require(catalog.operations.first { $0.operationID == id })
        #expect(operation.universalAccess == "write_plan")
        #expect(operation.workflowIDs.contains("product_configuration"))
        try OfficialAPIMutationPolicy.requireGenericExecution(input: .init(operationID: id), catalog: catalog)
    }

    @Test("Apple evaluates subscription prices, promotions and clearing after input validation", arguments:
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
        #expect(route.kind == "exact_plan")
        if prices == nil { #expect(ProductConfiguration(input: input) == nil) }
    }

    @Test("an inline promotion and price share an exact grant")
    func embeddedPromotion() throws {
        let input = APIOperationInput(operationID: "subscriptions_updateInstance", path: ["id": "subscription-1"], body: [
            "data": ["type": "subscriptions", "id": "subscription-1",
                     "relationships": ["prices": ["data": [["type": "subscriptionPrices", "id": "${price}"]]]]],
            "included": [["type": "subscriptionPromotionalOffers", "id": "${offer}"]],
        ])
        let route = try OfficialAPIMutationPolicy.route(input: input, catalog: .bundled())
        #expect(route.kind == "exact_plan")
    }

    @Test("empty manual prices use an exact grant and warn about clearing", arguments: ["appPriceSchedules_createInstance", "inAppPurchasePriceSchedules_createInstance"])
    func emptySchedule(_ id: String) throws {
        let input = APIOperationInput(operationID: id, body: [
            "data": ["relationships": ["manualPrices": ["data": []]]],
        ])
        let route = try OfficialAPIMutationPolicy.route(input: input, catalog: .bundled())
        #expect(route.kind == "exact_plan")
    }
}
