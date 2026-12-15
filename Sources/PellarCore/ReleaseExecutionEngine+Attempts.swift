import Foundation

/// How the engine reads apply attempts back out of the journal and records
/// what it learns about them.
extension ReleaseExecutionEngine {
    /// Keys the engine adds to observation and waiting events. Adapters may not
    /// supply them, and they never flow back to an adapter as attempt evidence.
    static let observationMetadataKeys: Set<String> = [
        ReleaseEvidenceKey.observationState, ReleaseEvidenceKey.observationConfidence,
        ReleaseEvidenceKey.recoveryAttemptID, ReleaseEvidenceKey.recoveryEvidence, ReleaseEvidenceKey.deferredAttemptID,
    ]

    struct UnresolvedAttempt {
        let id: String
        let replaySafety: ReleaseReplaySafety
        let authorizationID: String?
        let authorizationEvidence: [String: JSONValue]
    }

    func artifactFingerprintRequired(
        for step: ReleasePlan.ReleaseStep,
        in journal: ReleaseJournal
    ) throws -> ReleaseArtifactFingerprint? {
        guard let index = plan.steps.firstIndex(where: { $0.id == step.id }) else {
            throw ReleaseJournalError(issues: ["plan does not contain step \(step.id)"])
        }
        guard let boundIndex = plan.artifactFingerprintBoundStepIndex, index >= boundIndex else {
            return journal.artifactFingerprint
        }
        guard let fingerprint = journal.artifactFingerprint else {
            throw ReleaseJournalError(issues: [
                "step \(step.id) requires a journal-bound artifact fingerprint"
            ])
        }
        try fingerprint.validate(against: plan)
        return fingerprint
    }

    /// The latest attempt of the step that nothing has closed yet.
    func unresolvedAttempt(for stepID: String, in journal: ReleaseJournal) -> UnresolvedAttempt? {
        let events = journal.events.filter { $0.stepID == stepID }
        guard let started = events.last(where: { $0.kind == .applyStarted }),
            !events.contains(where: {
                $0.sequence > started.sequence
                    && ([.stepSucceeded, .stepFailed].contains($0.kind)
                        || ($0.kind == .stepWaiting && $0.attemptID == started.attemptID))
            })
        else { return nil }
        return attempt(startedBy: started)
    }

    /// The latest attempt of the step that the remote deferred with a retry delay.
    func deferredAttempt(for stepID: String, in journal: ReleaseJournal) -> UnresolvedAttempt? {
        let events = journal.events.filter { $0.stepID == stepID }
        guard let started = events.last(where: { $0.kind == .applyStarted }),
            let waiting = events.first(where: {
                $0.sequence > started.sequence && $0.kind == .stepWaiting
                    && $0.attemptID == started.attemptID
            }), (waiting.retryAfterSeconds ?? 0) > 0
        else { return nil }
        return attempt(startedBy: started)
    }

    private func attempt(startedBy started: ReleaseJournalEvent) -> UnresolvedAttempt? {
        guard let attemptID = started.attemptID,
            case .string(let rawSafety)? = started.evidence[ReleaseEvidenceKey.replaySafety],
            let replaySafety = ReleaseReplaySafety(rawValue: rawSafety)
        else { return nil }
        var authorizationEvidence = started.evidence
        let authorizationID: String?
        if case .string(let value)? = authorizationEvidence.removeValue(forKey: ReleaseEvidenceKey.authorizationID) {
            authorizationID = value
        } else {
            authorizationID = nil
        }
        authorizationEvidence.removeValue(forKey: ReleaseEvidenceKey.replaySafety)
        authorizationEvidence.removeValue(forKey: ReleaseEvidenceKey.initialObservation)
        authorizationEvidence.removeValue(forKey: ReleaseEvidenceKey.signingIdentity)
        return UnresolvedAttempt(
            id: attemptID,
            replaySafety: replaySafety,
            authorizationID: authorizationID,
            authorizationEvidence: authorizationEvidence
        )
    }

    func credentialIdentityEvidence(for kind: ReleasePlan.StepKind) -> JSONValue {
        if let stepSigningEvidence { return stepSigningEvidence(kind) }
        guard let credentialIdentity else { return .null }
        return .object(["default": credentialIdentity.json, "operations": .object([:])])
    }

