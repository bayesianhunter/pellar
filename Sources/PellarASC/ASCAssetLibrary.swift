import PellarCore
import Foundation

/// Raw enum values are preserved. Signed upload descriptors are intentionally
/// excluded from `publicJSON`, even when a reservation response contains them.
public struct ASCAssetLibraryResource: Decodable, Sendable {
    public let id: String
    public let type: String
    public let attributes: [String: JSONValue]?
    public let relationships: [String: JSONValue]?
    public func attribute(_ key: String) -> String? { AssetLibraryReference.string(attributes?[key]) }
    public func relationshipID(_ key: String) -> String? {
        guard case .object(let relationship)? = relationships?[key],
              case .object(let data)? = relationship["data"] else { return nil }
        return AssetLibraryReference.string(data["id"])
    }
    public var publicJSON: JSONValue { publicJSON(extraKeys: []) }
    /// Store-page reads widen the allowlist by named, non-secret attributes
    /// only; anything not listed (signed URLs, upload operations) stays out.
    public func publicJSON(extraKeys: Set<String>) -> JSONValue {
        let safeKeys: Set<String> = ["category", "createdDate", "lastModifiedDate", "fileName", "fileSize",
            "referenceName", "specId", "state", "stateDetails", "mediaType", "placementType", "placementGroup",
            "locale", "versionString", "platform", "appStoreState", "previewFrameTimeCode"]
        let allowed = safeKeys.union(extraKeys)
        return .object(["id": .string(id), "type": .string(type),
            "attributes": .object((attributes ?? [:]).filter { allowed.contains($0.key) }),
            "relationships": .object((relationships ?? [:]).compactMapValues { value in
                guard case .object(let relation) = value, let data = relation["data"] else { return nil }
                func linkage(_ value: JSONValue) -> JSONValue? {
                    guard case .object(let object) = value,
                          let id = object["id"], let type = object["type"] else { return nil }
                    return .object(["id": id, "type": type])
                }
                if data == .null { return .object(["data": .null]) }
                if case .array(let members) = data { return .object(["data": .array(members.compactMap(linkage))]) }
                return linkage(data).map { .object(["data": $0]) }
            })])
    }
    public func uploadOperations() throws -> [ASCUploadOperation] {
        guard let value = attributes?["uploadOperations"] else { return [] }
        return try JSONDecoder().decode([ASCUploadOperation].self, from: CanonicalJSON.data(for: value))
    }
}

public struct ASCAssetLibraryReferenceResource: Codable, Equatable, Sendable {
    public let id: String
    public let type: String
    public let attributes: [String: JSONValue]?
    public var snapshot: AssetLibraryReference? {
        attributes.map { .init(id: id, attributes: $0) }
    }
}

