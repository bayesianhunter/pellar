import PellarASC
import PellarCore
import Foundation

/// Read-only: authorization, durable intent and the HTTP dispatch belong to the engine.
public struct PhasedReleaseExecution: Sendable {
    private let client: ASCClient
    private let projectPolicy: any ReleaseProjectPolicyProviding
    private let now: @Sendable () -> Date

    public init(client: ASCClient, projectPolicy: any ReleaseProjectPolicyProviding,
        now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client; self.projectPolicy = projectPolicy; self.now = now
    }

    public func prepare(projectID: String, appID: String? = nil, versionID: String,
        action: PhasedReleaseAction) async throws -> PhasedReleasePolicyContext {
        let policy = try await projectPolicy.currentPolicy(projectID: projectID)
        guard policy.projectID == projectID, policy.releaseEnabled,
              let appID = appID ?? policy.ascAppID,
              policy.ascAppID.map({ $0 == appID }) ?? true,
              [appID, versionID].allSatisfy(PhasedReleasePolicyContext.validResourceID)
        else { throw Self.rejected("Current project policy does not enable the exact app identity.") }
        let app = try await client.getApp(id: appID)
        guard app.id == appID, let bundleID = app.attributes?.bundleId,
              bundleID == policy.expectedBundleIdentifier else {
            throw Self.rejected("ASC app identity does not match current project policy.")
        }
        let version = try await client.getAppStoreVersion(id: versionID, includeApp: true)
        guard version.id == versionID,
              let platform = version.attributes?.platform, ["IOS", "MAC_OS", "TV_OS"].contains(platform),
              let marketingVersion = version.attributes?.versionString, !marketingVersion.isEmpty,
              let buildID = version.relationships?.build?.data?.id,
              version.relationships?.build?.data?.type == "builds",
              PhasedReleasePolicyContext.validResourceID(buildID),
              Self.appRelationshipMatches(version, appID: appID) else {
            throw Self.rejected("Exact App Store version identity or build relationship is unproven.")
        }
        let state = try Self.versionState(version)
        let matches = try await client.listAppStoreVersions(appID: appID,
            marketingVersion: marketingVersion, platform: platform, includeApp: true)
        guard matches.count == 1, let scoped = matches.first, scoped.id == versionID,
              scoped.attributes?.platform == platform, scoped.attributes?.versionString == marketingVersion,
              scoped.relationships?.build?.data?.type == "builds",
              scoped.relationships?.build?.data?.id == buildID,
              Self.appRelationshipMatches(scoped, appID: appID),
              try Self.versionState(scoped) == state else {
            throw Self.rejected("Global and app-scoped version observations do not identify the same binary.")
        }
        let build = try await client.getBuild(id: buildID)
        guard build.id == buildID, let buildNumber = build.attributes?.version, !buildNumber.isEmpty,
              build.attributes?.processingState == "VALID", build.attributes?.expired == false,
              build.attributes?.buildAudienceType == "APP_STORE_ELIGIBLE" else {
            throw Self.rejected("The exact build is not proven VALID, unexpired and App Store eligible.")
        }
        let versions = try await client.listAppStoreVersions(appID: appID, platform: platform, includeApp: true)
        var witnesses: [(String, String)] = []
        for prior in versions where prior.id != versionID && prior.attributes?.platform == platform {
            guard PhasedReleasePolicyContext.validResourceID(prior.id),
                  Self.appRelationshipMatches(prior, appID: appID),
                  let priorState = try? Self.versionState(prior),
                  ReleasePlan.everReleasedAppStoreVersionStates.contains(priorState) else { continue }
            witnesses.append((prior.id, priorState))
        }
        // A positive witness is sufficient. A bounded list never proves a first release.
        guard let prior = witnesses.sorted(by: { $0.0 < $1.0 }).first else {
            throw OpsError(code: .interactionRequired,
                message: "A prior public release is unproven; phased release remains closed.",
                details: ["reason": "first_or_unproven"])
        }
        let baseline: PhasedReleaseBaseline
        do {
            if let phase = try await client.getAppStoreVersionPhasedRelease(versionID: versionID) {
                guard PhasedReleasePolicyContext.validResourceID(phase.id),
                      let phaseState = phase.attributes?.phasedReleaseState,
                      ASCPhasedReleaseState(rawValue: phaseState) != nil,
                      !(phaseState == "INACTIVE" && (phase.attributes?.startDate != nil
                        || (phase.attributes?.currentDayNumber ?? 0) > 0
                        || (phase.attributes?.totalPauseDuration ?? 0) > 0)) else {
                    throw Self.rejected("Phased release identity, state, start date or counters are inconsistent.")
                }
                // Apple's integer has no documented unit; bind it without computing a budget.
                baseline = .init(phaseID: phase.id, state: phaseState, startDate: phase.attributes?.startDate,
                    currentDay: phase.attributes?.currentDayNumber, totalPauseDuration: phase.attributes?.totalPauseDuration)
            } else {
                baseline = .init()
            }
        } catch let error as OpsError where error.details?["httpStatus"] == .int(404) {
            baseline = .init()
        }
        guard baseline.currentDay.map({ $0 >= 0 }) ?? true,
              baseline.totalPauseDuration.map({ $0 >= 0 }) ?? true else {
            throw Self.rejected("Phased release counters are inconsistent.")
        }
        if let date = baseline.startDate {
            let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard ISO8601DateFormatter().date(from: date) != nil || fractional.date(from: date) != nil else {
                throw Self.rejected("Phased release start date is unrecognized.")
            }
        }
        let context = PhasedReleasePolicyContext(projectID: projectID, policySHA256: try policy.policySHA256,
            appID: appID, bundleID: bundleID, versionID: versionID, platform: platform,
            marketingVersion: marketingVersion, versionState: state, buildID: buildID, buildNumber: buildNumber,
            priorReleasedVersionID: prior.0, priorReleasedVersionState: prior.1, action: action,
            observedAt: ISO8601DateFormatter().string(from: now()), baseline: baseline)
        let configuration = action == .configureInactive || action == .cancelUnstarted
        let eligibleState = configuration ? PhasedReleasePolicyContext.configurableStates.contains(state) : state == "READY_FOR_DISTRIBUTION"
        if eligibleState && ((action == .cancelUnstarted && baseline.phaseID == nil)
            || (baseline.phaseID != nil && baseline.state == action.desiredState)) {
            throw OpsError(code: .interactionRequired, message: "The observed phased action is already satisfied; no mutation was prepared.",
                details: ["alreadySatisfied": true])
        }
        try context.validate()
        try await verifyPolicy(policy)
        return context
    }

