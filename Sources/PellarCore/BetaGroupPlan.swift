import Foundation

/// A single group mutation, separate from build delivery and its grants.
public struct BetaGroupPlan: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case create, update }
    public struct Draft: Codable, Equatable, Sendable {
        public let schemaVersion: String
        public let createdAt: String
        public let appID: String
        public let bundleID: String
        public let action: Action
        public let groupID: String?
        public let baseline: [String: JSONValue]?
        public let attributes: [String: JSONValue]
        public init(createdAt: String, appID: String, bundleID: String, action: Action,
                    groupID: String? = nil, baseline: [String: JSONValue]? = nil, attributes: [String: JSONValue]) {
            schemaVersion = PellarSchemaVersion.v1; self.createdAt = createdAt; self.appID = appID; self.bundleID = bundleID
            self.action = action; self.groupID = groupID; self.baseline = baseline; self.attributes = attributes
        }
    }
    public let draft: Draft
    public let planHash: String
    public static let fields: Set<String> = ["name", "isInternalGroup", "hasAccessToAllBuilds", "publicLinkEnabled", "publicLinkLimitEnabled", "publicLinkLimit"]
    public static let updateFields: Set<String> = ["name", "publicLinkEnabled", "publicLinkLimitEnabled", "publicLinkLimit"]
    public static func create(_ draft: Draft) throws -> Self {
        let plan = try Self(draft: draft, planHash: CanonicalJSON.sha256(of: draft))
        try plan.validate(); return plan
    }
    public var desired: [String: JSONValue] {
        var value = draft.baseline ?? [:]
        if draft.action == .create, draft.attributes["isInternalGroup"] == .bool(false) {
            value = ["hasAccessToAllBuilds": .bool(false), "publicLinkEnabled": .bool(false), "publicLinkLimitEnabled": .bool(false)]
        }
        value.merge(draft.attributes) { _, new in new }; return value
    }
    public var requestAttributes: [String: JSONValue] { draft.action == .create ? desired : draft.attributes }
    public func validate() throws {
        let d = draft
        guard d.schemaVersion == PellarSchemaVersion.v1, ISO8601DateFormatter().date(from: d.createdAt) != nil,
              AssetLibraryPlan.validID(d.appID), AssetLibraryPlan.validID(d.bundleID), d.bundleID.contains("."),
              !d.attributes.isEmpty, Set(d.attributes.keys).isSubset(of: Self.fields),
              planHash == (try CanonicalJSON.sha256(of: d)) else { throw Self.invalid("Invalid beta-group plan identity, schema, attributes or hash.") }
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: self))
        try Self.validateFields(d.attributes, allowNull: false)
        switch d.action {
        case .create:
            guard d.groupID == nil, d.baseline == nil, case .string? = d.attributes["name"],
                  case .bool? = d.attributes["isInternalGroup"] else { throw Self.invalid("Create requires name and explicit isInternalGroup, with no existing group/baseline.") }
            if d.attributes["isInternalGroup"] == .bool(true) {
                guard case .bool? = d.attributes["hasAccessToAllBuilds"] else { throw Self.invalid("Explicitly choose hasAccessToAllBuilds=false for manual assignment or true for automatic internal access.") }
            } else if let access = d.attributes["hasAccessToAllBuilds"], access != .bool(false) {
                throw Self.invalid("External groups cannot receive every build automatically.")
            }
        case .update:
            guard let id = d.groupID, AssetLibraryPlan.validID(id), let baseline = d.baseline,
                  Set(baseline.keys) == Self.fields, case .string? = baseline["name"],
                  case .bool? = baseline["isInternalGroup"], Set(d.attributes.keys).isSubset(of: Self.updateFields),
                  desired != baseline else { throw Self.invalid("Update requires exact group/baseline and changed supported PATCH fields; audience and automatic access cannot be patched.") }
            try Self.validateFields(baseline, allowNull: true)
        }
        let publicFields: Set<String> = ["publicLinkEnabled", "publicLinkLimitEnabled", "publicLinkLimit"]
        if desired["isInternalGroup"] == .bool(true), !Set(d.attributes.keys).isDisjoint(with: publicFields) {
            throw Self.invalid("Public-link settings apply only to external groups.")
        }
        if desired["publicLinkLimitEnabled"] == .bool(true), Self.limit(desired["publicLinkLimit"]) == nil {
            throw Self.invalid("A public-link limit cannot be enabled without its exact valid value.")
        }
        if d.attributes["publicLinkLimit"] != nil, desired["publicLinkLimitEnabled"] == .bool(false),
           d.attributes["publicLinkLimitEnabled"] == nil {
            throw Self.invalid("Setting a cap while leaving the link unbounded requires an explicit publicLinkLimitEnabled policy.")
        }
        if desired["publicLinkEnabled"] == .bool(true) {
            if (d.action == .create || d.baseline?["publicLinkEnabled"] != .bool(true)),
               d.attributes["publicLinkLimitEnabled"] == nil {
                throw Self.invalid("Opening a public link requires an explicit bounded/unbounded policy; a closed-link default is not consent.")
            }
            guard case .bool(let limited)? = desired["publicLinkLimitEnabled"],
                  !limited || Self.limit(desired["publicLinkLimit"]) != nil else {
                throw Self.invalid("Enabling a public link requires an explicit bounded/unbounded policy and, when bounded, its exact limit.")
            }
        }
    }
    private static func limit(_ value: JSONValue?) -> Int? {
        guard case .int(let n)? = value, (1...10_000).contains(n) else { return nil }; return n
    }
    private static func validateFields(_ fields: [String: JSONValue], allowNull: Bool) throws {
        for (key, value) in fields {
            if allowNull, value == .null { continue }
            switch (key, value) {
            case ("name", .string(let name)) where !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= 255: break
            case ("publicLinkLimit", .int) where limit(value) != nil: break
            case ("isInternalGroup", .bool), ("hasAccessToAllBuilds", .bool), ("publicLinkEnabled", .bool), ("publicLinkLimitEnabled", .bool): break
            default: throw invalid("Invalid beta-group field \(key).")
            }
        }
    }
    static func invalid(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
}

