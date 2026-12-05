import Foundation
public enum ReleaseMachineProjection {
    public static func state(for plan: ReleasePlan, journal: ReleaseJournal) -> ReleaseMachineState {
        state(for: plan, journal: journal, reviewedArchiveAttemptID: nil)
    }

    static func state(for plan: ReleasePlan, journal: ReleaseJournal, reviewedArchiveAttemptID: String?) -> ReleaseMachineState {
        var succeeded = Set<String>()
        var succeededEvidence: [String: [String: JSONValue]] = [:]
        var latestEvidence: [String: [String: JSONValue]] = [:]
        var latestByStep: [String: ReleaseJournalEvent] = [:]
        for event in journal.events {
            if let stepID = event.stepID {
                latestByStep[stepID] = event
            }
            if event.kind == .stepSucceeded, let stepID = event.stepID {
                succeeded.insert(stepID)
                succeededEvidence[stepID] = event.evidence
                latestEvidence[stepID] = nil
            } else if let stepID = event.stepID, !event.evidence.isEmpty {
                latestEvidence[stepID] = event.evidence
            }
        }
        if journal.events.last?.kind == .runCompleted || journal.events.last?.kind == .preparationCancelled {
            return ReleaseMachineState(
                runID: journal.runID,
                planHash: journal.planHash,
                status: journal.events.last?.kind == .runCompleted ? .completed : .cancelled,
                currentStepID: nil,
                nextAction: .none,
                journalEventCount: journal.events.count,
                evidence: succeededEvidence,
                latestEvidence: latestEvidence
            )
        }
        if let terminal = journal.events.first(where: { $0.kind == .stepFailed }) ?? latestByStep.values
            .filter({
                [.stepFailed, .stepUnknown, .runCancelled].contains($0.kind)
                    || ($0.stepID.map(succeeded.contains) == true
                        && [.stepObserved, .stepWaiting].contains($0.kind))
            })
            .max(by: { $0.sequence < $1.sequence })
        {
            let status: ReleaseMachineState.Status
            let next: ReleaseMachineState.NextAction
            let fallback: String
            switch terminal.kind {
            case .stepFailed:
                status = .failed
                next = .requireUserAction
                fallback = "Resolve the recorded step failure before starting a new run."
            case .runCancelled:
                status = .cancelled
                next = .reconcile
                fallback = "Rerun reconcile or resume; it will observe before applying."
            case .stepWaiting:
                status = .waiting
                next = .wait
                fallback = "Wait for remote convergence; trusted success evidence remains unchanged."
            case .stepObserved:
                status = .unknown
                next = .requireUserAction
                fallback = "A later observation conflicts with trusted success evidence."
            default:
                status = .unknown
                next = .requireUserAction
                fallback = "Inspect the recorded evidence and recovery guidance before continuing."
            }
            return ReleaseMachineState(
                runID: journal.runID,
                planHash: journal.planHash,
                status: status,
                currentStepID: terminal.stepID,
                nextAction: next,
                journalEventCount: journal.events.count,
                evidence: succeededEvidence,
                latestEvidence: latestEvidence,
                retryAfterSeconds: terminal.kind == .stepWaiting
                    ? terminal.retryAfterSeconds : nil,
                recoverySuggestion: terminal.recoverySuggestion ?? fallback
            )
        }
        guard let current = plan.steps.first(where: { !succeeded.contains($0.id) }) else {
            return ReleaseMachineState(
                runID: journal.runID,
                planHash: journal.planHash,
                status: .ready,
                currentStepID: nil,
                nextAction: .reconcile,
                journalEventCount: journal.events.count,
                evidence: succeededEvidence,
                latestEvidence: latestEvidence,
                recoverySuggestion: "All step evidence is satisfied; reconcile once to seal run_completed."
            )
        }
        let latest = journal.events.last { $0.stepID == current.id }
        let status: ReleaseMachineState.Status
        let next: ReleaseMachineState.NextAction
        var retry: Int?
        var recovery = latest?.recoverySuggestion
        switch latest?.kind {
        case .stepWaiting:
            status = .waiting
            next = .wait
            retry = latest?.retryAfterSeconds
        case .applyStarted, .applyAccepted:
            status = .unknown
            next = .reconcile
            recovery = recovery
                ?? "An apply attempt lacks proven postcondition evidence; reconcile remote truth before retrying."
        case .stepObserved:
            if current.kind == .archive, latest?.evidence[ReleaseEvidenceKey.recoveryAttemptID] == nil,
                let failure = ReleaseLocalRetryPolicy.lastFailure(for: current.id, in: journal.events),
                reviewedArchiveAttemptID != failure.attemptID
            {
                status = .unknown
                next = .requireUserAction
                latestEvidence[current.id] = failure.event.evidence
                recovery = failure.event.recoverySuggestion
                    ?? ReleaseLocalRetryPolicy.reviewSuggestion(for: failure.attemptID)
            } else {
                status = .ready
                next = .apply
            }
        default:
            status = .ready
            next = .reconcile
        }
        return ReleaseMachineState(
            runID: journal.runID,
            planHash: journal.planHash,
            status: status,
            currentStepID: current.id,
            nextAction: next,
            journalEventCount: journal.events.count,
            evidence: succeededEvidence,
            latestEvidence: latestEvidence,
            retryAfterSeconds: retry,
            recoverySuggestion: recovery
        )
    }
}
