import Foundation
@testable import PellarCore
import Testing

@Suite("Explicit ASC build selection without historical local provenance")
struct RemoteBuildPlanTests {
    static func draft(acknowledged: Bool = true) throws -> ReleasePlanDraft {
        var gates = ReleasePlan.AppStoreIntent.Readiness.defaultManualGates(reviewDemoAccount: true)
        if acknowledged { gates.append(.remoteBuildProvenanceAccepted) }
        let original = ReviewDemoGateTests.draft(gates: gates.sorted { $0.rawValue < $1.rawValue })
        var object = try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: original)) as! [String: Any]
        var testFlight = object["testFlight"] as! [String: Any]
        testFlight["groups"] = []; object["testFlight"] = testFlight
        return try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
    }
    static func reference(_ draft: ReleasePlanDraft) -> RemoteBuildReference {
        .init(buildID: "remote-build-1", appID: draft.app.id, bundleIdentifier: draft.app.bundleIdentifier,
              marketingVersion: draft.release.marketingVersion, build: draft.release.build,
              platform: draft.appStore.platform.rawValue, uploadedDate: "2026-11-05T00:00:00Z")
    }
    @Test("remote plans cannot reach build, artifact validation, upload or TestFlight delivery")
    func noBuildOrUploadSteps() throws {
        let draft = try Self.draft(), reference = Self.reference(draft)
        let plan = try ReleasePlanFactory.create(from: draft, predecessor: nil, remoteBuild: reference)
        #expect(plan.steps.first?.kind == .adoptRemoteBuild)
        #expect(plan.steps.contains { $0.kind == .submitAppStoreReview })
        #expect(!plan.steps.contains { [.archive, .export, .validateArtifact, .upload, .waitForBuildProcessing, .distributeTestFlight, .syncBetaReviewMetadata].contains($0.kind) })
        #expect(plan.artifactFingerprintBoundStepIndex == nil && plan.predecessor == nil)
        #expect(reference.evidence["source_provenance"] == .string("not_observed"))
        #expect(reference.evidence["artifact_sha256"] == nil && reference.evidence["build_upload_id"] == nil)
        #expect(try ReleasePlanFile.decodePlan(CanonicalJSON.data(for: plan)) == plan)
    }
    @Test("unobserved provenance requires an explicit manual acknowledgement")
    func acknowledgementRequired() throws {
        let draft = try Self.draft(acknowledged: false)
        #expect(throws: ReleasePlanValidationError.self) {
            try ReleasePlanFactory.create(from: draft, predecessor: nil, remoteBuild: Self.reference(draft))
        }
    }
    @Test("a foreign app or a local symbol-validation claim cannot be attached to remote selection")
    func identityAndClaimsFailClosed() throws {
        let draft = try Self.draft()
        let wrong = RemoteBuildReference(buildID: "other", appID: "foreign-app", bundleIdentifier: draft.app.bundleIdentifier,
            marketingVersion: draft.release.marketingVersion, build: draft.release.build, platform: "IOS", uploadedDate: "2026-11-05T00:00:00Z")
        #expect(throws: ReleasePlanValidationError.self) { try ReleasePlanFactory.create(from: draft, predecessor: nil, remoteBuild: wrong) }
        #expect(throws: ReleasePlanValidationError.self) {
            try ReleasePlanFactory.create(from: draft.requiringCrashSymbols(.init(provider: .sentry, organization: "synthetic-org", project: "sample", regionURL: "https://us.sentry.io")), predecessor: nil, remoteBuild: Self.reference(draft))
        }
    }
}
