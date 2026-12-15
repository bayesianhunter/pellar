import PellarCore
import Darwin
import Foundation

public enum ReleaseAuthorizationAction: String, Codable, CaseIterable, Sendable {
    case archive
    case export
    case upload
    case assignBetaGroups = "assign_beta_groups"
    case syncBetaReviewMetadata = "sync_beta_review_metadata"
    case submitBetaReview = "submit_beta_review"
    /// One grant covers the whole submission: create it, add the exact version, submit.
    case appStoreSubmission = "submit_app_store_review_flow"
    case requestAppStoreRelease = "request_app_store_release"

    // Store metadata grants are split by how badly a wrong write hurts: `sync*`
    // carry user-visible copy confirmed byte for byte; the rest change which build ships or when.

    case cancelBlockingReviewSubmission = "cancel_blocking_review_submission"
    /// Creates the version record only when it does not exist; never re-points an existing one.
    case createAppStoreVersion = "create_app_store_version"

    /// Separate from creation: re-pointing a bound version silently changes what ships.
    case bindAppStoreBuild = "bind_app_store_build"

    case setAppStoreReleaseSchedule = "set_app_store_release_schedule"

    case syncAppStoreLocalizations = "sync_app_store_localizations"

    /// Separate from version copy: the subtitle belongs to the app, not the release.
    case syncAppStoreListing = "sync_app_store_listing"

    /// Separate from copy because it is destructive: Apple has no in-place
    /// asset swap, so the existing screenshots are deleted first, with no undo.
    case syncAppStoreScreenshots = "sync_app_store_screenshots"

    case syncAppStoreReviewDetail = "sync_app_store_review_detail"

    /// A legal statement, never inferred from the binary.
    case setExportCompliance = "set_export_compliance"

    /// Creates, resumes or pauses a rollout. Releasing to everyone early is an
    /// operational decision on a completed plan, so it has no action here.
    case configurePhasedRelease = "configure_phased_release"
}

