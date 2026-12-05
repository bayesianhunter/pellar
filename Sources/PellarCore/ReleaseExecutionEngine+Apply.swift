import Foundation

/// Apply phase: the resume loop that reconciles, waits, and dispatches at most
/// one authorized write per pass.
extension ReleaseExecutionEngine {
    /// A write attempt is dispatched at most this many times in one invocation.
    private static let dispatchBudget = 3

    private struct ResumeInvocation {
        let maxWaitSeconds: Int
        let deadline: Date
        let reviewedArchiveAttemptID: String?
        var dispatchedAttemptIDs = Set<String>()
        var dispatchCounts: [String: Int] = [:]
    }

    private enum ResumeProgress {
        case reconcileAgain
        case stop(ReleaseMachineState)
    }

    /// One write attempt after its durable intent was recorded.
    private struct ApplyDispatch {
        let step: ReleasePlan.ReleaseStep
        let adapter: any ReleaseExecutionAdapter
        let attemptID: String
        /// Reuses an unresolved attempt under proven safe recovery.
        let isRecovery: Bool
        let artifactFingerprint: ReleaseArtifactFingerprint?
        let authorization: ReleaseApplyAuthorizationDecision
        /// The journal that ends with the `apply_started` event.
        let intent: ReleaseJournal
    }

    func resumeInternal(maxWaitSeconds: Int, onlyStepID: String?, expectedAttemptID: String?,
        reviewedArchiveAttemptID: String? = nil) async throws -> ReleaseMachineState {
        guard maxWaitSeconds >= 0 else {
            throw ReleaseJournalError(issues: ["maxWaitSeconds must be non-negative"])
        }
        let deadline = clock.now().addingTimeInterval(TimeInterval(maxWaitSeconds))
        let original = try journal.load(boundTo: plan)
        if let reviewedArchiveAttemptID {
            try requireArchiveFailureAwaitingReview(reviewedArchiveAttemptID, in: original)
        }
        if let unverified = try repairPendingLocalOutcome(in: original) {
            return unverified
        }
        var invocation = ResumeInvocation(
            maxWaitSeconds: maxWaitSeconds, deadline: deadline, reviewedArchiveAttemptID: reviewedArchiveAttemptID)

        while true {
            if let onlyStepID {
                let current = try journal.load(boundTo: plan)
                if current.events.contains(where: { $0.stepID == onlyStepID && $0.kind == .stepSucceeded }) {
                    return machineState(current)
                }
            }
            let snapshot = try await reconcileSnapshot(onlyStepID: onlyStepID, expectedAttemptID: expectedAttemptID,
                reviewedArchiveAttemptID: reviewedArchiveAttemptID)
            let state = snapshot.state
            if let onlyStepID, state.currentStepID != onlyStepID { return state }
            let progress: ResumeProgress
            switch state.status {
            case .completed, .failed, .cancelled:
                return state
            case .unknown:
                guard onlyStepID == nil,
                    try closeProvedFailedExport(stepID: state.currentStepID, journalHead: snapshot.head)
                else { return state }
                continue
            case .waiting:
                progress = try await waitForConvergence(of: state, invocation: invocation)
            case .ready:
                progress = try await applyCurrentStep(of: snapshot, invocation: &invocation)
            }
            if case .stop(let final) = progress { return final }
        }
    }

    private func requireArchiveFailureAwaitingReview(_ reviewedAttemptID: String, in original: ReleaseJournal) throws {
        let archive = plan.steps.first { $0.kind == .archive }
        let failure = archive.flatMap { ReleaseLocalRetryPolicy.lastFailure(for: $0.id, in: original.events) }
        guard let failure, let archive,
            !original.events.contains(where: { $0.stepID == archive.id && [.stepSucceeded, .stepFailed].contains($0.kind) })
        else {
            throw OpsError(code: .usageError, message: "This run has no archive failure awaiting review.")
        }
        guard failure.attemptID == reviewedAttemptID else {
            throw OpsError(code: .usageError,
                message: "--reviewed-archive-attempt must name the most recent local archive failure: \(failure.attemptID).")
        }
    }

