import PellarCore
import Foundation

/// The grants a run still needs, with every binding value the journal already
/// proves. It is a review aid, never an authorization.
public enum ReleaseAuthorizationTemplate {
    public static func entries(
        plan: ReleasePlan, journal: ReleaseJournal, state: ReleaseMachineState
    ) -> [JSONValue] {
        let evidence = SealedEvidence(plan: plan, sealed: state.evidence, latest: state.latestEvidence)
        var entries: [JSONValue] = []
        var coveredActions: Set<ReleaseAuthorizationAction> = []
        for step in plan.steps {
            guard let action = step.kind.authorizationAction else { continue }
            if action == .syncAppStoreListing, state.evidence[step.id] != nil { continue }
            let rule = action.rule
            let stepIDs: [String]
            switch rule.scope {
            case .everyStep:
                guard coveredActions.insert(action).inserted else { continue }
                stepIDs = rule.planStepIDs(in: plan)
            case .singleStep:
                guard !plan.manualBetaGroupIDs(distributionStepID: step.id).isEmpty else { continue }
                stepIDs = [step.id]
            }
            let known = knownBinding(
                action: action, stepIDs: stepIDs, plan: plan, evidence: evidence,
                fingerprint: journal.artifactFingerprint
            )
            let reviewFields = ["authorizationID", "confirmationText", "authorizedAt", "expiresAt"]
                + rule.reviewedBindingKeys(knownBinding: known, plan: plan).map { "binding." + $0 }
            var entry: [String: JSONValue] = [
                "action": .string(action.rawValue),
                "stepIDs": .array(stepIDs.map(JSONValue.string)),
                "knownBinding": .object(known),
                "requiredReviewFields": .array(reviewFields.map(JSONValue.string)),
            ]
            if action == .appStoreSubmission {
                entry["finalStorefrontPreview"] = storefrontPreview(plan: plan, evidence: evidence)
            }
            if action == .archive || action == .export {
                entry["provisioningUpdates"] = .string(XcodeBuildExecutionAdapter.provisioningUpdatesDisclosure)
            }
            entries.append(.object(entry))
        }
        return entries
    }

    /// Evidence per step, preferring what a step sealed over what it last observed.
    private struct SealedEvidence {
        let plan: ReleasePlan
        let sealed: [String: [String: JSONValue]]
        let latest: [String: [String: JSONValue]]

        func value(_ kind: ReleasePlan.StepKind, key: String) -> JSONValue? {
            guard let stepID = plan.steps.first(where: { $0.kind == kind })?.id else { return nil }
            return sealed[stepID]?[key] ?? latest[stepID]?[key]
        }

        /// A promotion adopts the remote build instead of waiting for
        /// processing, so read whichever step this plan has.
        func remoteBuild(_ key: String) -> JSONValue? {
            value(.waitForBuildProcessing, key: key)
                ?? value(.adoptPredecessorBuild, key: key)
                ?? value(.adoptRemoteBuild, key: key)
        }

        /// Unknown until the create step seals it; the template says so rather than inventing one.
        var appStoreVersionID: JSONValue {
            value(.createAppStoreVersion, key: ReleaseEvidenceKey.appStoreVersionID) ?? .null
        }
    }

    /// The `final_storefront_preview` gate's content: the manifest readiness
    /// sealed, shown verbatim beside the copy the plan carried forward.
    private static func storefrontPreview(plan: ReleasePlan, evidence: SealedEvidence) -> JSONValue {
        guard let stepID = plan.steps.first(where: { $0.kind == .checkAppStoreReadiness })?.id else {
            return .null
        }
        let readiness = evidence.sealed[stepID] ?? evidence.latest[stepID] ?? [:]
        let copied: JSONValue = plan.appStore.copyForward
            .flatMap { try? JSONDecoder().decode(JSONValue.self, from: CanonicalJSON.data(for: $0)) } ?? .null
        guard let manifest = readiness["storefront_manifest"] else {
            return .object([
                "source": .string("journal:\(stepID).storefront_manifest"),
                "manifest": .null,
                "copyForward": copied,
                "hint": .string("This readiness seal predates the manifest; re-seal readiness to produce one."),
            ])
        }
        return .object([
            "source": .string("journal:\(stepID).storefront_manifest"),
            "sealed": .bool(evidence.sealed[stepID] != nil),
            "readinessSnapshotHash": readiness["readiness_snapshot_hash"] ?? .null,
            "manifest": manifest,
            "copyForward": copied,
        ])
    }

    private static func sha256(_ value: some Encodable) -> JSONValue {
        (try? CanonicalJSON.sha256(of: value)).map(JSONValue.string) ?? .null
    }

