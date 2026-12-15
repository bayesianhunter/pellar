import Foundation

/// Identities a journal seals once; every later step must repeat them exactly.
struct ReleaseSealedIdentities {
    var executionPath: ReleaseArtifactExecutionPath?
    var artifactFingerprint: ReleaseArtifactFingerprint?
    var buildUploadID: String?
    var remoteBuildID: String?
    var appStoreVersionID: String?
    var reviewSubmissionID: String?
    var reviewItemID: String?
    var reviewSubmittedDate: String?
}

/// Checks one `step_succeeded` event against the plan and the identities sealed
/// earlier in the same journal.
struct ReleaseSucceededEvidence {
    let event: ReleaseJournalEvent
    let step: ReleasePlan.ReleaseStep
    let plan: ReleasePlan

    func validate(sealing sealed: inout ReleaseSealedIdentities) throws {
        switch step.kind {
        case .adoptRemoteBuild: try validateRemoteBuildAdoption(sealing: &sealed)
        case .adoptPredecessorBuild: try validatePredecessorAdoption(sealing: &sealed)
        case .archive: try validateArchive(sealing: &sealed)
        case .export: try validateExport(against: sealed)
        case .validateArtifact: try validateArtifactFingerprint(sealing: &sealed)
        case .upload: try validateUpload(sealing: &sealed)
        case .waitForBuildProcessing: try validateBuildProcessing(sealing: &sealed)
        case .distributeTestFlight: try validateTestFlightDistribution(against: sealed)
        case .syncBetaReviewMetadata: try validateBetaReviewMetadata(against: sealed)
        case .submitBetaReview: try validateBetaReviewSubmission(against: sealed)
        case .createAppStoreVersion: try validateAppStoreVersionCreation(sealing: &sealed)
        case .bindAppStoreBuild: try validateAppStoreBuildBinding(against: sealed)
        case .setAppStoreReleaseSchedule: try validateReleaseSchedule(against: sealed)
        case .syncAppStoreLocalizations: try validateLocalizations(against: sealed)
        case .syncAppStoreScreenshots: try validateScreenshots(against: sealed)
        case .syncAppStoreListing: try validateListing()
        case .syncAppStoreReviewDetail: try validateReviewDetail(against: sealed)
        case .setExportCompliance: try validateExportCompliance(against: sealed)
        case .configurePhasedRelease: try validatePhasedRelease(against: sealed)
        case .checkAppStoreReadiness: try validateReadiness(sealing: &sealed)
        case .cancelBlockingReviewSubmission: try validateBlockingSubmissionCancellation(against: sealed)
        case .createAppStoreReviewSubmission:
            try validateReviewSubmissionCreation(against: sealed)
            sealed.reviewSubmissionID = try string("review_submission_id")
        case .addAppStoreReviewSubmissionItem:
            try validateReviewSubmissionItem(against: sealed)
            sealed.reviewItemID = try string("review_submission_item_id")
        case .submitAppStoreReview:
            try validateAppStoreReviewSubmission(against: sealed)
            sealed.reviewSubmittedDate = try string("submitted_date")
        case .monitorAppStoreReview: try validateAppStoreReviewApproval(against: sealed)
        case .requestAppStoreRelease: try validateReleaseRequest(against: sealed)
        case .monitorAppStoreRelease: try validateReleaseCompletion(against: sealed)
        }
    }

    private func string(_ key: String) throws -> String {
        if key == ReleaseEvidenceKey.buildUploadID, plan.remoteBuild != nil, plan.remoteBuild?.buildUploadID == nil,
           event.evidence[key] == nil || event.evidence[key] == .null { return "" }
        guard case .string(let value)? = event.evidence[key] else {
            throw ReleaseJournalError(issues: [
                "step_succeeded evidence \(key) must be a string for \(step.id)"
            ])
        }
        return value
    }

    private func requireSealedAppStoreVersionID(_ sealed: String?) throws {
        let observed = try string(ReleaseEvidenceKey.appStoreVersionID)
        guard !observed.isEmpty, let sealed, observed == sealed else {
            throw ReleaseJournalError(issues: [
                "\(step.id) App Store version ID must match the identity sealed earlier in this journal"
            ])
        }
    }