    /// Lets a local adapter verify the recorded outcome of the current unresolved
    /// attempt before anything is observed. Returns the state when it cannot.
    private func repairPendingLocalOutcome(in original: ReleaseJournal) throws -> ReleaseMachineState? {
        let pending = machineState(original)
        guard pending.status == .unknown, let step = plan.steps.first(where: { $0.id == pending.currentStepID }),
            unresolvedAttempt(for: step.id, in: original) != nil,
            let repair = try adapters.adapter(for: step) as? any ReleaseLocalOutcomeRepairing,
            let intent = original.events.last(where: { $0.stepID == step.id && $0.kind == .applyStarted }),
            intent.evidence[ReleaseEvidenceKey.signingIdentity] == credentialIdentityEvidence(for: step.kind)
        else { return nil }
        do {
            try repair.repairLocalOutcome(plan: plan, step: step, journal: original)
        } catch {
            let updated = try journal.append(.init(kind: .stepUnknown, stepID: step.id,
                evidence: DurableErrorSummary.evidence(for: error),
                message: "Local outcome could not be verified: \(DurableErrorSummary.message(for: error))",
                recoverySuggestion: step.kind == .archive
                    ? "Inspect the original archive and provenance path, then resume this run."
                    : "Inspect the original export command logs, IPA and sealed archive, then resume."),
                boundTo: plan, at: clock.now(), expectedJournalHead: original.events.last?.eventHash)
            return machineState(updated)
        }
        return nil
    }

    private func secondsRemaining(until deadline: Date) -> Int {
        let rawRemaining = max(0, deadline.timeIntervalSince(clock.now()).rounded(.down))
        return rawRemaining >= Double(Int.max) ? Int.max : Int(rawRemaining)
    }

    // MARK: Waiting

    private func waitForConvergence(
        of state: ReleaseMachineState, invocation: ResumeInvocation
    ) async throws -> ResumeProgress {
        let remaining = secondsRemaining(until: invocation.deadline)
        guard invocation.maxWaitSeconds > 0 else { return .stop(state) }
        guard remaining > 0 else {
            guard let stepID = state.currentStepID else { return .stop(state) }
            let loaded = try journal.append(
                ReleaseJournalAppend(
                    kind: .stepWaiting,
                    stepID: stepID,
                    evidence: state.latestEvidence[stepID] ?? [:],
                    message: "Resume wait budget expired before the postcondition became definitive.",
                    retryAfterSeconds: max(1, state.retryAfterSeconds ?? 1),
                    recoverySuggestion: "Rerun resume with a reviewed wait budget; it will reconcile before any apply."
                ),
                boundTo: plan,
                at: clock.now()
            )
            return .stop(machineState(loaded))
        }
        let requested = max(1, state.retryAfterSeconds ?? 1)
        do {
            try await clock.sleep(seconds: min(requested, remaining))
        } catch is CancellationError {
            guard let stepID = state.currentStepID else { return .stop(state) }
            let loaded = try journal.append(
                ReleaseJournalAppend(
                    kind: .runCancelled,
                    stepID: stepID,
                    message: "Waiting was cancelled; no apply occurred.",
                    recoverySuggestion: "Rerun reconcile or resume when ready."
                ),
                boundTo: plan,
                at: clock.now()
            )
            return .stop(machineState(loaded))
        }
        return .reconcileAgain
    }

    private func waitOutDeferral(
        _ delay: Int, step: ReleasePlan.ReleaseStep, journalHead: String?, invocation: ResumeInvocation
    ) async throws -> ResumeProgress {
        let remaining = secondsRemaining(until: invocation.deadline)
        guard invocation.maxWaitSeconds > 0, remaining >= delay else {
            let loaded = try journal.append(
                ReleaseJournalAppend(
                    kind: .stepWaiting, stepID: step.id,
                    message: "The remote endpoint's retry delay has not elapsed.",
                    retryAfterSeconds: delay,
                    recoverySuggestion: "Wait for the recorded delay, then reconcile before resuming."
                ), boundTo: plan, at: clock.now(), expectedJournalHead: journalHead
            )
            return .stop(machineState(loaded))
        }
        do {
            try await clock.sleep(seconds: delay)
        } catch is CancellationError {
            let loaded = try journal.append(
                ReleaseJournalAppend(
                    kind: .runCancelled, stepID: step.id,
                    message: "Waiting for the deferred retry was cancelled.",
                    recoverySuggestion: "Resume after the recorded delay; reconcile before applying."
                ), boundTo: plan, at: clock.now(), expectedJournalHead: journalHead
            )
            return .stop(machineState(loaded))
        }
        return .reconcileAgain
    }

