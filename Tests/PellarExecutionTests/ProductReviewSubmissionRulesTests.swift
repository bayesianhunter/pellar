import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarExecution

private struct FixedWire: ASCTransporting {
    let bodies: [String: String]
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        guard let body = bodies[request.path] else { throw OpsError(code: .internalError, message: "Unexpected fixture read " + request.path) }
        return .init(statusCode: 200, body: Data(body.utf8))
    }
}

@Suite("Product review submission and item rules")
struct ProductReviewSubmissionRulesTests {
    private let target = ProductReviewTarget(kind: .inAppPurchase, parentID: "product", versionID: "draft", productType: "CONSUMABLE")

    @Test("a blocking submission is named with its state and a resolution", arguments: [
        (#"{"type":"reviewSubmissions","id":"open","attributes":{"platform":"IOS","state":"READY_FOR_REVIEW"}}"#, "open", "READY_FOR_REVIEW"),
        (#"{"type":"reviewSubmissions","id":"busy","attributes":{"platform":"IOS","state":"WAITING_FOR_REVIEW"}}"#, "busy", "WAITING_FOR_REVIEW"),
        (#"{"type":"reviewSubmissions","id":"unseen","attributes":{}}"#, "unseen", nil)] as [(String, String, String?)])
    func blockingSubmission(_ row: String, _ id: String, _ state: String?) async throws {
        let wire = FixedWire(bodies: ["/v1/apps/app/reviewSubmissions": #"{"data":[{"type":"reviewSubmissions","id":"done","attributes":{"platform":"IOS","state":"COMPLETE"}},"# + row + "]}"])
        do {
            try await ProductReviewWorkflow.noOpenSubmission(client: ASCClient(transport: wire), appID: "app", platform: "IOS")
            Issue.record("The submission must block")
        } catch let error as OpsError {
            guard case .object(let blocking)? = error.details?["blockingSubmission"], case .object(let next)? = error.details?["nextAction"] else {
                Issue.record("Missing blocking details"); return
            }
            #expect(error.code == .interactionRequired)
            #expect(blocking["id"] == .string(id) && blocking["state"] == (state.map(JSONValue.string) ?? .null))
            #expect(next["kind"] == "resolve_blocking_review_submission" && next["submissionID"] == .string(id))
        }
    }

    @Test("other platforms and COMPLETE submissions never block")
    func nothingBlocks() async throws {
        let wire = FixedWire(bodies: ["/v1/apps/app/reviewSubmissions": #"{"data":[{"type":"reviewSubmissions","id":"mac","attributes":{"platform":"MAC_OS","state":"READY_FOR_REVIEW"}},{"type":"reviewSubmissions","id":"done","attributes":{"platform":"IOS","state":"COMPLETE"}}]}"#])
        try await ProductReviewWorkflow.noOpenSubmission(client: ASCClient(transport: wire), appID: "app", platform: "IOS")
    }

    @Test("a non-target relationship object without data, or with empty data, is not another target; linked data or a malformed relationship is", arguments: [
        (#"{"links":{"self":"https://example.invalid/rel"}}"#, true), (#"{"data":null}"#, true), (#"{"data":[]}"#, true),
        (#"{"data":{"type":"appStoreVersions","id":"binary"}}"#, false), (#""binary""#, false), (#"[]"#, false), ("null", false)])
    func otherRelationships(_ relation: String, _ accepted: Bool) async throws {
        let item = #"{"type":"reviewSubmissionItems","id":"item","relationships":{"inAppPurchaseVersion":{"data":{"type":"inAppPurchaseVersions","id":"draft"}},"appStoreVersion":"# + relation + "}}"
        let wire = FixedWire(bodies: ["/v1/reviewSubmissions/submission/items": #"{"data":["# + item + "]}"])
        let read = { try await ProductReviewWorkflow.exactItems(client: ASCClient(transport: wire), submissionID: "submission", targets: [target], requiredIDs: nil) }
        if accepted { #expect(try await read() == [target.key: "item"]) }
        else { await #expect(throws: OpsError.self) { _ = try await read() } }
    }
}