    // MARK: Build

    private func validateRemoteBuildAdoption(sealing sealed: inout ReleaseSealedIdentities) throws {
        guard let selected = plan.remoteBuild, event.evidence == selected.evidence else {
            throw ReleaseJournalError(issues: ["Remote build adoption must exactly match the sealed ASC selection."])
        }
        sealed.buildUploadID = selected.buildUploadID ?? ""
        sealed.remoteBuildID = selected.buildID
    }

    private func validatePredecessorAdoption(sealing sealed: inout ReleaseSealedIdentities) throws {
        guard let predecessor = plan.predecessor else {
            throw ReleaseJournalError(issues: [
                "adopt-predecessor-build cannot succeed on a plan without a sealed predecessor reference"
            ])
        }
        // Any drift means the run adopted a remote identity the plan hash does not cover.
        guard event.evidence == predecessor.evidence else {
            throw ReleaseJournalError(issues: [
                "adopted predecessor evidence does not match the immutable plan predecessor binding"
            ])
        }
        sealed.buildUploadID = predecessor.buildUploadID
        sealed.remoteBuildID = predecessor.buildID
    }

    private func validateArchive(sealing sealed: inout ReleaseSealedIdentities) throws {
        let rawPath = try string("execution_path")
        guard let path = ReleaseArtifactExecutionPath(rawValue: rawPath) else {
            throw ReleaseJournalError(issues: [
                "archive execution_path must be clean_build or prebuilt_adoption"
            ])
        }
        guard try string("source_commit") == plan.source.commit,
            try string("plan_hash") == plan.planHash
        else {
            throw ReleaseJournalError(issues: [
                "archive evidence does not match source commit and planHash"
            ])
        }
        if let executionPath = sealed.executionPath, executionPath != path {
            throw ReleaseJournalError(issues: ["archive execution_path changed"])
        }
        sealed.executionPath = path
    }

    private func validateExport(against sealed: ReleaseSealedIdentities) throws {
        let rawPath = try string("execution_path")
        guard let path = ReleaseArtifactExecutionPath(rawValue: rawPath) else {
            throw ReleaseJournalError(issues: [
                "export execution_path must be clean_build or prebuilt_adoption"
            ])
        }
        guard sealed.executionPath == path else {
            throw ReleaseJournalError(issues: [
                "archive and export execution_path evidence must match"
            ])
        }
        guard try string("artifact_path") == plan.artifact.path,
            try string("plan_hash") == plan.planHash
        else {
            throw ReleaseJournalError(issues: [
                "export evidence does not match artifact path and planHash"
            ])
        }
    }

    private func validateArtifactFingerprint(sealing sealed: inout ReleaseSealedIdentities) throws {
        do {
            let fingerprint = try ReleaseArtifactFingerprint(evidence: event.evidence)
            try fingerprint.validate(against: plan)
            if let bound = sealed.artifactFingerprint, bound != fingerprint {
                throw ReleaseJournalError(issues: [
                    "validate-artifact fingerprint changed after it was bound"
                ])
            }
            sealed.artifactFingerprint = fingerprint
        } catch let error as ReleaseJournalError {
            throw error
        } catch let error as ReleasePlanValidationError {
            throw ReleaseJournalError(issues: error.issues.map {
                "validate-artifact fingerprint: \($0)"
            })
        }
    }

    private func validateUpload(sealing sealed: inout ReleaseSealedIdentities) throws {
        guard sealed.artifactFingerprint != nil else {
            throw ReleaseJournalError(issues: [
                "upload success cannot precede the journal-bound artifact fingerprint"
            ])
        }
        let observedBuildUploadID = try string(ReleaseEvidenceKey.buildUploadID)
        let correlation = try string("correlation_strength")
        let identityKind = try string("remote_identity_kind")
        guard !observedBuildUploadID.isEmpty,
            [
                "exact_build_upload_id", "explicit_authorized_adoption",
            ].contains(correlation),
            identityKind == "build_upload"
        else {
            throw ReleaseJournalError(issues: [
                "upload evidence must identify a real Build Upload and an approved correlation strength"
            ])
        }
        if let bound = sealed.buildUploadID, bound != observedBuildUploadID {
            throw ReleaseJournalError(issues: ["Build Upload identity changed"])
        }
        sealed.buildUploadID = observedBuildUploadID
    }

