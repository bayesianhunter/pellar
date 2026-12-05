import Foundation
public enum ReleaseReplaySafety: String, Codable, Sendable {
    /// Repeating any unresolved attempt still requires fresh evidence.
    case safeToRepeat = "safe_to_repeat"
    /// Local attempt correlation does not establish server-side idempotency.
    case idempotentByAttemptID = "idempotent_by_attempt_id"
    /// Observe first. Only a proof bound to this attempt and grant permits another dispatch.
    case observeOnlyAfterAmbiguousWrite = "observe_only_after_ambiguous_write"
}
