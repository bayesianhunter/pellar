import PellarCore
import Foundation

extension ASCClient {
    public func listAppStoreVersions(
        appID: String, marketingVersion: String, platform: String
    ) async throws -> [ASCAppStoreVersionResource] {
        try await listAppStoreVersions(appID: appID, marketingVersion: marketingVersion, platform: platform, includeApp: false)
    }

    public func listAppStoreVersions(
        appID: String, marketingVersion: String, platform: String, includeApp: Bool
    ) async throws -> [ASCAppStoreVersionResource] {
        try await fetchPages(
            path: "/v1/apps/\(appID)/appStoreVersions",
            baseQuery: [
                "filter[versionString]": marketingVersion,
                "filter[platform]": platform,
                "include": includeApp ? "app,build" : "build",
            ], limit: 200, cursor: nil
        ).items
    }

    /// Capped at `limit` items: a caller proving absence must treat a full
    /// result as unproven.
    public func listAppStoreVersions(
        appID: String, platform: String, limit: Int = 200
    ) async throws -> [ASCAppStoreVersionResource] {
        try await listAppStoreVersions(appID: appID, platform: platform, limit: limit, includeApp: false)
    }

    public func listAppStoreVersions(
        appID: String, platform: String, limit: Int = 200, includeApp: Bool
    ) async throws -> [ASCAppStoreVersionResource] {
        var query = ["filter[platform]": platform]
        if includeApp { query["include"] = "app" }
        return try await fetchPages(
            path: "/v1/apps/\(appID)/appStoreVersions",
            baseQuery: query,
            limit: limit, cursor: nil
        ).items
    }

    public func getAppStoreVersion(id: String) async throws -> ASCAppStoreVersionResource {
        try await getAppStoreVersion(id: id, includeApp: false)
    }

    public func getAppStoreVersion(id: String, includeApp: Bool) async throws -> ASCAppStoreVersionResource {
        try await fetchSingle(path: "/v1/appStoreVersions/\(id)", query: ["include": includeApp ? "app,build" : "build"])
    }

    /// Null/404 means no related experience only after the caller proves the parent version.
    public func getAppClipDefaultExperienceID(versionID: String) async throws -> String? {
        guard PhasedReleasePolicyContext.validResourceID(versionID) else { throw OpsError(code: .usageError, message: "Invalid exact App Store version ID.") }
        let linkage: ASCResourceLinkage? = try await fetchIfPresent(
            path: "/v1/appStoreVersions/\(versionID)/relationships/appClipDefaultExperience", absentOn: [.notFound, .nullData]
        ) { _ in OpsError(code: .remoteStateError, message: "App Clip readiness linkage data is missing; absence is unproven.") }
        guard let clip = linkage else { return nil }
        guard clip.type == "appClipDefaultExperiences", PhasedReleasePolicyContext.validResourceID(clip.id) else {
            throw OpsError(code: .remoteStateError, message: "App Clip readiness linkage has an invalid identity.")
        }
        return clip.id
    }

    public func listAppStoreVersionLocalizations(versionID: String) async throws
        -> [ASCAppStoreVersionLocalizationResource]
    {
        let path = "/v1/appStoreVersions/\(versionID)/appStoreVersionLocalizations"
        return try await fetchAll(path: path, query: ["include": "appScreenshotSets,appPreviewSets"],
                                  incomplete: Self.incompleteAssetList(path))
    }

    public func getAppStoreVersionPhasedRelease(versionID: String) async throws
        -> ASCAppStoreVersionPhasedReleaseResource?
    {
        let path = "/v1/appStoreVersions/\(versionID)/appStoreVersionPhasedRelease"
        // Apple returns 200 with `data: null` when no phased release is configured.
        let typed: TypedResource<ASCAppStoreVersionPhasedReleaseResource>? = try await fetchIfPresent(
            path: path, absentOn: .nullData
        ) { _ in OpsError(code: .transportError, message: "Phased release response is missing explicit resource data.") }
        guard let typed else { return nil }
        guard typed.type == "appStoreVersionPhasedReleases", PhasedReleasePolicyContext.validResourceID(typed.resource.id) else {
            throw OpsError(code: .transportError, message: "Phased release response has an invalid resource identity.")
        }
        return typed.resource
    }

