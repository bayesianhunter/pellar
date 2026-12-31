import Foundation

/// A fresh read from the caller's actual project registry, never plan authority.
public struct ReleaseProjectPolicySnapshot: Codable, Equatable, Sendable {
    public let projectID: String
    public let expectedBundleIdentifier: String
    public let expectedTeamID: String?
    public let ascAppID: String?
    public let releaseEnabled: Bool
    public init(projectID: String, expectedBundleIdentifier: String, expectedTeamID: String? = nil, ascAppID: String?, releaseEnabled: Bool) {
        self.projectID = projectID; self.expectedBundleIdentifier = expectedBundleIdentifier
        self.ascAppID = ascAppID; self.releaseEnabled = releaseEnabled
        self.expectedTeamID = expectedTeamID
    }
    public var policySHA256: String { get throws { try CanonicalJSON.sha256(of: self) } }
}
public protocol ReleaseProjectPolicyProviding: Sendable {
    func currentPolicy(projectID: String) async throws -> ReleaseProjectPolicySnapshot
}
public enum PhasedReleaseAction: String, Codable, Sendable {
    case configureInactive = "configure_inactive", pause, resume, complete, cancelUnstarted = "cancel_unstarted"
    public var desiredState: String? {
        switch self { case .configureInactive: "INACTIVE"; case .pause: "PAUSED"; case .resume: "ACTIVE"; case .complete: "COMPLETE"; case .cancelUnstarted: nil }
    }
    public var effectDescription: String {
        switch self {
        case .configureInactive: "Configure an inactive phased update; this does not request initial public release."
        case .pause: "Pause this already-public binary's automatic rollout. Apple limits cumulative pauses to 30 days; remaining budget is not calculated locally."
        case .resume: "Resume this already-public binary's automatic rollout from the paused stage."
        case .complete: "Immediately make this already-public binary available to all users through automatic updates."
        case .cancelUnstarted: "Remove only the inactive, unstarted phased configuration."
        }
    }
}
public struct PhasedReleaseBaseline: Codable, Equatable, Sendable {
    public let phaseID: String?
    public let state: String?
    public let startDate: String?
    public let currentDay: Int?
    public let totalPauseDuration: Int?
    public init(phaseID: String? = nil, state: String? = nil, startDate: String? = nil,
        currentDay: Int? = nil, totalPauseDuration: Int? = nil) {
        self.phaseID = phaseID; self.state = state; self.startDate = startDate
        self.currentDay = currentDay; self.totalPauseDuration = totalPauseDuration
    }
}
public struct PhasedReleasePolicyContext: Codable, Equatable, Sendable {
    package static let configurableStates: Set<String> = [
        "PREPARE_FOR_SUBMISSION", "WAITING_FOR_REVIEW", "IN_REVIEW", "WAITING_FOR_EXPORT_COMPLIANCE",
        "PENDING_DEVELOPER_RELEASE", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED",
    ]
    public let schemaVersion: String
    public let projectID: String
    public let policySHA256: String
    public let appID: String
    public let bundleID: String
    public let versionID: String
    public let platform: String
    public let marketingVersion: String
    public let versionState: String
    public let buildID: String
    public let buildNumber: String
    public let priorReleasedVersionID: String
    public let priorReleasedVersionState: String
    public let action: PhasedReleaseAction
    public let observedAt: String
    public let baseline: PhasedReleaseBaseline
    public init(projectID: String, policySHA256: String, appID: String, bundleID: String,
        versionID: String, platform: String, marketingVersion: String, versionState: String,
        buildID: String, buildNumber: String, priorReleasedVersionID: String, priorReleasedVersionState: String,
        action: PhasedReleaseAction, observedAt: String, baseline: PhasedReleaseBaseline) {
        schemaVersion = PellarSchemaVersion.v1; self.projectID = projectID; self.policySHA256 = policySHA256
        self.appID = appID; self.bundleID = bundleID; self.versionID = versionID; self.platform = platform
        self.marketingVersion = marketingVersion; self.versionState = versionState; self.buildID = buildID; self.buildNumber = buildNumber
        self.priorReleasedVersionID = priorReleasedVersionID; self.priorReleasedVersionState = priorReleasedVersionState
        self.action = action; self.observedAt = observedAt; self.baseline = baseline
    }
    public func validate() throws {
        guard schemaVersion == PellarSchemaVersion.v1, AssetLibraryPlan.validSHA(policySHA256),
              [projectID, appID, bundleID, versionID, platform, marketingVersion, buildID, buildNumber, priorReleasedVersionID].allSatisfy(AssetLibraryPlan.validID),
              bundleID.contains("."), priorReleasedVersionID != versionID,
              ReleasePlan.everReleasedAppStoreVersionStates.contains(priorReleasedVersionState),
              ISO8601DateFormatter().date(from: observedAt) != nil,
              baseline.currentDay.map({ $0 >= 0 }) ?? true, baseline.totalPauseDuration.map({ $0 >= 0 }) ?? true else { throw invalid() }
        guard [appID, versionID, buildID, priorReleasedVersionID].allSatisfy(Self.validResourceID) else { throw invalid() }
        if let id = baseline.phaseID {
            guard Self.validResourceID(id), let state = baseline.state,
                  ["INACTIVE", "ACTIVE", "PAUSED", "COMPLETE"].contains(state) else { throw invalid() }
            if state == "INACTIVE" {
                guard baseline.startDate == nil, baseline.currentDay.map({ $0 == 0 }) ?? true,
                      baseline.totalPauseDuration.map({ $0 == 0 }) ?? true else { throw invalid() }
            }
        } else {
            guard baseline.state == nil, baseline.startDate == nil, baseline.currentDay == nil, baseline.totalPauseDuration == nil else { throw invalid() }
        }
        if let date = baseline.startDate {
            let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard ISO8601DateFormatter().date(from: date) != nil || fractional.date(from: date) != nil else { throw invalid() }
        }
        switch action {
        case .configureInactive:
            guard Self.configurableStates.contains(versionState), baseline.phaseID == nil else { throw invalid() }
        case .cancelUnstarted:
            guard Self.configurableStates.contains(versionState), baseline.phaseID != nil,
                  baseline.state == "INACTIVE", baseline.startDate == nil else { throw invalid() }
        case .pause:
            guard versionState == "READY_FOR_DISTRIBUTION", baseline.state == "ACTIVE" else { throw invalid() }
        case .resume:
            guard versionState == "READY_FOR_DISTRIBUTION", baseline.state == "PAUSED" else { throw invalid() }
        case .complete:
            guard versionState == "READY_FOR_DISTRIBUTION", ["INACTIVE", "ACTIVE", "PAUSED"].contains(baseline.state ?? "") else { throw invalid() }
        }
    }
    public static func validResourceID(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95, 126].contains($0)
        }
    }
    public var factsSHA256: String {
        get throws {
            var object = try CanonicalJSON.object(from: self); object.removeValue(forKey: "observedAt")
            return try CanonicalJSON.sha256(of: object)
        }
    }
    /// Exact bodies only. Nullable states, extra attributes and runtime targets
    /// cannot turn the protected workflow into a raw mutation bypass.
    public func operationInput() throws -> APIOperationInput {
        try validate()
        if action == .configureInactive {
            return .init(operationID: "appStoreVersionPhasedReleases_createInstance", body: ["data": ["type": "appStoreVersionPhasedReleases",
                "attributes": ["phasedReleaseState": "INACTIVE"],
                "relationships": ["appStoreVersion": ["data": ["type": "appStoreVersions", "id": .string(versionID)]]]]])
        }
        guard let id = baseline.phaseID else { throw invalid() }
        if action == .cancelUnstarted { return .init(operationID: "appStoreVersionPhasedReleases_deleteInstance", path: ["id": .string(id)]) }
        guard let desired = action.desiredState else { throw invalid() }
        return .init(operationID: "appStoreVersionPhasedReleases_updateInstance", path: ["id": .string(id)],
            body: ["data": ["type": "appStoreVersionPhasedReleases", "id": .string(id), "attributes": ["phasedReleaseState": .string(desired)]]])
    }
    private func invalid() -> OpsError { .init(code: .configurationError, message: "Phased release context has an unproven identity, prior release, baseline or unsupported transition. Initial public release and ambiguous/null transitions are not allowed.") }
}
public enum APIMutationPolicyContext: Equatable, Sendable {
    case phasedRelease(PhasedReleasePolicyContext)
    case protectedOperation(ProtectedAPIPolicyContext)
    case ppoPromotion(PPOPromotionSnapshot)
    public var projectID: String {
        switch self { case .phasedRelease(let value): value.projectID; case .protectedOperation(let value): value.projectID; case .ppoPromotion(let value): value.projectID }
    }
    public var effectDescription: String {
        switch self { case .phasedRelease(let value): value.action.effectDescription; case .protectedOperation(let value): value.action.effectDescription; case .ppoPromotion: PPOPromotionSnapshot.effectDescription }
    }
    public func validate(input: APIOperationInput) throws {
        switch self {
        case .phasedRelease(let value):
            guard try value.operationInput() == input else {
                throw OpsError(code: .configurationError, message: "Protected API input differs from the exact phased action/context.")
            }
        case .protectedOperation(let value): try value.validate(input: input)
        case .ppoPromotion(let value):
            guard try value.operationInput() == input else {
                throw OpsError(code: .configurationError, message: "Promotion input differs from its exact native target and effects.")
            }
        }
    }
}
extension APIMutationPolicyContext: Codable {
    private enum CodingKeys: String, CodingKey { case kind, phasedRelease, protectedOperation, ppoPromotion }
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "phased_release": self = .phasedRelease(try container.decode(PhasedReleasePolicyContext.self, forKey: .phasedRelease))
        case "protected_operation": self = .protectedOperation(try container.decode(ProtectedAPIPolicyContext.self, forKey: .protectedOperation))
        case "ppo_promotion": self = .ppoPromotion(try container.decode(PPOPromotionSnapshot.self, forKey: .ppoPromotion))
        default: throw OpsError(code: .configurationError, message: "Unknown API mutation policy context.")
        }
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .phasedRelease(let value):
            try container.encode("phased_release", forKey: .kind); try container.encode(value, forKey: .phasedRelease)
        case .protectedOperation(let value):
            try container.encode("protected_operation", forKey: .kind); try container.encode(value, forKey: .protectedOperation)
        case .ppoPromotion(let value):
            try container.encode("ppo_promotion", forKey: .kind); try container.encode(value, forKey: .ppoPromotion)
        }
    }
}
