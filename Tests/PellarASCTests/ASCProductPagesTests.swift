@testable import PellarASC
import PellarCore
import Foundation
import Testing

private func single(_ type: String, id: String, attributes: String = "{}") -> ASCResponse {
    ASCResponse(statusCode: 201, body: Data("{\"data\":{\"type\":\"\(type)\",\"id\":\"\(id)\",\"attributes\":\(attributes)}}".utf8))
}
private func page(_ type: String, ids: [String]) throws -> ASCResponse {
    ASCResponse(statusCode: 200, body: try JSONSerialization.data(withJSONObject: ["data": ids.map { ["type": type, "id": $0] }]))
}
private func body(_ request: ASCRequest) throws -> [String: Any] {
    let bytes = try #require(request.body)
    return try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
}
private func data(_ request: ASCRequest) throws -> [String: Any] { try #require(try body(request)["data"] as? [String: Any]) }
private func relationship(_ data: [String: Any], _ key: String) -> [String: String]? {
    ((data["relationships"] as? [String: Any])?[key] as? [String: Any])?["data"] as? [String: String]
}

/// Shapes checked against the pinned ASC OpenAPI component schemas:
/// AppCustomProductPageCreateRequest (+ inline version/localization creates),
/// AppStoreVersionExperimentV2CreateRequest/UpdateRequest,
/// AppStoreVersionExperimentTreatmentCreateRequest and ReviewSubmissionItemCreateRequest.
@Suite("Custom product page and v2 experiment official request shapes")
struct ASCProductPagesTests {
    @Test("standalone asset review items bind only the requested image or video",
        arguments: ["appAssetLibraryImage", "appAssetLibraryVideo"])
    func standaloneAssetItem(relationshipName: String) async throws {
        let transport = ScriptedTransport(single("reviewSubmissionItems", id: "item"))
        _ = try await ASCClient(transport: transport).createStorePageReviewSubmissionItem(
            submissionID: "review", relationship: relationshipName, resourceID: "asset")
        let request = try #require(transport.recordedRequests.first)
        #expect(request.method == "POST" && request.path == "/v1/reviewSubmissionItems")
        let value = try data(request)
        let relationships = try #require(value["relationships"] as? [String: Any])
        #expect(Set(relationships.keys) == ["reviewSubmission", relationshipName])
        #expect(relationship(value, relationshipName) == ["id": "asset", "type": relationshipName == "appAssetLibraryImage" ? "appAssetLibraryImages" : "appAssetLibraryVideos"])
    }
    @Test("page create sends one POST with inline version and every planned localization")
    func pageCreate() async throws {
        let transport = ScriptedTransport(single("appCustomProductPages", id: "page-1"))
        let page = try await ASCClient(transport: transport).createCustomProductPage(appID: "1234567890", name: "Hydration",
            deepLink: "sample://hydration", localizations: [("en-US", "Drink on time"), ("zh-Hans", nil)])
        #expect(page.id == "page-1")
        let request = try #require(transport.recordedRequests.first)
        #expect(request.method == "POST" && request.path == "/v1/appCustomProductPages")
        let root = try body(request), item = try data(request)
        #expect(item["type"] as? String == "appCustomProductPages")
        #expect((item["attributes"] as? [String: String]) == ["name": "Hydration"])
        #expect(relationship(item, "app") == ["type": "apps", "id": "1234567890"])
        let versions = try #require(((item["relationships"] as? [String: Any])?["appCustomProductPageVersions"] as? [String: Any])?["data"] as? [[String: String]])
        #expect(versions == [["type": "appCustomProductPageVersions", "id": "${pellar-version}"]])
        let included = try #require(root["included"] as? [[String: Any]])
        #expect(included.count == 3)
        #expect(included[0]["type"] as? String == "appCustomProductPageVersions")
        #expect((included[0]["attributes"] as? [String: String]) == ["deepLink": "sample://hydration"])
        #expect((included[1]["attributes"] as? [String: String]) == ["locale": "en-US", "promotionalText": "Drink on time"])
        #expect((included[2]["attributes"] as? [String: String]) == ["locale": "zh-Hans"])
        #expect(Set(included.dropFirst().compactMap { $0["id"] as? String }) == ["${pellar-localization-1}", "${pellar-localization-2}"])
    }

    @Test("experiments use the v2 resource, and treatments link through appStoreVersionExperimentV2")
    func experimentShapes() async throws {
        let transport = ScriptedTransport([single("appStoreVersionExperiments", id: "exp-1"),
            single("appStoreVersionExperimentTreatments", id: "treat-1"),
            single("appStoreVersionExperimentTreatmentLocalizations", id: "tloc-1"),
            single("appStoreVersionExperiments", id: "exp-1"), single("appStoreVersionExperiments", id: "exp-1")])
        let client = ASCClient(transport: transport)
        _ = try await client.createExperiment(appID: "app", name: "Icon test", platform: "IOS", trafficProportion: 30)
        _ = try await client.createExperimentTreatment(experimentID: "exp-1", name: "B")
        _ = try await client.createExperimentTreatmentLocalization(treatmentID: "treat-1", locale: "en-US")
        _ = try await client.setExperimentStarted(id: "exp-1", started: true)
        _ = try await client.setExperimentStarted(id: "exp-1", started: false)
        let requests = transport.recordedRequests
        #expect(requests.map { "\($0.method) \($0.path)" } == ["POST /v2/appStoreVersionExperiments",
            "POST /v1/appStoreVersionExperimentTreatments", "POST /v1/appStoreVersionExperimentTreatmentLocalizations",
            "PATCH /v2/appStoreVersionExperiments/exp-1", "PATCH /v2/appStoreVersionExperiments/exp-1"])
        let experiment = try data(requests[0])
        #expect((experiment["attributes"] as? [String: Any])?["trafficProportion"] as? Int == 30)
        #expect((experiment["attributes"] as? [String: Any])?["platform"] as? String == "IOS")
        let treatment = try data(requests[1])
        #expect(relationship(treatment, "appStoreVersionExperimentV2") == ["type": "appStoreVersionExperiments", "id": "exp-1"])
        #expect(relationship(treatment, "appStoreVersionExperiment") == nil)
        #expect(relationship(try data(requests[2]), "appStoreVersionExperimentTreatment") == ["type": "appStoreVersionExperimentTreatments", "id": "treat-1"])
        #expect((try data(requests[3])["attributes"] as? [String: Bool]) == ["started": true])
        #expect((try data(requests[4])["attributes"] as? [String: Bool]) == ["started": false])
    }

    @Test("store-page review items name exactly one supported store-page relationship", arguments: [
        ("appCustomProductPageVersion", "appCustomProductPageVersions"), ("appStoreVersionExperimentV2", "appStoreVersionExperiments")])
    func reviewItem(relationshipKey: String, type: String) async throws {
        let transport = ScriptedTransport(single("reviewSubmissionItems", id: "item-1"))
        _ = try await ASCClient(transport: transport).createStorePageReviewSubmissionItem(submissionID: "sub-1",
            relationship: relationshipKey, resourceID: "res-1")
        let item = try data(try #require(transport.recordedRequests.first))
        #expect(relationship(item, "reviewSubmission") == ["type": "reviewSubmissions", "id": "sub-1"])
        #expect(relationship(item, relationshipKey) == ["type": type, "id": "res-1"])
        #expect((item["relationships"] as? [String: Any])?.count == 2)
        await #expect(throws: OpsError.self) {
            _ = try await ASCClient(transport: ScriptedTransport([])).createStorePageReviewSubmissionItem(
                submissionID: "sub-1", relationship: "appStoreVersion", resourceID: "v")
        }
    }

    @Test("read helpers use the official collection paths, includes and state filter")
    func reads() async throws {
        let transport = ScriptedTransport([try page("appCustomProductPages", ids: ["p"]),
            try page("appCustomProductPageVersions", ids: ["v"]), try page("appCustomProductPageLocalizations", ids: ["l"]),
            try page("appStoreVersionExperiments", ids: ["e"]), try page("appStoreVersionExperimentTreatments", ids: ["t"]),
            try page("appStoreVersionExperimentTreatmentLocalizations", ids: ["tl"]), try page("appScreenshotSets", ids: []),
            try page("appAssetLibraryPlacements", ids: []), try page("appAssetLibraryPlacements", ids: [])])
        let client = ASCClient(transport: transport)
        _ = try await client.listCustomProductPages(appID: "app", limit: 5)
        _ = try await client.listCustomProductPageVersions(pageID: "p")
        _ = try await client.listCustomProductPageLocalizations(versionID: "v")
        _ = try await client.listExperiments(appID: "app", state: "APPROVED", limit: 5)
        _ = try await client.listExperimentTreatments(experimentID: "e")
        _ = try await client.listExperimentTreatmentLocalizations(treatmentID: "t")
        _ = try await client.listCustomProductPageScreenshotSets(localizationID: "l")
        _ = try await client.listAssetLibraryTargetPlacements(localizationID: "l", feature: "CUSTOM_PRODUCT_PAGES", limit: 5)
        _ = try await client.listAssetLibraryTargetPlacements(localizationID: "tl", feature: "PRODUCT_PAGE_OPTIMIZATIONS", limit: 5)
        let paths = transport.recordedRequests.map(\.path)
        #expect(paths == ["/v1/apps/app/appCustomProductPages", "/v1/appCustomProductPages/p/appCustomProductPageVersions",
            "/v1/appCustomProductPageVersions/v/appCustomProductPageLocalizations", "/v1/apps/app/appStoreVersionExperimentsV2",
            "/v2/appStoreVersionExperiments/e/appStoreVersionExperimentTreatments",
            "/v1/appStoreVersionExperimentTreatments/t/appStoreVersionExperimentTreatmentLocalizations",
            "/v1/appCustomProductPageLocalizations/l/appScreenshotSets",
            "/v1/appCustomProductPageLocalizations/l/placements", "/v1/appStoreVersionExperimentTreatmentLocalizations/tl/placements"])
        #expect(transport.recordedRequests[3].query["filter[state]"] == "APPROVED")
        #expect(transport.recordedRequests[4].query["include"] == "appStoreVersionExperimentV2")
        await #expect(throws: OpsError.self) {
            _ = try await client.listAssetLibraryTargetPlacements(localizationID: "l", feature: "IN_APP_EVENTS", limit: 5)
        }
    }

    @Test("public store-page JSON keeps named attributes and drops anything unlisted")
    func publicJSON() throws {
        let resource = try JSONDecoder().decode(ASCAssetLibraryResource.self, from: Data(#"""
            {"id":"p","type":"appCustomProductPages","attributes":{"name":"Hydration","url":"https://apps.apple.com/app/id1?ppid=p","visible":true,"futureSecret":"x"}}
            """#.utf8))
        guard case .object(let json) = resource.publicJSON(extraKeys: ASCClient.productPagePublicKeys),
              case .object(let attributes)? = json["attributes"] else { Issue.record("not an object"); return }
        #expect(Set(attributes.keys) == ["name", "url", "visible"])
    }
}