    private func validateBuildProcessing(sealing sealed: inout ReleaseSealedIdentities) throws {
        let observedUploadID = try string(ReleaseEvidenceKey.buildUploadID)
        let observedBuildID = try string(ReleaseEvidenceKey.remoteBuildID)
        guard observedUploadID == sealed.buildUploadID,
            !observedBuildID.isEmpty,
            try string("processing_state") == "VALID"
        else {
            throw ReleaseJournalError(issues: [
                "build processing evidence must preserve the exact Build Upload/build relationship and VALID state"
            ])
        }
        sealed.remoteBuildID = observedBuildID
    }

    // MARK: TestFlight

    private func validateTestFlightDistribution(against sealed: ReleaseSealedIdentities) throws {
        guard try string(ReleaseEvidenceKey.buildUploadID) == sealed.buildUploadID,
            try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string("group_visibility") == "visible"
        else {
            throw ReleaseJournalError(issues: [
                "TestFlight distribution evidence must preserve exact build identity and prove visibility"
            ])
        }
        let audience: ReleasePlan.TestFlightIntent.BetaGroup.Audience =
            step.id == "distribute-internal-testflight" ? .internal : .external
        let targets = plan.testFlight.groups.filter { $0.audience == audience }
        let expectedIDs = JSONValue.array(targets.map { .string($0.id) })
        let expectedModes = JSONValue.object(
            Dictionary(uniqueKeysWithValues: targets.map {
                ($0.id, .string($0.distribution.rawValue))
            })
        )
        guard event.evidence["group_ids"] == expectedIDs,
            event.evidence["distribution_modes"] == expectedModes
        else {
            throw ReleaseJournalError(issues: [
                "TestFlight distribution group evidence does not match the immutable plan"
            ])
        }
        if audience == .external, try string("beta_review_state") != "APPROVED" {
            throw ReleaseJournalError(issues: [
                "external TestFlight visibility requires APPROVED Beta App Review evidence"
            ])
        }
    }

    private func validateBetaReviewMetadata(against sealed: ReleaseSealedIdentities) throws {
        guard try string(ReleaseEvidenceKey.buildUploadID) == sealed.buildUploadID,
            try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string("planned_review_metadata_hash")
                == CanonicalJSON.sha256(of: plan.testFlight),
            try string("review_metadata_observation") == "nonsecret_fields_matched"
        else {
            throw ReleaseJournalError(issues: [
                "Beta Review metadata success must prove exact identity, plan hash, and read-back equality"
            ])
        }
    }

    private func validateBetaReviewSubmission(against sealed: ReleaseSealedIdentities) throws {
        guard try string(ReleaseEvidenceKey.buildUploadID) == sealed.buildUploadID,
            try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string("beta_review_state") == "APPROVED",
            try !string("beta_review_submission_id").isEmpty,
            // ASC does not always report a date; `BetaReviewEvidence.submittedDateNotReported` is accepted.
            try !string("submitted_at").isEmpty
        else {
            throw ReleaseJournalError(issues: [
                "Beta Review success must prove exact identity, approval, and submission"
            ])
        }
    }

    // MARK: Store metadata authoring
    //
    // Each step seals a write Pellar made itself, so each demands read-back
    // proof: an accepted request does not prove the record holds the intent.

    private func validateAppStoreVersionCreation(sealing sealed: inout ReleaseSealedIdentities) throws {
        let observedVersionID = try string(ReleaseEvidenceKey.appStoreVersionID)
        guard observedVersionID.isEmpty == false,
            try string("marketing_version") == plan.release.marketingVersion,
            try string("platform") == plan.appStore.platform.rawValue,
            // Both origins must stay valid: existing journals record `adopted_existing`
            // for records their own attempt created.
            ["created", "adopted_existing"].contains(try string("version_record_origin"))
        else {
            throw ReleaseJournalError(issues: [
                "App Store version success must prove the exact version identity and whether it was created or adopted"
            ])
        }
        if let bound = sealed.appStoreVersionID, bound != observedVersionID {
            throw ReleaseJournalError(issues: [
                "create-app-store-version App Store version ID changed within the journal"
            ])
        }
        sealed.appStoreVersionID = observedVersionID
    }

