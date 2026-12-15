import PellarASC
import PellarCore
import Foundation

struct ExactAppStoreRelease: Sendable {
    let version: ASCAppStoreVersionResource
    let build: ASCBuildResource
    let buildUploadID: String?
    let state: String
    let stateSource: String
}

private struct StorefrontBinding: Codable, Sendable {
    struct Localization: Codable, Sendable {
        let id: String
        let locale: String
        let description: String?
        let keywords: String?
        let supportURL: String?
        let whatsNew: String?
    }
    struct ReviewDetail: Codable, Sendable {
        let id: String
        let contactFirstName: String?
        let contactLastName: String?
        let contactEmail: String?
        let contactPhone: String?
        let notes: String?
        let demoAccountRequired: Bool?
    }
    struct Asset: Codable, Sendable {
        let id: String
        let deliveryState: String?
        let sourceFileChecksum: String?
    }
    let localizations: [Localization]
    let screenshotAssets: [Asset]
    let previewAssets: [Asset]
    let reviewDetail: ReviewDetail?
}

extension AppStoreReleaseAdapter {
    func exact(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ExactAppStoreRelease {
        let versions = try await client.listAppStoreVersions(
            appID: plan.app.id,
            marketingVersion: plan.release.marketingVersion,
            platform: plan.appStore.platform.rawValue
        )
        guard versions.count == 1 else {
            throw ReleasePlanValidationError(issues: ["exact app + marketingVersion + platform must resolve to one existing AppStoreVersion"])
        }
        let version = versions[0]
        if plan.steps.contains(where: { $0.kind == .createAppStoreVersion }) {
            guard sealedAppStoreVersionID(context: context) == version.id else {
                throw ReleasePlanValidationError(issues: [
                    "AppStoreVersion does not match the identity sealed by create-app-store-version"
                ])
            }
        }
        guard version.attributes?.platform == plan.appStore.platform.rawValue,
              version.attributes?.versionString == plan.release.marketingVersion,
              version.relationships?.build?.data?.type == "builds",
              let buildID = version.relationships?.build?.data?.id
        else { throw ReleasePlanValidationError(issues: ["AppStoreVersion identity/build relationship mismatch"]) }
        let sealedReadiness = context.sealed.from("check-app-store-readiness")
        let sealedIdentity = sealedBuildIdentity(plan: plan, context: context)
        // Most direct witness first; the authorization is a grant, not an
        // observation, so it comes last.
        let expectedBuildID = string(ReleaseEvidenceKey.remoteBuildID, in: context.attemptEvidence)
            ?? string(ReleaseEvidenceKey.remoteBuildID, in: sealedReadiness)
            ?? sealedIdentity?.buildID
            ?? submissionAuthorization?.snapshot.buildID
            ?? releaseAuthorization?.buildID
        guard expectedBuildID == buildID else {
            throw ReleasePlanValidationError(issues: ["AppStoreVersion is not associated with the exact uploaded build"])
        }
        let build = try await client.getBuild(id: buildID)
        guard build.id == buildID, build.attributes?.version == plan.release.build,
              build.attributes?.processingState == "VALID",
              build.attributes?.expired != true,
              build.attributes?.buildAudienceType == "APP_STORE_ELIGIBLE"
        else { throw ReleasePlanValidationError(issues: ["exact uploaded build is not App Store eligible and VALID"]) }
        let current = version.attributes?.appVersionState
        let legacy = version.attributes?.appStoreState
        guard let state = current ?? legacy, ASCAppVersionState(rawValue: state) != nil else {
            throw ReleasePlanValidationError(issues: ["AppStoreVersion state is missing or unknown"])
        }
        let buildUploadID = string(ReleaseEvidenceKey.buildUploadID, in: context.attemptEvidence)
            ?? string(ReleaseEvidenceKey.buildUploadID, in: sealedReadiness)
            ?? sealedIdentity?.uploadID
            ?? submissionAuthorization?.snapshot.buildUploadID
            // The only grant in scope on the manual-release path.
            ?? releaseAuthorization?.buildUploadID ?? ""
        if let selected = plan.remoteBuild {
            let app = try await client.getBuildApp(id: buildID)
            let train = try await client.getBuildPreReleaseVersion(id: buildID)
            guard buildID == selected.buildID, app.id == plan.app.id, app.attributes?.bundleId == plan.app.bundleIdentifier,
                  train.attributes?.version == plan.release.marketingVersion, train.attributes?.platform == plan.appStore.platform.rawValue,
                  build.attributes?.uploadedDate == selected.uploadedDate, build.attributes?.expired == false else {
                throw ReleasePlanValidationError(issues: ["Selected remote build no longer matches the sealed app/version/platform/upload identity"])
            }
            return .init(version: version, build: build, buildUploadID: selected.buildUploadID, state: state,
                         stateSource: current == nil ? "legacy_appStoreState" : "appVersionState")
        }
        guard !buildUploadID.isEmpty else { throw ReleasePlanValidationError(issues: ["exact Build Upload ID is missing"]) }
        let upload = try await client.getBuildUpload(id: buildUploadID)
        guard upload.relationships?.build?.data?.id == buildID,
              upload.attributes?.cfBundleShortVersionString == plan.release.marketingVersion,
              upload.attributes?.cfBundleVersion == plan.release.build,
              upload.attributes?.platform == plan.appStore.platform.rawValue
        else { throw ReleasePlanValidationError(issues: ["Build Upload identity does not match AppStoreVersion build"] ) }
        return .init(
            version: version, build: build, buildUploadID: buildUploadID,
            state: state,
            stateSource: current == nil ? "legacy_appStoreState" : "appVersionState"
        )
    }

    func baseEvidence(_ exact: ExactAppStoreRelease, plan: ReleasePlan) -> [String: JSONValue] {
        [
            ReleaseEvidenceKey.appStoreVersionID: .string(exact.version.id),
            ReleaseEvidenceKey.buildUploadID: exact.buildUploadID.map(JSONValue.string) ?? .null,
            ReleaseEvidenceKey.remoteBuildID: .string(exact.build.id),
            "platform": .string(plan.appStore.platform.rawValue),
            "marketing_version": .string(plan.release.marketingVersion),
            "app_version_state": .string(exact.state),
            "app_version_state_source": .string(exact.stateSource),
            "release_type": exact.version.attributes?.releaseType.map(JSONValue.string) ?? .null,
        ]
    }

    private func testFlightTerminalEvidence(
        plan: ReleasePlan,
        context: ReleaseObservationContext
    ) throws -> TestFlightTerminalEvidence? {
        // A promotion's build went out under the predecessor run, which is its
        // terminal producer.
        if let selected = plan.remoteBuild, context.sealed.from("adopt-remote-build") == selected.evidence {
            return .init(sourceStepID: "adopt-remote-build", buildUploadID: selected.buildUploadID, buildID: selected.buildID,
                         sealedEvidenceHash: try CanonicalJSON.sha256(of: selected.evidence))
        }
        if let sealed = plan.predecessor?.testFlightTerminal {
            return .init(
                sourceStepID: sealed.stepID,
                buildUploadID: sealed.buildUploadID,
                buildID: sealed.buildID,
                sealedEvidenceHash: sealed.evidenceSHA256
            )
        }
        let requiresBetaReview = plan.steps.contains { $0.id == "submit-beta-review" }
        let candidates = requiresBetaReview
            ? ["submit-beta-review"]
            : ["distribute-internal-testflight"]
        for stepID in candidates {
            let evidence = context.sealed.from(stepID)
            guard let buildUploadID = string(ReleaseEvidenceKey.buildUploadID, in: evidence),
                  let buildID = string(ReleaseEvidenceKey.remoteBuildID, in: evidence)
            else { continue }

            if stepID == "submit-beta-review" {
                guard string("beta_review_state", in: evidence) == "APPROVED",
                      string("beta_review_submission_id", in: evidence)?.isEmpty == false
                else { continue }
            } else {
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
            }
            return .init(
                sourceStepID: stepID,
                buildUploadID: buildUploadID,
                buildID: buildID,
                sealedEvidenceHash: try CanonicalJSON.sha256(of: evidence)
            )
        }
        return nil
    }

    func observeReadiness(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        let exact = try await exact(plan: plan, context: context)
        if string("readiness_snapshot_hash", in: context.sealed.own)?.isEmpty == false {
            let terminal = try testFlightTerminalEvidence(plan: plan, context: context)
            guard terminal != nil,
                  string("testflight_terminal_step_id", in: context.sealed.own)?.isEmpty == false,
                  string("testflight_terminal_evidence_hash", in: context.sealed.own)?.isEmpty == false,
                  string(ReleaseEvidenceKey.appStoreVersionID, in: context.sealed.own) == exact.version.id,
                  string(ReleaseEvidenceKey.buildUploadID, in: context.sealed.own) == exact.buildUploadID,
                  string(ReleaseEvidenceKey.remoteBuildID, in: context.sealed.own) == exact.build.id,
                  string("platform", in: context.sealed.own) == plan.appStore.platform.rawValue,
                  string("marketing_version", in: context.sealed.own) == plan.release.marketingVersion,
                  string("testflight_terminal_step_id", in: context.sealed.own) == terminal?.sourceStepID,
                  string("testflight_terminal_evidence_hash", in: context.sealed.own) == terminal?.sealedEvidenceHash,
                  context.sealed.own["readiness_blockers"] == .array([])
            else {
                return .init(
                    state: .unknown, confidence: .unknown,
                    recoverySuggestion: "Sealed App Store readiness identity or TestFlight terminal binding changed."
                )
            }
            return .init(
                state: .satisfied, confidence: .definitive,
                evidence: context.sealed.own
            )
        }
        var blockers: [String] = []
        // The same Core list the journal rule uses, so readiness cannot report no
        // blocker for an event the journal would refuse.
        if !ReleasePlan.preparableAppStoreVersionStates.contains(exact.state) {
            blockers.append("app_store_state_not_preparable")
        }
        let expectedReleaseType = plan.appStore.releasePolicy == .manual
            ? ASCAppStoreReleaseType.manual.rawValue : ASCAppStoreReleaseType.afterApproval.rawValue
        if exact.version.attributes?.releaseType != expectedReleaseType { blockers.append("release_type_mismatch_or_scheduled") }

        let localizations = try await client.listAppStoreVersionLocalizations(versionID: exact.version.id)
        let locales = localizations.compactMap { $0.attributes?.locale }.sorted()
        let requiredLocales = plan.appStore.readiness.requiredLocales.isEmpty ? locales : plan.appStore.readiness.requiredLocales
        if requiredLocales.isEmpty || !Set(requiredLocales).isSubset(of: Set(locales)) { blockers.append("required_localizations_missing") }
        var screenshotCount = 0
        var previewCount = 0
        var screenshotAssets: [StorefrontBinding.Asset] = []
        var previewAssets: [StorefrontBinding.Asset] = []
        var bindingLocalizations: [StorefrontBinding.Localization] = []
        var manifestLocales: [JSONValue] = []
        // Every locale, not only required ones: the manifest is what customers see.
        for localization in localizations.sorted(by: { ($0.attributes?.locale ?? "", $0.id) < ($1.attributes?.locale ?? "", $1.id) }) {
            guard let locale = localization.attributes?.locale else { continue }
            let metadata = localization.attributes
            var screenshotGroups: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])] = []
            for set in try await client.listAppScreenshotSets(localizationID: localization.id) {
                screenshotGroups.append((set, try await client.listAppScreenshots(setID: set.id)))
            }
            var previewGroups: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])] = []
            for set in try await client.listAppPreviewSets(localizationID: localization.id) {
                previewGroups.append((set, try await client.listAppPreviews(setID: set.id)))
            }
            manifestLocales.append(StorefrontManifest.locale(
                localization, screenshots: screenshotGroups, previews: previewGroups
            ))
            guard requiredLocales.contains(locale) else { continue }
            bindingLocalizations.append(.init(
                id: localization.id, locale: locale, description: metadata?.description,
                keywords: metadata?.keywords, supportURL: metadata?.supportUrl,
                whatsNew: metadata?.whatsNew
            ))
            if [metadata?.description, metadata?.keywords, metadata?.supportUrl, metadata?.whatsNew]
                .contains(where: {
                    $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                })
            {
                blockers.append("metadata_incomplete:\(locale)")
            }
            let localeScreenshots = screenshotGroups.flatMap(\.assets)
            screenshotAssets.append(contentsOf: localeScreenshots.map {
                .init(
                    id: $0.id,
                    deliveryState: $0.attributes?.assetDeliveryState?.state,
                    sourceFileChecksum: $0.attributes?.sourceFileChecksum
                )
            })
            screenshotCount += localeScreenshots.count
            if plan.appStore.readiness.screenshotsRequired, localeScreenshots.isEmpty {
                blockers.append("screenshots_missing:\(locale)")
            }
            for asset in localeScreenshots
            where asset.attributes?.assetDeliveryState?.state != "COMPLETE" {
                blockers.append("screenshot_not_complete:\(locale):\(asset.id)")
            }
            let localePreviews = previewGroups.flatMap(\.assets)
            previewAssets.append(contentsOf: localePreviews.map {
                .init(
                    id: $0.id,
                    deliveryState: $0.attributes?.videoDeliveryState?.state,
                    sourceFileChecksum: $0.attributes?.sourceFileChecksum
                )
            })
            previewCount += localePreviews.count
            if plan.appStore.readiness.appPreviewsRequired, localePreviews.isEmpty {
                blockers.append("app_previews_missing:\(locale)")
            }
            for asset in localePreviews
            where asset.attributes?.videoDeliveryState?.state != "COMPLETE" {
                blockers.append("app_preview_not_complete:\(locale):\(asset.id)")
            }
        }
        var reviewDetailValid = !plan.appStore.readiness.reviewDetailRequired
        let bindingReview: StorefrontBinding.ReviewDetail?
        if plan.appStore.readiness.reviewDetailRequired {
            let detail = try await client.getAppStoreReviewDetail(versionID: exact.version.id)
            bindingReview = .init(
                id: detail.id, contactFirstName: detail.attributes?.contactFirstName,
                contactLastName: detail.attributes?.contactLastName,
                contactEmail: detail.attributes?.contactEmail,
                contactPhone: detail.attributes?.contactPhone, notes: detail.attributes?.notes,
                demoAccountRequired: detail.attributes?.demoAccountRequired
            )
            let values = [detail.attributes?.contactFirstName, detail.attributes?.contactLastName, detail.attributes?.contactEmail, detail.attributes?.contactPhone]
            reviewDetailValid = values.allSatisfy { $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
            if !reviewDetailValid { blockers.append("review_detail_contact_incomplete") }
            if detail.attributes?.demoAccountRequired == true,
                !plan.appStore.readiness.manualGates.contains(.reviewDemoCredentialsConfigured)
            {
                blockers.append("review_demo_credentials_require_explicit_manual_gate")
            }
        } else { bindingReview = nil }
        if exact.build.attributes?.usesNonExemptEncryption == nil { blockers.append("export_compliance_unknown") }
        if exact.build.attributes?.usesNonExemptEncryption == true,
            !plan.appStore.readiness.manualGates.contains(.exportComplianceResolved)
        {
            blockers.append("export_compliance_requires_explicit_manual_gate")
        }
        let terminalEvidence = try testFlightTerminalEvidence(plan: plan, context: context)
        if terminalEvidence == nil
            || terminalEvidence?.buildUploadID != exact.buildUploadID
            || terminalEvidence?.buildID != exact.build.id
        {
            blockers.append("testflight_terminal_evidence_missing_or_mismatched")
        }

        var phasedState = "DISABLED_BY_PLAN"
        if plan.appStore.phasedRelease == .requireConfigured {
            do {
                let phased = try await client.getAppStoreVersionPhasedRelease(versionID: exact.version.id)
                phasedState = phased?.attributes?.phasedReleaseState ?? "UNKNOWN"
                if ASCPhasedReleaseState(rawValue: phasedState) == nil { blockers.append("phased_release_not_configured") }
            } catch { phasedState = "ABSENT"; blockers.append("phased_release_not_configured") }
        } else if try await phasedReleaseExists(versionID: exact.version.id) {
            blockers.append("phased_release_disabled_but_configured")
        }
        let appSettings = try await appStoreSettings(plan: plan, context: context)
        blockers += appSettings.blockers()
        blockers = Array(Set(blockers)).sorted()
        // Only proof of an earlier released version drops the first-production gate.
        let releasedEarlier = try await earlierReleasedVersion(plan: plan, excluding: exact.version.id)
        let firstProduction = ReleasePlan.AppStoreIntent.ManualGate.firstProductionSubmission.rawValue
        let gates = plan.appStore.readiness.manualGates.map(\.rawValue)
            .filter { releasedEarlier == nil || $0 != firstProduction }
            .sorted()
        let storefrontHash = try CanonicalJSON.sha256(of: StorefrontBinding(
            localizations: bindingLocalizations.sorted { ($0.locale, $0.id) < ($1.locale, $1.id) },
            screenshotAssets: screenshotAssets.sorted { $0.id < $1.id },
            previewAssets: previewAssets.sorted { $0.id < $1.id }, reviewDetail: bindingReview
        ))
        let snapshot = AppStoreReadinessSnapshot(
            appStoreVersionID: exact.version.id, buildUploadID: exact.buildUploadID,
            buildID: exact.build.id, platform: plan.appStore.platform.rawValue,
            marketingVersion: plan.release.marketingVersion, appStoreState: exact.state,
            stateEvidenceSource: exact.stateSource, releaseType: expectedReleaseType,
            phasedReleaseState: phasedState, localeIDs: requiredLocales,
            screenshotCount: screenshotCount, previewCount: previewCount,
            reviewDetailValid: reviewDetailValid, storefrontEvidenceHash: storefrontHash,
            usesNonExemptEncryption: exact.build.attributes?.usesNonExemptEncryption ?? true,
            blockers: blockers, manualGates: gates,
            testFlightTerminalEvidence: terminalEvidence,
            appClipDefaultExperienceID: try await client.getAppClipDefaultExperienceID(versionID: exact.version.id),
            appSettingsHash: try appSettings.canonicalHash()
        )
        var evidence = baseEvidence(exact, plan: plan)
        evidence.merge([
            "phased_release_state": .string(phasedState),
            "readiness_snapshot_hash": .string(try snapshot.canonicalHash()),
            "readiness_snapshot": .object(try CanonicalJSON.object(from: snapshot)),
            "readiness_blockers": .array(blockers.map(JSONValue.string)),
            "manual_gates": .array(gates.map(JSONValue.string)),
            "first_production_submission": .string(releasedEarlier == nil ? "first_or_unproven" : "not_first"),
            "earlier_released_version": releasedEarlier.map {
                .object(["id": .string($0.id), "versionString": .string($0.version), "state": .string($0.state)])
            } ?? .null,
            "storefront_manifest": .object([
                "schemaVersion": .string(StorefrontManifest.schemaVersion),
                "appStoreVersionID": .string(exact.version.id),
                "appSettings": try appSettings.manifest(),
                "locales": .array(manifestLocales),
            ]),
            "testflight_terminal_step_id": terminalEvidence.map { .string($0.sourceStepID) } ?? .null,
            "testflight_terminal_evidence_hash": terminalEvidence.map { .string($0.sealedEvidenceHash) } ?? .null,
        ]) { _, new in new }
        guard blockers.isEmpty else {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence, message: "App Store readiness has explicit blockers.", recoverySuggestion: "Resolve the listed official-visible blockers, create a new readiness snapshot, and re-authorize.")
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
    }

    /// The readiness manifest's `locales`, read live.
    func storefrontManifestLocales(versionID: String) async throws -> JSONValue {
        var locales: [JSONValue] = []
        let localizations = try await client.listAppStoreVersionLocalizations(versionID: versionID)
        for localization in localizations.sorted(by: { ($0.attributes?.locale ?? "", $0.id) < ($1.attributes?.locale ?? "", $1.id) }) {
            guard localization.attributes?.locale != nil else { continue }
            var screenshots: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])] = []
            for set in try await client.listAppScreenshotSets(localizationID: localization.id) {
                screenshots.append((set, try await client.listAppScreenshots(setID: set.id)))
            }
            var previews: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])] = []
            for set in try await client.listAppPreviewSets(localizationID: localization.id) {
                previews.append((set, try await client.listAppPreviews(setID: set.id)))
            }
            locales.append(StorefrontManifest.locale(localization, screenshots: screenshots, previews: previews))
        }
        return .array(locales)
    }

    func storefrontEvidenceHash(plan: ReleasePlan, versionID: String) async throws -> String {
        let values = try await client.listAppStoreVersionLocalizations(versionID: versionID)
        let required = plan.appStore.readiness.requiredLocales.isEmpty
            ? values.compactMap { $0.attributes?.locale }.sorted()
            : plan.appStore.readiness.requiredLocales
        let selected = values.filter { value in
            value.attributes?.locale.map(required.contains) == true
        }.sorted { ($0.attributes?.locale ?? "", $0.id) < ($1.attributes?.locale ?? "", $1.id) }
        var screenshotAssets: [StorefrontBinding.Asset] = []
        var previewAssets: [StorefrontBinding.Asset] = []
        for localization in selected {
            for set in try await client.listAppScreenshotSets(localizationID: localization.id) {
                screenshotAssets.append(contentsOf: try await client.listAppScreenshots(setID: set.id).map {
                    .init(
                        id: $0.id,
                        deliveryState: $0.attributes?.assetDeliveryState?.state,
                        sourceFileChecksum: $0.attributes?.sourceFileChecksum
                    )
                })
            }
            for set in try await client.listAppPreviewSets(localizationID: localization.id) {
                previewAssets.append(contentsOf: try await client.listAppPreviews(setID: set.id).map {
                    .init(
                        id: $0.id,
                        deliveryState: $0.attributes?.videoDeliveryState?.state,
                        sourceFileChecksum: $0.attributes?.sourceFileChecksum
                    )
                })
            }
        }
        let review: StorefrontBinding.ReviewDetail?
        if plan.appStore.readiness.reviewDetailRequired {
            let value = try await client.getAppStoreReviewDetail(versionID: versionID)
            review = .init(
                id: value.id, contactFirstName: value.attributes?.contactFirstName,
                contactLastName: value.attributes?.contactLastName,
                contactEmail: value.attributes?.contactEmail,
                contactPhone: value.attributes?.contactPhone,
                notes: value.attributes?.notes,
                demoAccountRequired: value.attributes?.demoAccountRequired
            )
        } else { review = nil }
        let binding = StorefrontBinding(
            localizations: selected.map { .init(
                id: $0.id, locale: $0.attributes?.locale ?? "",
                description: $0.attributes?.description, keywords: $0.attributes?.keywords,
                supportURL: $0.attributes?.supportUrl, whatsNew: $0.attributes?.whatsNew
            ) },
            screenshotAssets: screenshotAssets.sorted { $0.id < $1.id },
            previewAssets: previewAssets.sorted { $0.id < $1.id }, reviewDetail: review
        )
        return try CanonicalJSON.sha256(of: binding)
    }

    /// An explicit null or a related-resource 404 proves absence; permission and
    /// transport failures do not.
    func phasedReleaseExists(versionID: String) async throws -> Bool {
        do {
            return try await client.getAppStoreVersionPhasedRelease(versionID: versionID) != nil
        } catch let error as OpsError where error.code == .remoteStateError && error.details?["httpStatus"] == .int(404) {
            return false
        }
    }

    /// An earlier version of this app on this platform that App Store
    /// Connect reports as released, or `nil` when none is proven.
    private func earlierReleasedVersion(
        plan: ReleasePlan, excluding currentID: String
    ) async throws -> (id: String, version: String, state: String)? {
        let versions = try await client.listAppStoreVersions(
            appID: plan.app.id, platform: plan.appStore.platform.rawValue
        )
        for version in versions where version.id != currentID {
            let states = [version.attributes?.appVersionState, version.attributes?.appStoreState].compactMap { $0 }
            if let state = states.first(where: { ReleasePlan.everReleasedAppStoreVersionStates.contains($0) }) {
                return (version.id, version.attributes?.versionString ?? "", state)
            }
        }
        return nil
    }

    func appStoreSettings(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> AppStoreSettingsSnapshot {
        guard let info = listingInfo(try await client.listAppInfos(appID: plan.app.id), forWrite: false) else {
            throw OpsError(code: .interactionRequired, message: "Cannot prove a unique target app info for readiness settings.")
        }
        if let sealedID = string("app_info_id", in: context.sealed.from("sync-app-store-listing")), sealedID != info.id {
            throw OpsError(code: .interactionRequired,
                message: "The active app info differs from the sealed listing. Verify the draft and prepare a new plan if the target changed.")
        }
        let rows = try await client.listAppInfoLocalizations(appInfoID: info.id)
        for intent in plan.appStore.listing {
            let matches = rows.filter { $0.attributes?.locale?.lowercased() == intent.locale.lowercased() }
            guard matches.count == 1, Self.listingMismatches(matches[0].attributes, intent: intent).isEmpty else {
                throw OpsError(code: .interactionRequired,
                    message: "The active listing does not match the planned copy for \(intent.locale). Reconcile the listing before submission.")
            }
        }
        return try await AppStoreSettingsSnapshot(
            appInfoID: info.id, localizations: rows,
            declaration: client.getAgeRatingDeclaration(appInfoID: info.id),
            ratings: client.listTerritoryAgeRatings(appInfoID: info.id)
        )
    }
}
