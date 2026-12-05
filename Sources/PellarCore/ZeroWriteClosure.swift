import Foundation

/// The `aborted_no_write` evidence shared by the Asset Library and product-page
/// journals: why an attempt's intent was closed with nothing taking effect.
public enum ZeroWriteClosure {
    /// - Parameter preDispatchFailure: whether the lane may close after a read
    ///   or local failure before its first write.
    public static func valid(_ evidence: [String: JSONValue], preDispatchFailure: Bool) -> Bool {
        let base: Set<String> = ["reason", "write_attempt_count", "first_write_dispatched", "authorization_id", "authorization_sha256"]
        let keys = Set(evidence.keys)
        func code(_ key: String) -> Bool {
            if case .string(let raw)? = evidence[key] { return OpsErrorCode(rawValue: raw) != nil }
            return false
        }
        let undispatched = evidence["write_attempt_count"] == .int(0) && evidence["first_write_dispatched"] == .bool(false)
        switch evidence["reason"] {
        case .string("first_write_gate_rejected"):
            return keys == base.union(["gate_error_code"]) && code("gate_error_code") && undispatched
        case .string("pre_dispatch_failed") where preDispatchFailure:
            return keys == base.union(["error_code"]) && code("error_code") && undispatched
        case .string("first_write_rejected"):
            guard case .int(let status)? = evidence["http_status"], NoEffectHTTPStatus.refusedOrRateLimited(status) else { return false }
            var allowed = base.union(["error_code", "http_status"])
            if status == 429, RetryDeadline(.iso, in: evidence) != nil { allowed.insert(RetryDeadline.Encoding.iso.rawValue) }
            return keys == allowed && code("error_code")
                && evidence["write_attempt_count"] == .int(1) && evidence["first_write_dispatched"] == .bool(true)
        default:
            return false
        }
    }

    public static let inspectionAction: JSONValue = "inspect_rate_limit"
    public static let missingDeadline = OpsError(code: .rateLimited,
        message: "App Store Connect rate limited this effect and the journal has no usable retry deadline, so this run cannot write it again. Cancel the run, then prepare a new plan.",
        details: ["nextAction": inspectionAction])

    public enum RetryWindow: Equatable, Sendable {
        case until(RetryDeadline)
        case requiresInspection
    }

    /// The wait a 429 closure imposes; nil for any other closure.
    public static func retryWindow(_ closure: [String: JSONValue]) -> RetryWindow? {
        guard closure["http_status"] == .int(429) else { return nil }
        return RetryDeadline(.iso, in: closure).map(RetryWindow.until) ?? .requiresInspection
    }

    static func retryWindow(_ events: [EffectJournalEvent], effectID: String) -> RetryWindow? {
        guard let closure = events.last(where: { $0.kind == .abortedNoWrite && $0.effectID == effectID }) else { return nil }
        return retryWindow(closure.evidence)
    }

    public static func remainingWait(_ events: [EffectJournalEvent], effectID: String, now: Date) throws -> Int? {
        switch retryWindow(events, effectID: effectID) {
        case nil: return nil
        case .requiresInspection: throw missingDeadline
        case .until(let deadline): return deadline.remainingSeconds(at: now)
        }
    }
}