    private func validateAppStoreBuildBinding(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        guard try string(ReleaseEvidenceKey.buildUploadID) == sealed.buildUploadID,
            try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string(ReleaseEvidenceKey.appStoreVersionID).isEmpty == false,
            // The read-back build the version points at decides what ships.
            try string("bound_build_id") == sealed.remoteBuildID
        else {
            throw ReleaseJournalError(issues: [
                "App Store build binding success must prove the version points at this exact build"
            ])
        }
    }

    private func validateReleaseSchedule(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        guard try string(ReleaseEvidenceKey.appStoreVersionID).isEmpty == false,
            try string("release_type") == plan.appStore.releasePolicy.ascReleaseType,
            try string("release_type_observation") == "matched"
        else {
            throw ReleaseJournalError(issues: [
                "release schedule success must prove the observed release type matches the plan policy"
            ])
        }
    }

    private func validateLocalizations(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        guard try string(ReleaseEvidenceKey.appStoreVersionID).isEmpty == false,
            try string("planned_localization_hash")
                == CanonicalJSON.sha256(of: plan.appStore.localizations),
            try string("localization_observation") == "matched"
        else {
            throw ReleaseJournalError(issues: [
                "localization sync success must prove plan hash and read-back equality"
            ])
        }
    }

    private func validateScreenshots(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        // Apple reports per-asset failures in `assetDeliveryState` instead of failing
        // the write, so read-back equality alone does not prove a usable set.
        guard try string(ReleaseEvidenceKey.appStoreVersionID).isEmpty == false,
            try string("planned_screenshot_hash")
                == CanonicalJSON.sha256(of: plan.appStore.screenshots),
            try string("screenshot_observation") == "matched",
            try string("screenshot_delivery_state") == "all_complete"
        else {
            throw ReleaseJournalError(issues: [
                "screenshot sync success must prove plan hash, read-back equality, and COMPLETE delivery for every asset"
            ])
        }
    }

    private func validateListing() throws {
        guard try string("listing_locales")
                == plan.appStore.listing.map(\.locale).sorted().joined(separator: ","),
            try string("planned_listing_hash")
                == CanonicalJSON.sha256(of: plan.appStore.listing),
            try string("listing_observation") == "matched"
        else {
            throw ReleaseJournalError(issues: [
                "listing sync success must prove plan hash and read-back equality"
            ])
        }
    }

    private func validateReviewDetail(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        guard try string(ReleaseEvidenceKey.appStoreVersionID).isEmpty == false,
            // The demo password is never read back and never enters evidence.
            try string("review_detail_observation") == "nonsecret_fields_matched"
        else {
            throw ReleaseJournalError(issues: [
                "App Store review detail success must prove non-secret read-back equality"
            ])
        }
    }

    private func validateExportCompliance(against sealed: ReleaseSealedIdentities) throws {
        guard try string(ReleaseEvidenceKey.buildUploadID) == sealed.buildUploadID,
            try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            // Anchored to the plan: this declaration is a legal statement, so a seal
            // of "true" must never satisfy a plan that declares `false`.
            try string("uses_non_exempt_encryption")
                == (plan.appStore.usesNonExemptEncryption == true ? "true" : "false"),
            try string("export_compliance_observation") == "matched"
        else {
            throw ReleaseJournalError(issues: [
                "export compliance success must prove the declared value was read back"
            ])
        }
    }

    private func validatePhasedRelease(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        guard try string(ReleaseEvidenceKey.appStoreVersionID).isEmpty == false,
            // Seal the category, not the live state: a rollout moves on its own and
            // may be paused, so a live seal would wedge a healthy release.
            try string("phased_release_state") == "CONFIGURED_BY_PLAN",
            try string("phased_release_observation") == "matched"
        else {
            throw ReleaseJournalError(issues: [
                "configure-phased-release success must record the planned phased release as matched"
            ])
        }
    }

    // MARK: App Store submission

