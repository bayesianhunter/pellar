import PellarASC
import PellarCore
import Foundation

public struct AppStoreReadinessSnapshot: Codable, Equatable, Sendable {
    public let appStoreVersionID: String
    public let buildUploadID: String?
    public let buildID: String
    public let platform: String
    public let marketingVersion: String
    public let appStoreState: String
    public let stateEvidenceSource: String
    public let releaseType: String
    public let phasedReleaseState: String
    public let localeIDs: [String]
    public let screenshotCount: Int
    public let previewCount: Int
    public let reviewDetailValid: Bool
    public let storefrontEvidenceHash: String
    public let usesNonExemptEncryption: Bool
    public let blockers: [String]
    public let manualGates: [String]
    public let testFlightTerminalEvidence: TestFlightTerminalEvidence?
    public let appClipDefaultExperienceID: String?
    public let appSettingsHash: String?

    public init(appStoreVersionID: String, buildUploadID: String?, buildID: String, platform: String, marketingVersion: String, appStoreState: String, stateEvidenceSource: String, releaseType: String, phasedReleaseState: String, localeIDs: [String], screenshotCount: Int, previewCount: Int, reviewDetailValid: Bool, storefrontEvidenceHash: String, usesNonExemptEncryption: Bool, blockers: [String], manualGates: [String], testFlightTerminalEvidence: TestFlightTerminalEvidence?, appClipDefaultExperienceID: String? = nil, appSettingsHash: String? = nil) {
        self.appStoreVersionID = appStoreVersionID; self.buildUploadID = buildUploadID
        self.buildID = buildID; self.platform = platform; self.marketingVersion = marketingVersion
        self.appStoreState = appStoreState; self.stateEvidenceSource = stateEvidenceSource
        self.releaseType = releaseType; self.phasedReleaseState = phasedReleaseState
        self.localeIDs = localeIDs; self.screenshotCount = screenshotCount; self.previewCount = previewCount
        self.reviewDetailValid = reviewDetailValid; self.blockers = blockers; self.manualGates = manualGates
        self.storefrontEvidenceHash = storefrontEvidenceHash
        self.usesNonExemptEncryption = usesNonExemptEncryption
        self.testFlightTerminalEvidence = testFlightTerminalEvidence
        self.appClipDefaultExperienceID = appClipDefaultExperienceID
        self.appSettingsHash = appSettingsHash
    }

    public func canonicalHash() throws -> String { try CanonicalJSON.sha256(of: self) }
}

/// A compact, hash-bound reference to success evidence already sealed by the
/// release journal. Production submission authorization cannot be minted from
/// build identity alone: it must cite one of the locked TestFlight gates.
public struct TestFlightTerminalEvidence: Codable, Equatable, Sendable {
    public let sourceStepID: String
    public let buildUploadID: String?
    public let buildID: String
    public let sealedEvidenceHash: String

    public init(
        sourceStepID: String,
        buildUploadID: String?,
        buildID: String,
        sealedEvidenceHash: String
    ) {
        self.sourceStepID = sourceStepID
        self.buildUploadID = buildUploadID
        self.buildID = buildID
        self.sealedEvidenceHash = sealedEvidenceHash
    }
}

public struct AppStoreSubmissionAuthorization: Encodable, Equatable, Sendable {
    static let maximumLifetime: TimeInterval = 24 * 3600

    public let authorizationID: String
    public let planHash: String
    public let snapshot: AppStoreReadinessSnapshot
    public let releasePolicyHash: String
    public let acknowledgedManualGates: [String]
    public let baselineReviewSubmissionIDs: [String]
    public let adoptReviewSubmissionID: String?
    public let firstProductionSubmissionAcknowledged: Bool
    public let testFlightTerminalEvidence: TestFlightTerminalEvidence
    public let authorizedAt: String
    public let expiresAt: String
    /// Digest of the readiness seal evidence the user confirmed.
    public let readinessSealSHA256: String?

