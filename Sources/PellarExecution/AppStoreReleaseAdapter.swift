import PellarASC
import PellarCore
import Foundation

public struct AppStoreReleaseAdapter: ReleaseExecutionAdapter, Sendable {
    public let supportedKinds: Set<ReleasePlan.StepKind> = [
        .checkAppStoreReadiness, .createAppStoreReviewSubmission,
        .addAppStoreReviewSubmissionItem, .submitAppStoreReview,
        .monitorAppStoreReview, .requestAppStoreRelease, .monitorAppStoreRelease,
        .createAppStoreVersion, .bindAppStoreBuild, .setAppStoreReleaseSchedule,
        .setExportCompliance, .syncAppStoreReviewDetail, .syncAppStoreLocalizations,
        .syncAppStoreListing, .syncAppStoreScreenshots, .configurePhasedRelease,
        .cancelBlockingReviewSubmission,
    ]
    let client: any AppStoreASCClienting
    let submissionAuthorization: AppStoreSubmissionAuthorization?
    let releaseAuthorization: AppStoreReleaseAuthorization?
    let cancelAuthorization: AppStoreCancelSubmissionAuthorization?
    let reviewSecrets: (any ReviewSecretProviding)?
    let now: @Sendable () -> Date
    private let screenshotSync: AppStoreScreenshotSync

    public init(
        client: any AppStoreASCClienting,
        submissionAuthorization: AppStoreSubmissionAuthorization? = nil,
        releaseAuthorization: AppStoreReleaseAuthorization? = nil,
        cancelAuthorization: AppStoreCancelSubmissionAuthorization? = nil,
        reviewSecrets: (any ReviewSecretProviding)? = nil,
        binaryTransport: (any BuildUploadBinaryTransporting)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleepSeconds: @escaping @Sendable (Double) async -> Void = { _ in }
    ) {
        self.client = client
        self.submissionAuthorization = submissionAuthorization
        self.releaseAuthorization = releaseAuthorization
        self.cancelAuthorization = cancelAuthorization
        self.reviewSecrets = reviewSecrets
        self.now = now
        self.screenshotSync = .init(
            client: client,
            binaryTransport: binaryTransport ?? URLSessionBuildUploadBinaryTransport(),
            sleepSeconds: sleepSeconds,
            now: now
        )
    }

