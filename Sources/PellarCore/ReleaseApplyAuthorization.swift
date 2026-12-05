import Foundation
public struct ReleaseApplyAuthorizationDecision: Equatable, Sendable {
    public let allowed: Bool
    public let authorizationID: String?
    /// Non-secret; binds the apply attempt to the exact authorization semantics used.
    public let authorizationEvidence: [String: JSONValue]
    public let message: String
    public let recoverySuggestion: String

    public init(
        allowed: Bool,
        authorizationID: String? = nil,
        authorizationEvidence: [String: JSONValue] = [:],
        message: String,
        recoverySuggestion: String
    ) {
        self.allowed = allowed
        self.authorizationID = authorizationID
        self.authorizationEvidence = authorizationEvidence
        self.message = message
        self.recoverySuggestion = recoverySuggestion
    }
}

/// Checked before the engine records durable apply intent.
public protocol ReleaseApplyAuthorizing: Sendable {
    func authorize(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        journalEvents: [ReleaseJournalEvent]
    ) -> ReleaseApplyAuthorizationDecision
}

public struct PermissiveReleaseApplyAuthorizer: ReleaseApplyAuthorizing, Sendable {
    public init() {}

    public func authorize(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        journalEvents: [ReleaseJournalEvent]
    ) -> ReleaseApplyAuthorizationDecision {
        .init(
            allowed: true,
            message: "Library composition did not install a public authorization gate.",
            recoverySuggestion: "Use the canonical CLI composition for agent-operated release runs."
        )
    }
}