    /// A new version record has no localizations, so release notes are
    /// created here before they can be updated.
    public func createAppStoreVersionLocalization(
        versionID: String,
        locale: String,
        whatsNew: String?,
        description: String?,
        keywords: String?,
        promotionalText: String?,
        supportURL: String?,
        marketingURL: String?
    ) async throws -> ASCAppStoreVersionLocalizationResource {
        var attributes: [String: Any] = ["locale": locale]
        if let whatsNew { attributes["whatsNew"] = whatsNew }
        if let description { attributes["description"] = description }
        if let keywords { attributes["keywords"] = keywords }
        if let promotionalText { attributes["promotionalText"] = promotionalText }
        if let supportURL { attributes["supportUrl"] = supportURL }
        if let marketingURL { attributes["marketingUrl"] = marketingURL }
        let body = try Self.jsonBody([
            "data": [
                "type": "appStoreVersionLocalizations",
                "attributes": attributes,
                "relationships": [
                    "appStoreVersion": [
                        "data": ["type": "appStoreVersions", "id": versionID]
                    ]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(
                method: "POST", path: "/v1/appStoreVersionLocalizations", body: body
            )
        )
    }

    /// A nil field is left untouched, never cleared.
    public func updateAppStoreVersionLocalization(
        id: String,
        whatsNew: String?,
        description: String?,
        keywords: String?,
        promotionalText: String?,
        supportURL: String?,
        marketingURL: String?
    ) async throws -> ASCAppStoreVersionLocalizationResource {
        var attributes: [String: Any] = [:]
        if let whatsNew { attributes["whatsNew"] = whatsNew }
        if let description { attributes["description"] = description }
        if let keywords { attributes["keywords"] = keywords }
        if let promotionalText { attributes["promotionalText"] = promotionalText }
        if let supportURL { attributes["supportUrl"] = supportURL }
        if let marketingURL { attributes["marketingUrl"] = marketingURL }
        let body = try Self.jsonBody([
            "data": [
                "type": "appStoreVersionLocalizations",
                "id": id,
                "attributes": attributes,
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(
                method: "PATCH", path: "/v1/appStoreVersionLocalizations/\(id)", body: body
            )
        )
    }

    /// ASC rejects a second record for the same `versionString` and
    /// `platform`, so callers observe first; this is not idempotent.
    public func createAppStoreVersion(
        appID: String, marketingVersion: String, platform: String
    ) async throws -> ASCAppStoreVersionResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "appStoreVersions",
                "attributes": [
                    "versionString": marketingVersion,
                    "platform": platform,
                ],
                "relationships": ["app": ["data": ["type": "apps", "id": appID]]],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/appStoreVersions", body: body)
        )
    }

    /// Chooses the binary a submission carries, so it is its own authorized
    /// effect rather than part of a version update.
    public func bindAppStoreVersionBuild(versionID: String, buildID: String) async throws {
        let body = try Self.jsonBody([
            "data": ["type": "builds", "id": buildID]
        ])
        _ = try await sendExpectingSuccess(
            ASCRequest(
                method: "PATCH",
                path: "/v1/appStoreVersions/\(versionID)/relationships/build",
                body: body
            )
        )
    }

    /// `releaseType` is `MANUAL` or `AFTER_APPROVAL`; no scheduled date is
    /// ever sent.
    public func updateAppStoreVersionReleaseType(
        versionID: String, releaseType: String
    ) async throws -> ASCAppStoreVersionResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "appStoreVersions",
                "id": versionID,
                "attributes": ["releaseType": releaseType],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(
                method: "PATCH", path: "/v1/appStoreVersions/\(versionID)", body: body
            )
        )
    }

    public func requestAppStoreVersionRelease(versionID: String) async throws
        -> ASCAppStoreVersionReleaseRequestResource
    {
        let body = try Self.jsonBody([
            "data": [
                "type": "appStoreVersionReleaseRequests",
                "relationships": ["appStoreVersion": [
                    "data": ["type": "appStoreVersions", "id": versionID]
                ]],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/appStoreVersionReleaseRequests", body: body)
        )
    }
}

/// Reads the JSON:API `type` beside a resource model that does not decode it.
private struct TypedResource<Resource: Decodable & Sendable>: Decodable, Sendable {
    let type: String?
    let resource: Resource
    private enum CodingKeys: String, CodingKey { case type }
    init(from decoder: Decoder) throws {
        type = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .type)
        resource = try Resource(from: decoder)
    }
}
