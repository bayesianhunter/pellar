import PellarCore
import Foundation

extension ASCClient {
    public func listAppInfos(appID: String) async throws -> [ASCAppInfoResource] {
        try await fetchPages(
            path: "/v1/apps/\(appID)/appInfos", baseQuery: [:], limit: 200, cursor: nil
        ).items
    }

    /// Never written: the questionnaire is a legal declaration about the
    /// product, not a release step.
    public func getAgeRatingDeclaration(
        appInfoID: String
    ) async throws -> ASCAgeRatingDeclarationResource {
        try await fetchSingle(path: "/v1/appInfos/\(appInfoID)/ageRatingDeclaration")
    }

    public func listTerritoryAgeRatings(appInfoID: String) async throws -> [ASCTerritoryAgeRatingResource] {
        try await fetchAll(
            path: "/v1/appInfos/\(appInfoID)/territoryAgeRatings", query: ["include": "territory"], bound: 1_000,
            incomplete: OpsError(code: .remoteStateError, message: "Territory age ratings exceeded the complete-list safety limit.")
        )
    }

    public func listAppInfoLocalizations(
        appInfoID: String
    ) async throws -> [ASCAppInfoLocalizationResource] {
        try await fetchPages(
            path: "/v1/appInfos/\(appInfoID)/appInfoLocalizations",
            baseQuery: [:], limit: 200, cursor: nil
        ).items
    }

    /// The subtitle belongs to the app listing but still ships only through a
    /// version's review.
    public func updateAppInfoLocalization(
        id: String, subtitle: String?
    ) async throws -> ASCAppInfoLocalizationResource {
        var attributes: [String: Any] = [:]
        if let subtitle { attributes["subtitle"] = subtitle }
        let body = try Self.jsonBody([
            "data": [
                "type": "appInfoLocalizations", "id": id, "attributes": attributes,
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(
                method: "PATCH", path: "/v1/appInfoLocalizations/\(id)", body: body
            )
        )
    }
}
