import CryptoKit
import Darwin
import Foundation
public struct ReleaseJournalError: Error, Equatable, Sendable, LocalizedError {
    public enum Fault: Equatable, Sendable { case input, integrity, conflict }

    public let issues: [String]
    public let fault: Fault

    public init(issues: [String], fault: Fault = .integrity) {
        self.issues = issues
        self.fault = fault
    }

    public var errorDescription: String? {
        "Release journal validation failed: \(issues.joined(separator: "; "))"
    }
}

public struct ReleaseJournalEvent: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = PellarSchemaVersion.v1

    public enum Kind: String, Codable, CaseIterable, Sendable {
        case runStarted = "run_started"
        case stepObserved = "step_observed"
        case applyStarted = "apply_started"
        case applyAccepted = "apply_accepted"
        case stepSucceeded = "step_succeeded"
        case stepWaiting = "step_waiting"
        case stepFailed = "step_failed"
        case stepUnknown = "step_unknown"
        case runCancelled = "run_cancelled"
        case preparationCancelled = "preparation_cancelled"
        case runCompleted = "run_completed"
    }

    public let schemaVersion: String
    public let sequence: Int
    public let eventID: String
    public let runID: String
    public let planHash: String
    public let occurredAt: String
    public let kind: Kind
    public let stepID: String?
    public let attemptID: String?
    public let evidence: [String: JSONValue]
    public let message: String?
    public let retryAfterSeconds: Int?
    public let recoverySuggestion: String?
    public let previousEventHash: String?
    public let eventHash: String

    init(
        schemaVersion: String,
        sequence: Int,
        eventID: String,
        runID: String,
        planHash: String,
        occurredAt: String,
        kind: Kind,
        stepID: String?,
        attemptID: String?,
        evidence: [String: JSONValue],
        message: String?,
        retryAfterSeconds: Int?,
        recoverySuggestion: String?,
        previousEventHash: String?,
        eventHash: String
    ) {
        self.schemaVersion = schemaVersion
        self.sequence = sequence
        self.eventID = eventID
        self.runID = runID
        self.planHash = planHash
        self.occurredAt = occurredAt
        self.kind = kind
        self.stepID = stepID
        self.attemptID = attemptID
        self.evidence = evidence
        self.message = message
        self.retryAfterSeconds = retryAfterSeconds
        self.recoverySuggestion = recoverySuggestion
        self.previousEventHash = previousEventHash
        self.eventHash = eventHash
    }

    static func make(
        sequence: Int,
        runID: String,
        planHash: String,
        occurredAt: Date,
        kind: Kind,
        stepID: String? = nil,
        attemptID: String? = nil,
        evidence: [String: JSONValue] = [:],
        message: String? = nil,
        retryAfterSeconds: Int? = nil,
        recoverySuggestion: String? = nil,
        previousEventHash: String? = nil,
        eventID: String = UUID().uuidString.lowercased()
    ) throws -> ReleaseJournalEvent {
        let unsigned = Unsigned(
            schemaVersion: currentSchemaVersion,
            sequence: sequence,
            eventID: eventID,
            runID: runID,
            planHash: planHash,
            occurredAt: JournalTimestamp.string(from: occurredAt),
            kind: kind,
            stepID: stepID,
            attemptID: attemptID,
            evidence: evidence,
            message: message,
            retryAfterSeconds: retryAfterSeconds,
            recoverySuggestion: recoverySuggestion,
            previousEventHash: previousEventHash
        )
        return ReleaseJournalEvent(
            schemaVersion: unsigned.schemaVersion,
            sequence: unsigned.sequence,
            eventID: unsigned.eventID,
            runID: unsigned.runID,
            planHash: unsigned.planHash,
            occurredAt: unsigned.occurredAt,
            kind: unsigned.kind,
            stepID: unsigned.stepID,
            attemptID: unsigned.attemptID,
            evidence: unsigned.evidence,
            message: unsigned.message,
            retryAfterSeconds: unsigned.retryAfterSeconds,
            recoverySuggestion: unsigned.recoverySuggestion,
            previousEventHash: unsigned.previousEventHash,
            eventHash: try CanonicalJSON.sha256(of: unsigned)
        )
    }

    func validate(previous: ReleaseJournalEvent?) throws {
        var issues: [String] = []
        if schemaVersion != Self.currentSchemaVersion {
            issues.append("unsupported event schemaVersion \(schemaVersion)")
        }
        if sequence != (previous?.sequence ?? 0) + 1 {
            issues.append("event sequence is not contiguous at \(sequence)")
        }
        if previousEventHash != previous?.eventHash {
            issues.append("previousEventHash does not match at sequence \(sequence)")
        }
        if !Self.isCanonicalUUID(eventID) {
            issues.append("eventID must be a canonical lowercase UUID at sequence \(sequence)")
        }
        if !Self.isCanonicalUUID(runID) {
            issues.append("runID must be a canonical lowercase UUID at sequence \(sequence)")
        }
        if !Self.isLowercaseSHA256(planHash) {
            issues.append("planHash must be a lowercase SHA-256 at sequence \(sequence)")
        }
        if JournalTimestamp.date(from: occurredAt) == nil
            || JournalTimestamp.string(from: JournalTimestamp.date(from: occurredAt)!) != occurredAt
        {
            issues.append("occurredAt must use canonical UTC fractional ISO-8601 at sequence \(sequence)")
        }
        if let attemptID, !Self.isCanonicalUUID(attemptID) {
            issues.append("attemptID must be a canonical lowercase UUID at sequence \(sequence)")
        }
        if let retryAfterSeconds, retryAfterSeconds < 0 {
            issues.append("retryAfterSeconds must be non-negative at sequence \(sequence)")
        }

        switch kind {
        case .runStarted:
            if sequence != 1 || stepID != nil || attemptID != nil {
                issues.append("run_started must be the first event and cannot name a step/attempt")
            }
        case .stepObserved, .stepSucceeded, .stepFailed, .stepUnknown:
            if stepID == nil { issues.append("\(kind.rawValue) requires stepID") }
            if attemptID != nil { issues.append("\(kind.rawValue) cannot name attemptID") }
        case .stepWaiting:
            if stepID == nil { issues.append("step_waiting requires stepID") }
        case .applyStarted, .applyAccepted:
            if stepID == nil || attemptID == nil {
                issues.append("\(kind.rawValue) requires stepID and attemptID")
            }
            if kind == .applyStarted {
                switch evidence[ReleaseEvidenceKey.signingIdentity] {
                case .null?: break
                case .object(let identity)?:
                    func signer(_ value: JSONValue) -> Bool {
                        if value == .null { return true }
                        guard let bytes = try? CanonicalJSON.data(for: value),
                              (try? JSONDecoder().decode(APICredentialIdentity.self, from: bytes)) != nil else { return false }
                        return true
                    }
                    let valid: Bool
                    if identity.count == 2, let base = identity["default"], case .object(let routes)? = identity["operations"] {
                        valid = signer(base) && routes.allSatisfy { !$0.key.isEmpty && signer($0.value) }
                    } else {
                        valid = false
                    }
                    guard valid
                    else {
                        issues.append("apply_started requires a valid credential identity")
                        break
                    }
                default:
                    issues.append("apply_started requires a credential identity binding")
                }
                guard case .string(let rawSafety)? = evidence[ReleaseEvidenceKey.replaySafety],
                    ReleaseReplaySafety(rawValue: rawSafety) != nil
                else {
                    issues.append("apply_started requires a valid replaySafety evidence value")
                    break
                }
            }
        case .runCancelled:
            if stepID == nil { issues.append("run_cancelled requires the interrupted stepID") }
        case .preparationCancelled:
            if previous?.kind != .runStarted || sequence != 2 || stepID != nil || attemptID != nil || !evidence.isEmpty {
                issues.append("preparation_cancelled must immediately close an untouched run")
            }
        case .runCompleted:
            if stepID != nil || attemptID != nil {
                issues.append("run_completed cannot name a step/attempt")
            }
        }
        if kind == .stepWaiting, retryAfterSeconds == nil {
            issues.append("step_waiting requires retryAfterSeconds")
        }
        if kind == .stepUnknown,
            recoverySuggestion?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        {
            issues.append("step_unknown requires recoverySuggestion")
        }

        let expectedHash = try CanonicalJSON.sha256(of: Unsigned(event: self))
        if eventHash != expectedHash {
            issues.append("eventHash does not match canonical event content at sequence \(sequence)")
        }
        guard issues.isEmpty else { throw ReleaseJournalError(issues: issues) }
    }

    private static func isCanonicalUUID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased() && value.allSatisfy(\.isHexDigit)
    }

    private struct Unsigned: Codable, Sendable {
        let schemaVersion: String
        let sequence: Int
        let eventID: String
        let runID: String
        let planHash: String
        let occurredAt: String
        let kind: Kind
        let stepID: String?
        let attemptID: String?
        let evidence: [String: JSONValue]
        let message: String?
        let retryAfterSeconds: Int?
        let recoverySuggestion: String?
        let previousEventHash: String?

        init(
            schemaVersion: String,
            sequence: Int,
            eventID: String,
            runID: String,
            planHash: String,
            occurredAt: String,
            kind: Kind,
            stepID: String?,
            attemptID: String?,
            evidence: [String: JSONValue],
            message: String?,
            retryAfterSeconds: Int?,
            recoverySuggestion: String?,
            previousEventHash: String?
        ) {
            self.schemaVersion = schemaVersion
            self.sequence = sequence
            self.eventID = eventID
            self.runID = runID
            self.planHash = planHash
            self.occurredAt = occurredAt
            self.kind = kind
            self.stepID = stepID
            self.attemptID = attemptID
            self.evidence = evidence
            self.message = message
            self.retryAfterSeconds = retryAfterSeconds
            self.recoverySuggestion = recoverySuggestion
            self.previousEventHash = previousEventHash
        }

        init(event: ReleaseJournalEvent) {
            self.init(
                schemaVersion: event.schemaVersion,
                sequence: event.sequence,
                eventID: event.eventID,
                runID: event.runID,
                planHash: event.planHash,
                occurredAt: event.occurredAt,
                kind: event.kind,
                stepID: event.stepID,
                attemptID: event.attemptID,
                evidence: event.evidence,
                message: event.message,
                retryAfterSeconds: event.retryAfterSeconds,
                recoverySuggestion: event.recoverySuggestion,
                previousEventHash: event.previousEventHash
            )
        }
    }
}
private enum JournalTimestamp {
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func date(from string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.date(from: string)
    }
}
