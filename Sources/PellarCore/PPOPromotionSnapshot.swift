import Foundation

/// Content identity survives creation of new placements or legacy media records.
public struct PPOPromotionMediaIdentity: Codable, Equatable, Hashable, Sendable {
    public enum Storage: String, Codable, Sendable { case libraryAsset, legacyChecksum }
    public let storage: Storage
    public let value: String
    public let previewFrameTimeCode: String?
    public init(storage: Storage, value: String, previewFrameTimeCode: String? = nil) {
        self.storage = storage; self.value = value; self.previewFrameTimeCode = previewFrameTimeCode
    }

    func validate() throws {
        if let frame = previewFrameTimeCode {
            guard !frame.isEmpty, frame.utf8.count <= 128, !frame.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw PPOPromotionSnapshot.invalid()
            }
        }
        switch storage {
        case .libraryAsset:
            guard PhasedReleasePolicyContext.validResourceID(value) else { throw PPOPromotionSnapshot.invalid() }
        case .legacyChecksum:
            guard [32, 64].contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw PPOPromotionSnapshot.invalid()
            }
        }
    }
}

public struct PPOPromotionMediaEffect: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case screenshot, preview }
    public let locale: String
    public let displayGroup: String
    public let kind: Kind
    public let baseline: [PPOPromotionMediaIdentity]
    public let replacement: [PPOPromotionMediaIdentity]
    public init(locale: String, displayGroup: String, kind: Kind,
                baseline: [PPOPromotionMediaIdentity], replacement: [PPOPromotionMediaIdentity]) {
        self.locale = locale; self.displayGroup = displayGroup; self.kind = kind
        self.baseline = baseline; self.replacement = replacement
    }
    public var key: String { locale + "/" + displayGroup + "/" + kind.rawValue }
    func validate() throws {
        guard PhasedReleasePolicyContext.validResourceID(locale), PhasedReleasePolicyContext.validResourceID(displayGroup),
              baseline.count <= 100, replacement.count <= 100,
              Set(baseline).count == baseline.count, Set(replacement).count == replacement.count else {
            throw PPOPromotionSnapshot.invalid()
        }
        for value in baseline + replacement { try value.validate() }
    }
}

/// Runtime preparation must establish complete ownership, processing and media
/// reads; this context binds their exact effects to the existing API grant.
public struct PPOPromotionSnapshot: Codable, Equatable, Sendable {
    public struct Treatment: Codable, Equatable, Sendable {
        public let id: String
        public let experimentID: String
        public let promotedDate: String?
        public init(id: String, experimentID: String, promotedDate: String? = nil) {
            self.id = id; self.experimentID = experimentID; self.promotedDate = promotedDate
        }
    }
    public struct Experiment: Codable, Equatable, Sendable {
        public let id: String
        public let appID: String
        public let platform: String
        public let state: String
        public let startDate: String?
        public let endDate: String?
        public let treatments: [Treatment]
        public init(id: String, appID: String, platform: String, state: String, startDate: String? = nil,
                    endDate: String? = nil, treatments: [Treatment]) {
            self.id = id; self.appID = appID; self.platform = platform; self.state = state
            self.startDate = startDate; self.endDate = endDate; self.treatments = treatments
        }
    }
    public struct Version: Codable, Equatable, Sendable {
        public let id: String
        public let appID: String
        public let platform: String
        public let state: String
        public init(id: String, appID: String, platform: String, state: String) {
            self.id = id; self.appID = appID; self.platform = platform; self.state = state
        }
    }
    public let schemaVersion: String
    public let projectID: String
    public let policySHA256: String
    public let bundleID: String
    public let appID: String
    public let experiment: Experiment
    public let treatmentID: String
    public let version: Version
    public let mediaEffects: [PPOPromotionMediaEffect]
    public let observedAt: String

    public init(projectID: String, policySHA256: String, bundleID: String, appID: String,
                experiment: Experiment, treatmentID: String, version: Version,
                mediaEffects: [PPOPromotionMediaEffect], observedAt: String) {
        schemaVersion = PellarSchemaVersion.v1; self.projectID = projectID; self.policySHA256 = policySHA256
        self.bundleID = bundleID; self.appID = appID; self.experiment = experiment
        self.treatmentID = treatmentID; self.version = version; self.mediaEffects = mediaEffects
        self.observedAt = observedAt
    }

    public static let effectDescription = "Irreversibly apply this exact treatment's screenshots and previews to the selected App Store version. This does not select a winner, change the default app icon, start or stop a test, or publish a binary."

    public func validate() throws {
        let safe = PhasedReleasePolicyContext.validResourceID
        guard schemaVersion == PellarSchemaVersion.v1, safe(projectID), AssetLibraryPlan.validSHA(policySHA256),
              safe(bundleID), bundleID.contains("."), [appID, experiment.id, treatmentID, version.id].allSatisfy(safe),
              experiment.appID == appID, version.appID == appID,
              experiment.platform == "IOS", version.platform == experiment.platform,
              ["READY_FOR_DISTRIBUTION", "PREPARE_FOR_SUBMISSION"].contains(version.state),
              let observed = Self.date(observedAt), !experiment.treatments.isEmpty, experiment.treatments.count <= 3,
              Set(experiment.treatments.map(\.id)).count == experiment.treatments.count,
              experiment.treatments.contains(where: { $0.id == treatmentID }),
              experiment.treatments.allSatisfy({ safe($0.id) && $0.experimentID == experiment.id && $0.promotedDate == nil }),
              !mediaEffects.isEmpty, mediaEffects.count <= 1000,
              Set(mediaEffects.map(\.key)).count == mediaEffects.count,
              mediaEffects.map(\.key) == mediaEffects.map(\.key).sorted(),
              mediaEffects.contains(where: { $0.baseline != $0.replacement }),
              mediaEffects.contains(where: { !$0.replacement.isEmpty }) else { throw Self.invalid() }
        switch experiment.state {
        case "APPROVED":
            guard experiment.startDate == nil, experiment.endDate == nil else { throw Self.invalid() }
        case "STOPPED", "COMPLETED":
            guard let rawStart = experiment.startDate, let start = Self.date(rawStart),
                  let rawEnd = experiment.endDate, let end = Self.date(rawEnd),
                  start <= end, end <= observed else { throw Self.invalid() }
        default: throw Self.invalid()
        }
        for effect in mediaEffects { try effect.validate() }
    }

    public func operationInput() throws -> APIOperationInput {
        try validate()
        return .init(operationID: "appStoreVersionPromotions_createInstance", body: ["data": [
            "type": "appStoreVersionPromotions", "relationships": [
                "appStoreVersion": ["data": ["type": "appStoreVersions", "id": .string(version.id)]],
                "appStoreVersionExperimentTreatment": ["data": ["type": "appStoreVersionExperimentTreatments", "id": .string(treatmentID)]]]]])
    }

    public var factsSHA256: String {
        get throws {
            try validate()
            var facts = try CanonicalJSON.object(from: self)
            facts.removeValue(forKey: "observedAt")
            return try CanonicalJSON.sha256(of: facts)
        }
    }

    private static func date(_ value: String) -> Date? {
        if let date = ISO8601DateFormatter().date(from: value) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value)
    }
    static func invalid() -> OpsError {
        .init(code: .interactionRequired, message: "PPO promotion needs exact same-app identities, an unpromoted treatment, complete ordered media effects and a non-running experiment. Nothing was written.", details: ["remoteWrites": false])
    }
}