    private func validateReadiness(sealing sealed: inout ReleaseSealedIdentities) throws {
        let readinessVersionID = try string(ReleaseEvidenceKey.appStoreVersionID)
        if let bound = sealed.appStoreVersionID, readinessVersionID != bound {
            throw ReleaseJournalError(issues: [
                "readiness App Store version ID must match the identity sealed earlier in this journal"
            ])
        }
        if sealed.appStoreVersionID == nil { sealed.appStoreVersionID = readinessVersionID }
        guard try string(ReleaseEvidenceKey.buildUploadID) == sealed.buildUploadID,
            try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string("platform") == plan.appStore.platform.rawValue,
            try string("marketing_version") == plan.release.marketingVersion,
            ReleasePlan.preparableAppStoreVersionStates
                .contains(try string("app_version_state")),
            try !string(ReleaseEvidenceKey.appStoreVersionID).isEmpty,
            try !string("readiness_snapshot_hash").isEmpty,
            (plan.remoteBuild == nil ? ["distribute-internal-testflight", "submit-beta-review"] : ["adopt-remote-build"]).contains(
                try string("testflight_terminal_step_id")
            ),
            try !string("testflight_terminal_evidence_hash").isEmpty,
            event.evidence["readiness_blockers"] == .array([])
        else { throw ReleaseJournalError(issues: ["App Store readiness success must preserve exact version/build and contain zero blockers"]) }
    }

    private func validateBlockingSubmissionCancellation(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        let observation = try string("blocking_review_submission_observation")
        switch observation {
        case "none_blocking":
            // An explicit sentinel keeps "nothing to cancel" distinct from a missing record.
            guard try string("blocking_review_submission_id") == "none" else {
                throw ReleaseJournalError(issues: [
                    "cancel-blocking-review-submission with nothing to cancel must record the sentinel ID"
                ])
            }
        case "canceled":
            guard try !string("blocking_review_submission_id").isEmpty,
                try string("blocking_review_submission_id") != "none",
                try !string("authorization_id").isEmpty
            else {
                throw ReleaseJournalError(issues: [
                    "cancelling a blocking review submission must record the exact submission ID and its authorization"
                ])
            }
        default:
            throw ReleaseJournalError(issues: [
                "cancel-blocking-review-submission observation must be none_blocking or canceled"
            ])
        }
    }

    private func validateReviewSubmissionCreation(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        guard try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try !string(ReleaseEvidenceKey.appStoreVersionID).isEmpty,
            try !string("review_submission_id").isEmpty,
            try !string("authorization_id").isEmpty,
            try !string("authorization_at").isEmpty,
            try !string("readiness_snapshot_hash").isEmpty,
            try !string("testflight_terminal_evidence_hash").isEmpty
        else { throw ReleaseJournalError(issues: ["review submission create success requires exact identities and independent authorization evidence"]) }
    }

    private func validateReviewSubmissionItem(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        let version = try string("app_version_state")
        let item = try string("review_submission_item_state")
        let validPair: Bool
        if let origin = event.evidence["review_submission_item_origin"] {
            validPair = (origin == "outside_pellar" || origin == "unattributed")
                && plan.matchesRecoveredReview(event.evidence)
        } else {
            validPair = ReleasePlan.preparableAppStoreVersionStates.contains(version)
                && ReleasePlan.submittableReviewItemStates.contains(item)
        }
        guard try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID, validPair,
            try string("review_submission_id") == sealed.reviewSubmissionID,
            try !string("review_submission_item_id").isEmpty,
            try !string("authorization_id").isEmpty,
            try !string("readiness_snapshot_hash").isEmpty,
            try !string("testflight_terminal_evidence_hash").isEmpty
        else { throw ReleaseJournalError(issues: ["review item success must read back an exact submittable item/version under authorization"]) }
    }

