import PellarASC
import PellarCore
import Foundation
import Testing

@testable import PellarCLI

@Suite("beta-review status exact-build state")
struct BetaReviewStatusTests {
    private func submission(
        id: String = "submission-1",
        buildID: String = "build-1",
        state: String? = "WAITING_FOR_REVIEW",
        submittedDate: String? = "2026-08-23T08:12:15-07:00"
    ) throws -> ASCBetaAppReviewSubmissionResource {
        var attributes: [String: Any] = [:]
        if let state { attributes["betaReviewState"] = state }
        if let submittedDate { attributes["submittedDate"] = submittedDate }
        return try JSONDecoder().decode(
            ASCBetaAppReviewSubmissionResource.self,
            from: JSONSerialization.data(
                withJSONObject: [
                    "id": id,
                    "type": "betaAppReviewSubmissions",
                    "attributes": attributes,
                    "relationships": [
                        "build": ["data": ["type": "builds", "id": buildID]]
                    ],
                ]
            )
        )
    }

    @Test("known states expose stable poll semantics", arguments: [
        ("WAITING_FOR_REVIEW", false, false),
        ("IN_REVIEW", false, false),
        ("REJECTED", true, false),
        ("APPROVED", true, true),
    ])
    func knownState(state: String, terminal: Bool, approved: Bool) throws {
        let payload = try BetaReviewStatusSupport.payload(
            buildID: "build-1", submissions: [try submission(state: state)]
        )
        #expect(payload.data["reviewState"] == .string(state))
        #expect(payload.data["isSubmitted"] == .bool(true))
        #expect(payload.data["isTerminal"] == .bool(terminal))
        #expect(payload.data["isApproved"] == .bool(approved))
        #expect(payload.data["submissionId"] == .string("submission-1"))
    }

    @Test("no submission is explicit and non-terminal")
    func notSubmitted() throws {
        let payload = try BetaReviewStatusSupport.payload(buildID: "build-1", submissions: [])
        #expect(payload.data["reviewState"] == .string("NOT_SUBMITTED"))
        #expect(payload.data["isSubmitted"] == .bool(false))
        #expect(payload.data["isTerminal"] == .bool(false))
        #expect(payload.data["isApproved"] == .bool(false))
        #expect(payload.data["submissionId"] == .null)
    }

    @Test("unknown Apple states remain unknown")
    func unknownState() throws {
        let payload = try BetaReviewStatusSupport.payload(
            buildID: "build-1", submissions: [try submission(state: "FUTURE_STATE")]
        )
        #expect(payload.data["reviewState"] == .string("FUTURE_STATE"))
        #expect(payload.data["isTerminal"] == .null)
        #expect(payload.data["isApproved"] == .null)
    }

    @Test("a mismatched build relationship fails closed")
    func mismatchedBuild() throws {
        #expect(throws: OpsError.self) {
            try BetaReviewStatusSupport.payload(
                buildID: "build-1", submissions: [try submission(buildID: "build-2")]
            )
        }
    }

    @Test("duplicate submissions fail closed")
    func duplicateSubmissions() throws {
        #expect(throws: OpsError.self) {
            try BetaReviewStatusSupport.payload(
                buildID: "build-1",
                submissions: [try submission(id: "one"), try submission(id: "two")]
            )
        }
    }
}
