import Foundation

/// The one way a sealed step's evidence may change within a run. A readiness
/// re-seal appends a `step_succeeded` naming the seal it supersedes, and is
/// accepted only while no step after readiness has started applying.
public enum ReadinessReseal {
    /// SHA-256 of the canonical evidence of the seal being replaced.
    public static let supersededEvidenceKey = "superseded_readiness_evidence_sha256"

    /// Which version and build readiness is about. A re-seal may change what the
    /// storefront holds, never these.
    static let identityKeys = [
        ReleaseEvidenceKey.appStoreVersionID, ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID, "platform",
        "marketing_version", "testflight_terminal_step_id",
        "testflight_terminal_evidence_hash",
    ]

    /// The fresh observation plus the digest of the seal it replaces.
    public static func evidence(
        observed: [String: JSONValue], superseding trusted: [String: JSONValue]
    ) throws -> [String: JSONValue] {
        var evidence = observed
        evidence[supersededEvidenceKey] = .string(try CanonicalJSON.sha256(of: trusted))
        return evidence
    }

    /// Why a submission grant does not bind the journal's current readiness seal,
    /// or `nil` when it does.
    ///
    /// The snapshot hash sorts assets by ID, so a reorder-only re-seal leaves it
    /// unchanged; the grant therefore binds the digest of the whole seal evidence.
    /// A grant without that digest is accepted only while the seal is the run's first.
    public static func grantIssue(
        sealSHA256: String?, current: [String: JSONValue]
    ) -> String? {
        if let sealSHA256 {
            guard let expected = try? CanonicalJSON.sha256(of: current), expected == sealSHA256 else {
                return "App Store submission authorization binds a different readiness seal than the journal's current one."
            }
            return nil
        }
        if current[supersededEvidenceKey] != nil {
            return "Readiness was re-sealed; the submission authorization must bind the current seal (readinessSealSHA256)."
        }
        return nil
    }

    /// Steps after readiness whose apply has started; a write may already rely on the current seal.
    public static func blockingApplies(
        plan: ReleasePlan, events: [ReleaseJournalEvent]
    ) -> [String] {
        guard let index = plan.steps.firstIndex(where: { $0.kind == .checkAppStoreReadiness })
        else { return [] }
        let later = Set(plan.steps.suffix(from: index + 1).map(\.id))
        var seen: [String] = []
        for event in events where event.kind == .applyStarted {
            if let stepID = event.stepID, later.contains(stepID), !seen.contains(stepID) {
                seen.append(stepID)
            }
        }
        return seen
    }

    /// Why a changed readiness `step_succeeded` is not an acceptable re-seal,
    /// or `nil` when it is.
    static func rejection(
        evidence: [String: JSONValue],
        trusted: [String: JSONValue],
        blockingApplies: [String]
    ) -> String? {
        guard case .string(let superseded)? = evidence[supersededEvidenceKey],
              let expected = try? CanonicalJSON.sha256(of: trusted), superseded == expected
        else { return "a readiness re-seal must name the exact evidence it supersedes" }
        if let changed = identityKeys.first(where: { evidence[$0] != trusted[$0] }) {
            return "a readiness re-seal may not change \(changed)"
        }
        if !blockingApplies.isEmpty {
            return "readiness cannot be re-sealed after apply started for \(blockingApplies)"
        }
        return nil
    }
}