    package static func matches(_ context: PhasedReleasePolicyContext, transport: any ASCTransporting) async throws -> Bool {
        try context.validate()
        let client = ASCClient(transport: transport)
        let version = try await client.getAppStoreVersion(id: context.versionID, includeApp: true)
        guard version.id == context.versionID, version.attributes?.platform == context.platform,
              version.attributes?.versionString == context.marketingVersion,
              version.relationships?.app?.data == ASCResourceLinkage(type: "apps", id: context.appID),
              version.relationships?.build?.data == ASCResourceLinkage(type: "builds", id: context.buildID) else { return false }
        let phase: ASCAppStoreVersionPhasedReleaseResource?
        do {
            phase = try await client.getAppStoreVersionPhasedRelease(versionID: context.versionID)
        } catch let error as OpsError where error.details?["httpStatus"] == .int(404) {
            guard context.action == .cancelUnstarted,
                  case .array(let rows)? = error.details?["ascDiagnostics"], !rows.isEmpty else { return false }
            return rows.allSatisfy { $0["status"] == "404" && $0["code"] == "NOT_FOUND" }
        }
        guard let phase else { return context.action == .cancelUnstarted }
        guard let desired = context.action.desiredState, let attributes = phase.attributes,
              attributes.phasedReleaseState == desired,
              context.baseline.phaseID.map({ $0 == phase.id }) ?? true,
              (attributes.currentDayNumber ?? 0) >= 0, (attributes.totalPauseDuration ?? 0) >= 0 else { return false }
        if desired == "INACTIVE" {
            return attributes.startDate == nil && (attributes.currentDayNumber ?? 0) == 0 && (attributes.totalPauseDuration ?? 0) == 0
        }
        return try versionState(version) == "READY_FOR_DISTRIBUTION"
    }

    public func validate(plan: APIMutationPlan) async throws {
        guard case .phasedRelease(let context)? = plan.draft.policyContext,
              plan.draft.runtimeBindings.isEmpty else {
            throw Self.rejected("An exact phased policy context without runtime targets is required.")
        }
        try context.validate()
        try plan.draft.policyContext?.validate(input: plan.draft.input)
        let fresh = try await prepare(projectID: context.projectID, appID: context.appID,
            versionID: context.versionID, action: context.action)
        guard try fresh.factsSHA256 == context.factsSHA256 else {
            throw Self.rejected("Phased release policy or baseline changed; prepare a new exact plan.")
        }
        let current = try await projectPolicy.currentPolicy(projectID: context.projectID)
        guard current.projectID == context.projectID, current.releaseEnabled,
              try current.policySHA256 == context.policySHA256 else {
            throw Self.rejected("Current project policy changed; prepare a new exact plan.")
        }
    }

    private func verifyPolicy(_ expected: ReleaseProjectPolicySnapshot) async throws {
        let current = try await projectPolicy.currentPolicy(projectID: expected.projectID)
        guard current.releaseEnabled, current == expected else {
            throw Self.rejected("Project policy changed during observation; prepare again.")
        }
    }

    private static func appRelationshipMatches(_ version: ASCAppStoreVersionResource, appID: String) -> Bool {
        guard let relationship = version.relationships?.app else { return true }
        return relationship.data?.type == "apps" && relationship.data?.id == appID
    }

    private static func versionState(_ version: ASCAppStoreVersionResource) throws -> String {
        let current = version.attributes?.appVersionState, legacy = version.attributes?.appStoreState
        // Renamed states map to the same stage; otherwise both must agree, and a
        // legacy value cannot override the modern one.
        func normalized(_ value: String) -> String {
            switch value {
            case "READY_FOR_SALE": "READY_FOR_DISTRIBUTION"
            case "PROCESSING_FOR_APP_STORE": "PROCESSING_FOR_DISTRIBUTION"
            default: value
            }
        }
        if let current, ASCAppVersionState(rawValue: current) == nil {
            throw rejected("App Store version has an unknown current state.")
        }
        if let current, let legacy, normalized(current) != normalized(legacy) {
            throw rejected("Current and legacy App Store version states conflict.")
        }
        guard let raw = current ?? legacy,
              ASCAppVersionState(rawValue: normalized(raw)) != nil
                || ReleasePlan.everReleasedAppStoreVersionStates.contains(raw) else {
            throw rejected("App Store version state is missing or unknown.")
        }
        return normalized(raw)
    }

    private static func rejected(_ message: String) -> OpsError {
        .init(code: .interactionRequired, message: message)
    }
}