public struct ReleaseAuthorizationArtifact: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = "pellar/3.1.0"

    public struct Binding: Codable, Equatable, Sendable {
        public let artifactSHA256: String?
        public let adoptExistingBuildUploadID: String?
        public let buildUploadID: String?
        public let buildID: String?
        public let targetIDs: [String]?
        public let metadataSHA256: String?
        public let snapshot: AppStoreReadinessSnapshot?
        public let releasePolicyHash: String?
        public let acknowledgedManualGates: [String]?
        public let baselineReviewSubmissionIDs: [String]?
        public let adoptReviewSubmissionID: String?
        public let firstProductionSubmissionAcknowledged: Bool?
        public let testFlightTerminalEvidence: TestFlightTerminalEvidence?
        public let appStoreVersionID: String?
        public let reviewSubmissionID: String?
        public let releaseSideEffectsAcknowledged: Bool?

        public let marketingVersion: String?
        public let platform: String?
        /// `MANUAL` or `AFTER_APPROVAL`; `ReleasePolicy` has no scheduled date.
        public let releaseType: String?
        public let localizationLocales: [String]?
        public let listingTargets: [String: String]?
        public let listingCreateLocales: [String]?
        /// `nil` means the grant carries no declaration, never "assume false".
        public let usesNonExemptEncryption: Bool?
        public let phasedReleaseState: String?
        /// Sorted `locale/displayType` slots; a slot absent here keeps what it holds.
        public let screenshotTargets: [String]?
        /// Covers each file's digest, so swapping an image after confirmation breaks the grant.
        public let screenshotSHA256: String?
        /// Digest of the readiness seal the user confirmed. Unlike the snapshot
        /// hash it covers display order and changes with every re-seal.
        public let readinessSealSHA256: String?

        public init(
            artifactSHA256: String? = nil,
            adoptExistingBuildUploadID: String? = nil,
            buildUploadID: String? = nil,
            buildID: String? = nil,
            targetIDs: [String]? = nil,
            metadataSHA256: String? = nil,
            snapshot: AppStoreReadinessSnapshot? = nil,
            releasePolicyHash: String? = nil,
            acknowledgedManualGates: [String]? = nil,
            baselineReviewSubmissionIDs: [String]? = nil,
            adoptReviewSubmissionID: String? = nil,
            firstProductionSubmissionAcknowledged: Bool? = nil,
            testFlightTerminalEvidence: TestFlightTerminalEvidence? = nil,
            appStoreVersionID: String? = nil,
            reviewSubmissionID: String? = nil,
            releaseSideEffectsAcknowledged: Bool? = nil,
            marketingVersion: String? = nil,
            platform: String? = nil,
            releaseType: String? = nil,
            localizationLocales: [String]? = nil,
            listingTargets: [String: String]? = nil,
            listingCreateLocales: [String]? = nil,
            usesNonExemptEncryption: Bool? = nil,
            phasedReleaseState: String? = nil,
            screenshotTargets: [String]? = nil,
            screenshotSHA256: String? = nil,
            readinessSealSHA256: String? = nil
        ) {
            self.artifactSHA256 = artifactSHA256
            self.adoptExistingBuildUploadID = adoptExistingBuildUploadID
            self.buildUploadID = buildUploadID
            self.buildID = buildID
            self.targetIDs = targetIDs
            self.metadataSHA256 = metadataSHA256
            self.snapshot = snapshot
            self.releasePolicyHash = releasePolicyHash
            self.acknowledgedManualGates = acknowledgedManualGates
            self.baselineReviewSubmissionIDs = baselineReviewSubmissionIDs
            self.adoptReviewSubmissionID = adoptReviewSubmissionID
            self.firstProductionSubmissionAcknowledged = firstProductionSubmissionAcknowledged
            self.testFlightTerminalEvidence = testFlightTerminalEvidence
            self.appStoreVersionID = appStoreVersionID
            self.reviewSubmissionID = reviewSubmissionID
            self.releaseSideEffectsAcknowledged = releaseSideEffectsAcknowledged
            self.marketingVersion = marketingVersion
            self.platform = platform
            self.releaseType = releaseType
            self.localizationLocales = localizationLocales
            self.listingTargets = listingTargets
            self.listingCreateLocales = listingCreateLocales
            self.usesNonExemptEncryption = usesNonExemptEncryption
            self.phasedReleaseState = phasedReleaseState
            self.screenshotTargets = screenshotTargets
            self.screenshotSHA256 = screenshotSHA256
            self.readinessSealSHA256 = readinessSealSHA256
        }
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let authorizationID: String
        public let action: ReleaseAuthorizationAction
        public let stepIDs: [String]
        /// Exact natural-language confirmation shown to and accepted by the user.
        /// This is audit evidence, not a second executable instruction surface.
        public let confirmationText: String
        public let authorizedAt: String
        public let expiresAt: String
        public let binding: Binding

        public init(
            authorizationID: String,
            action: ReleaseAuthorizationAction,
            stepIDs: [String],
            confirmationText: String,
            authorizedAt: String,
            expiresAt: String,
            binding: Binding = .init()
        ) {
            self.authorizationID = authorizationID
            self.action = action
            self.stepIDs = stepIDs
            self.confirmationText = confirmationText
            self.authorizedAt = authorizedAt
            self.expiresAt = expiresAt
            self.binding = binding
        }
    }

    public let schemaVersion: String
    public let planHash: String
    public let runID: String?
    public let authorizations: [Entry]

    public init(
        schemaVersion: String? = nil,
        planHash: String,
        runID: String? = nil,
        authorizations: [Entry]
    ) {
        self.schemaVersion = schemaVersion ?? Self.currentSchemaVersion
        self.planHash = planHash
        self.runID = runID
        self.authorizations = authorizations
    }
}

public struct ReleaseAuthorizationBundle: ReleaseApplyAuthorizing, Sendable {
    private struct BoundEntry: Sendable {
        let entry: ReleaseAuthorizationArtifact.Entry
        let bindingSHA256: String
        let confirmationSHA256: String
    }

    public let artifact: ReleaseAuthorizationArtifact
    private let entriesByStep: [String: BoundEntry]
    private let now: @Sendable () -> Date

    private init(
        validatedArtifact artifact: ReleaseAuthorizationArtifact,
        entriesByStep: [String: BoundEntry],
        now: @escaping @Sendable () -> Date
    ) {
        self.artifact = artifact
        self.now = now
        self.entriesByStep = entriesByStep
    }

