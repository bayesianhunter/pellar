import Foundation
import PellarASC
import PellarCore
import Testing

@Suite("Native release and asset request boundaries")
struct ASCNativeMutationRequestTests {
    @Test("Binding a build, setting the release type and resolving an item use distinct writes")
    func releaseChanges() async throws {
        let transport = ScriptedTransport([
            .init(statusCode: 204),
            .init(statusCode: 200, body: Data(#"{"data":{"type":"appStoreVersions","id":"version","attributes":{"releaseType":"MANUAL"}}}"#.utf8)),
            .init(statusCode: 200, body: Data(#"{"data":{"type":"reviewSubmissionItems","id":"item","attributes":{"state":"READY_FOR_REVIEW"}}}"#.utf8)),
        ])
        let client = ASCClient(transport: transport)
        try await client.bindAppStoreVersionBuild(versionID: "version", buildID: "build")
        let version = try await client.updateAppStoreVersionReleaseType(versionID: "version", releaseType: "MANUAL")
        let item = try await client.resolveReviewSubmissionItem(id: "item")
        #expect(version.id == "version" && version.attributes?.releaseType == "MANUAL")
        #expect(item.id == "item" && item.attributes?.state == "READY_FOR_REVIEW")
        let requests = transport.recordedRequests
        #expect(requests.map(\.method) == ["PATCH", "PATCH", "PATCH"])
        #expect(requests.map(\.path) == [
            "/v1/appStoreVersions/version/relationships/build",
            "/v1/appStoreVersions/version",
            "/v1/reviewSubmissionItems/item",
        ])
        let bodies = try requests.map { try CanonicalJSON.value(from: #require($0.body)) }
        #expect(bodies == [
            ["data": ["type": "builds", "id": "build"]],
            ["data": ["type": "appStoreVersions", "id": "version", "attributes": ["releaseType": "MANUAL"]]],
            ["data": ["type": "reviewSubmissionItems", "id": "item", "attributes": ["resolved": true]]],
        ])
    }

    @Test("Video deletion targets only the exact video and propagates permission denial", arguments: [204, 403])
    func videoDeletion(status: Int) async throws {
        let transport = ScriptedTransport(ASCResponse(statusCode: status))
        let client = ASCClient(transport: transport)
        if status == 204 {
            try await client.deleteAssetLibraryMedia(id: "video-1", mediaType: "VIDEO")
        } else {
            let error = await #expect(throws: OpsError.self) {
                try await client.deleteAssetLibraryMedia(id: "video-1", mediaType: "VIDEO")
            }
            #expect(error?.code == .authorizationError)
        }
        #expect(transport.recordedRequests == [ASCRequest(method: "DELETE", path: "/v1/appAssetLibraryVideos/video-1")])
    }
}
