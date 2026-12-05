import Foundation
import PellarASC
import PellarCore

enum ReleaseRateLimit {
    static func delay(_ error: Error) -> Int? {
        guard let error = error as? OpsError, error.code == .rateLimited else { return nil }
        return seconds(error)
    }

    /// The server's `Retry-After` in seconds, or 30 when it sent none.
    static func seconds(_ error: OpsError) -> Int {
        if case .int(let seconds)? = error.details?["retryAfterSeconds"] { return max(0, seconds) }
        return 30
    }

    /// The refusal to start an attempt before an earlier rate-limited closure allows it.
    static func closedAttemptWait(seconds: Int) -> OpsError {
        OpsError(code: .rateLimited,
            message: "App Store Connect rate limited this effect's last attempt; nothing is sent before the recorded time. Retry after \(seconds)s.",
            details: ["retryAfterSeconds": .int(seconds)])
    }

    static func journalEvidence(for error: OpsError, retryAtFrom now: Date? = nil) -> [String: JSONValue] {
        var evidence = ASCErrorDiagnostics.evidence(for: error)
        evidence["error_code"] = .string(error.code.rawValue)
        if case .int(let seconds)? = error.details?["retryAfterSeconds"], seconds >= 0 {
            evidence["retryAfterSeconds"] = .int(seconds)
        }
        if let now, let seconds = delay(error) {
            evidence.merge(RetryDeadline(seconds: seconds, after: now).evidence(.iso)) { _, new in new }
        }
        return evidence
    }
}
