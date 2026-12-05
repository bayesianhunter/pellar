import CryptoKit
import CoreFoundation
import Foundation
public enum ReleasePlanFactory {
    public static func create(from draft: ReleasePlanDraft) throws -> ReleasePlan {
        try create(from: draft, predecessor: nil)
    }

    /// Creates a plan, optionally promoting one sealed predecessor run. Callers
    /// derive `predecessor` with `PromotionPredecessorFactory`, never from draft content.
    public static func create(
        from draft: ReleasePlanDraft,
        predecessor: ReleasePlan.PromotionPredecessor?,
        remoteBuild: RemoteBuildReference? = nil
    ) throws -> ReleasePlan {
        // Programmatic callers bypass ReleasePlanFile.decodeDraft, so scan here too.
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: draft))
        var draftIssues = validateDraft(draft, predecessor: predecessor, remoteBuild: remoteBuild)
        draftIssues += screenshotIssues(in: draft.appStore.screenshots)
        draftIssues += unwrittenContentIssues(in: draft)
        draftIssues += reviewLoginIssues(in: draft)
        draftIssues += draft.crashSymbols?.issues ?? []
        if draft.crashSymbols != nil, predecessor != nil || remoteBuild != nil {
            // A promotion has no local artifact; its build met the gate in the predecessor run.
            draftIssues.append("crashSymbols cannot be combined with a promotion predecessor")
        }
        if let predecessor {
            try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: predecessor))
            draftIssues += validatePredecessor(predecessor)
        }
        draftIssues += remoteBuildIssues(remoteBuild, draft: draft, predecessor: predecessor)
        guard draftIssues.isEmpty else { throw ReleasePlanValidationError(issues: draftIssues) }
        let steps = canonicalSteps(
            testFlight: draft.testFlight,
            appStore: draft.appStore,
            predecessor: predecessor,
            crashSymbols: draft.crashSymbols, remoteBuild: remoteBuild
        )
        let unsigned = UnsignedPlan(
            schemaVersion: draft.schemaVersion,
            createdAt: draft.createdAt,
            app: draft.app,
            release: draft.release,
            build: draft.build,
            archive: draft.archive,
            export: draft.export,
            source: draft.source,
            artifact: draft.artifact,
            testFlight: draft.testFlight,
            appStore: draft.appStore,
            predecessor: predecessor,
            crashSymbols: draft.crashSymbols, remoteBuild: remoteBuild,
            steps: steps,
        )
        let hash = try CanonicalJSON.sha256(of: unsigned)
        let plan = ReleasePlan(
            schemaVersion: unsigned.schemaVersion,
            planHash: hash,
            createdAt: unsigned.createdAt,
            app: unsigned.app,
            release: unsigned.release,
            build: unsigned.build,
            archive: unsigned.archive,
            export: unsigned.export,
            source: unsigned.source,
            artifact: unsigned.artifact,
            testFlight: unsigned.testFlight,
            appStore: unsigned.appStore,
            predecessor: unsigned.predecessor,
            crashSymbols: unsigned.crashSymbols, remoteBuild: unsigned.remoteBuild,
            steps: unsigned.steps,
        )
        try validate(plan)
        return plan
    }

    public static func validate(_ plan: ReleasePlan) throws {
        // Codable lets callers build a plan without ReleasePlanFile, so this is a complete trust boundary.
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: plan))
        var issues = validateDraft(
            ReleasePlanDraft(sealed: plan),
            predecessor: plan.predecessor, remoteBuild: plan.remoteBuild
        )
        issues += plan.crashSymbols?.issues ?? []
        issues += remoteBuildIssues(plan.remoteBuild, draft: .init(createdAt: plan.createdAt, app: plan.app, release: plan.release, build: plan.build, archive: plan.archive, export: plan.export, source: plan.source, artifact: plan.artifact, testFlight: plan.testFlight, appStore: plan.appStore, crashSymbols: plan.crashSymbols), predecessor: plan.predecessor)
        if let predecessor = plan.predecessor {
            issues += validatePredecessor(predecessor)
            if predecessor.planHash == plan.planHash {
                issues.append("predecessor.planHash must reference a different, earlier plan")
            }
        }
        let expectedSteps = canonicalSteps(
            testFlight: plan.testFlight,
            appStore: plan.appStore,
            predecessor: plan.predecessor,
            crashSymbols: plan.crashSymbols, remoteBuild: plan.remoteBuild
        )
        if plan.steps != expectedSteps {
            issues.append("steps do not match the canonical taxonomy")
        }
        let unsigned = UnsignedPlan(plan: plan)
        let expectedHash = try CanonicalJSON.sha256(of: unsigned)
        if plan.planHash != expectedHash {
            issues.append("planHash does not match canonical plan content")
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }

    private static func remoteBuildIssues(_ remote: RemoteBuildReference?, draft: ReleasePlanDraft,
                                          predecessor: ReleasePlan.PromotionPredecessor?) -> [String] {
        guard let remote else { return [] }
        var issues = remote.issues(app: draft.app, release: draft.release, platform: draft.appStore.platform.rawValue)
        if predecessor != nil || draft.crashSymbols != nil { issues.append("remote build selection cannot claim a predecessor or local symbol validation") }
        if draft.appStore.submission != .submit || draft.testFlight.betaReviewIntent != .none || !draft.testFlight.groups.isEmpty {
            issues.append("remote build selection is an App Store submission path, not a TestFlight delivery")
        }
        if !draft.appStore.readiness.manualGates.contains(.remoteBuildProvenanceAccepted) {
            issues.append("remote build selection requires explicit acknowledgement of unobserved source/artifact provenance")
        }
        return issues
    }

    /// Authored content composes steps only under authoring plus submission;
    /// otherwise no step would write it. Checked at creation only, so sealed plans
    /// stay readable.
    static func unwrittenContentIssues(in draft: ReleasePlanDraft) -> [String] {
        let authoredFields = [
            ("screenshots", !draft.appStore.screenshots.isEmpty),
            ("localizations", !draft.appStore.localizations.isEmpty),
            ("listing", !draft.appStore.listing.isEmpty),
        ].filter(\.1).map { "appStore." + $0.0 }
        guard !authoredFields.isEmpty,
              draft.appStore.metadataAuthoring != .enabled || draft.appStore.submission != .submit else { return [] }
        return ["\(authoredFields.joined(separator: ", ")) requires metadataAuthoring enabled and submission submit; otherwise no step would write it"]
    }

    static func validateDraftInputShape(_ draft: ReleasePlanDraft) throws {
        let issues = screenshotIssues(in: draft.appStore.screenshots)
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }

    public static func canonicalSteps(
        testFlight: ReleasePlan.TestFlightIntent,
        appStore: ReleasePlan.AppStoreIntent = .init(),
        predecessor: ReleasePlan.PromotionPredecessor? = nil,
        crashSymbols: ReleasePlan.CrashSymbolsRequirement? = nil,
        remoteBuild: RemoteBuildReference? = nil
    ) -> [ReleasePlan.ReleaseStep] {
        if let remoteBuild {
            return [.init(id: "adopt-remote-build", kind: .adoptRemoteBuild, irreversible: false,
                          advisoryPreconditions: ["exact_remote_build_selected"], advisoryPostcondition: "remote_build_selection_verified",
                          requiredEvidence: remoteBuild.evidence.keys.sorted())]
                + appStoreSteps(appStore: appStore, remoteBuildPostcondition: "remote_build_selection_verified").map { step in
                    .init(id: step.id, kind: step.kind, irreversible: step.irreversible, advisoryPreconditions: step.advisoryPreconditions, advisoryPostcondition: step.advisoryPostcondition, requiredEvidence: step.requiredEvidence.filter { $0 != ReleaseEvidenceKey.buildUploadID })
                }
        }
        if predecessor != nil {
            return promotionSteps(testFlight: testFlight, appStore: appStore)
        }
        var steps: [ReleasePlan.ReleaseStep] = [
            .init(
                id: "archive",
                kind: .archive,
                irreversible: false,
                advisoryPreconditions: ["source_clean", "source_commit_matches_plan"],
                advisoryPostcondition: "archive_created_or_prebuilt_adoption_selected",
                requiredEvidence: ["execution_path", "source_commit", "plan_hash"]
            ),
            .init(
                id: "export",
                kind: .export,
                irreversible: false,
                advisoryPreconditions: ["archive_created_or_prebuilt_adoption_selected"],
                advisoryPostcondition: "artifact_exported_or_prebuilt_adoption_confirmed",
                requiredEvidence: ["execution_path", "artifact_path", "plan_hash"]
            ),
            .init(
                id: "validate-artifact",
                kind: .validateArtifact,
                irreversible: false,
                advisoryPreconditions: ["artifact_exported_or_prebuilt_adoption_confirmed"],
                advisoryPostcondition: "artifact_fingerprint_bound_to_plan",
                requiredEvidence: ReleaseArtifactFingerprint.evidenceKeys
                    + (crashSymbols == nil
                        ? [] : ReleasePlan.CrashSymbolsRequirement.evidenceKeys)
            ),
            .init(
                id: "upload",
                kind: .upload,
                irreversible: true,
                advisoryPreconditions: ["artifact_fingerprint_bound_to_plan"],
                advisoryPostcondition: "build_upload_correlated_to_authorized_attempt",
                requiredEvidence: [
                    ReleaseEvidenceKey.buildUploadID, "correlation_strength", "remote_identity_kind",
                ]
            ),
            .init(
                id: "wait-for-build-processing",
                kind: .waitForBuildProcessing,
                irreversible: false,
                advisoryPreconditions: ["build_upload_correlated_to_authorized_attempt"],
                advisoryPostcondition: "remote_build_processing_is_valid",
                requiredEvidence: [
                    ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID, "processing_state", "observed_at",
                ]
            ),
        ]
        steps.append(
            contentsOf: testFlightSteps(
                testFlight: testFlight,
                remoteBuildPostcondition: "remote_build_processing_is_valid"
            )
        )
        steps.append(
            contentsOf: appStoreSteps(
                appStore: appStore,
                remoteBuildPostcondition: "remote_build_processing_is_valid"
            )
        )
        return steps
    }

    /// Post-upload promotion taxonomy. It has no build or upload step, so a
    /// promotion can never produce a new binary; it may still submit the adopted
    /// build to App Store review.
    private static func promotionSteps(
        testFlight: ReleasePlan.TestFlightIntent,
        appStore: ReleasePlan.AppStoreIntent
    ) -> [ReleasePlan.ReleaseStep] {
        var steps: [ReleasePlan.ReleaseStep] = [
            .init(
                id: "adopt-predecessor-build",
                kind: .adoptPredecessorBuild,
                irreversible: false,
                advisoryPreconditions: [
                    "predecessor_run_evidence_sealed", "predecessor_identity_matches_plan",
                ],
                advisoryPostcondition: "predecessor_build_identity_verified",
                requiredEvidence: ReleasePlan.PromotionPredecessor.evidenceKeys
            )
        ]
        steps.append(
            contentsOf: testFlightSteps(
                testFlight: testFlight,
                remoteBuildPostcondition: "predecessor_build_identity_verified"
            )
        )
        steps.append(
            contentsOf: appStoreSteps(
                appStore: appStore,
                remoteBuildPostcondition: "predecessor_build_identity_verified"
            )
        )
        return steps
    }

    /// The App Store tail, shared by every taxonomy so a promotion keeps a full
    /// run's journal semantics. Only the predecessor postcondition name differs.
    private static func appStoreSteps(
        appStore: ReleasePlan.AppStoreIntent,
        remoteBuildPostcondition: String
    ) -> [ReleasePlan.ReleaseStep] {
        var steps: [ReleasePlan.ReleaseStep] = []
        if appStore.submission == .submit, appStore.metadataAuthoring == .enabled {
            // Authoring runs before readiness, which must observe what these steps write.
            // Each content step is composed only when the plan authors that content.
            steps.append(contentsOf: [
                .init(
                    id: "create-app-store-version", kind: .createAppStoreVersion,
                    irreversible: false,
                    advisoryPreconditions: [remoteBuildPostcondition],
                    advisoryPostcondition: "exact_app_store_version_record_exists",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, "marketing_version", "platform",
                        "version_record_origin",
                    ]
                ),
                .init(
                    id: "bind-app-store-build", kind: .bindAppStoreBuild,
                    // It changes which binary a submission would carry.
                    irreversible: true,
                    advisoryPreconditions: ["exact_app_store_version_record_exists"],
                    advisoryPostcondition: "exact_app_store_version_points_at_this_build",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID,
                        "bound_build_id",
                    ]
                ),
                .init(
                    id: "set-export-compliance", kind: .setExportCompliance,
                    irreversible: true,
                    advisoryPreconditions: ["exact_app_store_version_points_at_this_build"],
                    advisoryPostcondition: "export_compliance_declared",
                    requiredEvidence: [
                        ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID, "uses_non_exempt_encryption",
                        "export_compliance_observation",
                    ]
                ),
                .init(
                    id: "set-app-store-release-schedule", kind: .setAppStoreReleaseSchedule,
                    irreversible: false,
                    advisoryPreconditions: ["exact_app_store_version_record_exists"],
                    advisoryPostcondition: "release_schedule_matches_plan_policy",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, "release_type", "release_type_observation",
                    ]
                ),
            ])
            if !appStore.localizations.isEmpty {
                steps.append(.init(
                    id: "sync-app-store-localizations", kind: .syncAppStoreLocalizations,
                    irreversible: true,
                    advisoryPreconditions: ["exact_app_store_version_record_exists"],
                    advisoryPostcondition: "store_copy_matches_sealed_plan",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, "planned_localization_hash",
                        "localization_observation",
                    ]
                ))
            }
            if !appStore.screenshots.isEmpty {
                steps.append(.init(
                    id: "sync-app-store-screenshots", kind: .syncAppStoreScreenshots,
                    irreversible: true,
                    advisoryPreconditions: ["exact_app_store_version_record_exists"],
                    advisoryPostcondition: "screenshots_match_sealed_plan",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, "planned_screenshot_hash",
                        "screenshot_observation", "screenshot_delivery_state",
                    ]
                ))
            }
            if !appStore.listing.isEmpty {
                steps.append(.init(
                    id: "sync-app-store-listing", kind: .syncAppStoreListing,
                    irreversible: true,
                    // App Store Connect exposes an editable app info only while a version is being prepared.
                    advisoryPreconditions: ["exact_app_store_version_record_exists"],
                    advisoryPostcondition: "listing_matches_sealed_plan",
                    requiredEvidence: [
                        "listing_locales", "planned_listing_hash",
                        "listing_observation",
                    ]
                ))
            }
            if appStore.readiness.reviewDetailRequired {
                steps.append(.init(
                    id: "sync-app-store-review-detail", kind: .syncAppStoreReviewDetail,
                    irreversible: true,
                    advisoryPreconditions: ["exact_app_store_version_record_exists"],
                    advisoryPostcondition: "app_store_review_detail_matches_plan",
                    requiredEvidence: [ReleaseEvidenceKey.appStoreVersionID, "review_detail_observation"]
                ))
            }
            if appStore.phasedRelease == .requireConfigured {
                steps.append(.init(
                    id: "configure-phased-release", kind: .configurePhasedRelease,
                    irreversible: false,
                    advisoryPreconditions: ["exact_app_store_version_record_exists"],
                    advisoryPostcondition: "phased_release_configured",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, "phased_release_state",
                        "phased_release_observation",
                    ]
                ))
            }
        }
        if appStore.submission == .submit {
            steps.append(contentsOf: [
                .init(
                    id: "check-app-store-readiness", kind: .checkAppStoreReadiness,
                    irreversible: false,
                    advisoryPreconditions: [remoteBuildPostcondition],
                    advisoryPostcondition: "exact_app_store_version_is_ready_for_submission",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, ReleaseEvidenceKey.remoteBuildID, "platform",
                        "marketing_version", "app_version_state", "release_type",
                        "phased_release_state", "readiness_snapshot_hash",
                        "readiness_blockers", "manual_gates",
                        "testflight_terminal_step_id", "testflight_terminal_evidence_hash",
                    ]
                ),
                // A rejected submission keeps holding its version, and App Store Connect
                // answers 409 when the version is added to a second submission.
                // Cancelling it is irreversible, so it is its own step with its own
                // grant. Usually nothing blocks and the step is a no-op.
                .init(
                    id: "cancel-blocking-review-submission",
                    kind: .cancelBlockingReviewSubmission, irreversible: true,
                    advisoryPreconditions: ["exact_app_store_version_is_ready_for_submission"],
                    advisoryPostcondition: "no_other_review_submission_holds_this_version",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, "blocking_review_submission_id",
                        "blocking_review_submission_observation",
                    ]
                ),
                .init(
                    id: "create-app-store-review-submission",
                    kind: .createAppStoreReviewSubmission, irreversible: true,
                    advisoryPreconditions: [
                        "exact_app_store_version_is_ready_for_submission",
                        "manual_gates_acknowledged", "independent_submit_authorization",
                    ],
                    advisoryPostcondition: "exact_review_submission_exists",
                    requiredEvidence: [
                        "review_submission_id", ReleaseEvidenceKey.appStoreVersionID, ReleaseEvidenceKey.remoteBuildID,
                        "review_submission_state", "authorization_id", "authorization_at",
                        "readiness_snapshot_hash", "testflight_terminal_step_id",
                        "testflight_terminal_evidence_hash",
                    ]
                ),
                .init(
                    id: "add-app-store-review-submission-item",
                    kind: .addAppStoreReviewSubmissionItem, irreversible: true,
                    advisoryPreconditions: ["exact_review_submission_exists"],
                    advisoryPostcondition: "exact_app_store_version_is_review_submission_item",
                    requiredEvidence: [
                        "review_submission_id", "review_submission_item_id",
                        ReleaseEvidenceKey.appStoreVersionID, ReleaseEvidenceKey.remoteBuildID,
                        "review_submission_item_state", "app_version_state",
                        "authorization_id", "authorization_at", "readiness_snapshot_hash",
                        "testflight_terminal_step_id", "testflight_terminal_evidence_hash",
                    ]
                ),
                .init(
                    id: "submit-app-store-review", kind: .submitAppStoreReview,
                    irreversible: true,
                    advisoryPreconditions: ["exact_app_store_version_is_review_submission_item"],
                    advisoryPostcondition: "review_submission_has_submitted_date",
                    requiredEvidence: [
                        "review_submission_id", "review_submission_item_id",
                        ReleaseEvidenceKey.appStoreVersionID, ReleaseEvidenceKey.remoteBuildID, "submitted_date",
                        "review_submission_state", "authorization_id", "authorization_at",
                        "readiness_snapshot_hash", "testflight_terminal_step_id",
                        "testflight_terminal_evidence_hash",
                    ]
                ),
                .init(
                    id: "monitor-app-store-review", kind: .monitorAppStoreReview,
                    irreversible: false,
                    advisoryPreconditions: ["review_submission_has_submitted_date"],
                    advisoryPostcondition: "app_store_review_is_approved",
                    requiredEvidence: [
                        "review_submission_id", "review_submission_item_id",
                        ReleaseEvidenceKey.appStoreVersionID, "review_submission_state",
                        "review_submission_item_state", "app_version_state",
                        "review_approved_evidence",
                    ]
                ),
            ])
            if appStore.releasePolicy == .manual {
                steps.append(.init(
                    id: "request-app-store-release", kind: .requestAppStoreRelease,
                    irreversible: true,
                    advisoryPreconditions: [
                        "app_store_review_is_approved", "pending_developer_release",
                        "independent_irreversible_release_authorization",
                    ],
                    advisoryPostcondition: "manual_release_request_was_accepted_or_release_completed",
                    requiredEvidence: [
                        ReleaseEvidenceKey.appStoreVersionID, ReleaseEvidenceKey.remoteBuildID, "review_submission_id",
                        "release_request_id", "release_request_correlation",
                        "release_side_effects_acknowledged", "release_policy",
                        "authorization_id", "authorization_at",
                    ]
                ))
            }
            steps.append(.init(
                id: "monitor-app-store-release", kind: .monitorAppStoreRelease,
                irreversible: false,
                advisoryPreconditions: appStore.releasePolicy == .manual
                    ? ["manual_release_request_was_accepted_or_release_completed"]
                    : ["app_store_review_is_approved"],
                advisoryPostcondition: "app_store_version_is_ready_for_distribution",
                requiredEvidence: [
                    ReleaseEvidenceKey.appStoreVersionID, ReleaseEvidenceKey.remoteBuildID, "app_version_state",
                    "release_policy", "phased_release_state", "released_evidence",
                ]
            ))
        }
        return steps
    }

    /// The TestFlight tail, shared by every taxonomy like `appStoreSteps`.
    private static func testFlightSteps(
        testFlight: ReleasePlan.TestFlightIntent,
        remoteBuildPostcondition: String
    ) -> [ReleasePlan.ReleaseStep] {
        var steps: [ReleasePlan.ReleaseStep] = []
        if testFlight.groups.contains(where: { $0.audience == .internal }) {
            steps.append(.init(
                id: "distribute-internal-testflight",
                kind: .distributeTestFlight,
                irreversible: true,
                advisoryPreconditions: [remoteBuildPostcondition, "internal_group_ids_unambiguous"],
                advisoryPostcondition: "build_visible_to_every_planned_internal_group",
                requiredEvidence: [
                    ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID, "group_ids", "group_visibility",
                    "distribution_modes",
                ]
            ))
        }
        if testFlight.betaReviewIntent == .submit {
            steps.append(
                .init(
                    id: "sync-beta-review-metadata",
                    kind: .syncBetaReviewMetadata,
                    irreversible: true,
                    advisoryPreconditions: [
                        remoteBuildPostcondition,
                        "beta_review_metadata_complete",
                        "what_to_test_copy_explicitly_confirmed",
                        "runtime_demo_login_verified",
                    ],
                    advisoryPostcondition: "beta_review_metadata_matches_plan",
                    requiredEvidence: [
                        ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID,
                        "planned_review_metadata_hash", "review_metadata_observation",
                    ]
                )
            )
            steps.append(
                .init(
                    id: "submit-beta-review",
                    kind: .submitBetaReview,
                    irreversible: true,
                    advisoryPreconditions: [
                        remoteBuildPostcondition, "beta_review_metadata_matches_plan",
                        "beta_app_localization_descriptions_present",
                    ],
                    advisoryPostcondition: "beta_review_is_approved",
                    requiredEvidence: [
                        ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID, "beta_review_submission_id",
                        "beta_review_state", "submitted_at",
                    ]
                )
            )
        }
        if testFlight.groups.contains(where: { $0.audience == .external }) {
            steps.append(.init(
                id: "distribute-testflight",
                kind: .distributeTestFlight,
                irreversible: true,
                advisoryPreconditions: ["beta_review_approved", "external_group_ids_unambiguous"],
                advisoryPostcondition: "build_visible_to_every_planned_external_group",
                requiredEvidence: [
                    ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID, "group_ids", "group_visibility",
                    "distribution_modes", "beta_review_state",
                ]
            ))
        }
        return steps
    }

    private static func validatePredecessor(
        _ predecessor: ReleasePlan.PromotionPredecessor
    ) -> [String] {
        var issues: [String] = []
        if let terminal = predecessor.testFlightTerminal {
            if terminal.buildUploadID != predecessor.buildUploadID
                || terminal.buildID != predecessor.buildID
            {
                issues.append(
                    "predecessor.testFlightTerminal must name the same build as the predecessor"
                )
            }
            // The journal and the submission authorization accept only these IDs.
            if !PromotionPredecessorFactory.recognisedTerminalStepIDs.contains(terminal.stepID) {
                issues.append(
                    "predecessor.testFlightTerminal.stepID must be a recognized TestFlight terminal step"
                )
            }
        }
        for (name, value) in [
            ("planHash", predecessor.planHash),
            ("evidenceSHA256", predecessor.evidenceSHA256),
            ("artifactSHA256", predecessor.artifactSHA256),
        ] + (predecessor.testFlightTerminal.map {
            [("testFlightTerminal.evidenceSHA256", $0.evidenceSHA256)]
        } ?? []) where value.count != 64 || value != value.lowercased()
            || !value.allSatisfy(\.isHexDigit)
        {
            issues.append("predecessor.\(name) must be a canonical lowercase SHA-256")
        }
        if UUID(uuidString: predecessor.runID)?.uuidString.lowercased() != predecessor.runID {
            issues.append("predecessor.runID must be a canonical lowercase UUID")
        }
        for (name, value) in [
            ("stepID", predecessor.stepID),
            ("buildUploadID", predecessor.buildUploadID),
            ("buildID", predecessor.buildID),
        ] where value.trimmingCharacters(in: .whitespacesAndNewlines) != value || value.isEmpty {
            issues.append("predecessor.\(name) must be an exact trimmed non-empty identifier")
        }
        return issues
    }

    static func reviewAccessIssues(_ access: ReleasePlan.TestFlightIntent.ReviewAccess, prefix: String = "") -> [String] {
        var issues: [String] = []
        if access.demoAccountRequired {
            let name = access.demoAccountName ?? ""
            if name.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines) != name {
                issues.append(prefix + "demo account review requires an explicit, trimmed, non-empty demoAccountName")
            }
            guard let locator = access.runtimeLogin else {
                issues.append(prefix + "demo account review requires a typed runtime Keychain locator; use an app-scoped service")
                return issues
            }
            let valid = locator.identifier.count <= 128
                && locator.identifier.range(
                    of: #"^[A-Za-z][A-Za-z0-9_-]*(\.[A-Za-z0-9][A-Za-z0-9_-]*){2,}$"#,
                    options: .regularExpression
                ) != nil
            if !valid {
                issues.append(prefix + "review runtime login locator identifier has an invalid canonical format")
            }
        } else {
            if access.runtimeLogin != nil {
                issues.append(prefix + "review runtime login locator requires demoAccountRequired=true")
            }
            if access.demoAccountName != nil {
                issues.append(prefix + "demoAccountName requires demoAccountRequired=true")
            }
        }
        return issues
    }

    /// The App Store review login gets TestFlight's checks, and one Keychain item
    /// holds one login. Checked at creation only, so sealed plans stay readable.
    static func reviewLoginIssues(in draft: ReleasePlanDraft) -> [String] {
        guard let appStore = draft.appStore.reviewDetail?.access else { return [] }
        var issues = reviewAccessIssues(appStore, prefix: "appStore.reviewDetail.access: ")
        if draft.testFlight.betaReviewIntent == .submit, let testFlight = draft.testFlight.reviewAccess,
           testFlight.demoAccountRequired, appStore.demoAccountRequired,
           testFlight.runtimeLogin == appStore.runtimeLogin, testFlight.demoAccountName != appStore.demoAccountName {
            issues.append("TestFlight and App Store review share one Keychain login item but name different demo accounts")
        }
        return issues
    }

    private static func screenshotIssues(
        in screenshots: [ReleasePlan.AppStoreIntent.ScreenshotSet]
    ) -> [String] {
        var issues: [String] = []
        if screenshots.isEmpty { return issues }

        var targets = Set<String>()
        for (setIndex, screenshot) in screenshots.enumerated() {
            let setPath = "appStore.screenshots[\(setIndex)]"
            for (name, value) in [
                ("locale", screenshot.locale),
                ("displayType", screenshot.displayType),
            ] where value.isEmpty || value.trimmingCharacters(in: .whitespacesAndNewlines) != value {
                issues.append("\(setPath).\(name) must be an exact trimmed non-empty identifier")
            }

            let target = "\(screenshot.locale)\u{001F}\(screenshot.displayType)"
            if !targets.insert(target).inserted {
                issues.append("\(setPath) duplicates an existing locale/displayType target")
            }
            if !(1...10).contains(screenshot.files.count) {
                issues.append("\(setPath).files must contain between one and ten files")
                continue
            }

            var fileNames = Set<String>()
            var paths = Set<String>()
            for (fileIndex, file) in screenshot.files.enumerated() {
                let filePath = "\(setPath).files[\(fileIndex)]"
                if file.fileName.isEmpty
                    || file.fileName.trimmingCharacters(in: .whitespacesAndNewlines) != file.fileName
                {
                    issues.append("\(filePath).fileName must be an exact trimmed non-empty identifier")
                }
                if !fileNames.insert(file.fileName).inserted {
                    issues.append("\(filePath).fileName duplicates another file in the set")
                }
                if !file.path.hasPrefix("/") {
                    issues.append("\(filePath).path must be absolute")
                } else if URL(fileURLWithPath: file.path).standardized.path != file.path {
                    issues.append("\(filePath).path must be normalized without . or .. components")
                }
                if !paths.insert(file.path).inserted {
                    issues.append("\(filePath).path duplicates another file in the set")
                }
                if file.sha256.count != 64
                    || file.sha256 != file.sha256.lowercased()
                    || !file.sha256.allSatisfy(\.isHexDigit)
                {
                    issues.append("\(filePath).sha256 must be a canonical lowercase SHA-256")
                }
            }
        }
        return issues
    }

    private struct UnsignedPlan: Codable, Sendable {
        let schemaVersion: String
        let createdAt: String
        let app: ReleasePlan.AppIdentity
        let release: ReleasePlan.ReleaseIdentity
        let build: ReleasePlan.BuildConfiguration
        let archive: ReleasePlan.ArchiveConfiguration
        let export: ReleasePlan.ExportConfiguration
        let source: ReleasePlan.SourceFingerprint
        let artifact: ReleasePlan.ArtifactExpectation
        let testFlight: ReleasePlan.TestFlightIntent
        let appStore: ReleasePlan.AppStoreIntent
        /// Omitted from canonical JSON when nil, so plans without it keep their hash.
        let predecessor: ReleasePlan.PromotionPredecessor?
        /// Omitted when nil for the same reason as `predecessor`.
        let crashSymbols: ReleasePlan.CrashSymbolsRequirement?
        let remoteBuild: RemoteBuildReference?
        let steps: [ReleasePlan.ReleaseStep]

        init(
            schemaVersion: String,
            createdAt: String,
            app: ReleasePlan.AppIdentity,
            release: ReleasePlan.ReleaseIdentity,
            build: ReleasePlan.BuildConfiguration,
            archive: ReleasePlan.ArchiveConfiguration,
            export: ReleasePlan.ExportConfiguration,
            source: ReleasePlan.SourceFingerprint,
            artifact: ReleasePlan.ArtifactExpectation,
            testFlight: ReleasePlan.TestFlightIntent,
            appStore: ReleasePlan.AppStoreIntent,
            predecessor: ReleasePlan.PromotionPredecessor?,
            crashSymbols: ReleasePlan.CrashSymbolsRequirement?,
            remoteBuild: RemoteBuildReference?,
            steps: [ReleasePlan.ReleaseStep]
        ) {
            self.schemaVersion = schemaVersion
            self.createdAt = createdAt
            self.app = app
            self.release = release
            self.build = build
            self.archive = archive
            self.export = export
            self.source = source
            self.artifact = artifact
            self.testFlight = testFlight
            self.appStore = appStore
            self.predecessor = predecessor
            self.crashSymbols = crashSymbols
            self.remoteBuild = remoteBuild
            self.steps = steps
        }

        init(plan: ReleasePlan) {
            self.init(
                schemaVersion: plan.schemaVersion,
                createdAt: plan.createdAt,
                app: plan.app,
                release: plan.release,
                build: plan.build,
                archive: plan.archive,
                export: plan.export,
                source: plan.source,
                artifact: plan.artifact,
                testFlight: plan.testFlight,
                appStore: plan.appStore,
                predecessor: plan.predecessor,
                crashSymbols: plan.crashSymbols, remoteBuild: plan.remoteBuild,
                steps: plan.steps,
            )
        }
    }
}
