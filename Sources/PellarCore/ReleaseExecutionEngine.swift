import Foundation
public struct ReleaseExecutionEngine: Sendable {
    let plan: ReleasePlan
    let journal: ReleaseJournalStore
    let adapters: ReleaseAdapterSet
    let clock: any ReleaseExecutionClock
    let artifactVerifier: any ReleaseArtifactVerifying
    let applyAuthorizer: any ReleaseApplyAuthorizing
    let stepSigningEvidence: (@Sendable (ReleasePlan.StepKind) -> JSONValue)?
    let credentialIdentity: APICredentialIdentity?

    public init(
        plan: ReleasePlan,
        journal: ReleaseJournalStore,
        adapters: ReleaseAdapterSet,
        clock: any ReleaseExecutionClock = SystemReleaseExecutionClock(),
        artifactVerifier: any ReleaseArtifactVerifying = LocalReleaseArtifactVerifier(),
        applyAuthorizer: any ReleaseApplyAuthorizing = PermissiveReleaseApplyAuthorizer(),
        credentialIdentity: APICredentialIdentity? = nil,
        stepSigningEvidence: (@Sendable (ReleasePlan.StepKind) -> JSONValue)? = nil
    ) {
        self.plan = plan
        self.journal = journal
        self.adapters = adapters
        self.clock = clock
        self.artifactVerifier = artifactVerifier
        self.applyAuthorizer = applyAuthorizer
        self.stepSigningEvidence = stepSigningEvidence
        self.credentialIdentity = credentialIdentity
    }

    @discardableResult
    public func start(runID: String = UUID().uuidString.lowercased()) throws -> ReleaseMachineState {
        let loaded = try journal.start(plan: plan, runID: runID, at: clock.now())
        return machineState(loaded)
    }

    public func status() throws -> ReleaseMachineState {
        machineState(try journal.load(boundTo: plan))
    }

    public func reconcile() async throws -> ReleaseMachineState {
        try await reconcileSnapshot().state
    }

    /// Observes `check-app-store-readiness` afresh, with its own seal withheld, and
    /// appends a superseding seal when the storefront changed. Read-only remotely.
    /// Refused once any later step has started applying, or when the fresh
    /// observation is not a definitive success. Earlier submission grants stop
    /// matching the new seal.
    public func resealReadiness() async throws -> ReleaseMachineState {
        let loaded = try journal.load(boundTo: plan)
        guard let step = plan.steps.first(where: { $0.kind == .checkAppStoreReadiness }) else {
            throw ReleaseJournalError(issues: ["this plan has no App Store readiness step"], fault: .input)
        }
        guard !loaded.events.contains(where: { $0.kind == .stepFailed }) else {
            throw ReleaseJournalError(issues: ["a run with a failed step cannot re-seal readiness"], fault: .conflict)
        }
        guard let trusted = loaded.events.last(where: {
            $0.kind == .stepSucceeded && $0.stepID == step.id
        })?.evidence else {
            throw ReleaseJournalError(issues: [
                "readiness has not been sealed in this run; use reconcile to seal it"
            ], fault: .conflict)
        }
        let blocking = ReadinessReseal.blockingApplies(plan: plan, events: loaded.events)
        guard blocking.isEmpty else {
            throw ReleaseJournalError(issues: [
                "readiness cannot be re-sealed after apply started for \(blocking)"
            ], fault: .conflict)
        }
        let context = observationContext(for: step.id, in: loaded)
        let observation = try await adapters.adapter(for: step).observe(
            plan: plan, step: step, artifactFingerprint: loaded.artifactFingerprint,
            context: ReleaseObservationContext(sealed: context.sealed.withoutOwn())
        )
        try validate(observation: observation, for: step)
        guard observation.state == .satisfied else {
            throw ReleaseJournalError(issues: [
                observation.message ?? "the fresh readiness observation is \(observation.state.rawValue)"
            ], fault: .conflict)
        }
        var current = trusted
        current.removeValue(forKey: ReadinessReseal.supersededEvidenceKey)
        guard current != observation.evidence else {
            return machineState(loaded)
        }
        let resealed = try journal.append(
            ReleaseJournalAppend(
                kind: .stepSucceeded,
                stepID: step.id,
                evidence: try ReadinessReseal.evidence(
                    observed: observation.evidence, superseding: trusted
                ),
                message: "Readiness re-sealed; earlier submission grants no longer match."
            ),
            boundTo: plan,
            at: clock.now(),
            expectedJournalHead: loaded.events.last?.eventHash
        )
        return machineState(resealed)
    }

    /// Reconciles before every apply. With `maxWaitSeconds == 0` it never sleeps and
    /// returns a waiting state with explicit retry evidence.
    public func resume(maxWaitSeconds: Int = 0, reviewedArchiveAttemptID: String? = nil) async throws -> ReleaseMachineState {
        try await journal.withExclusiveResume {
            try await resumeInternal(maxWaitSeconds: maxWaitSeconds, onlyStepID: nil, expectedAttemptID: nil,
                reviewedArchiveAttemptID: reviewedArchiveAttemptID)
        }
    }

    public func resumeRecovery(stepID: String, attemptID: String) async throws -> ReleaseMachineState {
        let loaded = try journal.load(boundTo: plan)
        let state = machineState(loaded)
        guard state.status == .unknown, state.currentStepID == stepID,
            unresolvedAttempt(for: stepID, in: loaded)?.id == attemptID else {
            throw ReleaseJournalError(issues: ["Recovery requires the exact unresolved current attempt"], fault: .conflict)
        }
        return try await journal.withExclusiveResume { try await resumeInternal(maxWaitSeconds: 0, onlyStepID: stepID, expectedAttemptID: attemptID) }
    }

    func machineState(_ journal: ReleaseJournal) -> ReleaseMachineState {
        ReleaseMachineProjection.state(for: plan, journal: journal)
    }
}