    // MARK: Apply

    private func applyCurrentStep(
        of snapshot: ReconcileSnapshot, invocation: inout ResumeInvocation
    ) async throws -> ResumeProgress {
        let state = snapshot.state
        // A ready projection with no current step seals on the next pass; no adapter is invoked.
        guard state.nextAction == .apply, let stepID = state.currentStepID,
            let step = plan.steps.first(where: { $0.id == stepID })
        else { return .reconcileAgain }
        let adapter = try adapters.adapter(for: step)
        let loaded = try journal.load(boundTo: plan)
        guard loaded.events.last?.eventHash == snapshot.head else { return .reconcileAgain }
        let boundFingerprint = try artifactFingerprintRequired(for: step, in: loaded)
        if let delay = remainingDeferral(for: step.id, in: loaded) {
            return try await waitOutDeferral(delay, step: step, journalHead: snapshot.head, invocation: invocation)
        }
        if invocation.dispatchCounts[step.id, default: 0] >= Self.dispatchBudget {
            let result = try appendUnknown(step: step, message: "The dispatch budget was exhausted before confirmation.",
                recovery: "Resume again to observe the exact outcome before any further write.")
            return .stop(machineState(result))
        }
        let authorization = applyAuthorizer.authorize(
            plan: plan,
            step: step,
            artifactFingerprint: boundFingerprint,
            journalEvents: loaded.events
        )
        guard authorization.allowed else {
            return .stop(state.requiringUserAction(
                at: step.id, journalEventCount: state.journalEventCount,
                recoverySuggestion: authorization.recoverySuggestion))
        }
        if step.irreversible, let boundFingerprint {
            // Re-hash right before durable write intent. The journal binding, never
            // the plan, is the authority for these bytes.
            try artifactVerifier.verifyArtifact(boundFingerprint, against: plan)
        }
        let unresolved = unresolvedAttempt(for: step.id, in: loaded)
        if let refusal = try refuseAttemptReuse(
            step: step, adapter: adapter, unresolved: unresolved,
            authorization: authorization, state: state, journal: loaded
        ) {
            return .stop(refusal)
        }
        let attemptID = unresolved?.id ?? UUID().uuidString.lowercased()
        if invocation.dispatchedAttemptIDs.contains(attemptID) {
            let result = try appendUnknown(
                step: step,
                message: "Apply was accepted but a definitive postcondition is still absent.",
                recovery: "Inspect adapter evidence for attempt \(attemptID); do not loop or create a new attempt automatically."
            )
            return .stop(machineState(result))
        }
        let intent = try recordApplyIntent(
            step: step, adapter: adapter, attemptID: attemptID, unresolved: unresolved,
            authorization: authorization, journal: loaded, reviewedArchiveAttemptID: invocation.reviewedArchiveAttemptID)
        invocation.dispatchedAttemptIDs.insert(attemptID)
        invocation.dispatchCounts[step.id, default: 0] += 1
        let dispatch = ApplyDispatch(
            step: step, adapter: adapter, attemptID: attemptID, isRecovery: unresolved != nil,
            artifactFingerprint: boundFingerprint, authorization: authorization, intent: intent)
        return try await apply(dispatch, invocation: &invocation)
    }

