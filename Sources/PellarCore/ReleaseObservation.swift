import Foundation
public enum ReleaseObservationConfidence: String, Codable, Sendable {
    /// The adapter can prove the postcondition's current truth or absence.
    case definitive
    /// Absence may be stale while the remote system converges.
    case eventuallyConsistent = "eventually_consistent"
    /// The response is incomplete or contradictory and cannot support action.
    case unknown
}

public struct ReleaseAttemptRecoveryProof: Equatable, Sendable {
    public let attemptID: String
    public let evidence: [String: JSONValue]

    public init(attemptID: String, evidence: [String: JSONValue]) {
        self.attemptID = attemptID
        self.evidence = evidence
    }
}

public struct ReleaseStepObservation: Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case satisfied
        case notSatisfied = "not_satisfied"
        case waiting
        case failed
        case unknown
    }

    public let state: State
    public let confidence: ReleaseObservationConfidence
    public let evidence: [String: JSONValue]
    public let message: String?
    public let retryAfterSeconds: Int?
    public let recoverySuggestion: String?
    public let recoveryProof: ReleaseAttemptRecoveryProof?

    public init(
        state: State,
        confidence: ReleaseObservationConfidence,
        evidence: [String: JSONValue] = [:],
        message: String? = nil,
        retryAfterSeconds: Int? = nil,
        recoverySuggestion: String? = nil,
        recoveryProof: ReleaseAttemptRecoveryProof? = nil
    ) {
        self.state = state
        self.confidence = confidence
        self.evidence = evidence
        self.message = message
        self.retryAfterSeconds = retryAfterSeconds
        self.recoverySuggestion = recoverySuggestion
        self.recoveryProof = recoveryProof
    }
}

public struct ReleaseStepApplication: Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// The adapter accepted the deterministic attempt. The engine still
        /// observes the postcondition before recording success.
        case accepted
        /// The endpoint definitively rejected this attempt without applying
        /// its side effect and supplied a bounded retry delay.
        case deferred
        case failed
        case unknown
        /// Provably no write request of this attempt left the adapter: a local
        /// prerequisite or a pre-write read failed first. The engine closes the
        /// attempt and requires user action. Anything that may have been sent is
        /// `unknown`, never this.
        case abortedBeforeWrite = "aborted_before_write"
        /// A local command of a step in `ReleaseLocalRetryPolicy.eligibleKinds`
        /// exited nonzero with no partial artifact and no App Store Connect write;
        /// evidence must carry `partial_artifact: false`. The engine closes the
        /// attempt so the run may retry within the policy's limit. Anything else
        /// is `failed` or `unknown`.
        case failedLocally = "failed_locally"
    }

    public let state: State
    public let evidence: [String: JSONValue]
    public let message: String?
    public let retryAfterSeconds: Int?
    public let recoverySuggestion: String?

    public init(
        state: State,
        evidence: [String: JSONValue] = [:],
        message: String? = nil,
        retryAfterSeconds: Int? = nil,
        recoverySuggestion: String? = nil
    ) {
        self.state = state
        self.evidence = evidence
        self.message = message
        self.retryAfterSeconds = retryAfterSeconds
        self.recoverySuggestion = recoverySuggestion
    }
}

/// Durable context from the release journal supplied to observation adapters.
/// Remote-write adapters use this to correlate an ambiguous request with
/// resources created after the engine recorded write intent. It never
/// contains transport credentials or process-library types.
public struct ReleaseObservationContext: Equatable, Sendable {
    public let attemptID: String?
    public let attemptStartedAt: String?
    public let attemptEvidence: [String: JSONValue]
    public let lastApplicationAccepted: Bool
    /// What earlier steps of this run sealed, and what this step sealed itself.
    public let sealed: SealedEvidence
    /// A read-only lower bound. A lagging response cannot replace a newer review cycle.
    package internal(set) var latestPendingReviewDate: String?
    private let recoveryWriteCheck: (@Sendable () throws -> Void)?

    public init(
        attemptID: String? = nil,
        attemptStartedAt: String? = nil,
        attemptEvidence: [String: JSONValue] = [:],
        sealed: SealedEvidence = .empty,
        lastApplicationAccepted: Bool = false
    ) {
        self.attemptID = attemptID
        self.attemptStartedAt = attemptStartedAt
        self.attemptEvidence = attemptEvidence
        self.lastApplicationAccepted = lastApplicationAccepted
        self.sealed = sealed
        self.recoveryWriteCheck = nil
    }