    func observationContext(
        for stepID: String,
        in journal: ReleaseJournal
    ) -> ReleaseObservationContext {
        let events = journal.events.filter { $0.stepID == stepID }
        let sealed = SealedEvidence(
            own: events.last(where: { $0.kind == .stepSucceeded })?.evidence ?? [:],
            predecessors: sealedPredecessors(of: stepID, in: journal)
        )
        if plan.steps.first(where: { $0.id == stepID })?.kind == .monitorAppStoreReview {
            var context = ReleaseObservationContext(sealed: sealed)
            if let pending = events.last(where: {
                $0.kind == .stepWaiting && $0.evidence["review_resubmission_origin"] == "outside_pellar"
            }), case .string(let date) = pending.evidence["submitted_date"] {
                context.latestPendingReviewDate = date
            }
            return context
        }
        guard let started = events.last(where: { $0.kind == .applyStarted }),
            let attemptID = started.attemptID,
            !events.contains(where: {
                $0.sequence > started.sequence
                    && ([.stepSucceeded, .stepFailed].contains($0.kind)
                        || ($0.kind == .stepWaiting && $0.attemptID == started.attemptID))
            })
        else {
            return ReleaseObservationContext(sealed: sealed)
        }

        let firstStarted = events.first(where: { $0.kind == .applyStarted && $0.attemptID == attemptID }) ?? started
        var evidence = firstStarted.evidence
        for event in events where event.sequence > firstStarted.sequence {
            evidence.merge(event.evidence) { _, newer in newer }
        }
        // An adapter that echoed these back would have its next observation
        // rejected, turning a healthy poll into `unknown`.
        for key in Self.observationMetadataKeys { evidence.removeValue(forKey: key) }
        evidence.removeValue(forKey: ReleaseEvidenceKey.replaySafety)
        if plan.steps.first(where: { $0.id == stepID })?.kind == .syncAppStoreScreenshots {
            evidence[ReleaseEvidenceKey.dispatchID] = .string(started.eventHash)
        }
        if let baseline = firstStarted.evidence[ReleaseEvidenceKey.initialObservation] {
            evidence[ReleaseEvidenceKey.initialObservation] = baseline
        }
        return ReleaseObservationContext(
            attemptID: attemptID,
            attemptStartedAt: started.occurredAt,
            attemptEvidence: evidence,
            sealed: sealed,
            lastApplicationAccepted: events.contains {
                $0.sequence > started.sequence && $0.kind == .applyAccepted && $0.attemptID == attemptID
            }
        )
    }

    /// Strictly earlier steps in plan order, nearest last. The step's own seal is
    /// kept apart as `SealedEvidence.own`.
    private func sealedPredecessors(
        of stepID: String, in journal: ReleaseJournal
    ) -> [(stepID: String, evidence: [String: JSONValue])] {
        guard let index = plan.steps.firstIndex(where: { $0.id == stepID }) else { return [] }
        return plan.steps.prefix(upTo: index).compactMap { step in
            journal.events.last(where: {
                $0.kind == .stepSucceeded && $0.stepID == step.id
            }).map { (stepID: step.id, evidence: $0.evidence) }
        }
    }

    func appendObservationIfChanged(
        step: ReleasePlan.ReleaseStep,
        observation: ReleaseStepObservation,
        journal loaded: ReleaseJournal
    ) throws -> ReleaseJournal {
        var evidence = observation.evidence
        evidence[ReleaseEvidenceKey.observationState] = .string(observation.state.rawValue)
        evidence[ReleaseEvidenceKey.observationConfidence] = .string(observation.confidence.rawValue)
        if let proof = observation.recoveryProof {
            evidence[ReleaseEvidenceKey.recoveryAttemptID] = .string(proof.attemptID)
            evidence[ReleaseEvidenceKey.recoveryEvidence] = .object(proof.evidence)
        }
        if let latest = loaded.events.last, latest.kind == .stepObserved,
            latest.stepID == step.id, latest.evidence == evidence,
            latest.message == observation.message
        {
            return loaded
        }
        return try journal.append(
            ReleaseJournalAppend(
                kind: .stepObserved,
                stepID: step.id,
                evidence: evidence,
                message: observation.message ?? "Postcondition is definitively not satisfied."
            ),
            boundTo: plan,
            at: clock.now(),
            expectedJournalHead: loaded.events.last?.eventHash
        )
    }

