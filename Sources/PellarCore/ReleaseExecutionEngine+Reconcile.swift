import Foundation

/// Observe phase: compares every step's postcondition with remote truth and
/// records what it proves. It never applies.
extension ReleaseExecutionEngine {
    struct ReconcileSnapshot {
        let state: ReleaseMachineState
        /// The journal head the state was projected from.
        let head: String?
    }

    private enum StepReconciliation {
        /// The postcondition holds; reconcile moves on to the next step.
        case sealed(ReleaseJournal)
        /// The postcondition is definitively absent, so the step may be applied.
        case awaitingApply(ReleaseJournal)
        /// Reconcile stops at this step.
        case halted(ReleaseJournal)
    }

    func reconcileSnapshot(onlyStepID: String? = nil, expectedAttemptID: String? = nil,
        reviewedArchiveAttemptID: String? = nil) async throws -> ReconcileSnapshot {
        var loaded = try journal.load(boundTo: plan)
        if let onlyStepID, let expectedAttemptID,
            unresolvedAttempt(for: onlyStepID, in: loaded)?.id != expectedAttemptID {
            throw ReleaseJournalError(issues: ["The exact recovery attempt is no longer unresolved"], fault: .conflict)
        }
        // Taken once: a step sealed during this pass is not "previously" succeeded.
        let succeededAtStart = Set(
            loaded.events.compactMap { $0.kind == .stepSucceeded ? $0.stepID : nil }
        )
        if loaded.events.last?.kind == .preparationCancelled || loaded.events.contains(where: { $0.kind == .stepFailed }) {
            return snapshot(loaded)
        }
        let steps = plan.steps.filter { onlyStepID == nil || $0.id == onlyStepID }
        if let changed = try recordCredentialIdentityChange(in: steps, succeededAtStart: succeededAtStart, journal: loaded) {
            return snapshot(changed)
        }
        for step in steps {
            switch try await reconcile(step, previouslySucceeded: succeededAtStart.contains(step.id), journal: loaded) {
            case .sealed(let updated):
                loaded = updated
            case .awaitingApply(let updated):
                return snapshot(updated, reviewedArchiveAttemptID: reviewedArchiveAttemptID)
            case .halted(let updated):
                return snapshot(updated)
            }
        }
        if onlyStepID == nil {
            loaded = try recordRunCompletedIfNeeded(loaded)
        }
        return snapshot(loaded)
    }

    private func snapshot(_ journal: ReleaseJournal, reviewedArchiveAttemptID: String? = nil) -> ReconcileSnapshot {
        ReconcileSnapshot(
            state: ReleaseMachineProjection.state(
                for: plan, journal: journal, reviewedArchiveAttemptID: reviewedArchiveAttemptID),
            head: journal.events.last?.eventHash
        )
    }

    /// An open attempt may only be observed under the credential identity that started it.
    private func recordCredentialIdentityChange(
        in steps: [ReleasePlan.ReleaseStep], succeededAtStart: Set<String>, journal loaded: ReleaseJournal
    ) throws -> ReleaseJournal? {
        for step in steps where !succeededAtStart.contains(step.id) {
            guard unresolvedAttempt(for: step.id, in: loaded) != nil
                    || deferredAttempt(for: step.id, in: loaded) != nil,
                let started = loaded.events.last(where: { $0.stepID == step.id && $0.kind == .applyStarted }),
                started.evidence[ReleaseEvidenceKey.signingIdentity] != credentialIdentityEvidence(for: step.kind)
            else { continue }
            return try appendUnknown(
                step: step,
                message: "The credential identity differs from the original attempt.",
                recovery: "Restore the original credential identity before observing or recovering this attempt."
            )
        }
        return nil
    }

