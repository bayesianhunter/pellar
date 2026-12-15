import PellarCore
import Foundation

extension ReleasePlan.StepKind {
    /// The grant action that authorizes this step; nil when no grant covers it.
    var authorizationAction: ReleaseAuthorizationAction? {
        switch self {
        case .archive: .archive
        case .export: .export
        case .upload: .upload
        case .distributeTestFlight: .assignBetaGroups
        case .syncBetaReviewMetadata: .syncBetaReviewMetadata
        case .submitBetaReview: .submitBetaReview
        case .createAppStoreVersion: .createAppStoreVersion
        case .bindAppStoreBuild: .bindAppStoreBuild
        case .setAppStoreReleaseSchedule: .setAppStoreReleaseSchedule
        case .syncAppStoreLocalizations: .syncAppStoreLocalizations
        case .syncAppStoreScreenshots: .syncAppStoreScreenshots
        case .syncAppStoreListing: .syncAppStoreListing
        case .syncAppStoreReviewDetail: .syncAppStoreReviewDetail
        case .setExportCompliance: .setExportCompliance
        case .configurePhasedRelease: .configurePhasedRelease
        case .cancelBlockingReviewSubmission: .cancelBlockingReviewSubmission
        case .createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem, .submitAppStoreReview:
            .appStoreSubmission
        case .requestAppStoreRelease: .requestAppStoreRelease
        case .adoptPredecessorBuild, .adoptRemoteBuild, .validateArtifact, .waitForBuildProcessing,
             .checkAppStoreReadiness, .monitorAppStoreReview, .monitorAppStoreRelease:
            nil
        }
    }
}

/// What one grant action covers and binds. The authorization template and the
/// artifact validator both read it, so the fields an agent is told to fill and
/// the fields a grant is checked against cannot drift apart.
struct ReleaseAuthorizationRule: Sendable {
    enum StepScope: Sendable {
        /// One grant covers every plan step of the action's kinds.
        case everyStep
        /// One grant per step, so each TestFlight audience is confirmed on its own.
        case singleStep
    }

    typealias BindingCheck = @Sendable (
        _ entry: ReleaseAuthorizationArtifact.Entry,
        _ context: ReleaseAuthorizationBindingContext,
        _ issues: inout [String]
    ) -> Void

    /// ASC write grants may not outlive this window.
    static let remoteWriteWindow: TimeInterval = 7 * 24 * 3600

    let action: ReleaseAuthorizationAction
    let scope: StepScope
    /// Binding keys the operator always reviews, in template order.
    let reviewedKeys: [String]
    /// Binding keys a grant may carry without always being asked for them.
    let optionalKeys: [String]
    /// Local actions have no ASC write window.
    let isRemoteWrite: Bool
    let reviewedOptionalKeys: @Sendable (_ knownBinding: [String: JSONValue]) -> [String]
    let checkBinding: BindingCheck

    init(
        _ action: ReleaseAuthorizationAction,
        scope: StepScope = .everyStep,
        reviewedKeys: [String],
        optionalKeys: [String] = [],
        reviewedOptionalKeys: @escaping @Sendable ([String: JSONValue]) -> [String] = { _ in [] },
        isRemoteWrite: Bool = true,
        checkBinding: @escaping BindingCheck
    ) {
        self.action = action
        self.scope = scope
        self.reviewedKeys = reviewedKeys
        self.optionalKeys = optionalKeys
        self.reviewedOptionalKeys = reviewedOptionalKeys
        self.isRemoteWrite = isRemoteWrite
        self.checkBinding = checkBinding
    }

    var stepKinds: [ReleasePlan.StepKind] {
        ReleasePlan.StepKind.allCases.filter { $0.authorizationAction == action }
    }

    /// Every key a grant for this action may carry; anything else is refused.
    var allowedKeys: Set<String> { Set(reviewedKeys + optionalKeys) }

    /// The binding fields the template asks the operator to review.
    func reviewedBindingKeys(knownBinding: [String: JSONValue], plan: ReleasePlan) -> [String] {
        // A remote build selected without an upload record has no Build Upload ID to bind.
        let hasNoUploadID = plan.remoteBuild != nil && plan.remoteBuild?.buildUploadID == nil
        return (reviewedKeys + reviewedOptionalKeys(knownBinding)).filter {
            $0 != "buildUploadID" || !hasNoUploadID
        }
    }

    func planStepIDs(in plan: ReleasePlan) -> [String] {
        let kinds = stepKinds
        return plan.steps.filter { kinds.contains($0.kind) }.map(\.id)
    }

