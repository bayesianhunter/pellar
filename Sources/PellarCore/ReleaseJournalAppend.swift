import CryptoKit
import Darwin
import Foundation
public struct ReleaseJournalAppend: Sendable {
    public let kind: ReleaseJournalEvent.Kind
    public let stepID: String?
    public let attemptID: String?
    public let evidence: [String: JSONValue]
    public let message: String?
    public let retryAfterSeconds: Int?
    public let recoverySuggestion: String?

    public init(
        kind: ReleaseJournalEvent.Kind,
        stepID: String? = nil,
        attemptID: String? = nil,
        evidence: [String: JSONValue] = [:],
        message: String? = nil,
        retryAfterSeconds: Int? = nil,
        recoverySuggestion: String? = nil
    ) {
        self.kind = kind
        self.stepID = stepID
        self.attemptID = attemptID
        self.evidence = evidence
        self.message = message
        self.retryAfterSeconds = retryAfterSeconds
        self.recoverySuggestion = recoverySuggestion
    }
}