    /// An existing attempt is reused only with current recovery proof, the same
    /// replay safety, and the same authorization binding.
    private func refuseAttemptReuse(
        step: ReleasePlan.ReleaseStep, adapter: any ReleaseExecutionAdapter, unresolved: UnresolvedAttempt?,
        authorization: ReleaseApplyAuthorizationDecision, state: ReleaseMachineState, journal loaded: ReleaseJournal
    ) throws -> ReleaseMachineState? {
        let existingAttempt = unresolved ?? deferredAttempt(for: step.id, in: loaded)
        if let unresolved {
            guard let observed = loaded.events.last(where: { $0.stepID == step.id }),
                observed.kind == .stepObserved,
                observed.evidence[ReleaseEvidenceKey.recoveryAttemptID] == .string(unresolved.id),
                case .object(let proof)? = observed.evidence[ReleaseEvidenceKey.recoveryEvidence],
                !proof.isEmpty
            else {
                let result = try appendUnknown(
                    step: step,
                    message: "The unresolved attempt lacks current safe-recovery proof.",
                    recovery: "Reconcile the original attempt before any further action."
                )
                return machineState(result)
            }
        }
        if let existingAttempt, existingAttempt.replaySafety != adapter.replaySafety(for: step) {
            let result = try appendUnknown(
                step: step,
                message: "Adapter replay safety changed after durable apply intent.",
                recovery: "Review the original attempt before continuing."
            )
            return machineState(result)
        }
        if let existingAttempt,
            existingAttempt.authorizationID != authorization.authorizationID
                || existingAttempt.authorizationEvidence
                    != authorization.authorizationEvidence
        {
            return state.requiringUserAction(
                at: step.id, journalEventCount: loaded.events.count,
                recoverySuggestion: "The current authorization identity or binding differs from the unresolved durable apply attempt. Reconcile and resolve that exact attempt; it cannot be reinterpreted with changed or missing authorization."
            )
        }
        return nil
    }

    private func recordApplyIntent(
        step: ReleasePlan.ReleaseStep, adapter: any ReleaseExecutionAdapter, attemptID: String,
        unresolved: UnresolvedAttempt?, authorization: ReleaseApplyAuthorizationDecision,
        journal loaded: ReleaseJournal, reviewedArchiveAttemptID: String?
    ) throws -> ReleaseJournal {
        var applyEvidence = authorization.authorizationEvidence
        applyEvidence[ReleaseEvidenceKey.signingIdentity] = credentialIdentityEvidence(for: step.kind)
        applyEvidence[ReleaseEvidenceKey.replaySafety] = .string(
            adapter.replaySafety(for: step).rawValue
        )
        if let authorizationID = authorization.authorizationID {
            applyEvidence[ReleaseEvidenceKey.authorizationID] = .string(authorizationID)
        }
        if let unresolved,
            let prior = loaded.events.first(where: {
                $0.stepID == step.id && $0.kind == .applyStarted
                    && $0.attemptID == unresolved.id
            }), let baseline = prior.evidence[ReleaseEvidenceKey.initialObservation] {
            applyEvidence[ReleaseEvidenceKey.initialObservation] = baseline
        } else if unresolved == nil,
            let observed = loaded.events.last(where: {
                $0.stepID == step.id && $0.kind == .stepObserved
            }) {
            var baseline = observed.evidence
            for key in Self.observationMetadataKeys { baseline.removeValue(forKey: key) }
            applyEvidence[ReleaseEvidenceKey.initialObservation] = .object(baseline)
        }
        var intentMessage = "Durable apply intent recorded before adapter call. \(authorization.message)"
        if step.kind == .archive, unresolved == nil, let reviewedArchiveAttemptID,
            ReleaseLocalRetryPolicy.lastFailure(for: step.id, in: loaded.events)?.attemptID == reviewedArchiveAttemptID
        {
            intentMessage += " Archive retry reviewed for attempt \(reviewedArchiveAttemptID)."
        }
        return try journal.append(
            ReleaseJournalAppend(
                kind: .applyStarted,
                stepID: step.id,
                attemptID: attemptID,
                evidence: applyEvidence,
                message: intentMessage
            ),
            boundTo: plan,
            at: clock.now(),
            expectedJournalHead: loaded.events.last?.eventHash
        )
    }

    /// A recovery write re-checks, right before it leaves, that the journal and the
    /// authorization are still exactly those the intent was recorded under.
    private func dispatchContext(for dispatch: ApplyDispatch) -> ReleaseObservationContext {
        let context = observationContext(for: dispatch.step.id, in: dispatch.intent)
        guard dispatch.isRecovery else { return context }
        let claimedHead = dispatch.intent.events.last?.eventHash
        return context.guardingRecoveryWrites {
            let current = try self.journal.load(boundTo: self.plan)
            guard current.events.last?.eventHash == claimedHead else {
                throw ReleaseJournalError(issues: ["Journal changed after the recovery claim"], fault: .conflict)
            }
            let decision = self.applyAuthorizer.authorize(
                plan: self.plan, step: dispatch.step, artifactFingerprint: dispatch.artifactFingerprint,
                journalEvents: current.events
            )
            guard decision.allowed, decision.authorizationID == dispatch.authorization.authorizationID,
                decision.authorizationEvidence == dispatch.authorization.authorizationEvidence,
                try self.journal.load(boundTo: self.plan).events.last?.eventHash == claimedHead else {
                throw ReleaseJournalError(issues: ["Recovery authorization or journal changed before write"], fault: .conflict)
            }
        }
    }

