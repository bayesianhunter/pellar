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
        let item = #"{"type":"reviewSubmissionItems","id":"item","attributes":{"state":"READY_FOR_REVIEW"},"relationships":{"inAppPurchaseVersion":{"data":{"type":"inAppPurchaseVersions","id":"draft"}},"appStoreVersion":"# + relation + "}}"
        let wire = FixedWire(bodies: ["/v1/reviewSubmissions/submission/items": #"{"data":["# + item + #"],"meta":{"paging":{"total":1}}}"#])
        let read = { try await ProductReviewWorkflow.exactItems(client: ASCClient(transport: wire), submissionID: "submission", targets: [target], requiredIDs: nil) }
        if accepted { #expect(try await read() == [target.key: "item"]) }
        else { await #expect(throws: OpsError.self) { _ = try await read() } }
    }

    @Test("a removed, missing-state or unknown-state exact item proves neither draft nor submission", arguments: [
        #"{"state":"REMOVED"}"#, #"{"state":"NEW_STATE"}"#, #"{}"#])
    func invalidItem(_ attributes: String) async throws {
        let item = #"{"type":"reviewSubmissionItems","id":"item","attributes":\#(attributes),"relationships":{"inAppPurchaseVersion":{"data":{"type":"inAppPurchaseVersions","id":"draft"}}}}"#
        let client = ASCClient(transport: FixedWire(bodies: [
            "/v1/reviewSubmissions/submission": #"{"data":{"type":"reviewSubmissions","id":"submission","attributes":{"state":"READY_FOR_REVIEW","platform":"IOS","submittedDate":null},"relationships":{"app":{"data":{"type":"apps","id":"app"}}}}}"#,
            "/v1/reviewSubmissions/submission/items": #"{"data":["# + item + #"],"meta":{"paging":{"total":1}}}"#]))
        let ids = [target.key: "item"]
        await #expect(throws: OpsError.self) {
            _ = try await ProductReviewWorkflow.draftItems(client: client, submissionID: "submission", appID: "app", platform: "IOS", targets: [target], requiredIDs: ids)
        }
        await #expect(throws: OpsError.self) {
            _ = try await ProductReviewWorkflow.exactItems(client: client, submissionID: "submission", targets: [target], requiredIDs: ids)
        }
    }

    @Test("a previously submitted review cannot be adopted even in READY_FOR_REVIEW")
    func submittedDraft() async throws {
        let client = ASCClient(transport: FixedWire(bodies: [
            "/v1/reviewSubmissions/submission": #"{"data":{"type":"reviewSubmissions","id":"submission","attributes":{"state":"READY_FOR_REVIEW","platform":"IOS","submittedDate":"2026-01-01T00:00:00Z"},"relationships":{"app":{"data":{"type":"apps","id":"app"}}}}}"#,
            "/v1/reviewSubmissions/submission/items": #"{"data":[],"meta":{"paging":{"total":0}}}"#]))
        await #expect(throws: OpsError.self) {
            _ = try await ProductReviewWorkflow.draftItems(client: client, submissionID: "submission", appID: "app", platform: "IOS", targets: [], requiredIDs: [:])
        }
    }
}