extension ASCClient {
    public func getAssetLibrary(appID: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/apps/\(try Self.assetIdentifier(appID))/assetLibrary")
    }
    public func getAssetLibrary(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appAssetLibraries/\(try Self.assetIdentifier(id))")
    }
    public func assetLibraryReferenceData(referenceID: String? = nil,
        feature: String? = nil, placementType: String? = nil, placementGroup: String? = nil,
        specID: String? = nil) async throws -> [ASCAssetLibraryReferenceResource] {
        guard referenceID == nil || [feature, placementType, placementGroup, specID].allSatisfy({ $0 == nil }) else {
            throw OpsError(code: .usageError, message: "An exact reference ID cannot be combined with reference filters.")
        }
        if let referenceID {
            let item: ASCAssetLibraryReferenceResource = try await fetchSingle(
                path: "/v1/appAssetLibraryRefData/\(try Self.assetIdentifier(referenceID))")
            return [item]
        }
        var query: [String: String] = [:]
        for (key, value) in [("filter[features]", feature), ("filter[placementTypes]", placementType),
            ("filter[placementProfileGroups]", placementGroup), ("filter[specs]", specID)] {
            if let value { query[key] = try Self.assetIdentifier(value) }
        }
        // refData has no limit/cursor parameters. Do not feed it to
        // the general page walker, which would invent an unsupported limit.
        let response = try await sendExpectingSuccess(.init(path: "/v1/appAssetLibraryRefData", query: query))
        let document: ASCPagedDocument<ASCAssetLibraryReferenceResource> = try decode(response, path: "/v1/appAssetLibraryRefData")
        guard document.links?.next == nil else {
            throw OpsError(code: .integrityError, message: "Reference data unexpectedly paginated; a partial snapshot cannot authorize media.")
        }
        return document.data
    }
    public func listAssetLibraryMedia(libraryID: String, mediaType: String, limit: Int,
        cursor: String? = nil) async throws -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v1/appAssetLibraries/\(try Self.assetIdentifier(libraryID))/\(try Self.assetCollection(mediaType))",
            baseQuery: [:], limit: limit, cursor: cursor)
    }
    public func getAssetLibraryMedia(id: String, mediaType: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/\(try Self.assetResourceType(mediaType))/\(try Self.assetIdentifier(id))")
    }
    public func listAssetLibraryPlacements(assetID: String, mediaType: String, limit: Int,
        cursor: String? = nil) async throws -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v1/\(try Self.assetResourceType(mediaType))/\(try Self.assetIdentifier(assetID))/placements",
            baseQuery: ["sort": "placementGroupPosition"], limit: limit, cursor: cursor)
    }
    public func listAssetLibraryTargetPlacements(localizationID: String, feature: String = AssetLibraryParent.appStoreVersionLocalization.feature,
        group: String? = nil, limit: Int, cursor: String? = nil) async throws -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        var query = ["sort": "placementGroupPosition", "include": Self.placementInclude]
        if let group { query["filter[placementGroup]"] = try Self.assetIdentifier(group) }
        let id = try Self.assetIdentifier(localizationID)
        // One literal path per parent keeps the surface test exact.
        switch try AssetLibraryParent.require(feature) {
        case .appStoreVersionLocalization:
            return try await fetchPages(path: "/v1/appStoreVersionLocalizations/\(id)/placements", baseQuery: query, limit: limit, cursor: cursor)
        case .customProductPageLocalization:
            return try await fetchPages(path: "/v1/appCustomProductPageLocalizations/\(id)/placements", baseQuery: query, limit: limit, cursor: cursor)
        case .experimentTreatmentLocalization:
            return try await fetchPages(path: "/v1/appStoreVersionExperimentTreatmentLocalizations/\(id)/placements", baseQuery: query, limit: limit, cursor: cursor)
        case .retentionMessageVersion:
            guard cursor == nil else { throw OpsError(code: .usageError, message: "A retention version has one image placement and no cursor.") }
            let item = try await retentionPlacement(versionID: id)
            let rows = item.map { [$0] } ?? []
            return (rows.filter { group == nil || $0.attribute("placementGroup") == group }, .init(count: rows.count, hasMore: false, nextCursor: nil))
        }
    }
    /// Every parent relationship is included so linkage data is present
    /// whichever localization owns the placement (the official include enum).
    static let placementInclude = "image,video,appStoreVersionLocalization,appCustomProductPageLocalization,appStoreVersionExperimentTreatmentLocalization,retentionMessageVersion"
    public func getAssetLibraryPlacement(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appAssetLibraryPlacements/\(try Self.assetIdentifier(id))", query: ["include": Self.placementInclude])
    }
    /// Only HTTP 404 means absent, so an unreadable state is never mistaken
    /// for a completed removal.
    public func assetLibraryPlacementIfPresent(id: String) async throws -> ASCAssetLibraryResource? {
        try await fetchIfPresent(path: "/v1/appAssetLibraryPlacements/\(try Self.assetIdentifier(id))", query: ["include": Self.placementInclude],
                                 absentOn: .notFound)
    }
    /// Takes one placement off its page. It never deletes the library asset;
    /// only `deleteAssetLibraryMedia` does that.
    public func deleteAssetLibraryPlacement(id: String) async throws {
        _ = try await sendExpectingSuccess(ASCRequest(method: "DELETE", path: "/v1/appAssetLibraryPlacements/\(try Self.assetIdentifier(id))"))
    }
    /// Only HTTP 404 means absent, as for placements.
    public func assetLibraryMediaIfPresent(id: String, mediaType: String) async throws -> ASCAssetLibraryResource? {
        try await fetchIfPresent(path: "/v1/\(try Self.assetResourceType(mediaType))/\(try Self.assetIdentifier(id))", absentOn: .notFound)
    }
    /// Deletes one library image or video. Only the Asset Library deletion
    /// effect calls it, after a fresh read sealed zero placements.
    public func deleteAssetLibraryMedia(id: String, mediaType: String) async throws {
        _ = try await sendExpectingSuccess(ASCRequest(method: "DELETE",
            path: "/v1/\(try Self.assetResourceType(mediaType))/\(try Self.assetIdentifier(id))"))
    }
    public func assetLibraryLocalization(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appStoreVersionLocalizations/\(try Self.assetIdentifier(id))", query: ["include": "appStoreVersion"])
    }
    public func assetLibraryVersion(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appStoreVersions/\(try Self.assetIdentifier(id))", query: ["include": "app"])
    }
    public func reserveAssetLibraryMedia(libraryID: String, mediaType: String, category: String,
        fileName: String, fileSize: Int, referenceName: String) async throws -> ASCAssetLibraryResource {
        let type = try Self.assetResourceType(mediaType)
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/\(type)", body: Self.jsonBody([
            "data": ["type": type, "attributes": ["category": category, "fileName": fileName,
                "fileSize": fileSize, "referenceName": referenceName],
                "relationships": ["assetLibrary": ["data": ["type": "appAssetLibraries", "id": try Self.assetIdentifier(libraryID)]]]],
        ])))
    }
    public func commitAssetLibraryMedia(id: String, mediaType: String) async throws -> ASCAssetLibraryResource {
        let type = try Self.assetResourceType(mediaType)
        // Unlike the deprecated screenshot/preview API, library image/video
        // updates accept uploaded:true and have no sourceFileChecksum field.
        return try await sendAndDecodeSingle(.init(method: "PATCH", path: "/v1/\(type)/\(try Self.assetIdentifier(id))",
            body: Self.jsonBody(["data": ["type": type, "id": id, "attributes": ["uploaded": true]]])))
    }
    public func createAssetLibraryPlacement(assetID: String, mediaType: String,
        localizationID: String, feature: String = AssetLibraryParent.appStoreVersionLocalization.feature,
        placementType: String, group: String) async throws -> ASCAssetLibraryResource {
        guard ["IMAGE", "VIDEO"].contains(mediaType) else { throw OpsError(code: .usageError, message: "Use IMAGE or VIDEO.") }
        let parent = try AssetLibraryParent.require(feature)
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/appAssetLibraryPlacements",
            body: Self.jsonBody(["data": ["type": "appAssetLibraryPlacements",
                "attributes": ["placementType": placementType, "placementGroup": group],
                "relationships": [mediaType == "IMAGE" ? "image" : "video": ["data": ["type": try Self.assetResourceType(mediaType), "id": try Self.assetIdentifier(assetID)]],
                    parent.relationshipKey: ["data": ["type": parent.resourceType, "id": try Self.assetIdentifier(localizationID)]]]]])))
    }
    public func orderAssetLibraryPlacements(localizationID: String, feature: String = AssetLibraryParent.appStoreVersionLocalization.feature,
        group: String, placementIDs: [String]) async throws -> ASCAssetLibraryResource {
        guard !placementIDs.isEmpty, Set(placementIDs).count == placementIDs.count else {
            throw OpsError(code: .configurationError, message: "Placement ordering needs unique exact IDs.")
        }
        let parent = try AssetLibraryParent.require(feature)
        let ordered = try placementIDs.map { ["type": "appAssetLibraryPlacements", "id": try Self.assetIdentifier($0)] }
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/appAssetLibraryPlacementOrderingRequests",
            body: Self.jsonBody(["data": ["type": "appAssetLibraryPlacementOrderingRequests",
                "attributes": ["placementGroup": group], "relationships": [
                    "orderedPlacements": ["data": ordered],
                    parent.relationshipKey: ["data": ["type": parent.resourceType, "id": try Self.assetIdentifier(localizationID)]]]]])))
    }
    // Parent chains for custom product page and experiment treatment targets.
    public func customProductPageLocalization(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appCustomProductPageLocalizations/\(try Self.assetIdentifier(id))", query: ["include": "appCustomProductPageVersion"])
    }
    public func customProductPageVersion(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appCustomProductPageVersions/\(try Self.assetIdentifier(id))", query: ["include": "appCustomProductPage"])
    }
    public func customProductPage(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appCustomProductPages/\(try Self.assetIdentifier(id))", query: ["include": "app"])
    }
    public func experimentTreatmentLocalization(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appStoreVersionExperimentTreatmentLocalizations/\(try Self.assetIdentifier(id))", query: ["include": "appStoreVersionExperimentTreatment"])
    }
    public func experimentTreatment(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appStoreVersionExperimentTreatments/\(try Self.assetIdentifier(id))", query: ["include": "appStoreVersionExperimentV2"])
    }
    public func experimentV2(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v2/appStoreVersionExperiments/\(try Self.assetIdentifier(id))", query: ["include": "app"])
    }
    static func assetIdentifier(_ id: String) throws -> String {
        guard AssetLibraryPlan.validID(id) else { throw OpsError(code: .usageError, message: "Use an exact nonempty resource identifier.") }
        return id
    }
    private static func assetCollection(_ mediaType: String) throws -> String {
        switch mediaType { case "IMAGE": return "images"; case "VIDEO": return "videos"
        default: throw OpsError(code: .usageError, message: "Use IMAGE or VIDEO.") }
    }
    private static func assetResourceType(_ mediaType: String) throws -> String {
        "appAssetLibrary\(try assetCollection(mediaType).capitalized)"
    }
}
