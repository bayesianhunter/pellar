import Foundation

/// Why a predecessor reference could not be established. Both faults are
/// recoverable, so an adapter must never report either as a terminal step failure.
public enum PromotionPredecessorFault: Equatable, Sendable {
    /// A predecessor input is absent, unreadable, or was not supplied.
    case input
    /// The predecessor content exists but does not prove what is claimed.
    case integrity
}

public struct PromotionPredecessorError: Error, Equatable, Sendable, LocalizedError {
    public let fault: PromotionPredecessorFault
    public let issues: [String]
    public let recoverySuggestion: String

    public init(
        fault: PromotionPredecessorFault,
        issues: [String],
        recoverySuggestion: String
    ) {
        self.fault = fault
        self.issues = issues
        self.recoverySuggestion = recoverySuggestion
    }

    public var errorDescription: String? {
        "Predecessor evidence is unusable: \(issues.joined(separator: "; "))"
    }
}

/// One sealed predecessor run reduced to the facts a promotion may reference.
public struct ResolvedPromotionPredecessor: Equatable, Sendable {
    public let predecessor: ReleasePlan.PromotionPredecessor
    /// Checked against the promoting plan so it cannot promote another app's or version's build.
    public let appID: String
    public let repository: RepositoryIdentity
    public let marketingVersion: String
    public let build: String

    public init(
        predecessor: ReleasePlan.PromotionPredecessor,
        appID: String,
        repository: RepositoryIdentity,
        marketingVersion: String,
        build: String
    ) {
        self.predecessor = predecessor
        self.appID = appID
        self.repository = repository
        self.marketingVersion = marketingVersion
        self.build = build
    }
}

/// Reads the exact predecessor identity out of a sealed run. Plan creation and
/// runtime adoption both derive it here, so the two can never disagree.
public enum PromotionPredecessorFactory {
    /// Steps whose sealed success proves an exact remote build exists, including
    /// an earlier promotion's adoption.
    private static let terminalKinds: [ReleasePlan.StepKind] = [
        .waitForBuildProcessing, .adoptPredecessorBuild,
    ]

    public static func derive(
        plan: ReleasePlan,
        journal: ReleaseJournal
    ) throws -> ResolvedPromotionPredecessor {
        guard let step = plan.steps.last(where: { terminalKinds.contains($0.kind) }) else {
            throw PromotionPredecessorError(
                fault: .integrity,
                issues: [
                    "predecessor plan contains no step that proves an exact remote build"
                ],
                recoverySuggestion:
                    "Reference a run whose plan uploaded a build or adopted one; a plan with no remote build cannot be promoted."
            )
        }
        // A later event that contradicted the seal puts the remote identity in dispute.
        guard let sealed = journal.events.last(where: { $0.stepID == step.id }),
            sealed.kind == .stepSucceeded
        else {
            throw PromotionPredecessorError(
                fault: .integrity,
                issues: [
                    "predecessor step \(step.id) is not currently sealed as step_succeeded"
                ],
                recoverySuggestion:
                    "Reconcile the predecessor run until \(step.id) reseals, then create the promotion plan."
            )
        }
        guard case .string(let buildUploadID)? = sealed.evidence[ReleaseEvidenceKey.buildUploadID],
            case .string(let buildID)? = sealed.evidence[ReleaseEvidenceKey.remoteBuildID],
            !buildUploadID.isEmpty, !buildID.isEmpty
        else {
            throw PromotionPredecessorError(
                fault: .integrity,
                issues: [
                    "sealed evidence for \(step.id) carries no exact Build Upload and build ID"
                ],
                recoverySuggestion:
                    "Only a run with exact remote identity evidence can be promoted; version/build lookups are not a substitute."
            )
        }
        let artifactSHA256: String
        if let fingerprint = journal.artifactFingerprint {
            artifactSHA256 = fingerprint.sha256
        } else if case .string(let inherited)? = sealed.evidence["artifact_sha256"] {
            artifactSHA256 = inherited
        } else {
            throw PromotionPredecessorError(
                fault: .integrity,
                issues: ["predecessor run has no journal-bound artifact SHA-256"],
                recoverySuggestion:
                    "Promote only a run whose validate-artifact step bound the exact local IPA digest."
            )
        }
        return ResolvedPromotionPredecessor(
            predecessor: .init(
                planHash: plan.planHash,
                runID: journal.runID,
                stepID: step.id,
                evidenceSHA256: try evidenceDigest(sealed.evidence),
                buildUploadID: buildUploadID,
                buildID: buildID,
                artifactSHA256: artifactSHA256,
                testFlightTerminal: try testFlightTerminal(
                    plan: plan, journal: journal,
                    buildUploadID: buildUploadID, buildID: buildID
                )
            ),
            appID: plan.app.id,
            repository: plan.source.repository,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build
        )
    }

