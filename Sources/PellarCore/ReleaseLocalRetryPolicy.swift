import Foundation

/// A local step that definitively failed with no partial artifact and no App Store
/// Connect write may run again in the same run, under a current exact grant, up to
/// `maximumAttempts` in total.
public enum ReleaseLocalRetryPolicy {
    /// Export has a separate proof requirement because Xcode can create a
    /// Build Upload reservation even when export fails.
    public static let eligibleKinds: Set<ReleasePlan.StepKind> = [.archive]
    public static let maximumAttempts = 3
    /// Engine-written evidence on the `step_unknown` or `step_failed` that
    /// records a local failure. Adapters may not supply it.
    public static let evidenceKey = "_ops_local_failure"

    /// Local failures already journaled for one step in this run.
    public static func recordedFailures(for stepID: String, in events: [ReleaseJournalEvent]) -> Int {
        events.count { $0.stepID == stepID && failedAttemptID(in: $0) != nil }
    }

    static func lastFailure(for stepID: String, in events: [ReleaseJournalEvent]) -> (event: ReleaseJournalEvent, attemptID: String)? {
        for event in events.reversed() where event.stepID == stepID {
            if let attemptID = failedAttemptID(in: event) { return (event, attemptID) }
        }
        return nil
    }

    static func reviewSuggestion(for attemptID: String, repair: String? = nil) -> String {
        let instruction = repair ?? "Read the command logs and repair the cause."
        return "\(instruction) Review any external build-phase effects. Then resume this run with its current exact grant and --reviewed-archive-attempt \(attemptID). Get the owner's approval if repeating a build phase could duplicate an external write."
    }

    private static func failedAttemptID(in event: ReleaseJournalEvent) -> String? {
        guard [.stepUnknown, .stepFailed].contains(event.kind),
            case .object(let failure)? = event.evidence[evidenceKey],
            case .string(let attemptID)? = failure[ReleaseEvidenceKey.attemptID]
        else { return nil }
        return attemptID
    }

    static func evidence(attemptID: String, failureNumber: Int) -> JSONValue {
        .object([
            ReleaseEvidenceKey.attemptID: .string(attemptID),
            "failure_number": .int(failureNumber),
            "attempt_limit": .int(maximumAttempts),
            "attempts_remaining": .int(max(0, maximumAttempts - failureNumber)),
        ])
    }
}