    private static func knownBinding(
        action: ReleaseAuthorizationAction,
        stepIDs: [String],
        plan: ReleasePlan,
        evidence: SealedEvidence,
        fingerprint: ReleaseArtifactFingerprint?
    ) -> [String: JSONValue] {
        let uploadID = evidence.remoteBuild(ReleaseEvidenceKey.buildUploadID) ?? .null
        let buildID = evidence.remoteBuild(ReleaseEvidenceKey.remoteBuildID)
        switch action {
        case .archive, .export: return [:]
        case .createAppStoreVersion:
            return [
                "marketingVersion": .string(plan.release.marketingVersion),
                "platform": .string(plan.appStore.platform.rawValue),
            ]
        case .bindAppStoreBuild:
            return [
                "appStoreVersionID": evidence.appStoreVersionID,
                "buildUploadID": uploadID,
                "buildID": buildID ?? .null,
            ]
        case .syncAppStoreScreenshots:
            return [
                "appStoreVersionID": evidence.appStoreVersionID,
                "screenshotTargets": .array(
                    plan.appStore.screenshots
                        .map { "\($0.locale)/\($0.displayType)" }
                        .sorted()
                        .map(JSONValue.string)
                ),
                "screenshotSHA256": .string(
                    (try? CanonicalJSON.sha256(of: plan.appStore.screenshots)) ?? ""
                ),
            ]
        case .setAppStoreReleaseSchedule:
            return [
                "appStoreVersionID": evidence.appStoreVersionID,
                "releaseType": .string(plan.appStore.releasePolicy.ascReleaseType),
            ]
        case .syncAppStoreLocalizations:
            return [
                "appStoreVersionID": evidence.appStoreVersionID,
                "localizationLocales": .array(plan.appStore.localizations.map(\.locale).sorted().map(JSONValue.string)),
                "metadataSHA256": sha256(plan.appStore.localizations),
            ]
        case .syncAppStoreListing:
            var binding: [String: JSONValue] = [
                "localizationLocales": .array(plan.appStore.listing.map(\.locale).sorted().map(JSONValue.string)),
                "metadataSHA256": sha256(plan.appStore.listing),
            ]
            if plan.appStore.listing.contains(where: { $0.name != nil }) {
                binding["listingTargets"] = evidence.value(.syncAppStoreListing, key: "setting_targets") ?? .null
                binding["listingCreateLocales"] = evidence.value(.syncAppStoreListing, key: "listing_missing_locales") ?? .null
            }
            return binding
        case .syncAppStoreReviewDetail:
            return [
                "appStoreVersionID": evidence.appStoreVersionID,
                "metadataSHA256": sha256(plan.appStore.reviewDetail),
            ]
        case .setExportCompliance:
            // The plan's own declaration, the only value validation accepts.
            return [
                "buildUploadID": uploadID,
                "buildID": buildID ?? .null,
                "usesNonExemptEncryption": plan.appStore.usesNonExemptEncryption.map(JSONValue.bool) ?? .null,
            ]
        case .configurePhasedRelease:
            return ["appStoreVersionID": evidence.appStoreVersionID, "phasedReleaseState": .null]
        case .cancelBlockingReviewSubmission:
            // The blocking submission is discovered remotely: the agent reads it
            // from the step's observation and shows it before it becomes a grant.
            return ["appStoreVersionID": evidence.appStoreVersionID, "reviewSubmissionID": .null]
        case .upload:
            var binding: [String: JSONValue] = [
                "artifactSHA256": fingerprint.map { JSONValue.string($0.sha256) } ?? .null
            ]
            if let reservation = evidence.value(.validateArtifact, key: "xcode_export_build_upload_id") {
                binding["adoptExistingBuildUploadID"] = reservation
            }
            return binding
        case .assignBetaGroups:
            return [
                "buildUploadID": uploadID,
                "buildID": buildID ?? .null,
                "targetIDs": .array(plan.manualBetaGroupIDs(distributionStepID: stepIDs[0]).map(JSONValue.string)),
            ]
        case .submitBetaReview, .syncBetaReviewMetadata:
            let targets: JSONValue
            if case .string(let buildID)? = buildID {
                targets = .array([plan.app.id, buildID].sorted().map(JSONValue.string))
            } else {
                targets = .array([.string(plan.app.id), .null])
            }
            var binding: [String: JSONValue] = [
                "buildUploadID": uploadID,
                "buildID": buildID ?? .null,
                "targetIDs": targets,
            ]
            if action == .syncBetaReviewMetadata {
                binding["metadataSHA256"] = sha256(plan.testFlight)
            }
            return binding
        case .appStoreSubmission:
            let snapshot = evidence.value(.checkAppStoreReadiness, key: "readiness_snapshot")
            let testFlightTerminalEvidence: JSONValue = {
                guard case .object(let object)? = snapshot else { return .null }
                return object["testFlightTerminalEvidence"] ?? .null
            }()
            let readinessSeal: JSONValue = plan.steps.first { $0.kind == .checkAppStoreReadiness }
                .flatMap { evidence.sealed[$0.id] }
                .flatMap { try? CanonicalJSON.sha256(of: $0) }
                .map(JSONValue.string) ?? .null
            return [
                "snapshot": snapshot ?? .null,
                "readinessSealSHA256": readinessSeal,
                "testFlightTerminalEvidence": testFlightTerminalEvidence,
                "releasePolicyHash": sha256(plan.appStore),
                "baselineReviewSubmissionIDs": evidence.value(
                    .createAppStoreReviewSubmission, key: "baseline_review_submission_ids"
                ) ?? .null,
            ]
        case .requestAppStoreRelease:
            return [
                "appStoreVersionID": evidence.value(
                    .checkAppStoreReadiness, key: ReleaseEvidenceKey.appStoreVersionID
                ) ?? .null,
                "buildUploadID": evidence.value(
                    .checkAppStoreReadiness, key: ReleaseEvidenceKey.buildUploadID
                ) ?? .null,
                "buildID": evidence.value(
                    .checkAppStoreReadiness, key: ReleaseEvidenceKey.remoteBuildID
                ) ?? .null,
                "reviewSubmissionID": evidence.value(.submitAppStoreReview, key: "review_submission_id")
                    ?? evidence.value(.monitorAppStoreReview, key: "review_submission_id")
                    ?? .null,
                "releasePolicyHash": sha256(plan.appStore),
            ]
        }
    }
}