    private func reconcile(
        _ step: ReleasePlan.ReleaseStep, previouslySucceeded: Bool, journal loaded: ReleaseJournal
    ) async throws -> StepReconciliation {
        let adapter = try adapters.adapter(for: step)
        let boundFingerprint = loaded.artifactFingerprint
        if let boundIndex = plan.artifactFingerprintBoundStepIndex,
            let index = plan.steps.firstIndex(where: { $0.id == step.id }),
            index >= boundIndex, boundFingerprint == nil
        {
            throw ReleaseJournalError(issues: [
                "step \(step.id) requires a journal-bound artifact fingerprint"
            ])
        }
        let observation: ReleaseStepObservation
        do {
            observation = try await adapter.observe(
                plan: plan,
                step: step,
                artifactFingerprint: boundFingerprint,
                context: observationContext(for: step.id, in: loaded)
            )
        } catch is CancellationError {
            return .halted(try journal.append(
                ReleaseJournalAppend(
                    kind: .runCancelled,
                    stepID: step.id,
                    message: "Observation was cancelled.",
                    recoverySuggestion: "Rerun reconcile or resume; no apply occurred."
                ),
                boundTo: plan,
                at: clock.now()
            ))
        } catch {
            return .halted(try appendUnknown(
                step: step,
                evidence: DurableErrorSummary.evidence(for: error),
                message: "Could not prove postcondition: \(DurableErrorSummary.message(for: error))",
                recovery: "Inspect adapter/remote health, then rerun reconcile. Do not apply manually from this state."
            ))
        }
        do {
            try validate(observation: observation, for: step)
        } catch {
            return .halted(try appendUnknown(
                step: step,
                evidence: ["invalid_adapter_evidence": .object(observation.evidence)],
                message: "Adapter evidence did not prove the postcondition: \(DurableErrorSummary.message(for: error))",
                recovery: "Fix the adapter evidence contract, then rerun reconcile. No apply was authorized."
            ))
        }

        switch observation.state {
        case .satisfied:
            return try recordSatisfied(observation, step: step, previouslySucceeded: previouslySucceeded, journal: loaded)
        case .notSatisfied:
            return try recordNotSatisfied(
                observation, step: step, adapter: adapter, previouslySucceeded: previouslySucceeded, journal: loaded)
        case .waiting:
            return .halted(try recordWaiting(observation, step: step, previouslySucceeded: previouslySucceeded))
        case .failed:
            return .halted(try recordFailed(observation, step: step, previouslySucceeded: previouslySucceeded))
        case .unknown:
            return .halted(try appendUnknown(
                step: step,
                evidence: observation.evidence,
                message: observation.message ?? "Adapter could not prove a safe state.",
                recovery: observation.recoverySuggestion
                    ?? "Inspect the recorded evidence and rerun reconcile after the ambiguity is resolved."
            ))
        }
    }

    private func recordSatisfied(
        _ observation: ReleaseStepObservation, step: ReleasePlan.ReleaseStep,
        previouslySucceeded: Bool, journal loaded: ReleaseJournal
    ) throws -> StepReconciliation {
        if step.kind == .validateArtifact {
            let fingerprint = try ReleaseArtifactFingerprint(evidence: observation.evidence)
            try fingerprint.validate(against: plan)
            try artifactVerifier.verifyArtifact(fingerprint, against: plan)
        }
        if previouslySucceeded,
            let prior = loaded.events.last(where: {
                $0.stepID == step.id && $0.kind == .stepSucceeded
            }), prior.evidence != observation.evidence
        {
            return .halted(try appendUnknown(
                step: step,
                evidence: observation.evidence,
                message: "Remote evidence changed after the step was recorded succeeded.",
                recovery: "Compare the prior and current evidence and resolve the remote regression before continuing."
            ))
        }
        let latestForStep = loaded.events.last(where: { $0.stepID == step.id })
        guard !previouslySucceeded || latestForStep?.kind != .stepSucceeded else {
            return .sealed(loaded)
        }
        return .sealed(try journal.append(
            ReleaseJournalAppend(
                kind: .stepSucceeded,
                stepID: step.id,
                evidence: observation.evidence,
                message: observation.message ?? "Postcondition satisfied."
            ),
            boundTo: plan,
            at: clock.now()
        ))
    }

    private func recordNotSatisfied(
        _ observation: ReleaseStepObservation, step: ReleasePlan.ReleaseStep, adapter: any ReleaseExecutionAdapter,
        previouslySucceeded: Bool, journal loaded: ReleaseJournal
    ) throws -> StepReconciliation {
        if previouslySucceeded {
            return .halted(try appendUnknown(
                step: step,
                evidence: observation.evidence,
                message: "A previously satisfied postcondition is now absent.",
                recovery: "Resolve the remote regression; the engine will not recreate it automatically."
            ))
        }
        let ambiguity = unresolvedAttempt(for: step.id, in: loaded)
        if observation.confidence == .unknown {
            return .halted(try appendUnknown(
                step: step,
                evidence: observation.evidence,
                message: observation.message
                    ?? "The adapter cannot prove whether the postcondition is absent.",
                recovery: observation.recoverySuggestion
                    ?? "Inspect the remote state and rerun reconcile; unproven absence cannot authorize apply."
            ))
        }
        if observation.confidence == .eventuallyConsistent {
            return .halted(try appendWaiting(
                step: step,
                observation: observation,
                message: observation.message
                    ?? "Postcondition absence is not yet definitive; waiting for convergence."
            ))
        }
        if let ambiguity,
            let refused = try refuseUnprovenRecovery(of: ambiguity, observation: observation, step: step, adapter: adapter)
        {
            return .halted(refused)
        }
        return .awaitingApply(try appendObservationIfChanged(
            step: step,
            observation: observation,
            journal: loaded
        ))
    }

