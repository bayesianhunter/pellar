import Foundation
import PellarASC
import PellarCore
import Testing

@Suite("Product version review client")
struct ASCProductReviewTests {
    @Test("review items contain exactly the typed version relationship", arguments: ProductReviewKind.allCases)
    func exactItem(kind: ProductReviewKind) async throws {
        let wire = ScriptedTransport(ASCResponse(statusCode: 201, body: Data(#"{"data":{"type":"reviewSubmissionItems","id":"item"}}"#.utf8)))
        _ = try await ASCClient(transport: wire).createProductReviewItem(submissionID: "submission", target: .init(kind: kind, parentID: "parent", versionID: "version", productType: "synthetic"))
        let request = try #require(wire.recordedRequests.first)
        let object = try JSONSerialization.jsonObject(with: #require(request.body)) as! [String: Any]
        let data = object["data"] as! [String: Any], relationships = data["relationships"] as! [String: Any]
        #expect(Set(relationships.keys) == ["reviewSubmission", kind.relationship])
        #expect(request.path == "/v1/reviewSubmissionItems" && request.method == "POST")
        #expect(!wire.recordedRequests.contains { $0.path.contains("PurchaseSubmissions") || $0.path.contains("subscriptionSubmissions") })
    }
    @Test("complete item reads include every competing review target and do not filter unknown items")
    func completeItems() async throws {
        let wire = ScriptedTransport(ASCResponse(statusCode: 200, body: Data(#"{"data":[{"type":"reviewSubmissionItems","id":"foreign","relationships":{"appStoreVersion":{"data":{"type":"appStoreVersions","id":"binary"}}}}],"meta":{"paging":{"total":1}}}"#.utf8)))
        let items = try await ASCClient(transport: wire).productReviewItems(submissionID: "submission")
        #expect(items.count == 1 && items[0].relationshipID("appStoreVersion") == "binary")
        let request = try #require(wire.recordedRequests.first)
        #expect(request.query["include"]?.contains("subscriptionGroupVersion") == true)
        #expect(request.query["include"]?.contains("appStoreVersion") == true)
    }
    @Test("review items need a complete page, so an unreturned item can never be submitted unseen", arguments: [
        "", #","meta":{"paging":{"total":2}}"#])
    func incompleteItems(_ evidence: String) async throws {
        let wire = ScriptedTransport(ASCResponse(statusCode: 200, body: Data((#"{"data":[{"type":"reviewSubmissionItems","id":"item"}]"# + evidence + "}").utf8)))
        await #expect(throws: OpsError.self) { _ = try await ASCClient(transport: wire).productReviewItems(submissionID: "submission") }
    }
    @Test("an absent review screenshot is HTTP 404 or explicit null data; a body without data proves nothing", arguments: [
        (404, #"{"errors":[{"status":"404"}]}"#, "none"), (200, #"{"data":null}"#, "none"), (200, #"{"links":{}}"#, "error"),
        (200, #"{"data":{"type":"inAppPurchaseAppStoreReviewScreenshots","id":"shot"}}"#, "shot")])
    func reviewScreenshotAbsence(_ status: Int, _ body: String, _ expected: String) async throws {
        let client = ASCClient(transport: ScriptedTransport(ASCResponse(statusCode: status, body: Data(body.utf8))))
        let read = { try await client.productReviewScreenshot(kind: .inAppPurchase, parentID: "product") }
        switch expected {
        case "none": #expect(try await read() == nil)
        case "error": await #expect(throws: OpsError.self) { _ = try await read() }
        default: #expect(try await read()?.id == expected)
        }
    }
}