public struct BetaGroupAuthorization: Codable, Sendable {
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
    public func authorize(plan: BetaGroupPlan, journal: BetaJournal, at now: Date) throws {
        try plan.validate()
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: self))
        guard schemaVersion == PellarSchemaVersion.v1, planHash == plan.planHash, runID == journal.runID,
              AssetLibraryPlan.validID(authorizationID), !confirmationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              GrantWindow(authorizedAt: authorizedAt, expiresAt: expiresAt)?.permits(at: now, maximumDuration: 7 * 24 * 3600) == true,
              journal.status != "complete", journal.status != "cancelled",
              !journal.events.contains(where: { $0.kind == .abortedNoWrite && $0.evidence["authorization_id"] == .string(authorizationID) }) else {
            throw OpsError(code: .authorizationError, message: "Beta-group grant must bind the exact plan/run, direct confirmation and bounded original time window.")
        }
        if let intent = journal.intent {
            guard intent.evidence["authorization_id"] == .string(authorizationID),
                  intent.evidence["authorization_sha256"] == .string(try CanonicalJSON.sha256(of: self)) else {
                throw OpsError(code: .authorizationError, message: "An in-flight beta-group grant cannot be replaced or renewed.")
            }
        }
    }
}

public enum BetaGroupFiles {
    public static func read<T: Codable>(_ type: T.Type, at url: URL) throws -> T {
        guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: url.path, maximumBytes: 128 * 1024,
            requiresPrivateOwnership: true, subject: "beta-group artifact") else { throw BetaGroupPlan.invalid("Beta-group artifact is missing.") }
        do {
            try SecretScanner.rejectSecrets(in: bytes)
            let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            let value = try JSONDecoder().decode(type, from: bytes)
            if value is BetaGroupPlan {
                try keys(object, allowed: ["draft", "planHash"])
                try keys(object?["draft"] as? [String: Any], allowed: draftKeys)
            } else if value is BetaGroupPlan.Draft { try keys(object, allowed: draftKeys) }
            else if value is BetaGroupAuthorization {
                try keys(object, allowed: ["schemaVersion", "planHash", "runID", "authorizationID", "confirmationText", "authorizedAt", "expiresAt"])
            }
            return value
        } catch let error as OpsError { throw error }
        catch { throw BetaGroupPlan.invalid("Beta-group artifact has missing or invalid typed fields.") }
    }
    private static let draftKeys: Set<String> = ["schemaVersion", "createdAt", "appID", "bundleID", "action", "groupID", "baseline", "attributes"]
    private static func keys(_ object: [String: Any]?, allowed: Set<String>) throws {
        guard let object, Set(object.keys).isSubset(of: allowed) else { throw BetaGroupPlan.invalid("Unknown beta-group artifact field.") }
    }
    public static func plan(at url: URL) throws -> BetaGroupPlan {
        let plan = try read(BetaGroupPlan.self, at: url); try plan.validate(); return plan
    }
}