    public func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        switch step.kind {
        case .createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
             .submitAppStoreReview, .requestAppStoreRelease, .syncAppStoreScreenshots:
            return .observeOnlyAfterAmbiguousWrite
        default:
            return .safeToRepeat
        }
    }

    public func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepObservation {
        try await observe(plan: plan, step: step, artifactFingerprint: artifactFingerprint, context: .none)
    }

    public func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        do {
            return try await observeChecked(plan: plan, step: step, artifactFingerprint: artifactFingerprint, context: context)
        } catch let error as OpsError {
            var evidence = ASCErrorDiagnostics.evidence(for: error)
            evidence["error_code"] = .string(error.code.rawValue)
            return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                         message: "App Store observation failed: \(DurableErrorSummary.message(for: error))",
                         recoverySuggestion: "Inspect the safe diagnostics and reconcile exact recorded identities; a read failure proves neither success nor absence and does not authorize a retry.")
        }
    }

    private func observeChecked(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        if Self.versionScopedKinds.contains(step.kind),
           plan.steps.contains(where: { $0.kind == .createAppStoreVersion }),
           sealedAppStoreVersionID(context: context) == nil
        {
            return .init(
                state: .unknown, confidence: .unknown,
                recoverySuggestion: "No create-app-store-version success has sealed which App Store version this run may inspect."
            )
        }
        switch step.kind {
        case .checkAppStoreReadiness:
            return try await observeReadiness(plan: plan, context: context)
        case .cancelBlockingReviewSubmission:
            return try await observeBlockingSubmission(plan: plan, context: context)
        case .createAppStoreReviewSubmission:
            return try await observeSubmissionCreation(plan: plan, context: context)
        case .addAppStoreReviewSubmissionItem:
            return try await observeItem(plan: plan, context: context)
        case .submitAppStoreReview:
            return try await observeSubmit(plan: plan, context: context)
        case .monitorAppStoreReview:
            return try await observeReview(plan: plan, context: context)
        case .requestAppStoreRelease:
            return try await observeReleaseRequest(plan: plan, context: context)
        case .monitorAppStoreRelease:
            return try await observeRelease(plan: plan, context: context)
        case .createAppStoreVersion:
            return try await observeVersionRecord(plan: plan, context: context)
        case .bindAppStoreBuild:
            return try await observeBuildBinding(plan: plan, context: context)
        case .setExportCompliance:
            return try await observeExportCompliance(plan: plan, context: context)
        case .syncAppStoreReviewDetail:
            return try await observeReviewDetail(plan: plan, context: context)
        case .configurePhasedRelease:
            return try await observePhasedRelease(plan: plan, context: context)
        case .setAppStoreReleaseSchedule:
            return try await observeReleaseSchedule(plan: plan, context: context)
        case .syncAppStoreLocalizations:
            return try await observeLocalizations(plan: plan, context: context)
        case .syncAppStoreScreenshots:
            guard let version = try await existingVersion(plan: plan, context: context) else {
                return .init(state: .notSatisfied, confidence: .definitive)
            }
            return try await screenshotSync.observe(plan: plan, versionID: version.id, context: context)
        case .syncAppStoreListing:
            return try await observeListing(plan: plan, context: context)
        default:
            return .init(state: .failed, confidence: .definitive, message: "Unsupported App Store step.")
        }
    }

    public func apply(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String, artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepApplication {
        try await apply(
            plan: plan, step: step, attemptID: attemptID,
            artifactFingerprint: artifactFingerprint, context: .none
        )
    }

    public func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepApplication {
        let setterKinds: Set<ReleasePlan.StepKind> = [
            .bindAppStoreBuild, .setAppStoreReleaseSchedule, .setExportCompliance,
            .syncAppStoreReviewDetail, .syncAppStoreLocalizations, .syncAppStoreListing,
        ]
        if setterKinds.contains(step.kind), context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil {
            let current = try await observe(plan: plan, step: step,
                                            artifactFingerprint: artifactFingerprint, context: context)
            if current.state == .satisfied { return .init(state: .accepted, evidence: current.evidence) }
            guard current.recoveryProof?.attemptID == attemptID else {
                return .init(state: .unknown, recoverySuggestion: "Reconcile the original target and values before retrying.")
            }
        }
        switch step.kind {
        case .cancelBlockingReviewSubmission:
            return await cancelBlockingSubmission(plan: plan, context: context)
        case .createAppStoreReviewSubmission:
            return await createSubmission(plan: plan, attemptID: attemptID, context: context)
        case .addAppStoreReviewSubmissionItem:
            return await createItem(plan: plan, attemptID: attemptID, context: context)
        case .submitAppStoreReview:
            return await submit(plan: plan, attemptID: attemptID, context: context)
        case .requestAppStoreRelease:
            return await requestRelease(plan: plan, attemptID: attemptID, context: context)
        case .createAppStoreVersion:
            return await createVersionRecord(plan: plan)
        case .bindAppStoreBuild:
            return await bindBuild(plan: plan, context: context)
        case .configurePhasedRelease:
            return configurePhasedRelease()
        case .setAppStoreReleaseSchedule:
            return await setReleaseSchedule(plan: plan, context: context)
        case .setExportCompliance:
            return await declareExportCompliance(plan: plan, context: context)
        case .syncAppStoreReviewDetail:
            return await syncReviewDetail(plan: plan, context: context)
        case .syncAppStoreLocalizations:
            return await syncLocalizations(plan: plan, context: context)
        case .syncAppStoreScreenshots:
            guard let version = try await existingVersion(plan: plan, context: context) else {
                return .init(
                    state: .failed,
                    message: "No App Store version record to attach screenshots to."
                )
            }
            let state = Self.versionState(version)
            guard !Self.uneditableVersionStates.contains(state) else {
                return .init(
                    state: .failed,
                    message: "App Store version \(version.id) is \(state) and cannot be edited."
                )
            }
            return await screenshotSync.apply(plan: plan, versionID: version.id, context: context)
        case .syncAppStoreListing:
            return await syncListing(plan: plan, context: context)
        default:
            return .init(state: .failed, message: "Read-only App Store steps cannot apply writes.")
        }
    }

    private static let versionScopedKinds: Set<ReleasePlan.StepKind> = [
        .bindAppStoreBuild, .setAppStoreReleaseSchedule,
        .syncAppStoreLocalizations, .syncAppStoreReviewDetail,
        .configurePhasedRelease, .checkAppStoreReadiness,
        .createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
        .submitAppStoreReview, .monitorAppStoreReview,
        .requestAppStoreRelease, .monitorAppStoreRelease,
    ]
}

func string(_ key: String, in evidence: [String: JSONValue]) -> String? {
    guard case .string(let value)? = evidence[key] else { return nil }
    return value
}
