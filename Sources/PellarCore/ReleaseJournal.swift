import CryptoKit
import Darwin
import Foundation
public struct ReleaseJournal: Equatable, Sendable {
    public let runID: String
    public let planHash: String
    public let events: [ReleaseJournalEvent]
    /// The one validated content fingerprint sealed by validate-artifact.
    /// Nil is valid only before that step succeeds.
    public let artifactFingerprint: ReleaseArtifactFingerprint?

    init(
        events: [ReleaseJournalEvent],
        artifactFingerprint: ReleaseArtifactFingerprint? = nil
    ) throws {
        guard let first = events.first else {
            throw ReleaseJournalError(issues: ["journal must contain run_started"])
        }
        self.runID = first.runID
        self.planHash = first.planHash
        self.events = events
        self.artifactFingerprint = artifactFingerprint
    }
}

/// Filesystem boundary for journal durability. Implementations must make the
/// compare-and-swap visible as either the old complete bytes or the new
/// complete bytes; a partial replacement is forbidden.
