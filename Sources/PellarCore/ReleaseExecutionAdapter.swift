import Foundation
/// Repairs a locally recorded command outcome before resume. Implementations must
/// neither dispatch the command again nor contact a remote system.
public protocol ReleaseLocalOutcomeRepairing: Sendable {
    func repairLocalOutcome(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, journal: ReleaseJournal) throws
    func proveFailedExportHadNoReservation(plan: ReleasePlan, journal: ReleaseJournal) throws -> ReleaseAttemptRecoveryProof?
}

public extension ReleaseLocalOutcomeRepairing {
    func proveFailedExportHadNoReservation(plan: ReleasePlan, journal: ReleaseJournal) throws -> ReleaseAttemptRecoveryProof? { nil }
}

public protocol ReleaseExecutionAdapter: Sendable {
    var supportedKinds: Set<ReleasePlan.StepKind> { get }
    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety
    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws
        -> ReleaseStepObservation
    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation
    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication
    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepApplication
}

public extension ReleaseExecutionAdapter {
    /// For local or read-only adapters that need no durable attempt correlation.
    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        try await observe(
            plan: plan,
            step: step,
            artifactFingerprint: artifactFingerprint
        )
    }

    /// For adapters whose write does not depend on sealed predecessor identity.
    /// Stateful remote adapters override it so apply sees the same evidence as observe.
    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepApplication {
        try await apply(
            plan: plan,
            step: step,
            attemptID: attemptID,
            artifactFingerprint: artifactFingerprint
        )
    }
}
