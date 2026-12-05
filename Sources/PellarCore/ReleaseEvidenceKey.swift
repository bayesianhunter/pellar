/// Evidence keys shared by the release engine and its adapters.
public enum ReleaseEvidenceKey {
    public static let attemptID = "attempt_id"
    public static let buildUploadID = "build_upload_id"
    public static let remoteBuildID = "remote_build_id"
    public static let appStoreVersionID = "app_store_version_id"
    /// Reserved by the engine for the observation taken before an attempt's first write.
    public static let initialObservation = "_ops_initial_observation"
}

/// Keys the engine writes into its own journal events.
extension ReleaseEvidenceKey {
    static let signingIdentity = "_ops_signing_identity"
    static let replaySafety = "replaySafety"
    static let authorizationID = "authorization_id"
    static let attemptStartedAt = "attempt_started_at"
    static let observationState = "_ops_observation_state"
    static let observationConfidence = "_ops_observation_confidence"
    static let recoveryAttemptID = "_ops_recovery_attempt_id"
    static let recoveryEvidence = "_ops_recovery_evidence"
    static let deferredAttemptID = "_ops_deferred_attempt_id"
    static let dispatchID = "_ops_dispatch_id"
}
