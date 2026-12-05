import PellarCore
import Foundation

public struct ASCAppAvailabilityResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let availableInNewTerritories: Bool?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCTerritoryAvailabilityResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let available: Bool?
        public let releaseDate: String?
        public let preOrderEnabled: Bool?
        public let preOrderPublishDate: String?
        /// Preserve new restriction/status values rather than misclassifying
        /// an unknown value as an available storefront.
        public let contentStatuses: [String]?
    }

    public struct Relationships: Decodable, Sendable {
        public let territory: ASCToOneRelationship?
    }

    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?

    public func validatedTerritoryID() throws -> String {
        guard let linkage = relationships?.territory?.data,
              linkage.type == "territories", !linkage.id.isEmpty else {
            throw OpsError(
                code: .remoteStateError,
                message: "Territory availability did not include its required territory relationship.",
                details: ["territoryAvailabilityId": .string(id)]
            )
        }
        return linkage.id
    }

    /// An observation of current storefront availability, not a grant or a
    /// promise that a future release will become available in that territory.
    public var observedStatus: String {
        guard let available = attributes?.available else { return "unknown" }
        guard available else { return "unavailable" }
        guard let statuses = attributes?.contentStatuses, !statuses.isEmpty else { return "unknown" }
        if statuses.allSatisfy({ $0 == "AVAILABLE" }) { return "available" }
        if statuses.contains(where: Self.isRestriction) { return "blocked" }
        let knownNonRestrictions: Set<String> = [
            "AVAILABLE", "AVAILABLE_FOR_PREORDER_ON_DATE", "PROCESSING_TO_NOT_AVAILABLE",
            "PROCESSING_TO_AVAILABLE", "PROCESSING_TO_PRE_ORDER", "AVAILABLE_FOR_SALE_UNRELEASED_APP",
            "PREORDER_ON_UNRELEASED_APP", "AVAILABLE_FOR_PREORDER",
        ]
        guard statuses.allSatisfy(knownNonRestrictions.contains) else { return "unknown" }
        if statuses.contains(where: { $0.hasPrefix("PROCESSING_") }) { return "pending" }
        if statuses.contains(where: { $0.contains("UNRELEASED_APP") }) { return "unreleased" }
        if statuses.contains(where: { $0.contains("PREORDER") }) { return "preorder" }
        return "unknown"
    }

    private static func isRestriction(_ value: String) -> Bool {
        // Explicit known restrictions, rather than an open-ended prefix rule:
        // future ASC values must remain unknown until their semantics are read.
        restrictions.contains(value)
    }

    private static let restrictions: Set<String> = [
        "MISSING_RATING", "CANNOT_SELL_RESTRICTED_RATING", "BRAZIL_REQUIRED_TAX_ID",
        "BRAZIL_GAMBLING_NOT_VERIFIED", "MISSING_GRN", "UNVERIFIED_GRN",
        "ICP_NUMBER_INVALID", "ICP_NUMBER_MISSING", "TRADER_STATUS_NOT_PROVIDED",
        "TRADER_STATUS_VERIFICATION_FAILED", "TRADER_STATUS_VERIFICATION_STATUS_MISSING",
        "CANNOT_SELL_SEVENTEEN_PLUS_APPS", "CANNOT_SELL_SEXUALLY_EXPLICIT", "CANNOT_SELL_NON_IOS_GAMES",
        "CANNOT_SELL_SEVENTEEN_PLUS_GAMES", "CANNOT_SELL_CASINO", "CANNOT_SELL_CASINO_WITHOUT_GRAC",
        "CANNOT_SELL_CASINO_WITHOUT_AGE_VERIFICATION", "CANNOT_SELL_ADULT_ONLY",
        "CANNOT_SELL_GAMBLING_CONTESTS", "CANNOT_SELL_GAMBLING", "CANNOT_SELL_CONTESTS",
        "CANNOT_SELL_NINETEEN_PLUS_WITHOUT_GRAC", "CANNOT_SELL", "CANNOT_SELL_FREQUENT_INTENSE_GAMBLING",
        "CANNOT_SELL_FREQUENT_INTENSE_ALCOHOL_TOBACCO_DRUGS", "CANNOT_SELL_FREQUENT_INTENSE_VIOLENCE",
        "CANNOT_SELL_FREQUENT_INTENSE_SEXUAL_CONTENT_NUDITY", "CANNOT_SELL_INFREQUENT_MILD_ALCOHOL_TOBACCO_DRUGS",
        "CANNOT_SELL_INFREQUENT_MILD_SEXUAL_CONTENT_NUDITY", "CANNOT_SELL_FREQUENT_INTENSE",
        "CANNOT_SELL_FREQUENT_INTENSE_WITHOUT_GRAC", "CANNOT_SELL_FREQUENT_GAMBLING",
        "CANNOT_SELL_FREQUENT_ALCOHOL_TOBACCO_DRUGS", "CANNOT_SELL_FREQUENT_VIOLENCE",
        "CANNOT_SELL_FREQUENT_SEXUAL_CONTENT_NUDITY", "CANNOT_SELL_INFREQUENT_ALCOHOL_TOBACCO_DRUGS",
        "CANNOT_SELL_INFREQUENT_SEXUAL_CONTENT_NUDITY", "CANNOT_SELL_FREQUENT",
        "CANNOT_SELL_FREQUENT_WITHOUT_GRAC",
    ]
}

extension ASCClient {
    public func listTerritories(
        limit: Int, cursor: String?
    ) async throws -> (items: [ASCTerritoryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v1/territories", baseQuery: [:], limit: limit, cursor: cursor)
    }

    public func getAppAvailability(appID: String) async throws -> ASCAppAvailabilityResource {
        try await fetchSingle(path: "/v1/apps/\(appID)/appAvailabilityV2")
    }

    public func listTerritoryAvailabilities(
        appAvailabilityID: String, limit: Int, cursor: String?
    ) async throws -> (items: [ASCTerritoryAvailabilityResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v2/appAvailabilities/\(appAvailabilityID)/territoryAvailabilities",
            baseQuery: ["include": "territory"], limit: limit, cursor: cursor
        )
    }
}