    private func validateAppStoreReviewSubmission(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        if let origin = event.evidence["review_submission_origin"],
           (origin != "outside_pellar" && origin != "unattributed") || !plan.matchesRecoveredReview(event.evidence) {
            throw ReleaseJournalError(issues: ["recovered submission requires a current dated review and matching item, version and release policy"])
        }
        guard try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string("review_submission_id") == sealed.reviewSubmissionID,
            try string("review_submission_item_id") == sealed.reviewItemID,
            try !string("submitted_date").isEmpty,
            // UNRESOLVED_ISSUES has not reached Apple, whatever date it carries from a
            // rejected attempt; sealing it would be a false success.
            try string("review_submission_state") != "UNRESOLVED_ISSUES",
            try !string("authorization_id").isEmpty,
            try !string("readiness_snapshot_hash").isEmpty,
            try !string("testflight_terminal_evidence_hash").isEmpty
        else { throw ReleaseJournalError(issues: ["App Store submit success requires a submission Apple is actually looking at, plus per-write authorization evidence"]) }
    }

    private func validateAppStoreReviewApproval(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        if let origin = event.evidence["review_resubmission_origin"] {
            guard origin == "outside_pellar",
                  let first = sealed.reviewSubmittedDate.flatMap(GrantWindow.timestamp),
                  let later = GrantWindow.timestamp(try string("submitted_date")), later > first,
                  event.evidence["release_type"] == .string(plan.appStore.releasePolicy.ascReleaseType),
                  event.evidence["review_submission_state"] == "COMPLETE",
                  ["APPROVED", "ACCEPTED"].contains(try string("review_submission_item_state")),
                  ["PENDING_DEVELOPER_RELEASE", "PENDING_APPLE_RELEASE", "PROCESSING_FOR_DISTRIBUTION", "READY_FOR_DISTRIBUTION"]
                    .contains(try string("app_version_state")) else {
                throw ReleaseJournalError(issues: ["resubmission approval requires a later dated, completed review of the same item"])
            }
        }
        guard try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string("review_submission_id") == sealed.reviewSubmissionID,
            try string("review_submission_item_id") == sealed.reviewItemID,
            try string("review_approved_evidence") == "exact_item_and_version_state"
        else { throw ReleaseJournalError(issues: ["App Store review success must keep submission/item/version states separate and prove approval"]) }
    }

    private func validateReleaseRequest(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        let correlation = try string("release_request_correlation")
        if correlation == "already_released", event.evidence["authorization_id"] == .null {
            guard try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
                  try string("review_submission_id") == sealed.reviewSubmissionID,
                  event.evidence["app_version_state"] == "READY_FOR_DISTRIBUTION",
                  event.evidence["release_type"] == "MANUAL",
                  event.evidence["release_policy"] == "manual",
                  event.evidence["release_request_id"] == .null,
                  event.evidence["authorization_at"] == .null,
                  event.evidence["release_side_effects_acknowledged"] == false else {
                throw ReleaseJournalError(issues: ["an external manual release requires the approved version and no Pellar request or authorization"])
            }
            return
        }
        let requestIDValid: Bool
        if correlation == "exact_release_request_id" {
            if case .string(let requestID)? = event.evidence["release_request_id"] {
                requestIDValid = !requestID.isEmpty
            } else {
                requestIDValid = false
            }
        } else {
            requestIDValid = correlation == "exact_version_state_transition"
                || correlation == "already_released"
            if event.evidence["release_request_id"] != .null { throw ReleaseJournalError(issues: ["state-only release correlation must keep release_request_id null"]) }
        }
        guard requestIDValid,
            try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string("release_policy") == "manual",
            event.evidence["release_side_effects_acknowledged"] == .bool(true),
            try !string("authorization_id").isEmpty,
            try !string("authorization_at").isEmpty
        else { throw ReleaseJournalError(issues: ["manual release success requires separate side-effects authorization and honest correlation"]) }
    }

    private func validateReleaseCompletion(against sealed: ReleaseSealedIdentities) throws {
        try requireSealedAppStoreVersionID(sealed.appStoreVersionID)
        guard try string(ReleaseEvidenceKey.remoteBuildID) == sealed.remoteBuildID,
            try string("app_version_state") == "READY_FOR_DISTRIBUTION",
            try string("released_evidence") == "exact_ready_for_distribution"
        else { throw ReleaseJournalError(issues: ["release completion requires exact READY_FOR_DISTRIBUTION AppStoreVersion state"]) }
    }
}