    /// Step IDs `ReleaseJournal` and `AppStoreSubmissionAuthorization` accept as
    /// `testflight_terminal_step_id`. Sealing anything outside this set makes a
    /// plan that validates and then cannot be journaled.
    static let recognisedTerminalStepIDs = ["distribute-internal-testflight", "submit-beta-review"]

    /// The predecessor's TestFlight terminal for this exact build, which App Store
    /// readiness needs to prove testers got the build it ships. Accepts what the
    /// App Store adapter accepts for a full run. Nil, not an error: a
    /// TestFlight-only promotion never needs it.
    private static func testFlightTerminal(
        plan: ReleasePlan,
        journal: ReleaseJournal,
        buildUploadID: String,
        buildID: String
    ) throws -> ReleasePlan.PromotionPredecessor.TestFlightTerminal? {
        // External `distribute-testflight` is absent on purpose: it always comes
        // with `submit-beta-review`, the stronger proof.
        let candidates = [
            "submit-beta-review", "distribute-internal-testflight", "adopt-predecessor-build",
        ]
        for stepID in candidates {
            guard plan.steps.contains(where: { $0.id == stepID }),
                  let sealed = journal.events.last(where: { $0.stepID == stepID }),
                  sealed.kind == .stepSucceeded
            else { continue }
            let evidence = sealed.evidence
            guard case .string(let sealedUpload)? = evidence[ReleaseEvidenceKey.buildUploadID],
                  case .string(let sealedBuild)? = evidence[ReleaseEvidenceKey.remoteBuildID],
                  sealedUpload == buildUploadID, sealedBuild == buildID
            else { continue }

            switch stepID {
            case "submit-beta-review":
                guard case .string("APPROVED")? = evidence["beta_review_state"],
                      case .string(let submissionID)? = evidence["beta_review_submission_id"],
                      !submissionID.isEmpty
                else { continue }
            case "distribute-internal-testflight":
                // Identity alone is not a terminal: it must have reached the planned groups as planned.
                let targets = plan.testFlight.groups.filter { $0.audience == .internal }
                guard !targets.isEmpty,
                      evidence["group_visibility"] == .string("visible"),
                      evidence["group_ids"] == .array(targets.map { .string($0.id) }),
                      evidence["distribution_modes"] == .object(
                        Dictionary(uniqueKeysWithValues: targets.map {
                            ($0.id, .string($0.distribution.rawValue))
                        })
                      )
                else { continue }
            case "adopt-predecessor-build":
                // Inherit only a real terminal, never the absent sentinel.
                guard case .string(let inherited)? = evidence["testflight_terminal_step_id"],
                      inherited != ReleasePlan.PromotionPredecessor.testFlightTerminalAbsent,
                      case .string(let inheritedHash)? =
                        evidence["testflight_terminal_evidence_sha256"],
                      inheritedHash != ReleasePlan.PromotionPredecessor.testFlightTerminalAbsent,
                      recognisedTerminalStepIDs.contains(inherited)
                else { continue }
                return .init(
                    stepID: inherited, buildUploadID: sealedUpload, buildID: sealedBuild,
                    evidenceSHA256: inheritedHash
                )
            default:
                break
            }
            return .init(
                stepID: stepID, buildUploadID: sealedUpload, buildID: sealedBuild,
                evidenceSHA256: try evidenceDigest(evidence)
            )
        }
        return nil
    }