    /// The exact step set a grant must name; empty when `stepIDs` cannot be valid.
    func expectedStepIDs(for stepIDs: [String], in plan: ReleasePlan) -> [String] {
        switch scope {
        case .everyStep:
            return planStepIDs(in: plan)
        case .singleStep:
            let kinds = stepKinds
            return stepIDs.count == 1
                && plan.steps.contains(where: { $0.id == stepIDs[0] && kinds.contains($0.kind) })
                ? stepIDs : []
        }
    }
}

struct ReleaseAuthorizationBindingContext {
    let plan: ReleasePlan
    let now: Date
    let allowExpired: Bool
}

extension ReleaseAuthorizationAction {
    var rule: ReleaseAuthorizationRule {
        typealias Check = ReleaseAuthorizationBindingChecks
        switch self {
        case .archive, .export:
            return .init(self, reviewedKeys: [], isRemoteWrite: false, checkBinding: { _, _, _ in })
        case .upload:
            return .init(
                self, reviewedKeys: ["artifactSHA256"], optionalKeys: ["adoptExistingBuildUploadID"],
                reviewedOptionalKeys: { known in
                    known["adoptExistingBuildUploadID"] == nil ? [] : ["adoptExistingBuildUploadID"]
                },
                checkBinding: Check.upload
            )
        case .assignBetaGroups:
            return .init(
                self, scope: .singleStep, reviewedKeys: ["buildUploadID", "buildID", "targetIDs"],
                checkBinding: Check.testFlight
            )
        case .submitBetaReview:
            return .init(self, reviewedKeys: ["buildUploadID", "buildID", "targetIDs"], checkBinding: Check.testFlight)
        case .syncBetaReviewMetadata:
            return .init(
                self, reviewedKeys: ["buildUploadID", "buildID", "targetIDs", "metadataSHA256"],
                checkBinding: Check.testFlight
            )
        case .appStoreSubmission:
            return .init(
                self,
                reviewedKeys: [
                    "snapshot", "readinessSealSHA256", "releasePolicyHash", "acknowledgedManualGates",
                    "baselineReviewSubmissionIDs", "testFlightTerminalEvidence",
                ],
                optionalKeys: ["adoptReviewSubmissionID", "firstProductionSubmissionAcknowledged"],
                reviewedOptionalKeys: { known in
                    // Readiness keeps this gate only for a first (or unprovable) production submission.
                    let firstProduction = JSONValue.string(
                        ReleasePlan.AppStoreIntent.ManualGate.firstProductionSubmission.rawValue
                    )
                    guard case .object(let snapshot)? = known["snapshot"],
                          case .array(let gates)? = snapshot["manualGates"],
                          !gates.contains(firstProduction)
                    else { return ["firstProductionSubmissionAcknowledged"] }
                    return []
                },
                checkBinding: Check.appStoreSubmission
            )
        case .requestAppStoreRelease:
            return .init(
                self,
                reviewedKeys: [
                    "appStoreVersionID", "buildUploadID", "buildID", "reviewSubmissionID",
                    "releasePolicyHash", "releaseSideEffectsAcknowledged",
                ],
                checkBinding: Check.requestAppStoreRelease
            )
        case .createAppStoreVersion:
            return .init(self, reviewedKeys: ["marketingVersion", "platform"], checkBinding: Check.createAppStoreVersion)
        case .bindAppStoreBuild:
            return .init(
                self, reviewedKeys: ["appStoreVersionID", "buildUploadID", "buildID"],
                checkBinding: Check.bindAppStoreBuild
            )
        case .setAppStoreReleaseSchedule:
            return .init(
                self, reviewedKeys: ["appStoreVersionID", "releaseType"],
                checkBinding: Check.setAppStoreReleaseSchedule
            )
        case .syncAppStoreScreenshots:
            return .init(
                self, reviewedKeys: ["appStoreVersionID", "screenshotTargets", "screenshotSHA256"],
                checkBinding: Check.syncAppStoreScreenshots
            )
        case .syncAppStoreLocalizations:
            return .init(
                self, reviewedKeys: ["appStoreVersionID", "localizationLocales", "metadataSHA256"],
                checkBinding: Check.syncAppStoreLocalizations
            )
        case .syncAppStoreListing:
            return .init(
                self, reviewedKeys: ["localizationLocales", "metadataSHA256"],
                optionalKeys: ["listingTargets", "listingCreateLocales"],
                reviewedOptionalKeys: { $0["listingTargets"] == nil ? [] : ["listingTargets", "listingCreateLocales"] },
                checkBinding: Check.syncAppStoreListing
            )
        case .syncAppStoreReviewDetail:
            return .init(
                self, reviewedKeys: ["appStoreVersionID", "metadataSHA256"],
                checkBinding: Check.syncAppStoreReviewDetail
            )
        case .setExportCompliance:
            return .init(
                self, reviewedKeys: ["buildUploadID", "buildID", "usesNonExemptEncryption"],
                checkBinding: Check.setExportCompliance
            )
        case .configurePhasedRelease:
            return .init(
                self, reviewedKeys: ["appStoreVersionID", "phasedReleaseState"],
                checkBinding: Check.configurePhasedRelease
            )
        case .cancelBlockingReviewSubmission:
            return .init(
                self, reviewedKeys: ["appStoreVersionID", "reviewSubmissionID"],
                checkBinding: Check.cancelBlockingReviewSubmission
            )
        }
    }