    func appendWaiting(
        step: ReleasePlan.ReleaseStep,
        observation: ReleaseStepObservation,
        message: String
    ) throws -> ReleaseJournal {
        var evidence = observation.evidence
        evidence[ReleaseEvidenceKey.observationState] = .string(observation.state.rawValue)
        evidence[ReleaseEvidenceKey.observationConfidence] = .string(observation.confidence.rawValue)
        return try journal.append(
            ReleaseJournalAppend(
                kind: .stepWaiting,
                stepID: step.id,
                evidence: evidence,
                message: message,
                retryAfterSeconds: max(0, observation.retryAfterSeconds ?? 1),
                recoverySuggestion: observation.recoverySuggestion
            ),
            boundTo: plan,
            at: clock.now()
        )
    }

    /// Seconds left before a deferred write of the step may be retried, if any.
    func remainingDeferral(for stepID: String, in journal: ReleaseJournal) -> Int? {
        guard let started = journal.events.last(where: { $0.stepID == stepID && $0.kind == .applyStarted }),
            let waiting = journal.events.first(where: {
                $0.sequence > started.sequence && $0.stepID == stepID
                    && $0.kind == .stepWaiting
                    && ($0.attemptID == started.attemptID
                        || $0.evidence[ReleaseEvidenceKey.deferredAttemptID] == .string(started.attemptID ?? ""))
            }), let seconds = waiting.retryAfterSeconds, seconds > 0
        else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let occurred = formatter.date(from: waiting.occurredAt) else { return nil }
        let remaining = occurred.addingTimeInterval(TimeInterval(seconds)).timeIntervalSince(clock.now())
        guard remaining > 0 else { return nil }
        let rounded = remaining.rounded(.up)
        return rounded >= Double(Int.max) ? Int.max : Int(rounded)
    }

    func closeAttemptForUserAction(step: ReleasePlan.ReleaseStep, attemptID: String,
        evidence: [String: JSONValue], closureMessage: String, message: String, recovery: String,
        expectedJournalHead: String? = nil
    ) throws -> ReleaseJournal {
        var closureEvidence = evidence
        closureEvidence.removeValue(forKey: ReleaseLocalRetryPolicy.evidenceKey)
        // Closure and diagnostic publish together so a retry cannot lose its budget charge.
        return try journal.append([
            .init(kind: .stepWaiting, stepID: step.id, attemptID: attemptID, evidence: closureEvidence,
                message: closureMessage, retryAfterSeconds: 0, recoverySuggestion: recovery),
            .init(kind: .stepUnknown, stepID: step.id, evidence: evidence,
                message: message, recoverySuggestion: recovery),
        ], boundTo: plan, at: clock.now(), expectedJournalHead: expectedJournalHead)
    }

    /// Records `step_unknown`, binding it to the open attempt's evidence when there is one.
    func appendUnknown(
        step: ReleasePlan.ReleaseStep,
        evidence: [String: JSONValue] = [:],
        message: String,
        recovery: String
    ) throws -> ReleaseJournal {
        let loaded = try journal.load(boundTo: plan)
        var recorded = evidence
        if let attempt = unresolvedAttempt(for: step.id, in: loaded),
            let started = loaded.events.last(where: {
                $0.stepID == step.id && $0.kind == .applyStarted && $0.attemptID == attempt.id
            })
        {
            var binding = observationContext(for: step.id, in: loaded).attemptEvidence
            binding.merge(recorded) { _, newer in newer }
            for (key, value) in started.evidence where key != ReleaseEvidenceKey.replaySafety {
                binding[key] = value
            }
            binding[ReleaseEvidenceKey.attemptID] = .string(attempt.id)
            binding[ReleaseEvidenceKey.attemptStartedAt] = .string(started.occurredAt)
            recorded = binding
        }
        return try journal.append(
            ReleaseJournalAppend(
                kind: .stepUnknown,
                stepID: step.id,
                evidence: recorded,
                message: message,
                recoverySuggestion: recovery
            ),
            boundTo: plan,
            at: clock.now()
        )
    }
}