    public static func validated(
        artifact: ReleaseAuthorizationArtifact,
        plan: ReleasePlan,
        journalEvents: [ReleaseJournalEvent] = [],
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> ReleaseAuthorizationBundle {
        try ReleaseAuthorizationArtifactFile.validateSerializedInput(
            try CanonicalJSON.data(for: artifact)
        )
        try ReleaseAuthorizationArtifactFile.validate(
            artifact,
            plan: plan,
            journalEvents: journalEvents,
            now: now()
        )
        var values: [String: BoundEntry] = [:]
        for entry in artifact.authorizations {
            let bound = BoundEntry(
                entry: entry,
                bindingSHA256: try CanonicalJSON.sha256(of: entry),
                confirmationSHA256: try CanonicalJSON.sha256(of: entry.confirmationText)
            )
            for stepID in entry.stepIDs { values[stepID] = bound }
        }
        return .init(validatedArtifact: artifact, entriesByStep: values, now: now)
    }

    public static func empty(
        planHash: String,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> ReleaseAuthorizationBundle {
        .init(
            validatedArtifact: .init(planHash: planHash, authorizations: []),
            entriesByStep: [:],
            now: now
        )
    }

    public func authorize(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        journalEvents: [ReleaseJournalEvent]
    ) -> ReleaseApplyAuthorizationDecision {
        if let runID = artifact.runID,
           !ReleaseAuthorizationArtifactFile.matchesRun(runID, planHash: artifact.planHash, events: journalEvents) {
            return denied("Authorization artifact runID does not match this journal.",
                          recovery: "Use the authorization for this exact run; consent cannot transfer between runs.")
        }
        guard let bound = entriesByStep[step.id] else {
            return denied(
                "No authorization artifact entry permits step \(step.id).",
                recovery: """
                    Run `run authorization-template --plan <plan> --journal <journal>` to see \
                    the exact binding fields step \(step.id) requires, create and review a \
                    canonical authorization entry for it, then rerun resume.
                    """
            )
        }
        let entry = bound.entry
        let flowStarted = Self.flowStarted(
            entry: entry,
            bindingSHA256: bound.bindingSHA256,
            schemaVersion: artifact.schemaVersion,
            in: journalEvents
        )
        guard Self.isCurrent(entry, at: now()) || flowStarted else {
            return denied(
                "Authorization \(entry.authorizationID) is not currently valid.",
                authorizationID: entry.authorizationID,
                recovery: "Create a fresh authorization artifact. Expiry is enforced until the first durable write intent of a multi-step authorized flow."
            )
        }
        if entry.action == .upload,
            entry.binding.artifactSHA256 != artifactFingerprint?.sha256
        {
            return denied(
                "Upload authorization no longer matches the journal-bound artifact.",
                authorizationID: entry.authorizationID,
                recovery: "Authorize the exact current IPA SHA-256; changed bytes require a new plan/run."
            )
        }
        if let mismatch = Self.storeAuthoringIdentityMismatch(
            entry: entry, plan: plan, journalEvents: journalEvents
        ) {
            return denied(
                mismatch,
                authorizationID: entry.authorizationID,
                recovery: "Regenerate and confirm an authorization from the exact current journal; do not edit or reuse stale remote IDs."
            )
        }
        var exportReservationEvidence: [String: JSONValue] = [:]
        if entry.action == .upload {
            let durableIntent = journalEvents.last { event in
                event.kind == .applyStarted && event.stepID == step.id
                    && event.evidence["authorization_id"] == .string(entry.authorizationID)
                    && event.evidence["authorization_binding_sha256"]
                        == .string(bound.bindingSHA256)
            }
            if let durableIntent {
                let keys = [
                    "xcode_export_build_upload_id",
                    "xcode_export_attempt_id",
                    "xcode_export_artifact_sha256",
                ]
                exportReservationEvidence = durableIntent.evidence.filter {
                    keys.contains($0.key)
                }
                let hasAttempt = exportReservationEvidence["xcode_export_attempt_id"] != nil
                let hasSHA = exportReservationEvidence["xcode_export_artifact_sha256"] != nil
                let hasID = exportReservationEvidence["xcode_export_build_upload_id"] != nil
                if hasAttempt != hasSHA || (hasID && !hasAttempt) {
                    return denied(
                        "The durable upload intent has incomplete Xcode export reservation evidence.",
                        authorizationID: entry.authorizationID,
                        recovery: "Reconcile the exact journal; do not reconstruct or reinterpret a partial reservation binding."
                    )
                }
            } else {
                do {
                    if let reservation = try XcodeExportBuildUploadReservation.readIfPresent(
                        artifactPath: plan.artifact.path, plan: plan
                    ) {
                        exportReservationEvidence = [
                            "xcode_export_attempt_id": .string(reservation.exportAttemptID),
                            "xcode_export_artifact_sha256": .string(
                                try requiredArtifactSHA256(reservation)
                            ),
                        ]
                        if let reservationID = reservation.buildUploadID {
                            exportReservationEvidence["xcode_export_build_upload_id"] = .string(
                                reservationID
                            )
                        }
                    }
                } catch {
                    return denied(
                        "The Xcode export Build Upload reservation could not be verified: \(error.localizedDescription)",
                        authorizationID: entry.authorizationID,
                        recovery: "Repair the exact sidecar and IPA bytes, then reconcile before any durable upload intent is recorded."
                    )
                }
            }
            if case .string(let sealedID)? = exportReservationEvidence[
                "xcode_export_build_upload_id"
            ],
               entry.binding.adoptExistingBuildUploadID != sealedID {
                return denied(
                    "Upload authorization does not adopt the exact Xcode export reservation \(sealedID).",
                    authorizationID: entry.authorizationID,
                    recovery: "Create a fresh authorization bound to the exact sealed Build Upload ID."
                )
            }
        }
        var authorizationEvidence: [String: JSONValue] = [
            "authorization_action": .string(entry.action.rawValue),
            "authorization_binding_sha256": .string(bound.bindingSHA256),
            "authorization_confirmation_sha256": .string(bound.confirmationSHA256),
            "authorization_schema_version": .string(artifact.schemaVersion),
            "authorization_step_ids": .array(entry.stepIDs.map(JSONValue.string)),
        ]
        authorizationEvidence.merge(exportReservationEvidence) { _, durable in durable }
        if entry.action == .requestAppStoreRelease {
            guard let versionID = entry.binding.appStoreVersionID,
                  let buildID = entry.binding.buildID,
                  let submissionID = entry.binding.reviewSubmissionID,
                  let policyHash = entry.binding.releasePolicyHash,
                  let acknowledged = entry.binding.releaseSideEffectsAcknowledged
            else {
                return denied(
                    "Manual release authorization binding is incomplete.",
                    authorizationID: entry.authorizationID,
                    recovery: "Create a fresh exact manual release authorization artifact."
                )
            }
            authorizationEvidence.merge([
                ReleaseEvidenceKey.appStoreVersionID: .string(versionID),
                ReleaseEvidenceKey.buildUploadID: entry.binding.buildUploadID.map(JSONValue.string) ?? .null,
                ReleaseEvidenceKey.remoteBuildID: .string(buildID),
                "review_submission_id": .string(submissionID),
                "release_policy_hash": .string(policyHash),
                "release_side_effects_acknowledged": .bool(acknowledged),
                "authorization_at": .string(entry.authorizedAt),
            ]) { _, new in new }
        }
        return .init(
            allowed: true,
            authorizationID: entry.authorizationID,
            authorizationEvidence: authorizationEvidence,
            message: flowStarted
                ? "Exact authorization \(entry.authorizationID) was consumed by this durable multi-step flow."
                : "Exact authorization \(entry.authorizationID) is present and current.",
            recoverySuggestion: "Rerun with a fresh exact authorization if remote identity checks reject drift."
        )
    }

    private func requiredArtifactSHA256(
        _ record: XcodeExportBuildUploadReservation.Record
    ) throws -> String {
        guard let value = record.artifactSHA256 else {
            throw ReleasePlanValidationError(issues: [
                "completed Xcode export outcome has no artifact SHA-256"
            ])
        }
        return value
    }

    /// Store-authoring grants name remote records that do not exist when the
    /// plan is sealed, so the journal is the authority: a grant naming another
    /// version or build than the succeeded prerequisite steps sealed is refused.
    private static func storeAuthoringIdentityMismatch(
        entry: ReleaseAuthorizationArtifact.Entry,
        plan: ReleasePlan,
        journalEvents: [ReleaseJournalEvent]
    ) -> String? {
        func succeededEvidence(
            _ kind: ReleasePlan.StepKind, key: String
        ) -> JSONValue? {
            guard let stepID = plan.steps.first(where: { $0.kind == kind })?.id else {
                return nil
            }
            return journalEvents.last {
                $0.kind == .stepSucceeded && $0.stepID == stepID
            }?.evidence[key]
        }
        func remoteBuildEvidence(_ key: String) -> JSONValue? {
            succeededEvidence(.waitForBuildProcessing, key: key)
                ?? succeededEvidence(.adoptPredecessorBuild, key: key)
                ?? succeededEvidence(.adoptRemoteBuild, key: key)
        }
        func string(_ value: JSONValue?) -> String? {
            guard case .string(let result)? = value, !result.isEmpty else { return nil }
            return result
        }

        if let stale = staleReadinessSnapshot(entry: entry, plan: plan, journalEvents: journalEvents) {
            return stale
        }

        if let stale = staleListingTargets(entry: entry, journalEvents: journalEvents) {
            return stale
        }

        let versionActions: [ReleaseAuthorizationAction] = [
            .bindAppStoreBuild, .setAppStoreReleaseSchedule,
            .syncAppStoreLocalizations, .syncAppStoreReviewDetail,
            .configurePhasedRelease,
        ]
        if versionActions.contains(entry.action) {
            guard let sealed = string(succeededEvidence(
                .createAppStoreVersion, key: ReleaseEvidenceKey.appStoreVersionID
            )) else {
                return "No succeeded create-app-store-version evidence is available for this authorization."
            }
            if entry.binding.appStoreVersionID != sealed {
                return "Authorization appStoreVersionID does not match the journal-sealed version."
            }
        }

        let buildActions: [ReleaseAuthorizationAction] = [
            .bindAppStoreBuild, .setExportCompliance,
        ]
        if buildActions.contains(entry.action) {
            let sealedUpload = string(remoteBuildEvidence(ReleaseEvidenceKey.buildUploadID))
            guard (plan.remoteBuild != nil || sealedUpload != nil),
                  let sealedBuild = string(remoteBuildEvidence(ReleaseEvidenceKey.remoteBuildID))
            else {
                return "No succeeded remote build identity is available for this authorization."
            }
            if entry.binding.buildUploadID != sealedUpload
                || entry.binding.buildID != sealedBuild
            {
                return "Authorization build identity does not match the journal-sealed build."
            }
        }
        return nil
    }

    static func staleListingTargets(
        entry: ReleaseAuthorizationArtifact.Entry, journalEvents: [ReleaseJournalEvent]
    ) -> String? {
        guard entry.action == .syncAppStoreListing, let targets = entry.binding.listingTargets else { return nil }
        guard let creates = entry.binding.listingCreateLocales,
              let observed = journalEvents.last(where: {
                  $0.stepID == entry.stepIDs.first && $0.kind == .stepObserved
              }),
              observed.evidence["setting_targets"] == .object(targets.mapValues(JSONValue.string)),
              observed.evidence["listing_missing_locales"] == .array(creates.map(JSONValue.string))
        else { return "Reconcile the listing and confirm the current app info, row IDs and locales to create." }
        return nil
    }

    /// A submission grant binds the readiness seal current in the journal;
    /// after a re-seal the earlier grant is refused, whatever its expiry.
    static func staleReadinessSnapshot(
        entry: ReleaseAuthorizationArtifact.Entry,
        plan: ReleasePlan,
        journalEvents: [ReleaseJournalEvent]
    ) -> String? {
        guard entry.action == .appStoreSubmission,
              let stepID = plan.steps.first(where: { $0.kind == .checkAppStoreReadiness })?.id,
              let sealed = journalEvents.last(where: {
                  $0.kind == .stepSucceeded && $0.stepID == stepID
              }),
              case .string(let sealedHash)? = sealed.evidence["readiness_snapshot_hash"]
        else { return nil }
        guard let snapshot = entry.binding.snapshot,
              (try? snapshot.canonicalHash()) == sealedHash
        else {
            return "App Store submission authorization does not bind the journal's current readiness seal."
        }
        return ReadinessReseal.grantIssue(
            sealSHA256: entry.binding.readinessSealSHA256, current: sealed.evidence
        )
    }

    public var uploadAuthorization: UploadAuthorization? {
        guard let entry = artifact.authorizations.first(where: { $0.action == .upload }),
              let sha = entry.binding.artifactSHA256 else { return nil }
        return .init(
            authorizationID: entry.authorizationID,
            planHash: artifact.planHash,
            artifactSHA256: sha,
            authorizedAt: entry.authorizedAt,
            adoptExistingBuildUploadID: entry.binding.adoptExistingBuildUploadID
        )
    }

    public var testFlightAuthorizations: [UserAuthorization] {
        artifact.authorizations.compactMap { entry in
            guard let action = entry.action.testFlightAction,
                  let uploadID = entry.binding.buildUploadID,
                  let buildID = entry.binding.buildID,
                  let targets = entry.binding.targetIDs else { return nil }
            return UserAuthorization(
                authorizationID: entry.authorizationID,
                action: action,
                planHash: artifact.planHash,
                buildUploadID: uploadID,
                buildID: buildID,
                targetIDs: targets,
                metadataSHA256: entry.binding.metadataSHA256,
                authorizedAt: entry.authorizedAt
            )
        }
    }

    public var appStoreSubmissionAuthorization: AppStoreSubmissionAuthorization? {
        guard let entry = artifact.authorizations.first(where: {
            $0.action == .appStoreSubmission
        }), let snapshot = entry.binding.snapshot,
           let policyHash = entry.binding.releasePolicyHash,
           let gates = entry.binding.acknowledgedManualGates,
           let baseline = entry.binding.baselineReviewSubmissionIDs,
           let testFlightTerminalEvidence = entry.binding.testFlightTerminalEvidence
        else { return nil }
        let acknowledged = entry.binding.firstProductionSubmissionAcknowledged ?? false
        return .init(
            authorizationID: entry.authorizationID,
            planHash: artifact.planHash,
            snapshot: snapshot,
            releasePolicyHash: policyHash,
            acknowledgedManualGates: gates,
            baselineReviewSubmissionIDs: baseline,
            adoptReviewSubmissionID: entry.binding.adoptReviewSubmissionID,
            firstProductionSubmissionAcknowledged: acknowledged,
            testFlightTerminalEvidence: testFlightTerminalEvidence,
            authorizedAt: entry.authorizedAt,
            expiresAt: entry.expiresAt,
            readinessSealSHA256: entry.binding.readinessSealSHA256
        )
    }

    /// Its own grant, not part of the submission grant: cancelling a review
    /// submission is irreversible, so the operator confirms it by ID on its own.
    public var appStoreCancelAuthorization: AppStoreCancelSubmissionAuthorization? {
        guard let entry = artifact.authorizations.first(where: {
            $0.action == .cancelBlockingReviewSubmission
        }), let versionID = entry.binding.appStoreVersionID,
           let submissionID = entry.binding.reviewSubmissionID
        else { return nil }
        return .init(
            authorizationID: entry.authorizationID,
            appStoreVersionID: versionID,
            reviewSubmissionID: submissionID,
            authorizedAt: entry.authorizedAt,
            expiresAt: entry.expiresAt
        )
    }

    public var appStoreReleaseAuthorization: AppStoreReleaseAuthorization? {
        guard let entry = artifact.authorizations.first(where: {
            $0.action == .requestAppStoreRelease
        }), let versionID = entry.binding.appStoreVersionID,
           let buildID = entry.binding.buildID,
           let submissionID = entry.binding.reviewSubmissionID,
           let policyHash = entry.binding.releasePolicyHash,
           let acknowledged = entry.binding.releaseSideEffectsAcknowledged
        else { return nil }
        return .init(
            authorizationID: entry.authorizationID,
            planHash: artifact.planHash,
            appStoreVersionID: versionID,
            buildUploadID: entry.binding.buildUploadID,
            buildID: buildID,
            reviewSubmissionID: submissionID,
            releasePolicyHash: policyHash,
            releaseSideEffectsAcknowledged: acknowledged,
            authorizedAt: entry.authorizedAt,
            expiresAt: entry.expiresAt
        )
    }

    private func denied(
        _ message: String,
        authorizationID: String? = nil,
        recovery: String
    ) -> ReleaseApplyAuthorizationDecision {
        .init(
            allowed: false,
            authorizationID: authorizationID,
            message: message,
            recoverySuggestion: recovery
        )
    }

    private static func isCurrent(
        _ entry: ReleaseAuthorizationArtifact.Entry,
        at now: Date
    ) -> Bool {
        GrantWindow(authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt)?.isCurrent(at: now) == true
    }

    static func flowStarted(
        entry: ReleaseAuthorizationArtifact.Entry,
        bindingSHA256: String,
        schemaVersion: String,
        in events: [ReleaseJournalEvent]
    ) -> Bool {
        guard entry.action == .appStoreSubmission,
              entry.stepIDs.count > 1,
              let firstStepID = entry.stepIDs.first,
              let window = GrantWindow(authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt)
        else { return false }
        let expectedSteps = JSONValue.array(entry.stepIDs.map(JSONValue.string))
        return events.contains { event in
            guard event.kind == .applyStarted, event.stepID == firstStepID,
                  event.evidence["authorization_id"] == .string(entry.authorizationID),
                  event.evidence["authorization_action"] == .string(entry.action.rawValue),
                  event.evidence["authorization_binding_sha256"] == .string(bindingSHA256),
                  event.evidence["authorization_schema_version"] == .string(schemaVersion),
                  event.evidence["authorization_step_ids"] == expectedSteps,
                  let occurred = GrantWindow.timestamp(event.occurredAt),
                  window.contains(occurred)
            else { return false }
            return !events.contains { later in
                later.sequence > event.sequence
                    && later.kind == .stepWaiting
                    && later.stepID == event.stepID
                    && later.attemptID == event.attemptID
            }
        }
    }
}

public enum ReleaseAuthorizationArtifactFile {
    static func matchesRun(_ runID: String, planHash: String, events: [ReleaseJournalEvent]) -> Bool {
        events.first?.kind == .runStarted && events.allSatisfy {
            $0.runID == runID && $0.planHash == planHash
        }
    }

    public static func read(
        at url: URL,
        plan: ReleasePlan,
        journalEvents: [ReleaseJournalEvent] = [],
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> ReleaseAuthorizationBundle {
        let data = try readSecurely(at: url)
        try validateSerializedInput(data)
        let artifact: ReleaseAuthorizationArtifact
        do {
            artifact = try JSONDecoder().decode(ReleaseAuthorizationArtifact.self, from: data)
        } catch {
            throw ReleasePlanValidationError(issues: [
                "authorization artifact is not valid schema JSON: \(error.localizedDescription)"
            ])
        }
        return try ReleaseAuthorizationBundle.validated(
            artifact: artifact,
            plan: plan,
            journalEvents: journalEvents,
            now: now
        )
    }

    public static func validate(
        _ artifact: ReleaseAuthorizationArtifact,
        plan: ReleasePlan,
        journalEvents: [ReleaseJournalEvent] = [],
        now: Date = Date()
    ) throws {
        var issues: [String] = []
        if artifact.schemaVersion != ReleaseAuthorizationArtifact.currentSchemaVersion {
            issues.append("unsupported authorization schemaVersion \(artifact.schemaVersion)")
        }
        if artifact.planHash != plan.planHash {
            issues.append("authorization artifact planHash mismatch")
        }
        if artifact.schemaVersion == ReleaseAuthorizationArtifact.currentSchemaVersion {
            if let runID = artifact.runID,
               UUID(uuidString: runID)?.uuidString.lowercased() == runID {
                if !matchesRun(runID, planHash: artifact.planHash, events: journalEvents) {
                    issues.append("authorization artifact runID requires the matching journal (--journal)")
                }
            } else {
                issues.append("Pellar authorization schema pellar/3.1.0 requires a canonical UUID runID")
            }
        }
        let allStepIDs = artifact.authorizations.flatMap(\.stepIDs)
        if Set(allStepIDs).count != allStepIDs.count {
            issues.append("authorization stepIDs must be unique across entries")
        }
        let authIDs = artifact.authorizations.map(\.authorizationID)
        if Set(authIDs).count != authIDs.count {
            issues.append("authorization IDs must be unique")
        }
        let indices = artifact.authorizations.compactMap { entry in
            entry.stepIDs.first.flatMap { id in plan.steps.firstIndex(where: { $0.id == id }) }
        }
        if indices.count != artifact.authorizations.count || indices != indices.sorted() {
            issues.append("authorizations must reference plan steps in canonical plan order")
        }
        for entry in artifact.authorizations {
            let bindingSHA256 = try? CanonicalJSON.sha256(of: entry)
            let flowStarted = bindingSHA256.map {
                ReleaseAuthorizationBundle.flowStarted(
                    entry: entry,
                    bindingSHA256: $0,
                    schemaVersion: artifact.schemaVersion,
                    in: journalEvents
                )
            } ?? false
            validateCommon(
                entry,
                plan: plan,
                now: now,
                allowExpired: flowStarted,
                issues: &issues
            )
            validateBinding(
                entry,
                plan: plan,
                now: now,
                allowExpired: flowStarted,
                issues: &issues
            )
            if let stale = ReleaseAuthorizationBundle.staleReadinessSnapshot(
                entry: entry, plan: plan, journalEvents: journalEvents
            ) {
                issues.append(stale)
            }
            if let stale = ReleaseAuthorizationBundle.staleListingTargets(entry: entry, journalEvents: journalEvents) {
                issues.append(stale)
            }
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }

    private static func validateCommon(
        _ entry: ReleaseAuthorizationArtifact.Entry,
        plan: ReleasePlan,
        now: Date,
        allowExpired: Bool,
        issues: inout [String]
    ) {
        if entry.authorizationID.isEmpty
            || entry.authorizationID.trimmingCharacters(in: .whitespacesAndNewlines)
                != entry.authorizationID
        {
            issues.append("authorization ID must be nonempty and trimmed")
        }
        let normalizedConfirmation = entry.confirmationText.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if normalizedConfirmation.isEmpty || entry.confirmationText.utf8.count > 16_384 {
            issues.append(
                "authorization \(entry.authorizationID) confirmationText must preserve one nonempty prompt at most 16 KiB"
            )
        }
        guard let window = GrantWindow(authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt),
              window.hasBegun(at: now), allowExpired || window.isCurrent(at: now) else {
            issues.append("authorization \(entry.authorizationID) is future-dated, expired, or malformed")
            return
        }
        let rule = entry.action.rule
        if rule.isRemoteWrite,
           window.duration > ReleaseAuthorizationRule.remoteWriteWindow {
            issues.append("authorization \(entry.authorizationID) exceeds the seven-day ASC write window")
        }
        let expectedStepIDs = rule.expectedStepIDs(for: entry.stepIDs, in: plan)
        if entry.stepIDs != expectedStepIDs || entry.stepIDs.isEmpty {
            issues.append(
                "authorization \(entry.authorizationID) must bind the exact canonical step set for \(entry.action.rawValue)"
            )
        }
    }

    private static func validateBinding(
        _ entry: ReleaseAuthorizationArtifact.Entry,
        plan: ReleasePlan,
        now: Date,
        allowExpired: Bool,
        issues: inout [String]
    ) {
        entry.action.rule.checkBinding(
            entry, .init(plan: plan, now: now, allowExpired: allowExpired), &issues
        )
    }

    static func validateSerializedInput(_ data: Data) throws {
        try rejectSecretLikeValues(in: data)
        try AuthorizationShape.rejectUnknownKeys(in: data)
    }

    private static func readSecurely(at url: URL) throws -> Data {
        let maximumByteCount = 1_048_576
        let path = url.path
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path else {
            throw ReleasePlanValidationError(issues: [
                "authorization path must be absolute and normalized"
            ])
        }
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw ReleasePlanValidationError(issues: [
                "authorization file could not be opened without following symlinks"
            ])
        }
        defer { Darwin.close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG else {
            throw ReleasePlanValidationError(issues: [
                "authorization path must be a regular file"
            ])
        }
        guard metadata.st_uid == getuid() else {
            throw ReleasePlanValidationError(issues: [
                "authorization file must be owned by the current user"
            ])
        }
        guard metadata.st_mode & 0o077 == 0 else {
            throw ReleasePlanValidationError(issues: [
                "authorization file permissions must deny group/other access (use chmod 600)"
            ])
        }
        guard metadata.st_size >= 0, metadata.st_size <= maximumByteCount else {
            throw ReleasePlanValidationError(issues: [
                "authorization file exceeds the 1 MiB safety limit"
            ])
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw ReleasePlanValidationError(issues: [
                    "authorization file changed or became unreadable during secure read"
                ])
            }
            guard data.count + count <= maximumByteCount else {
                throw ReleasePlanValidationError(issues: [
                    "authorization file exceeds the 1 MiB safety limit"
                ])
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private static func rejectSecretLikeValues(in data: Data) throws {
        let value = try JSONSerialization.jsonObject(with: data)
        var issues: [String] = []
        func inspect(_ value: Any, path: String) {
            if let object = value as? [String: Any] {
                for (key, child) in object { inspect(child, path: "\(path).\(key)") }
            } else if let array = value as? [Any] {
                for (index, child) in array.enumerated() {
                    inspect(child, path: "\(path)[\(index)]")
                }
            } else if let string = value as? String {
                if string.contains("BEGIN PRIVATE KEY")
                    || string.range(
                        of: #"eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#,
                        options: .regularExpression
                    ) != nil
                    || (URLComponents(string: string)?.scheme == "https"
                        && URLComponents(string: string)?.query?.isEmpty == false)
                {
                    issues.append("secret-like value is forbidden at \(path)")
                }
            }
        }
        inspect(value, path: "$")
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }
}

private enum AuthorizationShape {
    static func rejectUnknownKeys(in data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReleasePlanValidationError(issues: ["authorization artifact must be an object"])
        }
        var issues: [String] = []
        check(
            root,
            allowed: ["schemaVersion", "planHash", "runID", "authorizations"],
            path: "$",
            issues: &issues
        )
        guard let entries = root["authorizations"] as? [[String: Any]] else {
            throw ReleasePlanValidationError(issues: ["authorizations must be an array of objects"])
        }
        for (index, entry) in entries.enumerated() {
            let path = "$.authorizations[\(index)]"
            check(
                entry,
                allowed: [
                    "authorizationID", "action", "stepIDs", "confirmationText",
                    "authorizedAt", "expiresAt", "binding",
                ],
                path: path,
                issues: &issues
            )
            guard let rawAction = entry["action"] as? String,
                  let action = ReleaseAuthorizationAction(rawValue: rawAction),
                  let binding = entry["binding"] as? [String: Any] else { continue }
            check(binding, allowed: action.rule.allowedKeys, path: "\(path).binding", issues: &issues)
            if let snapshot = binding["snapshot"] as? [String: Any] {
                check(
                    snapshot,
                    allowed: [
                        "appStoreVersionID", "buildUploadID", "buildID", "platform",
                        "marketingVersion", "appStoreState", "stateEvidenceSource",
                        "releaseType", "phasedReleaseState", "localeIDs", "screenshotCount",
                        "previewCount", "reviewDetailValid", "storefrontEvidenceHash",
                        "usesNonExemptEncryption", "blockers", "manualGates",
                        "testFlightTerminalEvidence", "appClipDefaultExperienceID", "appSettingsHash",
                    ],
                    path: "\(path).binding.snapshot",
                    issues: &issues
                )
            }
            if let terminal = binding["testFlightTerminalEvidence"] as? [String: Any] {
                check(
                    terminal,
                    allowed: ["sourceStepID", "buildUploadID", "buildID", "sealedEvidenceHash"],
                    path: "\(path).binding.testFlightTerminalEvidence",
                    issues: &issues
                )
            }
            if let snapshot = binding["snapshot"] as? [String: Any],
               let terminal = snapshot["testFlightTerminalEvidence"] as? [String: Any]
            {
                check(
                    terminal,
                    allowed: ["sourceStepID", "buildUploadID", "buildID", "sealedEvidenceHash"],
                    path: "\(path).binding.snapshot.testFlightTerminalEvidence",
                    issues: &issues
                )
            }
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }

    private static func check(
        _ object: [String: Any],
        allowed: Set<String>,
        path: String,
        issues: inout [String]
    ) {
        for key in object.keys where !allowed.contains(key) {
            issues.append("unknown key at \(path).\(key)")
        }
    }
}