    var testFlightAction: UserAuthorization.Action? {
        switch self {
        case .assignBetaGroups: .assignBetaGroups
        case .syncBetaReviewMetadata: .syncBetaReviewMetadata
        case .submitBetaReview: .submitBetaReview
        default: nil
        }
    }
}

extension ReleasePlan {
    /// Manual groups of the audience a TestFlight distribution step serves.
    func manualBetaGroupIDs(distributionStepID: String?) -> [String] {
        let audience: TestFlightIntent.BetaGroup.Audience =
            distributionStepID == "distribute-internal-testflight" ? .internal : .external
        return testFlight.groups.filter {
            $0.audience == audience && $0.distribution == .manual
        }.map(\.id).sorted()
    }
}

/// Each check proves the exact identity being written and, for anything a user
/// will read, a canonical digest of it. Absent-but-required is an issue; the
/// shape check already refuses keys the action does not bind.
enum ReleaseAuthorizationBindingChecks {
    typealias Entry = ReleaseAuthorizationArtifact.Entry
    typealias Context = ReleaseAuthorizationBindingContext

    static func isCanonicalSHA256(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.count == 64 && value == value.lowercased() && value.allSatisfy(\.isHexDigit)
    }

    static func upload(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        if !isCanonicalSHA256(entry.binding.artifactSHA256) {
            issues.append("upload authorization requires canonical artifactSHA256")
        }
    }

    static func createAppStoreVersion(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        let plan = context.plan
        guard let version = entry.binding.marketingVersion, !version.isEmpty,
              version == plan.release.marketingVersion,
              let platform = entry.binding.platform,
              platform == plan.appStore.platform.rawValue
        else {
            issues.append(
                "create-app-store-version authorization must bind the plan's exact marketing version and platform"
            )
            return
        }
    }

    /// True when the grant's Build Upload ID is the plan's selected one, or any
    /// nonempty ID when the plan selects no remote build.
    private static func bindsPlannedUpload(_ uploadID: String?, plan: ReleasePlan) -> Bool {
        plan.remoteBuild != nil ? uploadID == plan.remoteBuild?.buildUploadID : uploadID?.isEmpty == false
    }

    static func bindAppStoreBuild(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        let plan = context.plan
        let uploadID = entry.binding.buildUploadID
        guard bindsPlannedUpload(uploadID, plan: plan),
              let buildID = entry.binding.buildID, !buildID.isEmpty,
              let versionID = entry.binding.appStoreVersionID, !versionID.isEmpty
        else {
            issues.append(
                "bind-app-store-build authorization requires exact version, Build Upload, and build IDs"
            )
            return
        }
        if let selected = plan.remoteBuild, buildID != selected.buildID {
            issues.append("Remote build grant selects another build")
            return
        }
        // This write decides which binary ships, so on a promotion the grant
        // must name the build the plan promotes, not merely some build.
        if let predecessor = plan.predecessor,
           buildID != predecessor.buildID || uploadID != predecessor.buildUploadID
        {
            issues.append("bind-app-store-build authorization must name the build this plan promotes")
            return
        }
    }

    static func setAppStoreReleaseSchedule(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        // `ReleasePolicy` has no scheduled date, so the grant binds none.
        guard let versionID = entry.binding.appStoreVersionID, !versionID.isEmpty,
              let releaseType = entry.binding.releaseType,
              releaseType == context.plan.appStore.releasePolicy.ascReleaseType
        else {
            issues.append(
                "release-schedule authorization must bind the exact version and the plan's release policy"
            )
            return
        }
    }

