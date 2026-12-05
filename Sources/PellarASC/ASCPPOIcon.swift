import Foundation
import PellarCore

extension ASCClient {
    public func createExperimentTreatmentWithIcon(experimentID: String, name: String, appIconName: String) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/appStoreVersionExperimentTreatments", body: Self.jsonBody([
            "data": ["type": "appStoreVersionExperimentTreatments", "attributes": ["name": name, "appIconName": appIconName],
                     "relationships": ["appStoreVersionExperimentV2": ["data": ["type": "appStoreVersionExperiments", "id": try Self.assetIdentifier(experimentID)]]]]])))
    }
    public func setExperimentTreatmentIcon(treatmentID: String, appIconName: String) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "PATCH", path: "/v1/appStoreVersionExperimentTreatments/\(try Self.assetIdentifier(treatmentID))",
            body: Self.jsonBody(["data": ["type": "appStoreVersionExperimentTreatments", "id": treatmentID,
                                         "attributes": ["appIconName": appIconName]]])))
    }
    public func ppoIconExperiment(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v2/appStoreVersionExperiments/\(try Self.assetIdentifier(id))", query: ["include": "app,latestControlVersion"])
    }
    public func ppoIconBuild(versionID: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appStoreVersions/\(try Self.assetIdentifier(versionID))/build", query: ["include": "app"])
    }
    public func ppoIconBuildIcons(buildID: String, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        guard cursor == nil else { throw OpsError(code: .remoteStateError, message: "Published icon completeness is unavailable for a partial page.") }
        let path = "/v1/builds/\(try Self.assetIdentifier(buildID))/icons"
        let response = try await sendExpectingSuccess(.init(path: path, query: ["limit": "200"]))
        let value = try JSONDecoder().decode(JSONValue.self, from: response.body)
        let next = try? APIJSONPointer.value(in: value, at: "/links/next")
        guard case .object(let document) = value, case .array(let raw)? = document["data"],
              next == nil || next == JSONValue.null else {
            throw OpsError(code: .remoteStateError, message: "Published icon list is incomplete; availability remains notValidated.")
        }
        if case .int(let total)? = try? APIJSONPointer.value(in: value, at: "/meta/paging/total"), total != raw.count {
            throw OpsError(code: .remoteStateError, message: "Published icon total does not match its complete page.")
        }
        let items = try raw.map { try JSONDecoder().decode(ASCAssetLibraryResource.self, from: CanonicalJSON.data(for: $0)) }
        return (items, .init(count: items.count, hasMore: false, nextCursor: nil))
    }
}
