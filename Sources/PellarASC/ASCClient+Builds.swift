import PellarCore
import Foundation

extension ASCClient {
    /// `marketingVersion` scopes the result to one pre-release version train.
    /// Build numbers are unique and increasing *within* a train, not across an
    /// app, so any "next build number" derivation must filter first.
    public func listBuilds(
        appID: String?,
        marketingVersion: String? = nil,
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCBuildResource], pagination: ASCPagination) {
        var query = ["sort": "-uploadedDate"]
        if let appID {
            query["filter[app]"] = appID
        }
        if let marketingVersion {
            query["filter[preReleaseVersion.version]"] = marketingVersion
        }
        return try await fetchPages(path: "/v1/builds", baseQuery: query, limit: limit, cursor: cursor)
    }

    public func getBuild(id: String) async throws -> ASCBuildResource {
        try await fetchSingle(path: "/v1/builds/\(id)")
    }

    public func getBuildApp(id: String) async throws -> ASCAppResource {
        try await fetchSingle(path: "/v1/builds/\(id)/app")
    }

    public func getBuildPreReleaseVersion(id: String) async throws -> ASCPreReleaseVersionResource {
        try await fetchSingle(path: "/v1/builds/\(id)/preReleaseVersion")
    }

    public func createBuildUpload(
        appID: String,
        marketingVersion: String,
        buildNumber: String,
        platform: String
    ) async throws -> ASCBuildUploadResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "buildUploads",
                "attributes": [
                    "cfBundleShortVersionString": marketingVersion,
                    "cfBundleVersion": buildNumber,
                    "platform": platform,
                ],
                "relationships": [
                    "app": [
                        "data": ["type": "apps", "id": appID]
                    ]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/buildUploads", body: body)
        )
    }

    public func reserveBuildUploadFile(
        buildUploadID: String,
        fileName: String,
        fileSize: Int64,
        uti: String = "com.apple.ipa",
        assetType: String = "ASSET"
    ) async throws -> ASCBuildUploadFileResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "buildUploadFiles",
                "attributes": [
                    "assetType": assetType,
                    "fileName": fileName,
                    "fileSize": fileSize,
                    "uti": uti,
                ],
                "relationships": [
                    "buildUpload": [
                        "data": ["type": "buildUploads", "id": buildUploadID]
                    ]
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "POST", path: "/v1/buildUploadFiles", body: body)
        )
    }

    public func commitBuildUploadFile(
        id: String
    ) async throws -> ASCBuildUploadFileResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "buildUploadFiles",
                "id": id,
                "attributes": [
                    "uploaded": true,
                ],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/buildUploadFiles/\(id)", body: body)
        )
    }

    public func listBuildUploads(
        appID: String,
        marketingVersion: String,
        buildNumber: String,
        limit: Int = 200,
        cursor: String? = nil
    ) async throws -> (items: [ASCBuildUploadResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v1/apps/\(appID)/buildUploads",
            baseQuery: [
                "filter[cfBundleShortVersionString]": marketingVersion,
                "filter[cfBundleVersion]": buildNumber,
                "include": "build",
                "sort": "-uploadedDate",
            ],
            limit: limit,
            cursor: cursor
        )
    }

    public func getBuildUpload(id: String) async throws -> ASCBuildUploadResource {
        try await fetchSingle(path: "/v1/buildUploads/\(id)", query: ["include": "build"])
    }

    public func listBuildUploadFiles(uploadID: String) async throws -> [ASCBuildUploadFileResource] {
        let path = "/v1/buildUploads/\(uploadID)/buildUploadFiles"
        return try await fetchAll(path: path, incomplete: Self.incompleteAssetList(path))
    }

    /// Export-compliance declaration on the build itself. ASC keys this to the
    /// build, not the version, so it survives a version being recreated.
    public func setBuildExportCompliance(
        buildID: String, usesNonExemptEncryption: Bool
    ) async throws -> ASCBuildResource {
        let body = try Self.jsonBody([
            "data": [
                "type": "builds",
                "id": buildID,
                "attributes": ["usesNonExemptEncryption": usesNonExemptEncryption],
            ]
        ])
        return try await sendAndDecodeSingle(
            ASCRequest(method: "PATCH", path: "/v1/builds/\(buildID)", body: body)
        )
    }
}