    static func syncAppStoreScreenshots(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        // The effect deletes what is there now, so targets and digest come
        // from the sealed plan and may not be widened at authorization time.
        let screenshots = context.plan.appStore.screenshots
        let plannedTargets = screenshots.map { "\($0.locale)/\($0.displayType)" }.sorted()
        guard let versionID = entry.binding.appStoreVersionID, !versionID.isEmpty,
              let targets = entry.binding.screenshotTargets,
              !targets.isEmpty,
              targets == targets.sorted(), Set(targets).count == targets.count,
              targets == plannedTargets,
              let hash = entry.binding.screenshotSHA256, isCanonicalSHA256(hash),
              hash == (try? CanonicalJSON.sha256(of: screenshots))
        else {
            issues.append(
                "authorization \(entry.authorizationID) must bind the sealed App Store version, the exact screenshot targets, and the planned screenshot digest"
            )
            return
        }
    }

    static func syncAppStoreLocalizations(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        let localizations = context.plan.appStore.localizations
        guard let versionID = entry.binding.appStoreVersionID, !versionID.isEmpty,
              let locales = entry.binding.localizationLocales,
              !locales.isEmpty,
              locales == locales.sorted(), Set(locales).count == locales.count,
              // A locale the sealed plan never carried is copy nobody confirmed.
              Set(locales) == Set(localizations.map(\.locale)),
              let hash = entry.binding.metadataSHA256, isCanonicalSHA256(hash),
              hash == (try? CanonicalJSON.sha256(of: localizations))
        else {
            issues.append(
                "localization authorization must bind the plan's exact locale set and canonical copy digest"
            )
            return
        }
    }

    static func syncAppStoreListing(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        let listing = context.plan.appStore.listing
        guard let locales = entry.binding.localizationLocales, !locales.isEmpty,
              locales == locales.sorted(), Set(locales).count == locales.count,
              Set(locales) == Set(listing.map(\.locale)),
              let hash = entry.binding.metadataSHA256, isCanonicalSHA256(hash),
              hash == (try? CanonicalJSON.sha256(of: listing))
        else {
            issues.append(
                "listing authorization must bind the plan's exact locale set and canonical copy digest"
            )
            return
        }
        let named = Set(listing.filter { $0.name != nil }.map(\.locale))
        if named.isEmpty && entry.binding.listingTargets == nil && entry.binding.listingCreateLocales == nil {
            return
        }
        guard let targets = entry.binding.listingTargets, let creates = entry.binding.listingCreateLocales,
              creates == Set(creates).sorted(), Set(creates).isSubset(of: named),
              targets.values.allSatisfy({ !$0.isEmpty }),
              Set(targets.keys) == Set(locales.filter { !creates.contains($0) }.map { "locale." + $0 }).union(["app_info"])
        else {
            issues.append("listing authorization must bind the app info, existing rows and exact named locales to create")
            return
        }
    }

    static func syncAppStoreReviewDetail(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        guard let versionID = entry.binding.appStoreVersionID, !versionID.isEmpty,
              let hash = entry.binding.metadataSHA256, isCanonicalSHA256(hash),
              // Without this equality any 64 hex characters would authorize
              // writing review contact and demo-account locator nobody confirmed.
              hash == (try? CanonicalJSON.sha256(of: context.plan.appStore.reviewDetail))
        else {
            issues.append(
                "App Store review detail authorization requires the exact version and a canonical metadataSHA256"
            )
            return
        }
    }

    static func setExportCompliance(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        let plan = context.plan
        guard bindsPlannedUpload(entry.binding.buildUploadID, plan: plan),
              let buildID = entry.binding.buildID, !buildID.isEmpty,
              // A legal statement: never read a missing declaration as `false`,
              // and never file a value other than the one the plan declares.
              entry.binding.usesNonExemptEncryption != nil,
              entry.binding.usesNonExemptEncryption == plan.appStore.usesNonExemptEncryption
        else {
            issues.append(
                "export-compliance authorization requires exact build identity and an explicit declaration"
            )
            return
        }
        if let selected = plan.remoteBuild, buildID != selected.buildID {
            issues.append("Export-compliance grant selects another remote build")
            return
        }
    }

    static func cancelBlockingReviewSubmission(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        let auth = AppStoreCancelSubmissionAuthorization(
            authorizationID: entry.authorizationID,
            appStoreVersionID: entry.binding.appStoreVersionID ?? "",
            reviewSubmissionID: entry.binding.reviewSubmissionID ?? "",
            authorizedAt: entry.authorizedAt,
            expiresAt: entry.expiresAt
        )
        do { try auth.validate(now: context.now) }
        catch { issues.append(error.localizedDescription) }
    }

