import Foundation

/// One app-level localized TestFlight description; independent of build What to Test.
public struct BetaDescriptionPlan: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case create, update }
    public struct Draft: Codable, Sendable {
        public let schemaVersion: String
        public let createdAt: String
        public let appID: String
        public let bundleID: String
        public let action: Action
        public let localizationID: String?
        public let baseline: [String: JSONValue]?
        public let attributes: [String: JSONValue]
        public init(createdAt: String, appID: String, bundleID: String, action: Action,
                    localizationID: String? = nil, baseline: [String: JSONValue]? = nil, attributes: [String: JSONValue]) {
            schemaVersion = PellarSchemaVersion.v1; self.createdAt = createdAt; self.appID = appID; self.bundleID = bundleID
            self.action = action; self.localizationID = localizationID; self.baseline = baseline; self.attributes = attributes
        }
    }
    public let draft: Draft
    public let planHash: String
    public var desired: [String: JSONValue] { draft.attributes }
    public static func create(_ draft: Draft) throws -> Self {
        let plan = try Self(draft: draft, planHash: CanonicalJSON.sha256(of: draft))
        try plan.validate(); return plan
    }
    public func validate() throws {
        let d = draft
        guard d.schemaVersion == PellarSchemaVersion.v1, ISO8601DateFormatter().date(from: d.createdAt) != nil,
              AssetLibraryPlan.validID(d.appID), AssetLibraryPlan.validID(d.bundleID), d.bundleID.contains("."),
              Set(d.attributes.keys) == ["locale", "description"],
              case .string(let locale)? = d.attributes["locale"], AssetLibraryPlan.validID(locale),
              case .string(let text)? = d.attributes["description"], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 64 * 1024, planHash == (try CanonicalJSON.sha256(of: d)) else {
            throw Self.invalid("Description plan requires an exact app/bundle, locale and non-empty bounded text; unsupported fields are rejected.")
        }
        let bytes = try CanonicalJSON.data(for: self)
        guard bytes.count <= 128 * 1024 else { throw Self.invalid("Description plan exceeds the private artifact read limit.") }
        try SecretScanner.rejectSecrets(in: bytes)
        switch d.action {
        case .create:
            guard d.localizationID == nil, d.baseline == nil else { throw Self.invalid("Create cannot target an existing localization/baseline.") }
        case .update:
            guard let id = d.localizationID, AssetLibraryPlan.validID(id), let baseline = d.baseline,
                  Set(baseline.keys) == ["locale", "description"], baseline["locale"] == d.attributes["locale"],
                  baseline["description"] == .null || Self.isString(baseline["description"]),
                  baseline != desired else { throw Self.invalid("Update requires the exact ID and unchanged locale, with a changed description and sealed baseline.") }
        }
    }
    private static func isString(_ value: JSONValue?) -> Bool { if case .string? = value { return true }; return false }
    static func invalid(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
}

public struct BetaDescriptionAuthorization: Codable, Sendable {
    public let schemaVersion: String
    public let planHash: String
    public let runID: String
    public let authorizationID: String
    public let confirmationText: String
    public let authorizedAt: String
    public let expiresAt: String
    public init(planHash: String, runID: String, authorizationID: String, confirmationText: String, authorizedAt: String, expiresAt: String) {
        schemaVersion = PellarSchemaVersion.v1; self.planHash = planHash; self.runID = runID; self.authorizationID = authorizationID
        self.confirmationText = confirmationText; self.authorizedAt = authorizedAt; self.expiresAt = expiresAt
    }
    public func authorize(plan: BetaDescriptionPlan, journal: BetaJournal, at now: Date) throws {
        try plan.validate()
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: self))
        guard schemaVersion == PellarSchemaVersion.v1, planHash == plan.planHash, runID == journal.runID,
              AssetLibraryPlan.validID(authorizationID), !confirmationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              GrantWindow(authorizedAt: authorizedAt, expiresAt: expiresAt)?.permits(at: now, maximumDuration: 7 * 24 * 3600) == true,
              journal.status != "complete", journal.status != "cancelled",
              !journal.events.contains(where: { $0.kind == .abortedNoWrite && $0.evidence["authorization_id"] == .string(authorizationID) }) else {
            throw OpsError(code: .authorizationError, message: "Beta-description grant must bind the exact plan/run, direct confirmation and bounded original time window.")
        }
        if let intent = journal.intent {
            guard intent.evidence["authorization_id"] == .string(authorizationID),
                  intent.evidence["authorization_sha256"] == .string(try CanonicalJSON.sha256(of: self)) else {
                throw OpsError(code: .authorizationError, message: "An in-flight beta-description grant cannot be replaced or renewed.")
            }
        }
    }
}

public enum BetaDescriptionFiles {
    public static func read<T: Codable>(_ type: T.Type, at url: URL) throws -> T {
        guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: url.path, maximumBytes: 128 * 1024,
            requiresPrivateOwnership: true, subject: "beta-description artifact") else { throw BetaDescriptionPlan.invalid("Beta-description artifact is missing.") }
        do {
            try SecretScanner.rejectSecrets(in: bytes)
            let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            let value = try JSONDecoder().decode(type, from: bytes)
            if value is BetaDescriptionPlan {
                try keys(object, allowed: ["draft", "planHash"])
                try keys(object?["draft"] as? [String: Any], allowed: draftKeys)
            } else if value is BetaDescriptionPlan.Draft { try keys(object, allowed: draftKeys) }
            else if value is BetaDescriptionAuthorization {
                try keys(object, allowed: ["schemaVersion", "planHash", "runID", "authorizationID", "confirmationText", "authorizedAt", "expiresAt"])
            }
            return value
        } catch let error as OpsError { throw error }
        catch { throw BetaDescriptionPlan.invalid("Beta-description artifact has missing or invalid typed fields.") }
    }
    private static let draftKeys: Set<String> = ["schemaVersion", "createdAt", "appID", "bundleID", "action", "localizationID", "baseline", "attributes"]
    private static func keys(_ object: [String: Any]?, allowed: Set<String>) throws {
        guard let object, Set(object.keys).isSubset(of: allowed) else { throw BetaDescriptionPlan.invalid("Unknown beta-description artifact field.") }
    }
    public static func plan(at url: URL) throws -> BetaDescriptionPlan {
        let plan = try read(BetaDescriptionPlan.self, at: url); try plan.validate(); return plan
    }
}