    public init(authorizationID: String, planHash: String, snapshot: AppStoreReadinessSnapshot, releasePolicyHash: String, acknowledgedManualGates: [String], baselineReviewSubmissionIDs: [String], adoptReviewSubmissionID: String? = nil, firstProductionSubmissionAcknowledged: Bool, testFlightTerminalEvidence: TestFlightTerminalEvidence, authorizedAt: String, expiresAt: String, readinessSealSHA256: String? = nil) {
        self.readinessSealSHA256 = readinessSealSHA256
        self.authorizationID = authorizationID; self.planHash = planHash; self.snapshot = snapshot
        self.releasePolicyHash = releasePolicyHash; self.acknowledgedManualGates = acknowledgedManualGates
        self.baselineReviewSubmissionIDs = baselineReviewSubmissionIDs; self.adoptReviewSubmissionID = adoptReviewSubmissionID
        self.firstProductionSubmissionAcknowledged = firstProductionSubmissionAcknowledged
        self.testFlightTerminalEvidence = testFlightTerminalEvidence
        self.authorizedAt = authorizedAt; self.expiresAt = expiresAt
    }

    public func validate(
        plan: ReleasePlan,
        now: Date = Date(),
        requireCurrent: Bool = true
    ) throws {
        var issues: [String] = []
        let expectedPolicyHash = try CanonicalJSON.sha256(of: plan.appStore)
        if authorizationID.isEmpty || authorizationID.trimmingCharacters(in: .whitespacesAndNewlines) != authorizationID { issues.append("App Store submission authorization ID is required and must be trimmed") }
        if planHash != plan.planHash { issues.append("App Store submission authorization plan hash mismatch") }
        if snapshot.blockers.isEmpty == false { issues.append("readiness snapshot contains blockers") }
        if snapshot.platform != plan.appStore.platform.rawValue || snapshot.marketingVersion != plan.release.marketingVersion { issues.append("readiness snapshot release identity mismatch") }
        if releasePolicyHash != expectedPolicyHash { issues.append("release policy hash mismatch") }
        if acknowledgedManualGates != acknowledgedManualGates.sorted() || Set(acknowledgedManualGates).count != acknowledgedManualGates.count || Set(acknowledgedManualGates) != Set(snapshot.manualGates) { issues.append("manual gate acknowledgements mismatch") }
        if baselineReviewSubmissionIDs != baselineReviewSubmissionIDs.sorted() || Set(baselineReviewSubmissionIDs).count != baselineReviewSubmissionIDs.count { issues.append("baseline review submission IDs are not canonical") }
        // Readiness keeps this gate only when App Store Connect cannot prove an
        // earlier release, so the acknowledgement follows the sealed snapshot.
        if snapshot.manualGates.contains(ReleasePlan.AppStoreIntent.ManualGate.firstProductionSubmission.rawValue),
           !firstProductionSubmissionAcknowledged {
            issues.append("first production submission acknowledgement is required")
        }
        if testFlightTerminalEvidence != snapshot.testFlightTerminalEvidence
            || testFlightTerminalEvidence.buildUploadID != snapshot.buildUploadID
            || testFlightTerminalEvidence.buildID != snapshot.buildID
        {
            issues.append("submission authorization TestFlight terminal evidence mismatch")
        }
        let remoteSelection = plan.remoteBuild.map { selected in
            testFlightTerminalEvidence.sourceStepID == "adopt-remote-build" && testFlightTerminalEvidence.buildID == selected.buildID
                && testFlightTerminalEvidence.buildUploadID == selected.buildUploadID
                && testFlightTerminalEvidence.sealedEvidenceHash == (try? CanonicalJSON.sha256(of: selected.evidence))
                && acknowledgedManualGates.contains(ReleasePlan.AppStoreIntent.ManualGate.remoteBuildProvenanceAccepted.rawValue)
        } ?? false
        if (plan.remoteBuild != nil ? !remoteSelection : !["distribute-internal-testflight", "submit-beta-review"].contains(testFlightTerminalEvidence.sourceStepID))
            || testFlightTerminalEvidence.sealedEvidenceHash.isEmpty
        {
            issues.append("submission authorization requires a recognized sealed TestFlight terminal evidence reference")
        }
        let window = GrantWindow(authorizedAt: authorizedAt, expiresAt: expiresAt)
        if window?.permits(at: now, maximumDuration: Self.maximumLifetime, allowingExpired: !requireCurrent) != true {
            issues.append("submission authorization is invalid, future-dated, expired, or exceeds the 24-hour TTL maximum")
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }
}

public struct AppStoreReleaseAuthorization: Equatable, Sendable {
    static let maximumLifetime: TimeInterval = 24 * 3600