    static func configurePhasedRelease(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        guard let versionID = entry.binding.appStoreVersionID, !versionID.isEmpty,
              let state = entry.binding.phasedReleaseState,
              ["ACTIVE", "PAUSED"].contains(state)
        else {
            issues.append(
                "configure-phased-release authorization must bind the exact version and ACTIVE or PAUSED"
            )
            return
        }
    }

    static func testFlight(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        let plan = context.plan
        guard let action = entry.action.testFlightAction else { return }
        guard let uploadID = entry.binding.buildUploadID, !uploadID.isEmpty,
              let buildID = entry.binding.buildID, !buildID.isEmpty,
              let targets = entry.binding.targetIDs,
              targets == targets.sorted(), Set(targets).count == targets.count,
              !targets.isEmpty else {
            issues.append("TestFlight authorization requires exact canonical build and target IDs")
            return
        }
        if action == .syncBetaReviewMetadata, !isCanonicalSHA256(entry.binding.metadataSHA256) {
            issues.append("Beta Review metadata authorization requires a canonical metadataSHA256")
            return
        }
        let auth = UserAuthorization(
            authorizationID: entry.authorizationID,
            action: action,
            planHash: plan.planHash,
            buildUploadID: uploadID,
            buildID: buildID,
            targetIDs: targets,
            metadataSHA256: entry.binding.metadataSHA256,
            authorizedAt: entry.authorizedAt
        )
        let expectedTargets = action == .assignBetaGroups
            ? plan.manualBetaGroupIDs(distributionStepID: entry.stepIDs.first)
            : [plan.app.id, buildID].sorted()
        do {
            try auth.validate(
                action: action,
                plan: plan,
                buildUploadID: uploadID,
                buildID: buildID,
                targetIDs: expectedTargets,
                metadataSHA256: action == .syncBetaReviewMetadata
                    ? try CanonicalJSON.sha256(of: plan.testFlight) : nil
            )
        } catch { issues.append(error.localizedDescription) }
    }

    static func appStoreSubmission(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        guard let snapshot = entry.binding.snapshot,
              let policy = entry.binding.releasePolicyHash,
              let gates = entry.binding.acknowledgedManualGates,
              let baseline = entry.binding.baselineReviewSubmissionIDs,
              let testFlightTerminalEvidence = entry.binding.testFlightTerminalEvidence
        else { issues.append("App Store submission authorization binding is incomplete"); return }
        let auth = AppStoreSubmissionAuthorization(
            authorizationID: entry.authorizationID,
            planHash: context.plan.planHash,
            snapshot: snapshot,
            releasePolicyHash: policy,
            acknowledgedManualGates: gates,
            baselineReviewSubmissionIDs: baseline,
            adoptReviewSubmissionID: entry.binding.adoptReviewSubmissionID,
            // `validate` requires the acknowledgement only while the sealed
            // snapshot still carries the first-production gate.
            firstProductionSubmissionAcknowledged: entry.binding.firstProductionSubmissionAcknowledged ?? false,
            testFlightTerminalEvidence: testFlightTerminalEvidence,
            authorizedAt: entry.authorizedAt,
            expiresAt: entry.expiresAt
        )
        do { try auth.validate(plan: context.plan, now: context.now, requireCurrent: !context.allowExpired) }
        catch { issues.append(error.localizedDescription) }
    }

    static func requestAppStoreRelease(_ entry: Entry, _ context: Context, _ issues: inout [String]) {
        guard let versionID = entry.binding.appStoreVersionID,
              let buildID = entry.binding.buildID,
              let submissionID = entry.binding.reviewSubmissionID,
              let policy = entry.binding.releasePolicyHash,
              let acknowledged = entry.binding.releaseSideEffectsAcknowledged
        else { issues.append("manual release authorization binding is incomplete"); return }
        let auth = AppStoreReleaseAuthorization(
            authorizationID: entry.authorizationID,
            planHash: context.plan.planHash,
            appStoreVersionID: versionID,
            buildUploadID: entry.binding.buildUploadID,
            buildID: buildID,
            reviewSubmissionID: submissionID,
            releasePolicyHash: policy,
            releaseSideEffectsAcknowledged: acknowledged,
            authorizedAt: entry.authorizedAt,
            expiresAt: entry.expiresAt
        )
        do { try auth.validate(plan: context.plan, now: context.now) }
        catch { issues.append(error.localizedDescription) }
    }
}
