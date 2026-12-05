import PellarASC
import PellarCore
import Foundation

// Every write here is read back: a 2xx says ASC accepted the call, only a
// read says the record now holds what was meant.
extension AppStoreReleaseAdapter {
    /// Resolves the version record for this exact plan, or nil when none exists.
    /// More than one match is ambiguity, not a candidate to pick from.
    func existingVersion(plan: ReleasePlan) async throws -> ASCAppStoreVersionResource? {
        let versions = try await client.listAppStoreVersions(
            appID: plan.app.id,
            marketingVersion: plan.release.marketingVersion,
            platform: plan.appStore.platform.rawValue
        )
        guard versions.count <= 1 else {
            throw ReleasePlanValidationError(issues: [
                "exact app + marketingVersion + platform resolved to \(versions.count) versions"
            ])
        }
        return versions.first
    }

    /// Resolves the version tuple and, once the create/adopt step has sealed an
    /// identity, refuses to observe or mutate any replacement record. A version
    /// deleted and recreated with the same marketing version is a different
    /// release target and needs a new plan/journal, not silent adoption.
    func existingVersion(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async throws -> ASCAppStoreVersionResource? {
        guard let version = try await existingVersion(plan: plan) else { return nil }
        guard plan.steps.contains(where: { $0.kind == .createAppStoreVersion }) else {
            return version
        }
        // Remote-state errors on purpose: a recreated version is definitively
        // the wrong target, and a validation error would read as repairable.
        guard let sealedID = sealedAppStoreVersionID(context: context) else {
            throw OpsError(
                code: .remoteStateError,
                message: "no sealed create-app-store-version identity is available for version-scoped work"
            )
        }
        guard version.id == sealedID else {
            throw OpsError(
                code: .remoteStateError,
                message: "App Store version identity changed from sealed \(sealedID) to resolved \(version.id)"
            )
        }
        return version
    }

    /// Which version this run is about, on either plan shape: a plain submit
    /// plan has no `create-app-store-version`, so readiness seals it first.
    func runAppStoreVersionID(context: ReleaseObservationContext) -> String? {
        if let sealed = sealedAppStoreVersionID(context: context) { return sealed }
        guard case .string(let value)? =
            context.sealed.from("check-app-store-readiness")[ReleaseEvidenceKey.appStoreVersionID],
            !value.isEmpty
        else { return nil }
        return value
    }

    func sealedAppStoreVersionID(
        context: ReleaseObservationContext
    ) -> String? {
        guard case .string(let value)? =
            context.sealed.from("create-app-store-version")[ReleaseEvidenceKey.appStoreVersionID],
            !value.isEmpty
        else { return nil }
        return value
    }

    /// States in which ASC will not accept edits. Attempting a write here would
    /// fail remotely; failing locally keeps the reason legible.
    static let uneditableVersionStates: Set<String> = [
        "PENDING_APPLE_RELEASE", "PENDING_DEVELOPER_RELEASE", "IN_REVIEW",
        "WAITING_FOR_REVIEW", "PROCESSING_FOR_DISTRIBUTION", "READY_FOR_DISTRIBUTION",
        "READY_FOR_SALE", "REPLACED_WITH_NEW_VERSION", "REMOVED_FROM_SALE",
    ]

    static func versionState(_ version: ASCAppStoreVersionResource) -> String {
        version.attributes?.appVersionState ?? version.attributes?.appStoreState ?? "UNKNOWN"
    }

    /// `app_version_state` is deliberately not sealed: the state moves as the
    /// release progresses, and a sealed state would make a normal release
    /// re-observe as changed remote evidence.
    func observeVersionRecord(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        // A step already sealed in this run keeps its seal. Re-deriving it after
        // approval would hit the uneditable PENDING_DEVELOPER_RELEASE state and
        // make `request-app-store-release` unreachable.
        if !context.sealed.own.isEmpty,
           string(ReleaseEvidenceKey.appStoreVersionID, in: context.sealed.own)?.isEmpty == false {
            return .init(
                state: .satisfied, confidence: .definitive, evidence: context.sealed.own
            )
        }
        guard let version = try await existingVersion(plan: plan) else {
            return .init(
                state: .notSatisfied, confidence: .definitive,
                message: "No App Store version record for this marketing version yet."
            )
        }
        // Apply runs only after `notSatisfied`, so an exhausted version is refused
        // here. Uneditable is the wrong test: PENDING_DEVELOPER_RELEASE is what the
        // release step acts on, and the writing steps carry their own guard.
        let state = Self.versionState(version)
        guard !ReleasePlan.exhaustedAppStoreVersionStates.contains(state) else {
            return .init(
                state: .failed, confidence: .definitive,
                message: "App Store version \(plan.release.marketingVersion) is \(state).",
                recoverySuggestion: "This marketing version has already shipped; author a plan for a new marketing version."
            )
        }
        // The seal must record what this attempt did, or a record it just created
        // is sealed as `adopted_existing`.
        let createdByThisAttempt =
            string("version_record_origin", in: context.attemptEvidence) == "created"
            && string(ReleaseEvidenceKey.appStoreVersionID, in: context.attemptEvidence) == version.id
        return .init(state: .satisfied, confidence: .definitive, evidence: [
            ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
            "marketing_version": .string(plan.release.marketingVersion),
            "platform": .string(plan.appStore.platform.rawValue),
            "version_record_origin": .string(createdByThisAttempt ? "created" : "adopted_existing"),
        ])
    }

    func createVersionRecord(plan: ReleasePlan) async -> ReleaseStepApplication {
        var writes = AuthoringWrites()
        do {
            // Adoption is recorded distinctly so a half-configured version someone
            // else made is never hidden.
            if let existing = try await existingVersion(plan: plan) {
                let state = Self.versionState(existing)
                guard !Self.uneditableVersionStates.contains(state) else {
                    return .init(
                        state: .failed, evidence: [:],
                        message: "App Store version \(existing.id) is \(state) and cannot be edited."
                    )
                }
                return .init(state: .accepted, evidence: [
                    ReleaseEvidenceKey.appStoreVersionID: .string(existing.id),
                    "marketing_version": .string(plan.release.marketingVersion),
                    "platform": .string(plan.appStore.platform.rawValue),
                    "version_record_origin": .string("adopted_existing"),
                ], message: nil)
            }
            writes.begin()
            let created = try await client.createAppStoreVersion(
                appID: plan.app.id,
                marketingVersion: plan.release.marketingVersion,
                platform: plan.appStore.platform.rawValue
            )
            writes.landed()
            // The version exists from here on; any read-back doubt keeps its ID
            // instead of ending the run.
            let createdEvidence: [String: JSONValue] = [
                ReleaseEvidenceKey.appStoreVersionID: .string(created.id),
                "version_record_origin": .string("created"),
            ]
            let readBack: ASCAppStoreVersionResource
            do {
                readBack = try await client.getAppStoreVersion(id: created.id)
            } catch {
                return .init(
                    state: .unknown, evidence: createdEvidence,
                    message: "Created version \(created.id), but reading it back failed (\(DurableErrorSummary.message(for: error)))",
                    recoverySuggestion: "Reconcile once App Store Connect shows version \(created.id); it was created and must not be created again."
                )
            }
            guard readBack.attributes?.versionString == plan.release.marketingVersion,
                  readBack.attributes?.platform == plan.appStore.platform.rawValue
            else {
                return .init(
                    state: .unknown, evidence: createdEvidence,
                    message: "Created version \(created.id) did not read back with the planned identity.",
                    recoverySuggestion: "Read version \(created.id) in App Store Connect; if its version string or platform differs from the plan, remove it there before reconciling."
                )
            }
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.appStoreVersionID: .string(created.id),
                "marketing_version": .string(plan.release.marketingVersion),
                "platform": .string(plan.appStore.platform.rawValue),
                "version_record_origin": .string("created"),
            ], message: nil)
        } catch {
            return authoringFailure(error, operation: "creating the App Store version record", writes: writes)
        }
    }

    /// Which build this release is about, from whichever earlier step sealed it.
    /// `nearestTuple` takes both IDs from one step, so they cannot describe two
    /// different binaries.
    func sealedBuildIdentity(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) -> (buildID: String, uploadID: String)? {
        if let selected = plan.remoteBuild,
           context.sealed.from("adopt-remote-build") == selected.evidence {
            return (selected.buildID, selected.buildUploadID ?? "")
        }
        guard let fact = context.sealed.nearestTuple([ReleaseEvidenceKey.remoteBuildID, ReleaseEvidenceKey.buildUploadID]),
              let buildID = fact[ReleaseEvidenceKey.remoteBuildID],
              let uploadID = fact[ReleaseEvidenceKey.buildUploadID]
        else { return nil }
        return (buildID, uploadID)
    }

    func observeBuildBinding(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        guard let version = try await existingVersion(plan: plan, context: context) else {
            return .init(state: .notSatisfied, confidence: .definitive)
        }
        guard let identity = sealedBuildIdentity(plan: plan, context: context) else {
            return .init(
                state: .unknown, confidence: .unknown,
                recoverySuggestion: "No earlier step has sealed which build this release is about."
            )
        }
        let buildID = identity.buildID
        let uploadID = identity.uploadID
        guard let relationship = version.relationships?.build,
            relationship.data != nil || relationship.hasExplicitNull else {
            return .init(state: .unknown, confidence: .unknown,
                recoverySuggestion: "Read the version build relationship, including its data member.")
        }
        guard relationship.data == nil || relationship.data?.type == "builds" else {
            return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Read the build relationship type.")
        }
        guard relationship.data?.id == buildID else {
            guard relationship.hasExplicitNull, Self.versionState(version) != "UNKNOWN" else {
                return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Resolve the existing build binding and version state.")
            }
            return pendingSetting(context: context, targets: ["version": version.id, "build": buildID],
                differences: ["bound": relationship.data?.id ?? "absent"],
                eligible: relationship.hasExplicitNull && Self.versionState(version) != "UNKNOWN"
                    && !Self.uneditableVersionStates.contains(Self.versionState(version)))
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: [
            ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
            ReleaseEvidenceKey.buildUploadID: uploadID.isEmpty ? .null : .string(uploadID),
            ReleaseEvidenceKey.remoteBuildID: .string(buildID),
            "bound_build_id": .string(buildID),
        ])
    }

    func bindBuild(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async -> ReleaseStepApplication {
        var writes = AuthoringWrites()
        do {
            guard let version = try await existingVersion(plan: plan, context: context) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "No App Store version record to bind a build to."
                )
            }
            // The run's own journal, not the plan or a fresh lookup, says which
            // build this release is about.
            guard let identity = sealedBuildIdentity(plan: plan, context: context) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "No sealed remote build identity to bind."
                )
            }
            let buildID = identity.buildID
            let uploadID = identity.uploadID
            let state = Self.versionState(version)
            guard !Self.uneditableVersionStates.contains(state) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "App Store version \(version.id) is \(state) and cannot be edited."
                )
            }
            // Replacing a different bound build needs its own confirmation, never
            // a silent overwrite.
            let current = version.relationships?.build?.data?.id
            if current != buildID, current != nil {
                return .init(
                    state: .failed, evidence: [:],
                    message: "Version \(version.id) already points at build \(current ?? "?"); replacing it is a separate decision."
                )
            }
            if current == nil {
                guard state != "UNKNOWN", recoveryStillSafe(context: context,
                    targets: ["version": version.id, "build": buildID], differences: ["bound": "absent"]) else {
                    return .init(state: .unknown, recoverySuggestion: "Reconcile the original build target and version state.")
                }
                guard version.relationships?.build?.hasExplicitNull == true else {
                    return .init(state: .unknown, recoverySuggestion: "Read the explicit build relationship before binding.")
                }
                writes.begin()
                try await client.bindAppStoreVersionBuild(versionID: version.id, buildID: buildID)
                writes.landed()
            }
            let readBack = try await existingVersion(plan: plan, context: context)
            guard let bound = readBack?.relationships?.build?.data?.id, bound == buildID else {
                return .init(
                    state: .unknown, evidence: [:],
                    message: "Version did not read back pointing at build \(buildID).",
                    recoverySuggestion: "Reconcile to read version \(version.id)'s build relationship again; if it names another build, that is a separate decision, not a retry."
                )
            }
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
                ReleaseEvidenceKey.buildUploadID: uploadID.isEmpty ? .null : .string(uploadID),
                ReleaseEvidenceKey.remoteBuildID: .string(buildID),
                "bound_build_id": .string(bound),
            ], message: nil)
        } catch {
            return authoringFailure(error, operation: "binding the App Store build", writes: writes)
        }
    }

    func observeReleaseSchedule(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        guard let version = try await existingVersion(plan: plan, context: context) else {
            return .init(state: .notSatisfied, confidence: .definitive)
        }
        let wanted = plan.appStore.releasePolicy.ascReleaseType
        guard version.attributes?.releaseType == wanted else {
            return pendingSetting(context: context, targets: ["version": version.id],
                differences: ["release_type": version.attributes?.releaseType ?? "unknown"],
                eligible: version.attributes?.releaseType != nil && Self.versionState(version) != "UNKNOWN"
                    && !Self.uneditableVersionStates.contains(Self.versionState(version)))
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: [
            ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
            "release_type": .string(wanted),
            "release_type_observation": .string("matched"),
        ])
    }

    func setReleaseSchedule(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async -> ReleaseStepApplication {
        var writes = AuthoringWrites()
        do {
            guard let version = try await existingVersion(plan: plan, context: context) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "No App Store version record to set a release schedule on."
                )
            }
            let wanted = plan.appStore.releasePolicy.ascReleaseType
            let state = Self.versionState(version)
            guard !Self.uneditableVersionStates.contains(state) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "App Store version \(version.id) is \(state) and cannot be edited."
                )
            }
            if version.attributes?.releaseType != wanted {
                guard state != "UNKNOWN", let current = version.attributes?.releaseType,
                    recoveryStillSafe(context: context, targets: ["version": version.id], differences: ["release_type": current]) else {
                    return .init(state: .unknown, recoverySuggestion: "Reconcile the original release schedule and version state.")
                }
                writes.begin()
                _ = try await client.updateAppStoreVersionReleaseType(
                    versionID: version.id, releaseType: wanted
                )
                writes.landed()
            }
            let readBack = try await client.getAppStoreVersion(id: version.id)
            guard readBack.attributes?.releaseType == wanted else {
                return .init(
                    state: .unknown, evidence: [:],
                    message: "Release type did not read back as \(wanted).",
                    recoverySuggestion: "Reconcile to read version \(version.id)'s release type again before any further change."
                )
            }
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
                "release_type": .string(wanted),
                "release_type_observation": .string("matched"),
            ], message: nil)
        } catch {
            return authoringFailure(error, operation: "setting the App Store release schedule", writes: writes)
        }
    }

    func observeExportCompliance(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        guard let declared = plan.appStore.usesNonExemptEncryption else {
            return .init(
                state: .unknown, confidence: .unknown,
                recoverySuggestion: "Export compliance is a declaration and the plan carries none."
            )
        }
        guard let identity = sealedBuildIdentity(plan: plan, context: context) else {
            return .init(
                state: .unknown, confidence: .unknown,
                recoverySuggestion: "No earlier step has sealed which build this release is about."
            )
        }
        let complianceBuild = try await client.getBuild(id: identity.buildID)
        // Absent is not `false`: an undeclared build must stay not-satisfied
        // so the declaration is actually written.
        guard complianceBuild.id == identity.buildID, let attributes = complianceBuild.attributes else {
            return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Read the sealed build ID and its encryption attributes.")
        }
        guard attributes.usesNonExemptEncryption == declared else {
            return pendingSetting(context: context, targets: ["build": identity.buildID],
                differences: ["encryption": attributes.usesNonExemptEncryption.map(String.init) ?? "undeclared"], eligible: true)
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: [
            ReleaseEvidenceKey.buildUploadID: .string(identity.uploadID),
            ReleaseEvidenceKey.remoteBuildID: .string(identity.buildID),
            "uses_non_exempt_encryption": .string(declared ? "true" : "false"),
            "export_compliance_observation": .string("matched"),
        ])
    }

    func declareExportCompliance(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async -> ReleaseStepApplication {
        guard let identity = sealedBuildIdentity(plan: plan, context: context) else {
            return .init(
                state: .failed, evidence: [:],
                message: "No sealed remote build identity to declare compliance for."
            )
        }
        let buildID = identity.buildID
        let uploadID = identity.uploadID
        // Absent is never `false`.
        guard let declared = plan.appStore.usesNonExemptEncryption else {
            return .init(
                state: .failed, evidence: [:],
                message: "Export compliance is a declaration and the plan carries none."
            )
        }
        var writes = AuthoringWrites()
        do {
            let current = try await client.getBuild(id: buildID)
            guard current.id == buildID, let attributes = current.attributes else {
                return .init(state: .unknown, recoverySuggestion: "Read the exact build and compliance attributes.")
            }
            if attributes.usesNonExemptEncryption != declared {
                guard recoveryStillSafe(context: context, targets: ["build": buildID], differences: ["encryption": attributes.usesNonExemptEncryption.map(String.init) ?? "undeclared"]) else {
                    return .init(state: .unknown, recoverySuggestion: "Reconcile the original compliance declaration.")
                }
                writes.begin()
                _ = try await client.setBuildExportCompliance(
                    buildID: buildID, usesNonExemptEncryption: declared
                )
                writes.landed()
            }
            let readBack = try await client.getBuild(id: buildID)
            guard readBack.attributes?.usesNonExemptEncryption == declared else {
                return .init(
                    state: .unknown, evidence: [:],
                    message: "Export compliance did not read back as \(declared).",
                    recoverySuggestion: "Reconcile to read build \(buildID)'s encryption declaration again before any further change."
                )
            }
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.buildUploadID: uploadID.isEmpty ? .null : .string(uploadID),
                ReleaseEvidenceKey.remoteBuildID: .string(buildID),
                "uses_non_exempt_encryption": .string(declared ? "true" : "false"),
                "export_compliance_observation": .string("matched"),
            ], message: nil)
        } catch {
            return authoringFailure(error, operation: "declaring export compliance", writes: writes)
        }
    }

    func observePhasedRelease(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        guard let version = try await existingVersion(plan: plan, context: context) else {
            return .init(state: .notSatisfied, confidence: .definitive)
        }
        // A missing record is definitively not configured, but an unreadable one
        // is unknown: a definitive `notSatisfied` authorizes a write, so a 401 or
        // 429 must never become one.
        let phased: ASCAppStoreVersionPhasedReleaseResource?
        do { phased = try await client.getAppStoreVersionPhasedRelease(versionID: version.id) }
        catch let error as OpsError where error.code == .remoteStateError {
            phased = nil
        } catch {
            return .init(
                state: .unknown, confidence: .unknown,
                recoverySuggestion: "Could not read the phased release record: \(error)."
            )
        }
        guard let phasedState = phased?.attributes?.phasedReleaseState else {
            return .init(state: .notSatisfied, confidence: .definitive)
        }
        // Configured means a recognised state, not an active rollout: App Store
        // Connect keeps a prepared version's phased release INACTIVE until release.
        guard ASCPhasedReleaseState(rawValue: phasedState) != nil else {
            return .init(state: .notSatisfied, confidence: .definitive)
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: [
            ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
            // The category, not the live value: the rollout advances on its own,
            // and a sealed live state would wedge later reconciles.
            "phased_release_state": .string("CONFIGURED_BY_PLAN"),
            "phased_release_observation": .string("matched"),
        ])
    }

    /// This tool never creates or changes the phased release; a human sets it in
    /// App Store Connect, so apply can only say so.
    func configurePhasedRelease() -> ReleaseStepApplication {
        .init(
            state: .unknown, evidence: [:],
            message: "Phased release is configured in App Store Connect, not by this tool.",
            recoverySuggestion: "Set the version's phased release to ACTIVE or PAUSED in App Store Connect, then rerun reconcile; this step only observes it."
        )
    }
}
