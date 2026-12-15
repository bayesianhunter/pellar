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

    /// Name and subtitle belong to the app listing but still ship only
    /// through a version's review. A nil field is left untouched, never cleared.
    public func updateAppInfoLocalization(
        id: String, name: String?, subtitle: String?
    ) async throws -> ASCAppInfoLocalizationResource {
        var attributes: [String: Any] = [:]
        if let name { attributes["name"] = name }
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

    /// Apple requires a name to create a listing locale.
    public func createAppInfoLocalization(
        appInfoID: String, locale: String, name: String, subtitle: String?
    ) async throws -> ASCAppInfoLocalizationResource {
        var attributes: [String: Any] = ["locale": locale, "name": name]
        if let subtitle { attributes["subtitle"] = subtitle }
        let body = try Self.jsonBody([
            "data": [
                "type": "appInfoLocalizations",
                "attributes": attributes,
                "relationships": [
                    "appInfo": ["data": ["type": "appInfos", "id": appInfoID]]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/appInfoLocalizations", body: body)
        )
    }
}