    /// Canonical sorted-key digest, stable across processes and reconcile passes.
    public static func evidenceDigest(_ evidence: [String: JSONValue]) throws -> String {
        try CanonicalJSON.sha256(of: evidence)
    }
}

/// Runtime boundary that re-establishes the predecessor reference from the
/// sealed source rather than trusting the copy embedded in the plan.
public protocol PromotionPredecessorResolving: Sendable {
    func resolve() throws -> ResolvedPromotionPredecessor
}

/// Resolves the predecessor from its on-disk plan and journal. Every failure is
/// recoverable: supply the right path or find which document is wrong.
public struct SealedJournalPromotionPredecessorResolver: PromotionPredecessorResolving {
    private let planURL: URL?
    private let journalURL: URL?

    public init(planURL: URL?, journalURL: URL?) {
        self.planURL = planURL
        self.journalURL = journalURL
    }

    public func resolve() throws -> ResolvedPromotionPredecessor {
        guard let planURL, let journalURL else {
            throw PromotionPredecessorError(
                fault: .input,
                issues: ["predecessor plan and journal paths were not supplied"],
                recoverySuggestion:
                    "Rerun with --predecessor-plan and --predecessor-journal pointing at the sealed run that uploaded this build."
            )
        }
        let plan: ReleasePlan
        let journal: ReleaseJournal
        do {
            (plan, _) = try ReleasePlanFile.readSealedPredecessorPlan(at: planURL)
        } catch {
            throw PromotionPredecessorError(
                fault: FileManager.default.isReadableFile(atPath: planURL.path)
                    ? .integrity : .input,
                issues: ["predecessor plan at \(planURL.path): \(error.localizedDescription)"],
                recoverySuggestion:
                    "Supply the exact immutable plan JSON of the predecessor run; it is never regenerated or edited."
            )
        }
        do {
            journal = try ReleaseJournalStore(url: journalURL)
                .load(boundTo: plan)
        } catch {
            throw PromotionPredecessorError(
                fault: FileManager.default.isReadableFile(atPath: journalURL.path)
                    ? .integrity : .input,
                issues: [
                    "predecessor journal at \(journalURL.path): \(error.localizedDescription)"
                ],
                recoverySuggestion:
                    "Supply the append-only journal that belongs to the predecessor plan; a journal bound to another plan is never adopted."
            )
        }
        return try PromotionPredecessorFactory.derive(plan: plan, journal: journal)
    }
}

public extension ResolvedPromotionPredecessor {
    /// Fails unless this source reproduces the plan's predecessor binding exactly
    /// and targets the same app and release.
    func verify(matches plan: ReleasePlan) throws {
        guard let expected = plan.predecessor else {
            throw PromotionPredecessorError(
                fault: .integrity,
                issues: ["plan carries no predecessor binding to verify"],
                recoverySuggestion:
                    "Use a promotion plan created with --predecessor-plan/--predecessor-journal."
            )
        }
        var issues: [String] = []
        if predecessor != expected {
            issues.append(
                "sealed predecessor evidence does not reproduce the plan-bound identity"
            )
        }
        if appID != plan.app.id { issues.append("predecessor app identity differs from the plan") }
        if repository != plan.source.repository { issues.append("predecessor repository identity differs from the plan") }
        if marketingVersion != plan.release.marketingVersion {
            issues.append("predecessor marketing version differs from the plan")
        }
        if build != plan.release.build {
            issues.append("predecessor build number differs from the plan")
        }
        guard issues.isEmpty else {
            throw PromotionPredecessorError(
                fault: .integrity,
                issues: issues,
                recoverySuggestion:
                    "Point at the exact sealed predecessor run named by this plan, or create a new promotion plan from the run you actually mean to promote."
            )
        }
    }
}
