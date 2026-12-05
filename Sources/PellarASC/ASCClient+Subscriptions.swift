import PellarCore
import Foundation

extension ASCClient {
    public func listSubscriptionGroups(appID: String) async throws -> [ASCSubscriptionGroupResource] {
        try await fetchPages(
            path: "/v1/apps/\(appID)/subscriptionGroups",
            baseQuery: [:],
            limit: 200,
            cursor: nil
        ).items
    }

    public func listSubscriptions(groupID: String) async throws -> [ASCSubscriptionResource] {
        try await fetchPages(
            path: "/v1/subscriptionGroups/\(groupID)/subscriptions",
            baseQuery: [:],
            limit: 200,
            cursor: nil
        ).items
    }

    public func listSubscriptionIntroductoryOffers(
        subscriptionID: String,
        territory: String
    ) async throws -> [ASCSubscriptionIntroductoryOfferResource] {
        try await fetchPages(
            path: "/v1/subscriptions/\(subscriptionID)/introductoryOffers",
            baseQuery: ["filter[territory]": territory],
            limit: 200,
            cursor: nil
        ).items
    }

    public func listPlanAvailabilities(
        subscriptionID: String
    ) async throws -> [ASCSubscriptionPlanAvailabilityResource] {
        try await fetchPages(
            path: "/v1/subscriptions/\(subscriptionID)/planAvailabilities",
            baseQuery: [:],
            limit: 200,
            cursor: nil
        ).items
    }

    public func listAvailableTerritories(
        planAvailabilityID: String
    ) async throws -> [ASCTerritoryResource] {
        try await fetchPages(
            path: "/v1/subscriptionPlanAvailabilities/\(planAvailabilityID)/availableTerritories",
            baseQuery: [:],
            limit: 1000,
            cursor: nil
        ).items
    }

    public func listSubscriptionPrices(
        subscriptionID: String,
        territory: String
    ) async throws -> [ASCSubscriptionPriceResource] {
        try await fetchPages(
            path: "/v1/subscriptions/\(subscriptionID)/prices",
            baseQuery: [
                "filter[territory]": territory,
                // Without include, ASC may omit the relationship linkage,
                // leaving the configured price point impossible to resolve.
                "include": "subscriptionPricePoint,territory",
            ],
            limit: 200,
            cursor: nil
        ).items
    }

    public func getSubscriptionPricePoint(
        id: String
    ) async throws -> ASCSubscriptionPricePointResource {
        try await fetchSingle(path: "/v1/subscriptionPricePoints/\(id)")
    }
}