    private func apply(_ dispatch: ApplyDispatch, invocation: inout ResumeInvocation) async throws -> ResumeProgress {
        let context = dispatchContext(for: dispatch)
        do {
            let result = try await dispatch.adapter.apply(
                plan: plan,
                step: dispatch.step,
                attemptID: dispatch.attemptID,
                artifactFingerprint: dispatch.artifactFingerprint,
                context: context
            )
            if dispatch.isRecovery,
                try journal.load(boundTo: plan).events.last?.eventHash != dispatch.intent.events.last?.eventHash {
                throw ReleaseJournalError(issues: ["Journal changed during recovery dispatch"], fault: .conflict)
            }
            try validate(application: result)
            return try await record(result, of: dispatch, invocation: &invocation)
        } catch let error as ReleaseJournalError where error.fault == .conflict {
            throw error
        } catch is CancellationError {
            return .stop(machineState(try recordCancelledApply(dispatch)))
        } catch {
            let result = try appendUnknown(
                step: dispatch.step,
                evidence: DurableErrorSummary.evidence(for: error),
                message: "Apply returned no trustworthy result: \(DurableErrorSummary.message(for: error))",
                recovery: "Treat attempt \(dispatch.attemptID) as potentially executed; reconcile before any retry."
            )
            return .stop(machineState(result))
        }
    }

    // MARK: Apply results

    private func record(
        _ result: ReleaseStepApplication, of dispatch: ApplyDispatch, invocation: inout ResumeInvocation
    ) async throws -> ResumeProgress {
        let step = dispatch.step
        switch result.state {
        case .accepted:
            _ = try journal.append(
                ReleaseJournalAppend(
                    kind: .applyAccepted,
                    stepID: step.id,
                    attemptID: dispatch.attemptID,
                    evidence: result.evidence,
                    message: result.message ?? "Adapter accepted apply attempt."
                ),
                boundTo: plan,
                at: clock.now()
            )
            return .reconcileAgain
        case .deferred:
            return try await recordDeferral(result, of: dispatch, invocation: &invocation)
        case .failed:
            let loaded = try journal.append(
                ReleaseJournalAppend(
                    kind: .stepFailed,
                    stepID: step.id,
                    evidence: result.evidence,
                    message: result.message ?? "Adapter reported apply failure.",
                    recoverySuggestion: result.recoverySuggestion
                ),
                boundTo: plan,
                at: clock.now()
            )
            return .stop(machineState(loaded))
        case .unknown:
            let loaded = try appendUnknown(
                step: step,
                evidence: result.evidence,
                message: result.message ?? "Apply result is ambiguous.",
                recovery: result.recoverySuggestion
                    ?? "Reconcile remote truth using the recorded attempt ID before any retry."
            )
            return .stop(machineState(loaded))
        case .failedLocally:
            return .stop(machineState(try recordLocalFailure(result, of: dispatch)))
        case .abortedBeforeWrite:
            return .stop(machineState(try recordAbortedBeforeWrite(result, of: dispatch)))
        }
    }

