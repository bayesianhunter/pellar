import Testing
import PellarCore

@Suite("Age rating completeness without content decisions")
struct AgeRatingAssessmentTests {
    private var answers: [String: JSONValue] {
        Dictionary(uniqueKeysWithValues: AgeRatingAssessment.booleanFields.map { ($0, .bool(false)) }
            + AgeRatingAssessment.frequencyFields.map { ($0, .string("NONE")) })
    }
    @Test func conditionalAndOptionalAnswers() {
        var values = answers
        values["socialMediaAgeRestricted"] = .null
        values["kidsAgeBand"] = .null
        values["gracRatingClassificationNumber"] = .null
        #expect(AgeRatingAssessment.issues(in: values).isEmpty)
        values["socialMedia"] = .bool(true)
        #expect(AgeRatingAssessment.issues(in: values) == ["age_rating_unanswered.socialMediaAgeRestricted"])
        values["socialMediaAgeRestricted"] = .bool(false)
        #expect(AgeRatingAssessment.issues(in: values).isEmpty)
    }
    @Test func absentAndInvalidAnswersAreNotDefaulted() {
        var values = answers
        values["healthOrWellnessTopics"] = nil
        values["gambling"] = .string("false")
        values["contests"] = .string("FUTURE_FREQUENCY")
        #expect(AgeRatingAssessment.issues(in: values) == ["age_rating_invalid.contests", "age_rating_invalid.gambling", "age_rating_unanswered.healthOrWellnessTopics"])
    }
    @Test func durableOpsErrorSummaryDoesNotReflectRemoteValues() {
        let error = OpsError(code: .remoteStateError, message: "PRIVATE_VALUE", details: ["httpStatus": .int(409), "path": .string("PRIVATE_PATH")])
        #expect(DurableErrorSummary.message(for: error) == "remote_state_error (HTTP 409).")
        #expect(DurableErrorSummary.evidence(for: error) == ["error_code": .string("remote_state_error"), "httpStatus": .int(409)])
    }
}