    /// Definitive absence reopens an unresolved attempt only with positive proof for that exact attempt.
    private func refuseUnprovenRecovery(
        of attempt: UnresolvedAttempt, observation: ReleaseStepObservation,
        step: ReleasePlan.ReleaseStep, adapter: any ReleaseExecutionAdapter
    ) throws -> ReleaseJournal? {
        if attempt.replaySafety != adapter.replaySafety(for: step) {
            return try appendUnknown(
                step: step,
                message: "Adapter replay safety changed after durable apply intent.",
                recovery: "Review attempt \(attempt.id) and the adapter change; the engine will not reinterpret persisted safety automatically."
            )
        }
        if observation.recoveryProof?.attemptID != attempt.id
            || observation.recoveryProof?.evidence.isEmpty != false
        {
            return try appendUnknown(
                step: step,
                message: "The unresolved apply attempt lacks positive proof of safe recovery.",
                recovery: observation.recoverySuggestion
                    ?? "Verify the remote operation using the recorded attempt ID, then append trusted evidence or start an explicitly reviewed recovery."
            )
        }
        return nil
    }

    private func recordWaiting(
        _ observation: ReleaseStepObservation, step: ReleasePlan.ReleaseStep, previouslySucceeded: Bool
    ) throws -> ReleaseJournal {
        if previouslySucceeded {
            return try appendUnknown(
                step: step,
                evidence: observation.evidence,
                message: "A previously satisfied postcondition is no longer definitive.",
                recovery: observation.recoverySuggestion
                    ?? "Wait for remote convergence and reseal only with the original trusted success evidence."
            )
        }
        return try appendWaiting(
            step: step,
            observation: observation,
            message: observation.message ?? "Postcondition is still pending."
        )
    }

    private func recordFailed(
        _ observation: ReleaseStepObservation, step: ReleasePlan.ReleaseStep, previouslySucceeded: Bool
    ) throws -> ReleaseJournal {
        if previouslySucceeded {
            return try appendUnknown(
                step: step,
                evidence: observation.evidence,
                message: "A previously satisfied postcondition now reports terminal failure.",
                recovery: observation.recoverySuggestion
                    ?? "Resolve the remote regression; historical success cannot be rewritten as a new apply opportunity."
            )
        }
        return try journal.append(
            ReleaseJournalAppend(
                kind: .stepFailed,
                stepID: step.id,
                evidence: observation.evidence,
                message: observation.message ?? "Adapter observed a terminal step failure.",
                recoverySuggestion: observation.recoverySuggestion
            ),
            boundTo: plan,
            at: clock.now()
        )
    }

    private func recordRunCompletedIfNeeded(_ loaded: ReleaseJournal) throws -> ReleaseJournal {
        guard loaded.events.last?.kind != .runCompleted else { return loaded }
        return try journal.append(
            ReleaseJournalAppend(
                kind: .runCompleted,
                evidence: ["satisfiedStepCount": .int(plan.steps.count)],
                message: "All planned postconditions are satisfied."
            ),
            boundTo: plan,
            at: clock.now()
        )
    }

    func validate(observation: ReleaseStepObservation, for step: ReleasePlan.ReleaseStep)
        throws
    {
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: observation.evidence))
        var issues: [String] = []
        let reserved = Set(observation.evidence.keys).intersection(
            Self.observationMetadataKeys.union([ReleaseEvidenceKey.initialObservation, ReleaseLocalRetryPolicy.evidenceKey])
        )
        if !reserved.isEmpty {
            issues.append("adapter evidence uses reserved observation keys \(reserved.sorted())")
        }
        if let proof = observation.recoveryProof {
            if observation.state != .notSatisfied || observation.confidence != .definitive
                || proof.attemptID.isEmpty || proof.evidence.isEmpty {
                issues.append("recovery proof requires definitive absence, attempt identity, and non-empty evidence")
            }
            try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: proof.evidence))
        }
        if observation.state == .satisfied {
            let missing = step.requiredEvidence.filter { observation.evidence[$0] == nil }
            if !missing.isEmpty {
                issues.append("satisfied observation is missing required evidence \(missing.sorted())")
            }
            if observation.confidence != .definitive {
                issues.append("satisfied observation must be definitive")
            }
        }
        if observation.state == .waiting,
            observation.retryAfterSeconds.map({ $0 >= 0 }) != true
        {
            issues.append("waiting observation requires non-negative retryAfterSeconds")
        }
        if observation.state == .waiting,
            observation.confidence != .eventuallyConsistent
        {
            issues.append("waiting observation must be eventually_consistent")
        }
        if observation.state == .unknown,
            observation.recoverySuggestion?.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty != false
        {
            issues.append("unknown observation requires recoverySuggestion")
        }
        if observation.state == .unknown, observation.confidence != .unknown {
            issues.append("unknown observation must use unknown confidence")
        }
        guard issues.isEmpty else { throw ReleaseJournalError(issues: issues) }
    }
}