    private func recordDeferral(
        _ result: ReleaseStepApplication, of dispatch: ApplyDispatch, invocation: inout ResumeInvocation
    ) async throws -> ResumeProgress {
        let step = dispatch.step
        let retryAfterSeconds = max(1, result.retryAfterSeconds ?? 30)
        var deferralEvidence = result.evidence
        if dispatch.isRecovery {
            deferralEvidence[ReleaseEvidenceKey.deferredAttemptID] = .string(dispatch.attemptID)
        }
        let deferred = try journal.append(
            ReleaseJournalAppend(
                kind: .stepWaiting,
                stepID: step.id,
                attemptID: dispatch.isRecovery ? nil : dispatch.attemptID,
                evidence: deferralEvidence,
                message: result.message
                    ?? "The remote endpoint deferred this write attempt.",
                retryAfterSeconds: retryAfterSeconds,
                recoverySuggestion: result.recoverySuggestion
                    ?? "Wait for the recorded delay, reconcile exact remote truth, then retry only while the same authorization remains valid."
            ),
            boundTo: plan,
            at: clock.now()
        )
        invocation.dispatchedAttemptIDs.remove(dispatch.attemptID)
        if invocation.dispatchCounts[step.id, default: 0] >= Self.dispatchBudget || invocation.maxWaitSeconds == 0 {
            return .stop(machineState(deferred))
        }
        guard secondsRemaining(until: invocation.deadline) >= retryAfterSeconds else {
            return .stop(machineState(deferred))
        }
        do {
            try await clock.sleep(seconds: retryAfterSeconds)
        } catch is CancellationError {
            let cancelled = try journal.append(
                ReleaseJournalAppend(
                    kind: .runCancelled,
                    stepID: step.id,
                    message: "Waiting after a definitively deferred write was cancelled; no side effect was accepted.",
                    recoverySuggestion: "Rerun reconcile or resume after the recorded retry delay."
                ),
                boundTo: plan,
                at: clock.now()
            )
            return .stop(machineState(cancelled))
        }
        return .reconcileAgain
    }

    /// Only a fresh attempt of a reversible eligible step with explicit
    /// no-partial-artifact evidence closes; anything else stays unresolved.
    private func recordLocalFailure(_ result: ReleaseStepApplication, of dispatch: ApplyDispatch) throws -> ReleaseJournal {
        let step = dispatch.step
        let attemptID = dispatch.attemptID
        guard !dispatch.isRecovery, !step.irreversible,
            ReleaseLocalRetryPolicy.eligibleKinds.contains(step.kind),
            result.evidence["partial_artifact"] == .bool(false)
        else {
            return try appendUnknown(
                step: step,
                evidence: result.evidence,
                message: result.message
                    ?? "A local failure could not be proven free of partial or remote effects.",
                recovery: "Inspect attempt \(attemptID) and its artifacts before any retry."
            )
        }
        let failureNumber = ReleaseLocalRetryPolicy.recordedFailures(
            for: step.id, in: dispatch.intent.events
        ) + 1
        var failureEvidence = result.evidence
        failureEvidence[ReleaseLocalRetryPolicy.evidenceKey] =
            ReleaseLocalRetryPolicy.evidence(attemptID: attemptID, failureNumber: failureNumber)
        let detail = result.message ?? "The local command failed."
        let repair = result.recoverySuggestion
        guard failureNumber < ReleaseLocalRetryPolicy.maximumAttempts else {
            return try journal.append(
                ReleaseJournalAppend(
                    kind: .stepFailed,
                    stepID: step.id,
                    evidence: failureEvidence,
                    message: "\(detail) This was attempt \(failureNumber) of \(ReleaseLocalRetryPolicy.maximumAttempts); the run allows no further attempt.",
                    recoverySuggestion: "\(repair ?? "Fix the cause using the command logs.") A further dispatch needs a new run and its own exact grant. Reuse the sealed plan if its inputs still match."
                ),
                boundTo: plan,
                at: clock.now()
            )
        }
        return try closeAttemptForUserAction(
            step: step,
            attemptID: attemptID,
            evidence: failureEvidence,
            closureMessage: "Local archive command exited without a planned archive.",
            message: "\(detail) Attempt \(failureNumber) of \(ReleaseLocalRetryPolicy.maximumAttempts) failed without a partial archive.",
            recovery: ReleaseLocalRetryPolicy.reviewSuggestion(for: attemptID, repair: repair)
        )
    }

