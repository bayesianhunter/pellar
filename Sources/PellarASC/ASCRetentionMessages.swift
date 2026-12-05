import Foundation
import PellarCore

extension ASCClient {
    public func retentionResource(_ resource: String, id: String, include: String? = nil) async throws -> ASCAssetLibraryResource {
        switch resource {
        case "retentionMessages": return try await fetchSingle(path: "/v1/retentionMessages/\(try Self.assetIdentifier(id))", query: include.map { ["include": $0] } ?? [:])
        case "retentionMessageVersions": return try await fetchSingle(path: "/v1/retentionMessageVersions/\(try Self.assetIdentifier(id))", query: include.map { ["include": $0] } ?? [:])
        case "retentionMessageLocalizations": return try await fetchSingle(path: "/v1/retentionMessageLocalizations/\(try Self.assetIdentifier(id))", query: include.map { ["include": $0] } ?? [:])
        case "retentionOffers": return try await fetchSingle(path: "/v1/retentionOffers/\(try Self.assetIdentifier(id))", query: include.map { ["include": $0] } ?? [:])
        default: throw OpsError(code: .usageError, message: "Unsupported retention resource.")
        }
    }
    public func retentionMessages(appID: String) async throws -> [ASCAssetLibraryResource] {
        try await retentionCollection(path: "/v1/apps/\(try Self.assetIdentifier(appID))/retentionMessages")
    }
    public func retentionVersions(messageID: String) async throws -> [ASCAssetLibraryResource] {
        try await retentionCollection(path: "/v1/retentionMessages/\(try Self.assetIdentifier(messageID))/versions", query: ["include": "retentionMessage"])
    }
    public func retentionLocalizations(versionID: String) async throws -> [ASCAssetLibraryResource] {
        try await retentionCollection(path: "/v1/retentionMessageVersions/\(try Self.assetIdentifier(versionID))/localizations", query: ["include": "retentionMessageVersion"])
    }
    public func retentionSubscriptions(messageID: String) async throws -> [ASCAssetLibraryResource] {
        try await retentionCollection(path: "/v1/retentionMessages/\(try Self.assetIdentifier(messageID))/subscriptions")
    }
    public func retentionOffers(subscriptionID: String) async throws -> [ASCAssetLibraryResource] {
        try await retentionCollection(path: "/v1/subscriptions/\(try Self.assetIdentifier(subscriptionID))/retentionMessageOffers")
    }
    public func retentionOfferPrices(offerID: String) async throws -> [ASCAssetLibraryResource] {
        try await retentionCollection(path: "/v1/retentionOffers/\(try Self.assetIdentifier(offerID))/prices", query: ["include": "territory,subscriptionPricePoint"])
    }
    public func retentionSubscription(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/subscriptions/\(try Self.assetIdentifier(id))", query: ["include": "group,retentionMessage"])
    }
    public func retentionSubscriptionGroups(appID: String) async throws -> [ASCAssetLibraryResource] {
        try await retentionCollection(path: "/v1/apps/\(try Self.assetIdentifier(appID))/subscriptionGroups")
    }
    public func retentionPricePoints(subscriptionID: String) async throws -> [ASCAssetLibraryResource] {
        try await retentionCollection(path: "/v1/subscriptions/\(try Self.assetIdentifier(subscriptionID))/pricePoints", query: ["include": "territory"])
    }
    public func retentionPricePoint(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/subscriptionPricePoints/\(try Self.assetIdentifier(id))", query: ["include": "territory"])
    }
    public func retentionCurrencies() async throws -> [String: String] {
        let rows = try await retentionCollection(path: "/v1/territories")
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            row.attribute("currency").map { (row.id, $0) }
        })
    }
    public func retentionPlacement(versionID: String) async throws -> ASCAssetLibraryResource? {
        let path = "/v1/retentionMessageVersions/\(try Self.assetIdentifier(versionID))/relationships/placement"
        guard let linkage: ASCAssetLibraryResource = try await fetchIfPresent(path: path, absentOn: .nullData) else { return nil }
        guard linkage.type == "appAssetLibraryPlacements" else { throw OpsError(code: .remoteStateError, message: "Retention placement linkage has an unexpected type.") }
        let placement = try await getAssetLibraryPlacement(id: linkage.id)
        guard placement.type == linkage.type, placement.id == linkage.id else {
            throw OpsError(code: .remoteStateError, message: "Retention placement identity differs from its version linkage.")
        }
        return placement
    }
    private func retentionCollection(path: String, query: [String: String] = [:]) async throws -> [ASCAssetLibraryResource] {
        var result: [ASCAssetLibraryResource] = [], cursor: String?, seen = Set<String>()
        repeat {
            let page: (items: [ASCAssetLibraryResource], pagination: ASCPagination) = try await fetchPages(path: path, baseQuery: query, limit: 200, cursor: cursor)
            result += page.items
            guard page.pagination.hasMore else { break }
            guard let next = page.pagination.nextCursor, seen.insert(next).inserted else {
                throw OpsError(code: .remoteStateError, message: "Retention listing is incomplete or repeated.")
            }
            cursor = next
        } while true
        guard Set(result.map(\.id)).count == result.count else { throw OpsError(code: .remoteStateError, message: "Retention listing contains repeated identities.") }
        return result
    }
}
