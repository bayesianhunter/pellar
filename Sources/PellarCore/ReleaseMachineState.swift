import Foundation
public struct ReleaseMachineState: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = "pellar/2.0.0"

    public enum Status: String, Codable, Sendable {
        case ready
        case waiting
        case failed
        case unknown
        case cancelled
        case completed
    }

    public enum NextAction: String, Codable, Sendable {
        case apply
        case wait
        case reconcile
        case requireUserAction = "require_user_action"
        case none
    }

    public let schemaVersion: String
    public let runID: String
    public let planHash: String
    public let status: Status
    public let currentStepID: String?
    public let nextAction: NextAction
    public let journalEventCount: Int
    /// Trusted postcondition evidence from step_succeeded only.
    public let evidence: [String: [String: JSONValue]]
    /// Latest non-success observation/attempt evidence. It can never replace
    /// the trusted success domain above.
    public let latestEvidence: [String: [String: JSONValue]]
    public let retryAfterSeconds: Int?
    public let recoverySuggestion: String?

    public init(
        runID: String,
        planHash: String,
        status: Status,
        currentStepID: String?,
        nextAction: NextAction,
        journalEventCount: Int,
        evidence: [String: [String: JSONValue]],
        latestEvidence: [String: [String: JSONValue]] = [:],
        retryAfterSeconds: Int? = nil,
        recoverySuggestion: String? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.runID = runID
        self.planHash = planHash
        self.status = status
        self.currentStepID = currentStepID
        self.nextAction = nextAction
        self.journalEventCount = journalEventCount
        self.evidence = evidence
        self.latestEvidence = latestEvidence
        self.retryAfterSeconds = retryAfterSeconds
        self.recoverySuggestion = recoverySuggestion
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, runID, planHash, status, currentStepID, nextAction
        case journalEventCount, evidence, latestEvidence, retryAfterSeconds, recoverySuggestion
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(runID, forKey: .runID)
        try container.encode(planHash, forKey: .planHash)
        try container.encode(status, forKey: .status)
        if let currentStepID {
            try container.encode(currentStepID, forKey: .currentStepID)
        } else {
            try container.encodeNil(forKey: .currentStepID)
        }
        try container.encode(nextAction, forKey: .nextAction)
        try container.encode(journalEventCount, forKey: .journalEventCount)
        try container.encode(evidence, forKey: .evidence)
        try container.encode(latestEvidence, forKey: .latestEvidence)
        if let retryAfterSeconds {
            try container.encode(retryAfterSeconds, forKey: .retryAfterSeconds)
        } else {
            try container.encodeNil(forKey: .retryAfterSeconds)
        }
        if let recoverySuggestion {
            try container.encode(recoverySuggestion, forKey: .recoverySuggestion)
        } else {
            try container.encodeNil(forKey: .recoverySuggestion)
        }
    }
}