    public let authorizationID: String
    public let planHash: String
    public let appStoreVersionID: String
    public let buildUploadID: String?
    public let buildID: String
    public let reviewSubmissionID: String
    public let releasePolicyHash: String
    public let releaseSideEffectsAcknowledged: Bool
    public let authorizedAt: String
    public let expiresAt: String

    public init(authorizationID: String, planHash: String, appStoreVersionID: String, buildUploadID: String?, buildID: String, reviewSubmissionID: String, releasePolicyHash: String, releaseSideEffectsAcknowledged: Bool, authorizedAt: String, expiresAt: String) {
        self.authorizationID = authorizationID; self.planHash = planHash
        self.appStoreVersionID = appStoreVersionID; self.buildID = buildID
        self.buildUploadID = buildUploadID
        self.reviewSubmissionID = reviewSubmissionID; self.releasePolicyHash = releasePolicyHash
        self.releaseSideEffectsAcknowledged = releaseSideEffectsAcknowledged
        self.authorizedAt = authorizedAt; self.expiresAt = expiresAt
    }

    public func validate(plan: ReleasePlan, now: Date = Date()) throws {
        var issues: [String] = []
        let expectedPolicyHash = try CanonicalJSON.sha256(of: plan.appStore)
        if authorizationID.isEmpty || authorizationID.trimmingCharacters(in: .whitespacesAndNewlines) != authorizationID || planHash != plan.planHash || (plan.remoteBuild == nil && buildUploadID?.isEmpty != false) { issues.append("manual release authorization identity mismatch") }
        if let selected = plan.remoteBuild, buildID != selected.buildID || buildUploadID != selected.buildUploadID { issues.append("manual release selects another remote build") }
        if plan.appStore.releasePolicy != .manual || releasePolicyHash != expectedPolicyHash { issues.append("manual release authorization policy mismatch") }
        if !releaseSideEffectsAcknowledged { issues.append("manual release side-effects and no-automated-rollback acknowledgement is required") }
        let window = GrantWindow(authorizedAt: authorizedAt, expiresAt: expiresAt)
        if window?.permits(at: now, maximumDuration: Self.maximumLifetime) != true {
            issues.append("manual release authorization is invalid, expired, or exceeds the 24-hour TTL maximum")
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }
}

/// A grant to cancel one exact review submission that is blocking this version.
public struct AppStoreCancelSubmissionAuthorization: Equatable, Sendable {
    public let authorizationID: String
    public let appStoreVersionID: String
    public let reviewSubmissionID: String
    public let authorizedAt: String
    public let expiresAt: String

    public init(
        authorizationID: String, appStoreVersionID: String, reviewSubmissionID: String,
        authorizedAt: String, expiresAt: String
    ) {
        self.authorizationID = authorizationID
        self.appStoreVersionID = appStoreVersionID
        self.reviewSubmissionID = reviewSubmissionID
        self.authorizedAt = authorizedAt
        self.expiresAt = expiresAt
    }

    public func validate(now: Date = Date()) throws {
        var issues: [String] = []
        if appStoreVersionID.isEmpty || reviewSubmissionID.isEmpty || reviewSubmissionID == "none" {
            issues.append("cancel-blocking-review-submission authorization must name the exact version and the exact submission it cancels")
        }
        let window = GrantWindow(authorizedAt: authorizedAt, expiresAt: expiresAt)
        if window?.permits(at: now, maximumDuration: ReleaseAuthorizationRule.remoteWriteWindow) != true {
            issues.append("cancel-blocking-review-submission authorization is invalid, expired, or exceeds the seven-day ASC write window")
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }
}
