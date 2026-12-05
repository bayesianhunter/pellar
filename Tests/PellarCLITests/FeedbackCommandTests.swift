import PellarASC
import PellarCore
import Foundation
import Testing

@testable import PellarCLI

@Suite("feedback read surface")
struct FeedbackCommandTests {
    private func submission(_ attributes: [String: Any]) throws -> ASCFeedbackSubmissionResource {
        try JSONDecoder().decode(
            ASCFeedbackSubmissionResource.self,
            from: JSONSerialization.data(withJSONObject: [
                "id": "feedback-1",
                "type": "betaFeedbackScreenshotSubmissions",
                "attributes": attributes,
            ])
        )
    }

    private func review(_ attributes: [String: Any]) throws -> ASCCustomerReviewResource {
        try JSONDecoder().decode(
            ASCCustomerReviewResource.self,
            from: JSONSerialization.data(withJSONObject: [
                "id": "review-1",
                "type": "customerReviews",
                "attributes": attributes,
            ])
        )
    }

    private let pagination = ASCPagination(count: 1, hasMore: false, nextCursor: nil)

    /// The reason this surface passes attributes through instead of freezing a
    /// field list: Apple adds telemetry to these payloads, and the field a
    /// reader has never heard of is exactly the one worth seeing.
    @Test("attributes Apple adds later still reach the caller")
    func unknownAttributesSurvive() throws {
        let json = FeedbackPresentation.submissionJSON(
            try submission(["comment": "x", "somethingAppleAddedLater": 7])
        )
        guard case .object(let object) = json,
              case .object(let attributes)? = object["attributes"] else {
            Issue.record("expected an attributes object")
            return
        }
        #expect(attributes["somethingAppleAddedLater"] == .int(7))
        #expect(attributes["comment"] == .string("x"))
    }

    /// `email` is null unless the tester chose to share it, so the fixture
    /// carries the null: a null must not reach a human as the word "null".
    @Test("a submission reports who, what and where")
    func submissionLines() throws {
        let lines = FeedbackPresentation.submissionLines(
            [try submission([
                "createdDate": "2026-09-20T07:56:10.439Z",
                "deviceModel": "iPhone18_1",
                "osVersion": "27.0",
                "email": NSNull(),
                "comment": "数值不匹配",
                "screenshots": [["url": "https://example.invalid/a.jpg"]],
            ])],
            pagination: pagination
        )
        #expect(lines[0].contains("feedback-1"))
        #expect(lines[0].contains("iPhone18_1"))
        #expect(lines[0].contains("27.0"))
        #expect(!lines[0].contains("null"))
        #expect(lines[1] == "    数值不匹配")
        #expect(lines[2] == "    screenshots: 1")
    }

    @Test("an attribute-less submission still prints its id")
    func emptyAttributes() throws {
        let lines = FeedbackPresentation.submissionLines(
            [try submission([:])], pagination: pagination
        )
        #expect(lines[0] == "feedback-1  (no attributes)")
    }

    @Test("no feedback says so rather than printing nothing")
    func noFeedback() {
        #expect(FeedbackPresentation.submissionLines([], pagination: pagination).first == "no feedback")
        #expect(FeedbackPresentation.reviewLines([], pagination: pagination).first == "no reviews")
    }

    @Test("a review reports its rating, origin and text")
    func reviewLines() throws {
        let lines = FeedbackPresentation.reviewLines(
            [try review([
                "rating": 3,
                "createdDate": "2026-06-25T19:32:13-07:00",
                "territory": "CHN",
                "reviewerNickname": "reviewerX123",
                "title": "建议更新优化",
                "body": "第一行\n第二行",
            ])],
            pagination: pagination
        )
        #expect(lines[0].contains("3/5"))
        #expect(lines[0].contains("CHN"))
        #expect(lines[0].contains("reviewerX123"))
        #expect(lines[1] == "    建议更新优化")
        #expect(lines[2] == "    第一行")
        #expect(lines[3] == "    第二行")
    }
}
