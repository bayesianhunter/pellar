import PellarCore
import Foundation

extension ASCClient {
    public func listAppScreenshotSets(localizationID: String) async throws
        -> [ASCAppStoreAssetSetResource]
    {
        let path = "/v1/appStoreVersionLocalizations/\(localizationID)/appScreenshotSets"
        return try await fetchAll(path: path, incomplete: Self.incompleteAssetList(path))
    }

    public func listAppScreenshots(setID: String) async throws -> [ASCAppStoreAssetResource] {
        let path = "/v1/appScreenshotSets/\(setID)/appScreenshots"
        return try await fetchAll(path: path, incomplete: Self.incompleteAssetList(path))
    }

    static func incompleteAssetList(_ path: String) -> OpsError {
        OpsError(code: .remoteStateError, message: "Asset list is incomplete.", details: ["path": .string(path)])
    }

    public func createAppScreenshotSet(
        localizationID: String,
        screenshotDisplayType: String
    ) async throws -> ASCAppStoreAssetSetResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "appScreenshotSets",
                "attributes": ["screenshotDisplayType": screenshotDisplayType],
                "relationships": [
                    "appStoreVersionLocalization": [
                        "data": [
                            "type": "appStoreVersionLocalizations", "id": localizationID,
                        ]
                    ]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/appScreenshotSets", body: body)
        )
    }

    public func reserveAppScreenshot(
        setID: String,
        fileName: String,
        fileSize: Int64
    ) async throws -> ASCAppStoreAssetResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "appScreenshots",
                "attributes": ["fileName": fileName, "fileSize": fileSize],
                "relationships": [
                    "appScreenshotSet": [
                        "data": ["type": "appScreenshotSets", "id": setID]
                    ]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/appScreenshots", body: body)
        )
    }

    /// Apple keeps this checksum on the resource, so the adapter reads it back
    /// and refuses to seal a mismatch.
    public func commitAppScreenshot(
        id: String,
        sourceFileChecksum: String
    ) async throws -> ASCAppStoreAssetResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "appScreenshots",
                "id": id,
                "attributes": ["uploaded": true, "sourceFileChecksum": sourceFileChecksum],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/appScreenshots/\(id)", body: body)
        )
    }

    /// Irreversible. Replacing a screenshot means delete and re-upload, so
    /// deletion is its own authorized effect.
    public func deleteAppScreenshot(id: String) async throws {
        _ = try await sendExpectingSuccess(
            ASCRequest(method: "DELETE", path: "/v1/appScreenshots/\(id)")
        )
    }

    public func getAppScreenshot(id: String) async throws -> ASCAppStoreAssetResource {
        try await fetchSingle(path: "/v1/appScreenshots/\(id)")
    }

    public func listAppPreviewSets(localizationID: String) async throws
        -> [ASCAppStoreAssetSetResource]
    {
        try await fetchPages(
            path: "/v1/appStoreVersionLocalizations/\(localizationID)/appPreviewSets",
            baseQuery: [:], limit: 200, cursor: nil
        ).items
    }

    public func listAppPreviews(setID: String) async throws -> [ASCAppStoreAssetResource] {
        try await fetchPages(
            path: "/v1/appPreviewSets/\(setID)/appPreviews",
            baseQuery: [:], limit: 200, cursor: nil
        ).items
    }
}
