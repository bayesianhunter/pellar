@testable import PellarASC
import PellarCore
import Foundation
import Testing

private func libraryResponse(_ body: String, status: Int = 200) -> ASCResponse {
    ASCResponse(statusCode: status, body: Data(body.utf8))
}

private func librarySingle(_ type: String, id: String, status: Int = 200) -> ASCResponse {
    libraryResponse("{\"data\":{\"type\":\"\(type)\",\"id\":\"\(id)\"}}", status: status)
}

private func libraryPage(_ type: String, ids: [String], next: String? = nil) throws -> ASCResponse {
    var body: [String: Any] = ["data": ids.map { ["type": type, "id": $0] }]
    if let next { body["links"] = ["next": "https://api.appstoreconnect.apple.com/v1/resources?cursor=\(next)"] }
    return ASCResponse(statusCode: 200, body: try JSONSerialization.data(withJSONObject: body))
}

private func libraryRequestJSON(_ request: ASCRequest) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: #require(request.body))
}

private func libraryType(_ mediaType: String) -> String {
    mediaType == "IMAGE" ? "appAssetLibraryImages" : "appAssetLibraryVideos"
}

@Suite("Asset Library official request and response shapes")
struct ASCAssetLibraryTests {
    @Test("IMAGE and VIDEO reservation use the library relationship and declared create attributes",
          arguments: ["IMAGE", "VIDEO"])
    func reserve(mediaType: String) async throws {
        let type = libraryType(mediaType)
        let transport = ScriptedTransport(libraryResponse("""
            {"data":{"type":"\(type)","id":"asset-1","attributes":{
            "state":"AWAITING_UPLOAD","fileName":"asset.file","fileSize":32,
            "uploadOperations":[{"method":"PUT","url":"https://upload.example.invalid/file?signature=private-fixture","offset":0,"length":32,"requestHeaders":[{"name":"X-Upload-Token","value":"private-header"}]}]}}}
            """, status: 201))
        let item = try await ASCClient(transport: transport).reserveAssetLibraryMedia(
            libraryID: "library-1", mediaType: mediaType, category: "APP_SCREENSHOTS_AND_PREVIEWS",
            fileName: "asset.file", fileSize: 32, referenceName: "file-sha-reference"
        )
        #expect(item.id == "asset-1" && item.type == type)
        #expect(item.attribute("state") == "AWAITING_UPLOAD")
        let operations = try item.uploadOperations()
        #expect(operations.count == 1)
        #expect(operations[0].url == "https://upload.example.invalid/file?signature=private-fixture")
        #expect(operations[0].requestHeaders?.first?.value == "private-header")
        let request = try #require(transport.recordedRequests.first)
        #expect(request.method == "POST" && request.path == "/v1/\(type)")
        #expect(request.query.isEmpty)
        #expect(try libraryRequestJSON(request) == .object(["data": .object([
            "type": .string(type), "attributes": .object([
                "category": "APP_SCREENSHOTS_AND_PREVIEWS", "fileName": "asset.file",
                "fileSize": 32, "referenceName": "file-sha-reference",
            ]), "relationships": .object(["assetLibrary": .object([
                "data": .object(["type": "appAssetLibraries", "id": "library-1"]),
            ])]),
        ])]))
    }

    @Test("IMAGE and VIDEO commit contain only uploaded true, never a screenshot checksum",
          arguments: ["IMAGE", "VIDEO"])
    func commit(mediaType: String) async throws {
        let type = libraryType(mediaType)
        let transport = ScriptedTransport(libraryResponse("""
            {"data":{"type":"\(type)","id":"asset-1","attributes":{"state":"UPLOAD_COMPLETE","specId":"server-selected-spec"}}}
            """))
        let item = try await ASCClient(transport: transport).commitAssetLibraryMedia(id: "asset-1", mediaType: mediaType)
        #expect(item.attribute("state") == "UPLOAD_COMPLETE")
        #expect(item.attribute("specId") == "server-selected-spec")
        let request = try #require(transport.recordedRequests.first)
        #expect(request.method == "PATCH" && request.path == "/v1/\(type)/asset-1")
        #expect(try libraryRequestJSON(request) == .object(["data": .object([
            "type": .string(type), "id": "asset-1", "attributes": .object(["uploaded": true]),
        ])]))
        let encodedBody = String(decoding: try #require(request.body), as: UTF8.self)
        #expect(!encodedBody.contains("sourceFileChecksum") && !encodedBody.contains("sha256"))
    }

    @Test("Placements link the correct media kind and exact parent localization",
          arguments: ["IMAGE", "VIDEO"])
    func placement(mediaType: String) async throws {
        let type = libraryType(mediaType)
        let relationship = mediaType == "IMAGE" ? "image" : "video"
        let placementType = mediaType == "IMAGE" ? "APP_SCREENSHOT" : "APP_PREVIEW"
        let transport = ScriptedTransport(libraryResponse("""
            {"data":{"type":"appAssetLibraryPlacements","id":"placement-1","attributes":{"mediaType":"\(mediaType)","placementType":"\(placementType)","placementGroup":"dynamic-duo-group","state":"PARENT_PREPARE_FOR_SUBMISSION"},"relationships":{"\(relationship)":{"data":{"type":"\(type)","id":"asset-1"}},"appStoreVersionLocalization":{"data":{"type":"appStoreVersionLocalizations","id":"locale-1"}}}}}
            """, status: 201))
        let item = try await ASCClient(transport: transport).createAssetLibraryPlacement(
            assetID: "asset-1", mediaType: mediaType, localizationID: "locale-1",
            placementType: placementType, group: "dynamic-duo-group"
        )
        #expect(item.relationshipID(relationship) == "asset-1")
        #expect(item.relationshipID("appStoreVersionLocalization") == "locale-1")
        #expect(item.attribute("state") == "PARENT_PREPARE_FOR_SUBMISSION")
        let request = try #require(transport.recordedRequests.first)
        #expect(request.method == "POST" && request.path == "/v1/appAssetLibraryPlacements")
        #expect(try libraryRequestJSON(request) == .object(["data": .object([
            "type": "appAssetLibraryPlacements",
            "attributes": .object(["placementType": .string(placementType), "placementGroup": "dynamic-duo-group"]),
            "relationships": .object([
                relationship: .object(["data": .object(["type": .string(type), "id": "asset-1"])]),
                "appStoreVersionLocalization": .object(["data": .object(["type": "appStoreVersionLocalizations", "id": "locale-1"])]),
            ]),
        ])]))
    }

    @Test("Ordering preserves every exact placement ID in the caller's order")
    func ordering() async throws {
        let transport = ScriptedTransport(libraryResponse(#"{"data":{"type":"appAssetLibraryPlacementOrderingRequests","id":"order-1","relationships":{"orderedPlacements":{"data":[{"type":"appAssetLibraryPlacements","id":"p3"},{"type":"appAssetLibraryPlacements","id":"p1"},{"type":"appAssetLibraryPlacements","id":"p2"}]}}}}"#, status: 201))
        let item = try await ASCClient(transport: transport).orderAssetLibraryPlacements(
            localizationID: "locale-1", group: "group-duo", placementIDs: ["p3", "p1", "p2"]
        )
        #expect(item.id == "order-1")
        let request = try #require(transport.recordedRequests.first)
        #expect(request.method == "POST" && request.path == "/v1/appAssetLibraryPlacementOrderingRequests")
        #expect(try libraryRequestJSON(request) == .object(["data": .object([
            "type": "appAssetLibraryPlacementOrderingRequests", "attributes": .object(["placementGroup": "group-duo"]),
            "relationships": .object([
                "orderedPlacements": .object(["data": .array(["p3", "p1", "p2"].map {
                    .object(["type": "appAssetLibraryPlacements", "id": .string($0)])
                })]),
                "appStoreVersionLocalization": .object(["data": .object(["type": "appStoreVersionLocalizations", "id": "locale-1"])]),
            ]),
        ])]))
    }

    @Test("Empty and duplicate placement ordering stop before any remote write",
          arguments: [[], ["p1", "p1"]])
    func invalidOrdering(ids: [String]) async throws {
        let transport = ScriptedTransport([])
        do {
            _ = try await ASCClient(transport: transport).orderAssetLibraryPlacements(
                localizationID: "locale-1", group: "group-duo", placementIDs: ids
            )
            Issue.record("Invalid ordering accepted")
        } catch let error as OpsError {
            #expect(error.code == .configurationError)
        }
        #expect(transport.recordedRequests.isEmpty)
    }

    @Test("Path-like identifiers and unsupported media types stop before network access")
    func invalidIdentifiersAndMedia() async throws {
        let transport = ScriptedTransport([])
        let client = ASCClient(transport: transport)
        do {
            _ = try await client.getAssetLibrary(appID: "app/other")
            Issue.record("Path-like identifier accepted")
        } catch let error as OpsError { #expect(error.code == .usageError) }
        do {
            _ = try await client.reserveAssetLibraryMedia(libraryID: "library-1", mediaType: "OTHER",
                category: "CREATIVE_ASSETS", fileName: "asset.file", fileSize: 32, referenceName: "ref")
            Issue.record("Unknown media kind accepted")
        } catch let error as OpsError { #expect(error.code == .usageError) }
        do {
            _ = try await client.orderAssetLibraryPlacements(localizationID: "locale-1", group: "group-duo", placementIDs: ["p1", "p2?other"])
            Issue.record("Query-like placement identifier accepted")
        } catch let error as OpsError { #expect(error.code == .usageError) }
        #expect(transport.recordedRequests.isEmpty)
    }

    @Test("Reference data uses the four official filters and never invents paging parameters")
    func referenceFilters() async throws {
        let transport = ScriptedTransport(libraryResponse(#"{"data":[{"type":"appAssetLibraryRefData","id":"ref-1","attributes":{"displayClasses":[{"displayClassId":"IPHONE_DUO","deviceFamily":"IPHONE"}],"futureSpecificationField":"preserved"}}]}"#))
        let items = try await ASCClient(transport: transport).assetLibraryReferenceData(
            feature: "APP_STORE_VERSIONS", placementType: "APP_SCREENSHOT",
            placementGroup: "server-duo-group", specID: "server-duo-spec"
        )
        #expect(items.count == 1 && items[0].id == "ref-1")
        #expect(items[0].snapshot?.attributes["futureSpecificationField"] == "preserved")
        #expect(transport.recordedRequests == [ASCRequest(path: "/v1/appAssetLibraryRefData", query: [
            "filter[features]": "APP_STORE_VERSIONS", "filter[placementTypes]": "APP_SCREENSHOT",
            "filter[placementProfileGroups]": "server-duo-group", "filter[specs]": "server-duo-spec",
        ])])
    }

    @Test("Reference data exact snapshot lookup decodes a single resource without list parameters")
    func referenceExactLookup() async throws {
        let transport = ScriptedTransport(libraryResponse(#"{"data":{"type":"appAssetLibraryRefData","id":"ref-1","attributes":{"features":[]}}}"#))
        let result = try await ASCClient(transport: transport).assetLibraryReferenceData(referenceID: "ref-1")
        #expect(result.map(\.id) == ["ref-1"])
        #expect(transport.recordedRequests == [ASCRequest(path: "/v1/appAssetLibraryRefData/ref-1")])
    }

    @Test("An unexpected reference-data next page is rejected rather than sealing a partial snapshot")
    func referenceUnexpectedPagination() async throws {
        let transport = ScriptedTransport(libraryResponse(#"{"data":[{"type":"appAssetLibraryRefData","id":"ref-1"}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/appAssetLibraryRefData?cursor=next"}}"#))
        do {
            _ = try await ASCClient(transport: transport).assetLibraryReferenceData()
            Issue.record("Partial reference data accepted")
        } catch let error as OpsError { #expect(error.code == .integrityError) }
        #expect(transport.recordedRequests.count == 1)
        #expect(transport.recordedRequests[0].query.isEmpty)
    }

    @Test("IMAGE and VIDEO media listing follows cursors with exact library scope",
          arguments: ["IMAGE", "VIDEO"])
    func mediaPagination(mediaType: String) async throws {
        let type = libraryType(mediaType)
        let collection = mediaType == "IMAGE" ? "images" : "videos"
        let transport = ScriptedTransport([
            try libraryPage(type, ids: ["asset-1"], next: "next"),
            try libraryPage(type, ids: ["asset-2"]),
        ])
        let result = try await ASCClient(transport: transport).listAssetLibraryMedia(
            libraryID: "library-1", mediaType: mediaType, limit: 3, cursor: "resume"
        )
        #expect(result.items.map(\.id) == ["asset-1", "asset-2"])
        #expect(result.pagination == ASCPagination(count: 2, hasMore: false, nextCursor: nil))
        #expect(transport.recordedRequests == [
            ASCRequest(path: "/v1/appAssetLibraries/library-1/\(collection)", query: ["limit": "3", "cursor": "resume"]),
            ASCRequest(path: "/v1/appAssetLibraries/library-1/\(collection)", query: ["limit": "2", "cursor": "next"]),
        ])
    }

    @Test("IMAGE and VIDEO placement lists use official ascending order and resumable pagination",
          arguments: ["IMAGE", "VIDEO"])
    func assetPlacements(mediaType: String) async throws {
        let type = libraryType(mediaType)
        let transport = ScriptedTransport(try libraryPage("appAssetLibraryPlacements", ids: ["placement-1"], next: "next"))
        let result = try await ASCClient(transport: transport).listAssetLibraryPlacements(
            assetID: "asset-1", mediaType: mediaType, limit: 1, cursor: "resume"
        )
        #expect(result.items.map(\.id) == ["placement-1"])
        #expect(result.pagination == ASCPagination(count: 1, hasMore: true, nextCursor: "next"))
        #expect(transport.recordedRequests == [ASCRequest(path: "/v1/\(type)/asset-1/placements",
            query: ["sort": "placementGroupPosition", "limit": "1", "cursor": "resume"])])
    }

    @Test("Target placements preserve group filtering and order across page boundaries")
    func targetPlacementsPagination() async throws {
        let transport = ScriptedTransport([
            try libraryPage("appAssetLibraryPlacements", ids: ["p3"], next: "next"),
            try libraryPage("appAssetLibraryPlacements", ids: ["p1", "p2"]),
        ])
        let result = try await ASCClient(transport: transport).listAssetLibraryTargetPlacements(
            localizationID: "locale-1", group: "group-duo", limit: 3, cursor: "resume"
        )
        #expect(result.items.map(\.id) == ["p3", "p1", "p2"])
        #expect(!result.pagination.hasMore)
        let path = "/v1/appStoreVersionLocalizations/locale-1/placements"
        #expect(transport.recordedRequests == [
            ASCRequest(path: path, query: ["include": "image,video,appStoreVersionLocalization,appCustomProductPageLocalization,appStoreVersionExperimentTreatmentLocalization,retentionMessageVersion", "sort": "placementGroupPosition", "filter[placementGroup]": "group-duo", "limit": "3", "cursor": "resume"]),
            ASCRequest(path: path, query: ["include": "image,video,appStoreVersionLocalization,appCustomProductPageLocalization,appStoreVersionExperimentTreatmentLocalization,retentionMessageVersion", "sort": "placementGroupPosition", "filter[placementGroup]": "group-duo", "limit": "2", "cursor": "next"]),
        ])
    }

    @Test("Read helpers use official detail paths and included parent linkages")
    func detailPaths() async throws {
        let transport = ScriptedTransport([
            librarySingle("appAssetLibraries", id: "library-1"), librarySingle("appAssetLibraries", id: "library-1"),
            librarySingle("appAssetLibraryImages", id: "image-1"), librarySingle("appAssetLibraryVideos", id: "video-1"),
            librarySingle("appAssetLibraryPlacements", id: "p1"),
            libraryResponse(#"{"data":{"type":"appStoreVersionLocalizations","id":"locale-1","attributes":{"locale":"en-US"},"relationships":{"appStoreVersion":{"data":{"type":"appStoreVersions","id":"version-1"}}}},"included":[{"type":"appStoreVersions","id":"version-1","attributes":{"appStoreState":"PREPARE_FOR_SUBMISSION"}}]}"#),
            libraryResponse(#"{"data":{"type":"appStoreVersions","id":"version-1","attributes":{"appStoreState":"PREPARE_FOR_SUBMISSION"},"relationships":{"app":{"data":{"type":"apps","id":"101"}}}},"included":[{"type":"apps","id":"101","attributes":{"bundleId":"com.example.app"}}]}"#),
        ])
        let client = ASCClient(transport: transport)
        #expect(try await client.getAssetLibrary(appID: "101").id == "library-1")
        #expect(try await client.getAssetLibrary(id: "library-1").id == "library-1")
        #expect(try await client.getAssetLibraryMedia(id: "image-1", mediaType: "IMAGE").id == "image-1")
        #expect(try await client.getAssetLibraryMedia(id: "video-1", mediaType: "VIDEO").id == "video-1")
        #expect(try await client.getAssetLibraryPlacement(id: "p1").id == "p1")
        let localization = try await client.assetLibraryLocalization(id: "locale-1")
        #expect(localization.id == "locale-1")
        #expect(localization.relationshipID("appStoreVersion") == "version-1")
        let version = try await client.assetLibraryVersion(id: "version-1")
        #expect(version.id == "version-1")
        #expect(version.relationshipID("app") == "101")
        #expect(version.attribute("appStoreState") == "PREPARE_FOR_SUBMISSION")
        #expect(transport.recordedRequests.map(\.path) == [
            "/v1/apps/101/assetLibrary", "/v1/appAssetLibraries/library-1", "/v1/appAssetLibraryImages/image-1",
            "/v1/appAssetLibraryVideos/video-1", "/v1/appAssetLibraryPlacements/p1", "/v1/appStoreVersionLocalizations/locale-1",
            "/v1/appStoreVersions/version-1",
        ])
        #expect(transport.recordedRequests[5].query == ["include": "appStoreVersion"])
        #expect(transport.recordedRequests[6].query == ["include": "app"])
        #expect(transport.recordedRequests[4].query == ["include": "image,video,appStoreVersionLocalization,appCustomProductPageLocalization,appStoreVersionExperimentTreatmentLocalization,retentionMessageVersion"])
        #expect(transport.recordedRequests.prefix(4).allSatisfy { $0.query.isEmpty })
        #expect(transport.recordedRequests.allSatisfy { $0.method == "GET" && $0.body == nil })
    }

    @Test("Public media JSON retains evidence while excluding signed operations, asset URLs and frame descriptors")
    func publicJSONExcludesPrivateDescriptors() throws {
        let resource = try JSONDecoder().decode(ASCAssetLibraryResource.self, from: Data(#"""
            {"type":"appAssetLibraryVideos","id":"asset-1","attributes":{
              "state":"FUTURE_STATE","specId":"spec-1","fileName":"asset.mov","fileSize":32,"referenceName":"ref-1",
              "stateDetails":[{"code":"KNOWN_CODE","description":"Safe processing detail"}],
              "uploadOperations":[{"url":"https://upload.example.invalid/file?signature=private-upload","requestHeaders":[{"name":"Authorization","value":"private-upload-header"}]}],
              "imageAsset":{"templateUrl":"https://asset.example.invalid/image?signature=private-image"},
              "videoAsset":"https://asset.example.invalid/video?signature=private-video",
              "previewFrameImage":{"templateUrl":"https://asset.example.invalid/frame?signature=private-frame"},
              "futurePrivateDescriptor":{"url":"https://asset.example.invalid/future?signature=private-future"}
            },"relationships":{"placements":{"data":[{"type":"appAssetLibraryPlacements","id":"p1"}]}}}
            """#.utf8))
        guard case .object(let json) = resource.publicJSON,
              case .object(let attributes)? = json["attributes"] else { Issue.record("Missing public attributes"); return }
        #expect(attributes["state"] == "FUTURE_STATE")
        #expect(attributes["specId"] == "spec-1" && attributes["fileSize"] == 32)
        #expect(json["relationships"] == .object(["placements": .object(["data": .array([.object(["type": "appAssetLibraryPlacements", "id": "p1"])])])]))
        for key in ["uploadOperations", "imageAsset", "videoAsset", "previewFrameImage", "futurePrivateDescriptor"] {
            #expect(attributes[key] == nil)
        }
        let serialized = String(decoding: try JSONEncoder().encode(resource.publicJSON), as: UTF8.self)
        #expect(!serialized.contains("signature=") && !serialized.contains("private-"))
        #expect(!serialized.contains("example.invalid"))
    }

    @Test("Missing upload operations are empty; malformed descriptors are rejected without becoming public evidence")
    func uploadDescriptorDecoding() throws {
        let absent = try JSONDecoder().decode(ASCAssetLibraryResource.self, from: Data(#"{"type":"appAssetLibraryImages","id":"asset-1"}"#.utf8))
        #expect(try absent.uploadOperations().isEmpty)
        let malformed = try JSONDecoder().decode(ASCAssetLibraryResource.self, from: Data(#"{"type":"appAssetLibraryImages","id":"asset-1","attributes":{"uploadOperations":"bad"}}"#.utf8))
        #expect(throws: DecodingError.self) { try malformed.uploadOperations() }
    }

    @Test("Asset Library writes preserve HTTP error taxonomy and retry evidence",
          arguments: [(401, OpsErrorCode.authenticationError), (403, .authorizationError), (404, .remoteStateError), (429, .rateLimited), (500, .transportError)])
    func errorClassification(expected: (Int, OpsErrorCode)) async throws {
        let transport = ScriptedTransport(ASCResponse(statusCode: expected.0,
            headers: ["retry-after": "9"], body: Data(#"{"errors":[{"code":"SYNTHETIC","title":"Synthetic error"}]}"#.utf8)))
        do {
            _ = try await ASCClient(transport: transport).reserveAssetLibraryMedia(libraryID: "library-1", mediaType: "IMAGE",
                category: "CREATIVE_ASSETS", fileName: "asset.png", fileSize: 32, referenceName: "ref")
            Issue.record("HTTP failure accepted")
        } catch let error as OpsError {
            #expect(error.code == expected.1)
            #expect(error.details?["httpStatus"] == .int(expected.0))
            #expect(error.details?["path"] == "/v1/appAssetLibraryImages")
            if expected.0 == 429 { #expect(error.details?["retryAfterSeconds"] == 9) }
            guard case .array(let errors)? = error.details?["ascDiagnostics"] else { Issue.record("Missing ASC error evidence"); return }
            #expect(errors.count == 1)
        }
        #expect(transport.recordedRequests.count == 1 && transport.recordedRequests[0].method == "POST")
    }

    @Test("Successful HTTP status with an undecodable resource does not imply a known write result")
    func malformedSuccessResponse() async throws {
        let transport = ScriptedTransport(libraryResponse(#"{"data":{"attributes":{"state":"UPLOAD_COMPLETE"}}}"#))
        do {
            _ = try await ASCClient(transport: transport).commitAssetLibraryMedia(id: "asset-1", mediaType: "IMAGE")
            Issue.record("Malformed resource accepted")
        } catch let error as OpsError {
            #expect(error.code == .transportError)
            #expect(error.details?["httpStatus"] == 200)
        }
        #expect(transport.recordedRequests.count == 1)
    }
}
