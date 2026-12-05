import Foundation
import PellarCore

extension ASCClient {
    public func promotionVersionLocalizations(versionID: String, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v1/appStoreVersions/\(try Self.assetIdentifier(versionID))/appStoreVersionLocalizations",
                             baseQuery: ["include": "appStoreVersion"], limit: 200, cursor: cursor)
    }

    public func promotionLegacySets(localizationID: String, treatment: Bool, previews: Bool, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        let parent = treatment ? "appStoreVersionExperimentTreatmentLocalizations" : "appStoreVersionLocalizations"
        let relation = treatment ? "appStoreVersionExperimentTreatmentLocalization" : "appStoreVersionLocalization"
        let collection = previews ? "appPreviewSets" : "appScreenshotSets"
        return try await fetchPages(path: "/v1/\(parent)/\(try Self.assetIdentifier(localizationID))/\(collection)",
                                   baseQuery: ["include": relation], limit: 200, cursor: cursor)
    }

    public func promotionLegacyMedia(setID: String, previews: Bool, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        let collection = previews ? "appPreviewSets" : "appScreenshotSets"
        let members = previews ? "appPreviews" : "appScreenshots"
        return try await fetchPages(path: "/v1/\(collection)/\(try Self.assetIdentifier(setID))/\(members)",
                                   baseQuery: ["include": previews ? "appPreviewSet" : "appScreenshotSet"], limit: 200, cursor: cursor)
    }

    public func promotionLegacyOrder(setID: String, previews: Bool) async throws -> [String] {
        let collection = previews ? "appPreviewSets" : "appScreenshotSets"
        let members = previews ? "appPreviews" : "appScreenshots"
        let set: ASCAssetLibraryResource = try await fetchSingle(path: "/v1/\(collection)/\(try Self.assetIdentifier(setID))",
                                                                query: ["include": members])
        guard set.id == setID, set.type == collection,
              case .object(let relation)? = set.relationships?[members],
              case .array(let data)? = relation["data"] else {
            throw OpsError(code: .interactionRequired, message: "PPO promotion needs the complete original legacy media ordering.")
        }
        let next = try? APIJSONPointer.value(in: .object(relation), at: "/links/next")
        guard next == nil || next == JSONValue.null else {
            throw OpsError(code: .interactionRequired, message: "PPO promotion needs the complete original legacy media ordering.")
        }
        let ids = try data.map { value -> String in
            guard case .object(let member) = value, member["type"] == .string(members), case .string(let id)? = member["id"],
                  PhasedReleasePolicyContext.validResourceID(id) else {
                throw OpsError(code: .remoteStateError, message: "Legacy media ordering contains an invalid resource identity.")
            }
            return id
        }
        guard Set(ids).count == ids.count else { throw OpsError(code: .remoteStateError, message: "Legacy media order contains duplicate members.") }
        return ids
    }
}