    /// The adapter speaks for this invocation only. A reused attempt had an earlier
    /// invocation that may have written, so it stays unresolved like `.unknown`.
    private func recordAbortedBeforeWrite(_ result: ReleaseStepApplication, of dispatch: ApplyDispatch) throws -> ReleaseJournal {
        if dispatch.isRecovery {
            return try appendUnknown(
                step: dispatch.step,
                evidence: result.evidence,
                message: result.message
                    ?? "A local prerequisite failed before this invocation wrote.",
                recovery: result.recoverySuggestion
                    ?? "Reconcile attempt \(dispatch.attemptID) before any retry; an earlier invocation may have written."
            )
        }
        return try closeAttemptForUserAction(
            step: dispatch.step,
            attemptID: dispatch.attemptID,
            evidence: result.evidence,
            closureMessage: "Apply attempt closed without a remote write taking effect.",
            message: result.message
                ?? "A local prerequisite failed before any remote write was sent.",
            recovery: result.recoverySuggestion
                ?? "Repair the local prerequisite, then resume with a current exact authorization."
        )
    }

    private func recordCancelledApply(_ dispatch: ApplyDispatch) throws -> ReleaseJournal {
        let context = observationContext(for: dispatch.step.id, in: dispatch.intent)
        var evidence = context.attemptEvidence
        evidence[ReleaseEvidenceKey.attemptID] = .string(dispatch.attemptID)
        if let startedAt = context.attemptStartedAt {
            evidence[ReleaseEvidenceKey.attemptStartedAt] = .string(startedAt)
        }
        return try journal.append(
            ReleaseJournalAppend(
                kind: .runCancelled,
                stepID: dispatch.step.id,
                attemptID: dispatch.attemptID,
                evidence: evidence,
                message: "Apply was cancelled after durable intent; side-effect status is unknown.",
                recoverySuggestion: "Rerun reconcile; it must observe before reusing attempt \(dispatch.attemptID)."
            ),
            boundTo: plan,
            at: clock.now()
        )
    }

    private func closeProvedFailedExport(stepID: String?, journalHead: String?) throws -> Bool {
        guard let step = plan.steps.first(where: { $0.kind == .export && $0.id == stepID }),
              let repair = try adapters.adapter(for: step) as? any ReleaseLocalOutcomeRepairing else { return false }
        let loaded = try journal.load(boundTo: plan)
        guard loaded.events.last?.eventHash == journalHead,
              let unresolved = unresolvedAttempt(for: step.id, in: loaded),
              let intent = loaded.events.last(where: { $0.stepID == step.id && $0.kind == .applyStarted }),
              intent.evidence[ReleaseEvidenceKey.signingIdentity] == credentialIdentityEvidence(for: step.kind),
              let proof = try? repair.proveFailedExportHadNoReservation(plan: plan, journal: loaded),
              proof.attemptID == unresolved.id, !proof.evidence.isEmpty else { return false }
        _ = try closeAttemptForUserAction(step: step, attemptID: unresolved.id, evidence: proof.evidence,
            closureMessage: "Xcode rejected the export inputs before it could create a Build Upload.",
            message: "The failed export attempt is closed. The sealed archive can be reused.",
            recovery: "Restore access to the sealed export inputs and resume with a current export grant.",
            expectedJournalHead: journalHead)
        return true
    }

    private func validate(application: ReleaseStepApplication) throws {
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: application.evidence))
        guard application.evidence[ReleaseLocalRetryPolicy.evidenceKey] == nil else {
            throw ReleaseJournalError(issues: ["Adapter application uses reserved local failure evidence"])
        }
        if [.unknown, .abortedBeforeWrite, .failedLocally].contains(application.state),
            application.recoverySuggestion?.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty != false
        {
            throw ReleaseJournalError(issues: [
                "\(application.state.rawValue) apply result requires recoverySuggestion"
            ])
        }
        if application.state == .deferred,
            application.retryAfterSeconds.map({ $0 >= 0 }) != true
        {
            throw ReleaseJournalError(issues: [
                "deferred apply result requires non-negative retryAfterSeconds"
            ])
        }
    }
}

private extension ReleaseMachineState {
    func requiringUserAction(at stepID: String, journalEventCount: Int, recoverySuggestion: String) -> ReleaseMachineState {
        ReleaseMachineState(
            runID: runID,
            planHash: planHash,
            status: .ready,
            currentStepID: stepID,
            nextAction: .requireUserAction,
            journalEventCount: journalEventCount,
            evidence: evidence,
            latestEvidence: latestEvidence,
            recoverySuggestion: recoverySuggestion
        )
    }
}
