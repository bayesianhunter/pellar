import PellarASC
import PellarCore
import Foundation

/// Read-only: its sealed evidence is the `trustedEvidence` later TestFlight and
/// Beta Review steps consume, as `wait-for-build-processing` provides in a full run.
public struct PredecessorBuildAdoptionAdapter: ReleaseExecutionAdapter, Sendable {
    public let supportedKinds: Set<ReleasePlan.StepKind> = [.adoptPredecessorBuild]

    private let client: any TestFlightASCClienting
    private let resolver: any PromotionPredecessorResolving

    public init(
        client: any TestFlightASCClienting,
        resolver: any PromotionPredecessorResolving
    ) {
        self.client = client
        self.resolver = resolver
    }

    public func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        .safeToRepeat
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        guard let predecessor = plan.predecessor else {
            return unresolved(
                "This plan carries no sealed predecessor reference, so there is nothing to adopt.",
                recovery: "Create the promotion plan with --predecessor-plan and --predecessor-journal."
            )
        }
        // A missing or mismatched predecessor document stays recoverable: the
        // fix is supplying the right one.
        do {
            try resolver.resolve().verify(matches: plan)
        } catch let error as PromotionPredecessorError {
            return unresolved(
                error.issues.joined(separator: "; "),
                recovery: error.recoverySuggestion
            )
        } catch {
            return unresolved(
                "Predecessor evidence could not be read: \(error.localizedDescription)",
                recovery: "Supply the exact sealed predecessor plan and journal, then rerun reconcile."
            )
        }

        // Re-check by exact ID only, never by version, build number or recency.
        let upload: ASCBuildUploadResource
        let build: ASCBuildResource
        do {
            upload = try await client.getBuildUpload(id: predecessor.buildUploadID)
            build = try await client.getBuild(id: predecessor.buildID)
        } catch {
            return unresolved(
                "Could not read the exact predecessor Build Upload/build: \(error.localizedDescription)",
                recovery: "Check ASC credentials and connectivity, then rerun reconcile; no write was attempted."
            )
        }
        guard upload.id == predecessor.buildUploadID,
            upload.relationships?.build?.data?.type == "builds",
            upload.relationships?.build?.data?.id == predecessor.buildID,
            upload.attributes?.cfBundleShortVersionString == plan.release.marketingVersion,
            upload.attributes?.cfBundleVersion == plan.release.build,
            upload.attributes?.platform == "IOS",
            build.id == predecessor.buildID,
            build.attributes?.version == plan.release.build
        else {
            return unresolved(
                "The exact predecessor Build Upload no longer agrees with this plan's release identity.",
                recovery: "Do not promote this plan. Confirm which run owns the intended build and create a promotion plan from that sealed run."
            )
        }
        if build.attributes?.expired == true {
            return .init(
                state: .failed,
                confidence: .definitive,
                evidence: predecessor.evidence.merging(["build_expired": .bool(true)]) { _, new in
                    new
                },
                message: "The predecessor build has expired and can no longer be distributed.",
                recoverySuggestion: "Upload a new build; an expired build cannot be promoted."
            )
        }
        switch build.attributes?.processingState {
        case "VALID":
            // Seal only terminally stable facts so every reconcile reproduces these bytes.
            return .init(
                state: .satisfied,
                confidence: .definitive,
                evidence: predecessor.evidence,
                message: "Exact predecessor build is VALID and adopted by sealed identity."
            )
        case "FAILED", "INVALID":
            return .init(
                state: .failed,
                confidence: .definitive,
                evidence: predecessor.evidence.merging([
                    "observed_processing_state": .string(
                        build.attributes?.processingState ?? "UNKNOWN"
                    )
                ]) { _, new in new },
                message: "The predecessor build failed processing and can never be promoted.",
                recoverySuggestion: "Upload a replacement build and create a new plan for it."
            )
        default:
            return unresolved(
                "The predecessor build's processing state is \(build.attributes?.processingState ?? "absent"), which does not prove it is distributable.",
                recovery: "Reconcile again once App Store Connect reports a state this tool version knows; do not guess."
            )
        }
    }

    /// Unreachable because `observe` never reports `.notSatisfied`; stays
    /// recoverable rather than killing the run if that changes.
    public func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        .init(
            state: .unknown,
            evidence: plan.predecessor?.evidence ?? [:],
            message: "Predecessor adoption is observe-only and creates nothing.",
            recoverySuggestion: "Resolve the predecessor reference locally and reconcile; this step never writes to App Store Connect."
        )
    }

    private func unresolved(_ message: String, recovery: String) -> ReleaseStepObservation {
        .init(
            state: .unknown,
            confidence: .unknown,
            message: message,
            recoverySuggestion: recovery
        )
    }
}