    private init(attemptID: String?, attemptStartedAt: String?, attemptEvidence: [String: JSONValue],
                 sealed: SealedEvidence, lastApplicationAccepted: Bool,
                 recoveryWriteCheck: @escaping @Sendable () throws -> Void) {
        self.attemptID = attemptID
        self.attemptStartedAt = attemptStartedAt
        self.attemptEvidence = attemptEvidence
        self.lastApplicationAccepted = lastApplicationAccepted
        self.sealed = sealed
        self.recoveryWriteCheck = recoveryWriteCheck
    }

    func guardingRecoveryWrites(_ check: @escaping @Sendable () throws -> Void) -> Self {
        .init(attemptID: attemptID, attemptStartedAt: attemptStartedAt, attemptEvidence: attemptEvidence,
              sealed: sealed, lastApplicationAccepted: lastApplicationAccepted, recoveryWriteCheck: check)
    }

    public var isRecoveryDispatch: Bool { recoveryWriteCheck != nil }

    public func validateRecoveryWrite() throws {
        guard let recoveryWriteCheck else {
            throw ReleaseJournalError(issues: ["Recovery write requires an engine-issued authorization check"], fault: .conflict)
        }
        try recoveryWriteCheck()
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.attemptID == rhs.attemptID && lhs.attemptStartedAt == rhs.attemptStartedAt
            && lhs.attemptEvidence == rhs.attemptEvidence && lhs.sealed == rhs.sealed
            && lhs.lastApplicationAccepted == rhs.lastApplicationAccepted
            && lhs.latestPendingReviewDate == rhs.latestPendingReviewDate
            && lhs.isRecoveryDispatch == rhs.isRecoveryDispatch
    }

    public static let none = ReleaseObservationContext()
}

/// What this run has already sealed. `own` answers "has this step succeeded?";
/// `nearest`, `nearestTuple` and `from` answer "what did an earlier step seal?",
/// always in plan order. There is deliberately no "latest by journal sequence"
/// accessor: it would let a predecessor's keys shadow either answer.
public struct SealedEvidence: Equatable, Sendable {
    /// One sealed fact, with the step that sealed it (what `testflight_terminal_step_id` records).
    public struct Fact: Equatable, Sendable {
        public let sourceStepID: String
        public let values: [String: String]

        public init(sourceStepID: String, values: [String: String]) {
            self.sourceStepID = sourceStepID
            self.values = values
        }

        public subscript(_ key: String) -> String? { values[key] }
    }

    /// This step's own sealed success evidence; empty when it has not succeeded.
    public let own: [String: JSONValue]

    /// Predecessors that sealed a success, **in plan order**, nearest last.
    private let predecessors: [(stepID: String, evidence: [String: JSONValue])]

    public init(
        own: [String: JSONValue] = [:],
        predecessors: [(stepID: String, evidence: [String: JSONValue])] = []
    ) {
        self.own = own
        self.predecessors = predecessors
    }

    public static let empty = SealedEvidence()

    public static func == (lhs: SealedEvidence, rhs: SealedEvidence) -> Bool {
        lhs.own == rhs.own
            && lhs.predecessors.count == rhs.predecessors.count
            && zip(lhs.predecessors, rhs.predecessors).allSatisfy {
                $0.stepID == $1.stepID && $0.evidence == $1.evidence
            }
    }

    /// The nearest predecessor that sealed a non-empty string for `key`.
    public func nearest(_ key: String) -> Fact? {
        nearestTuple([key])
    }

    /// The nearest predecessor that sealed non-empty strings for all of `keys`.
    /// Values never mix steps: an upload ID and a build ID from two steps could
    /// describe two binaries.
    public func nearestTuple(_ keys: [String]) -> Fact? {
        for entry in predecessors.reversed() {
            var values: [String: String] = [:]
            for key in keys {
                guard case .string(let value)? = entry.evidence[key], !value.isEmpty else {
                    values.removeAll()
                    break
                }
                values[key] = value
            }
            if values.count == keys.count {
                return Fact(sourceStepID: entry.stepID, values: values)
            }
        }
        return nil
    }

    /// Exactly what one named step sealed.
    public func from(_ stepID: String) -> [String: JSONValue] {
        predecessors.last { $0.stepID == stepID }?.evidence ?? [:]
    }

    /// The same predecessors with this step's own seal withheld, so the step can
    /// be observed afresh.
    public func withoutOwn() -> SealedEvidence {
        .init(own: [:], predecessors: predecessors)
    }

    /// Whether a named step has sealed a success at all.
    public func hasSealed(_ stepID: String) -> Bool {
        predecessors.contains { $0.stepID == stepID }
    }
}
