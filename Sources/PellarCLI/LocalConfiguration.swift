import PellarASC
import PellarCore
import PellarExecution
import Darwin
import Foundation

/// Where things are on this machine, never what they contain: secret values
/// are not valid fields.
struct LocalConfiguration: Equatable, Sendable {
    static let schemaVersion = PellarSchemaVersion.v1
    static let environmentKey = "PELLAR_CONFIG"
    static let defaultRelativePath = ".config/pellar/config.json"
    static let maximumByteCount = 64 * 1_024
    @TaskLocal static var beforePublish: (@Sendable () throws -> Void)?

    enum Profile: Equatable, Sendable {
        /// A credential config JSON in the `ASC_CONFIG_PATH` format.
        case ascConfig(path: String)
        case inline(identity: APICredentialIdentity, privateKeyPath: String, issuerStatus: IssuerStatus = .unverified)

        /// Tracked only for inline team keys; an `ascConfig` file can change outside Pellar.
        var issuerStatus: IssuerStatus? {
            if case .inline(.team, _, let status) = self { return status }
            return nil
        }
    }

    /// What App Store Connect said about a team key with its issuer ID. Verified is
    /// permanent for that pair: a later 401 means the key was revoked, not that the issuer is wrong.
    enum IssuerStatus: String, Sendable {
        case unverified, verified, rejected
    }

    struct KeychainLocator: Equatable, Sendable {
        enum Purpose: String, Sendable, CaseIterable {
            case reviewDemoAccount = "review_demo_account"
            case crashSymbols = "crash_symbols"
        }
        let purpose: Purpose
        let service: String
        let account: String
    }

    struct Project: Equatable, Sendable {
        let checkout: String?
        var profile: String?
        let keychainLocators: [KeychainLocator]
        var capabilityProfiles: [KeyCapability: String] = [:]
    }

    // Keep Ads profiles out of ASC default selection and capability routes.
    var adsProfiles: [String: AdsProfile] = [:]
    var profiles: [String: Profile]
    func hasProfile(_ name: String) -> Bool { profiles[name] != nil || adsProfiles[name] != nil }

    func adsName(_ requested: String?) throws -> String {
        if let requested {
            try ProfileName.require(requested)
            guard profiles[requested] == nil else { throw Self.invalid("Select an Apple Ads profile. This name belongs to App Store Connect.") }
            return requested
        }
        guard adsProfiles.count <= 1 else {
            throw Self.invalid("Multiple Apple Ads profiles. Select one with --profile after checking profiles list.")
        }
        if let existing = adsProfiles.keys.first { return existing }
        guard profiles["apple-ads"] == nil else { throw Self.invalid("Choose a distinct Apple Ads name with --profile.") }
        return "apple-ads"
    }

    var defaultProfile: String?
    /// Only for capabilities the default key cannot exercise.
    var capabilityProfiles: [KeyCapability: String]
    var projects: [String: Project]
    /// Searched before the organization registry; the first directory that
    /// holds a project ID wins.
    var registryDirectories: [String]

    static let empty = LocalConfiguration(
        profiles: [:], defaultProfile: nil, capabilityProfiles: [:], projects: [:], registryDirectories: [])

    // MARK: Location

    static func path(environment: [String: String] = ASCOverrides.effectiveEnvironment) throws -> String {
        if let explicit = environment[environmentKey], !explicit.isEmpty {
            try requireAbsoluteNormalized(explicit, "\(environmentKey)")
            return explicit
        }
        guard let home = environment["HOME"], home.hasPrefix("/") else {
            throw invalid("HOME is not set; set \(environmentKey) to an absolute path.")
        }
        return URL(fileURLWithPath: home).appendingPathComponent(defaultRelativePath).standardized.path
    }

    static func loadIfPresent(
        environment: [String: String] = ASCOverrides.effectiveEnvironment
    ) throws -> (configuration: LocalConfiguration, path: String)?
    {
        if environment[environmentKey]?.isEmpty != false, environment["HOME"]?.hasPrefix("/") != true {
            return nil
        }
        let location = try path(environment: environment)
        guard let configuration = try readIfPresent(at: location) else { return nil }
        return (configuration, location)
    }

    private static func readIfPresent(at location: String) throws -> LocalConfiguration? {
        var metadata = stat()
        guard lstat(location, &metadata) == 0 else {
            if errno == ENOENT { return nil }
            throw invalid("Local configuration at \(location) cannot be inspected.")
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else {
            throw invalid("Local configuration must be a regular file, not a symbolic link or directory.")
        }
        guard metadata.st_uid == getuid() else {
            throw invalid("Local configuration must be owned by the current user.")
        }
        guard metadata.st_mode & 0o077 == 0 else {
            throw invalid("Local configuration permissions must deny group/other access (chmod 600).")
        }
        let data = try SecureLocalFile.readBoundedRegularFile(
            at: location, maximumBytes: maximumByteCount, requiresPrivateOwnership: true,
            subject: "local configuration")
        return try decode(data)
    }

    // MARK: Decoding

    static func decode(_ data: Data) throws -> LocalConfiguration {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw invalid("Local configuration must be a JSON object.")
        }
        try exactKeys(root, required: ["schemaVersion"],
                      optional: ["profiles", "defaultProfile", "capabilityProfiles", "projects", "registryDirectories"],
                      at: "config")
        guard root["schemaVersion"] as? String == schemaVersion else {
            throw invalid("Unsupported local configuration schemaVersion; expected \(schemaVersion).")
        }
        // Labels may legally contain dots and "eyJ", so only metadata is scanned
        // for secret shapes; labels follow the profile-name grammar instead.
        var metadata = root
        if let profiles = root["profiles"] as? [String: Any] { metadata["profiles"] = Array(profiles.values) }
        metadata.removeValue(forKey: "defaultProfile")
        metadata.removeValue(forKey: "capabilityProfiles")
        if let projects = root["projects"] as? [String: [String: Any]] {
            metadata["projects"] = projects.mapValues { fields in
                var fields = fields
                fields.removeValue(forKey: "profile")
                fields.removeValue(forKey: "capabilityProfiles")
                return fields
            }
        }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: metadata), as: UTF8.self)
        if containsSecretMaterial(text) {
            throw invalid("Local configuration must not contain secret material; store key paths, not keys.")
        }
        var profiles: [String: Profile] = [:]
        var ads: [String: AdsProfile] = [:]
        for (name, value) in try object(root["profiles"] ?? [String: Any](), at: "profiles") {
            try ProfileName.require(name, code: .configurationError)
            let fields = try object(value, at: "profiles.\(name)")
            if fields["provider"] as? String == "apple-ads" {
                let at = "profiles.\(name)"
                try exactKeys(fields, required: ["provider", "privateKeyPath", "publicKeySHA256"], optional: ["identifiers"], at: at)
                let path = try string(fields["privateKeyPath"], at: at)
                try requireAbsoluteNormalized(path, at)
                let digest = try string(fields["publicKeySHA256"], at: at)
                guard digest.wholeMatch(of: /[0-9a-f]{64}/) != nil, path.hasSuffix(".pem"),
                      !ads.values.contains(where: { $0.publicKeySHA256 == digest || $0.privateKeyPath == path })
                else { throw invalid("Invalid or duplicate Apple Ads key reference.") }
                var ids: AdsIdentifiers?
                if let value = fields["identifiers"] {
                    let values = try object(value, at: at)
                    try exactKeys(values, required: ["clientId", "teamId", "keyId"], optional: [], at: at)
                    ids = try AdsIdentifiers(client: string(values["clientId"], at: at),
                        team: string(values["teamId"], at: at), key: string(values["keyId"], at: at))
                }
                ads[name] = AdsProfile(privateKeyPath: path, publicKeySHA256: digest, identifiers: ids)
            } else if fields.keys.contains("ascConfigPath") {
                try exactKeys(fields, required: ["ascConfigPath"], optional: [], at: "profiles.\(name)")
                let path = try string(fields["ascConfigPath"], at: "profiles.\(name).ascConfigPath")
                try requireAbsoluteNormalized(path, "profiles.\(name).ascConfigPath")
                profiles[name] = .ascConfig(path: path)
            } else {
                try exactKeys(fields, required: ["identity", "privateKeyPath"], optional: ["issuerStatus"],
                              at: "profiles.\(name)")
                let keyPath = try string(fields["privateKeyPath"], at: "profiles.\(name).privateKeyPath")
                try requireAbsoluteNormalized(keyPath, "profiles.\(name).privateKeyPath")
                let identity = try JSONDecoder().decode(APICredentialIdentity.self,
                    from: JSONSerialization.data(withJSONObject: fields["identity"] as Any))
                var status = IssuerStatus.unverified
                if let raw = fields["issuerStatus"] {
                    guard identity.kind == .team, let given = IssuerStatus(rawValue: try string(raw, at: "profiles.\(name).issuerStatus")) else {
                        throw invalid("profiles.\(name).issuerStatus must be unverified, verified or rejected, and only for a team key.")
                    }
                    status = given
                }
                profiles[name] = .inline(identity: identity, privateKeyPath: keyPath, issuerStatus: status)
            }
        }
        let defaultProfile = try root["defaultProfile"].map { try string($0, at: "defaultProfile") }
        if let defaultProfile, profiles[defaultProfile] == nil {
            throw invalid("defaultProfile names an unknown profile.")
        }
        func routes(_ value: Any?, at path: String) throws -> [KeyCapability: String] {
            var result: [KeyCapability: String] = [:]
            for (key, value) in try object(value ?? [String: Any](), at: path) {
                guard let capability = KeyCapability(rawValue: key) else { throw invalid("Unknown capability at \(path).\(key).") }
                let name = try string(value, at: "\(path).\(key)")
                guard profiles[name] != nil else { throw invalid("\(path).\(key) names an unknown profile.") }
                result[capability] = name
            }
            return result
        }
        let capabilityProfiles = try routes(root["capabilityProfiles"], at: "capabilityProfiles")
        var projects: [String: Project] = [:]
        for (id, value) in try object(root["projects"] ?? [String: Any](), at: "projects") {
            try requireName(id, "project ID")
            let fields = try object(value, at: "projects.\(id)")
            try exactKeys(fields, required: [], optional: ["checkout", "profile", "keychainLocators", "capabilityProfiles"],
                          at: "projects.\(id)")
            let checkout = try fields["checkout"].map { try string($0, at: "projects.\(id).checkout") }
            if let checkout { try requireAbsoluteNormalized(checkout, "projects.\(id).checkout") }
            let profile = try fields["profile"].map { try string($0, at: "projects.\(id).profile") }
            if let profile, profiles[profile] == nil {
                throw invalid("projects.\(id).profile names an unknown profile.")
            }
            guard let rawLocators = (fields["keychainLocators"] ?? [Any]()) as? [Any] else {
                throw invalid("projects.\(id).keychainLocators must be an array.")
            }
            let locators = try rawLocators.enumerated().map { index, raw -> KeychainLocator in
                let at = "projects.\(id).keychainLocators[\(index)]"
                let locator = try object(raw, at: at)
                try exactKeys(locator, required: ["purpose", "service", "account"], optional: [], at: at)
                guard let purpose = KeychainLocator.Purpose(rawValue: try string(locator["purpose"], at: at)) else {
                    throw invalid("\(at).purpose must be review_demo_account or crash_symbols.")
                }
                return KeychainLocator(
                    purpose: purpose, service: try string(locator["service"], at: at),
                    account: try string(locator["account"], at: at))
            }
            projects[id] = Project(checkout: checkout, profile: profile, keychainLocators: locators,
                capabilityProfiles: try routes(fields["capabilityProfiles"], at: "projects.\(id).capabilityProfiles"))
        }
        guard let rawDirectories = (root["registryDirectories"] ?? [Any]()) as? [Any] else {
            throw invalid("registryDirectories must be an array.")
        }
        let directories = try rawDirectories.enumerated().map { index, raw -> String in
            let path = try string(raw, at: "registryDirectories[\(index)]")
            try requireAbsoluteNormalized(path, "registryDirectories[\(index)]")
            return path
        }
        return LocalConfiguration(
            adsProfiles: ads, profiles: profiles, defaultProfile: defaultProfile, capabilityProfiles: capabilityProfiles,
            projects: projects, registryDirectories: directories)
    }

    // MARK: Encoding and writing

    var jsonValue: JSONValue {
        var root: [String: JSONValue] = [
            "schemaVersion": .string(Self.schemaVersion),
            "profiles": .object(profiles.mapValues { profile in
                switch profile {
                case .ascConfig(let path): .object(["ascConfigPath": .string(path)])
                case .inline(let identity, let path, let status):
                    status == .unverified
                        ? .object(["identity": identity.json, "privateKeyPath": .string(path)])
                        : .object(["identity": identity.json, "privateKeyPath": .string(path), "issuerStatus": .string(status.rawValue)])
                }
            }),
            "capabilityProfiles": .object(Dictionary(uniqueKeysWithValues: capabilityProfiles.map {
                ($0.key.rawValue, JSONValue.string($0.value))
            })),
            "projects": .object(projects.mapValues { project in
                var fields: [String: JSONValue] = [
                    "keychainLocators": .array(project.keychainLocators.map {
                        .object(["purpose": .string($0.purpose.rawValue), "service": .string($0.service),
                                 "account": .string($0.account)])
                    }),
                ]
                if !project.capabilityProfiles.isEmpty {
                    fields["capabilityProfiles"] = .object(Dictionary(uniqueKeysWithValues: project.capabilityProfiles.map {
                        ($0.key.rawValue, JSONValue.string($0.value))
                    }))
                }
                if let checkout = project.checkout { fields["checkout"] = .string(checkout) }
                if let profile = project.profile { fields["profile"] = .string(profile) }
                return .object(fields)
            }),
            "registryDirectories": .array(registryDirectories.map(JSONValue.string)),
        ]
        if !adsProfiles.isEmpty, case .object(var entries) = root["profiles"] {
            for (name, profile) in adsProfiles {
                var fields: [String: JSONValue] = ["provider": "apple-ads", "privateKeyPath": .string(profile.privateKeyPath),
                                                  "publicKeySHA256": .string(profile.publicKeySHA256)]
                if let ids = profile.identifiers {
                    fields["identifiers"] = ["clientId": .string(ids.client), "teamId": .string(ids.team), "keyId": .string(ids.key)]
                }
                entries[name] = .object(fields)
            }
            root["profiles"] = .object(entries)
        }
        if let defaultProfile { root["defaultProfile"] = .string(defaultProfile) }
        return .object(root)
    }

    func commit(replacing expected: LocalConfiguration?, at path: String) throws -> Bool {
        guard Set(profiles.keys).isDisjoint(with: adsProfiles.keys) else {
            throw Self.invalid("App Store Connect and Apple Ads profile names must be distinct.")
        }
        try Self.requireAbsoluteNormalized(path, "local configuration path")
        guard path != "/" else { throw Self.invalid("Local configuration must name a file.") }
        var bytes = try CanonicalJSON.data(for: jsonValue)
        bytes.append(0x0A)
        guard bytes.count <= Self.maximumByteCount else {
            throw Self.invalid("Local configuration exceeds its 64 KiB limit; nothing was written.")
        }
        _ = try Self.decode(bytes)
        let target = URL(fileURLWithPath: path)
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        // Never follow a symlink at the configuration itself.
        let location = parent.resolvingSymlinksInPath().appendingPathComponent(target.lastPathComponent).path
        let descriptor = open(location + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.invalid("Cannot lock local configuration at \(path).") }
        // Keep the lock inode: unlinking it would split waiters across independent locks.
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid(), metadata.st_mode & 0o077 == 0,
              flock(descriptor, LOCK_EX) == 0 else {
            throw Self.invalid("Local configuration lock must be a current-user-owned private regular file.")
        }
        defer { flock(descriptor, LOCK_UN) }
        let current = try Self.readIfPresent(at: location)
        guard current == expected else {
            throw Self.invalid("Machine configuration changed during setup. Rerun; no newer configuration was overwritten.")
        }
        if current == self { return false }
        try Self.beforePublish?()
        do {
            guard try SecureLocalFile.publishPrivate(bytes, at: location, replacingExisting: current != nil) else {
                throw Self.invalid("Machine configuration appeared during setup; nothing was overwritten.")
            }
        } catch {
            throw Self.invalid("Cannot write local configuration at \(path).")
        }
        return true
    }

    // MARK: Credential selection

    func credentialProfileName(explicit: String?, project: String?, capability: KeyCapability?) -> String? {
        let binding = project.flatMap { projects[$0] }
        return explicit
            ?? capability.flatMap { binding?.capabilityProfiles[$0] }
            ?? capability.flatMap { capabilityProfiles[$0] }
            ?? binding?.profile
            ?? defaultProfile
    }

    func credentialProfile(explicit: String?, project: String?, capability: KeyCapability? = nil) throws -> ASCLocalProfile? {
        guard let name = credentialProfileName(explicit: explicit, project: project, capability: capability) else {
            return nil
        }
        guard let profile = profiles[name] else {
            throw Self.invalid("Unknown credential profile \(name) in local configuration.")
        }
        switch profile {
        case .ascConfig(let path):
            return try ASCLocalProfile.load(name: name, configPath: path)
        case .inline(let identity, let path, _):
            return ASCLocalProfile(name: name, identity: identity, privateKeyPath: path)
        }
    }

    // MARK: Issuer pairing

    /// The only way a stored issuer changes; the new pairing is unverified until Apple answers.
    @discardableResult
    mutating func replaceIssuer(_ issuer: String, profile name: String) throws -> (issuerID: String, keyID: String) {
        guard UUID(uuidString: issuer) != nil else {
            throw OpsError(code: .usageError, message: "The issuer ID must be a UUID, as shown in App Store Connect.")
        }
        guard let profile = profiles[name] else { throw Self.invalid("Unknown profile \(name).") }
        switch profile {
        case .ascConfig(let path):
            throw Self.invalid("Profile \(name) reads its identity from \(path); correct the issuer ID in that file.")
        case .inline(.individual, _, _):
            throw OpsError(code: .usageError, message: "Profile \(name) holds an individual key, which has no issuer ID.")
        case .inline(.team(let previous, let keyID), let path, _):
            if previous != issuer {
                profiles[name] = .inline(identity: .team(issuerID: issuer, keyID: keyID), privateKeyPath: path)
            }
            return (previous, keyID)
        }
    }

    /// Records Apple's verdict on an inline team pairing; other profiles are unchanged.
    mutating func recordIssuer(_ status: IssuerStatus, profile name: String) {
        guard case .inline(let identity, let path, let current)? = profiles[name], identity.kind == .team,
              current != .verified || status == .verified else { return }
        profiles[name] = .inline(identity: identity, privateKeyPath: path, issuerStatus: status)
    }

    // MARK: Validation helpers

    static func containsSecretMaterial(_ text: String) -> Bool {
        text.contains("PRIVATE KEY")
            || text.range(of: #"eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#, options: .regularExpression) != nil
    }

    static func invalid(_ message: String) -> OpsError {
        OpsError(code: .configurationError, message: message)
    }

    static func requireAbsoluteNormalized(_ path: String, _ field: String) throws {
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path else {
            throw invalid("\(field) must be an absolute normalized path.")
        }
    }

    private static func requireName(_ name: String, _ what: String) throws {
        guard !name.isEmpty, name.count <= 64,
              name.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") })
        else { throw invalid("Invalid \(what) \(name): use lowercase letters, digits and hyphens.") }
    }

    private static func object(_ value: Any, at path: String) throws -> [String: Any] {
        guard let object = value as? [String: Any] else { throw invalid("\(path) must be a JSON object.") }
        return object
    }

    private static func string(_ value: Any?, at path: String) throws -> String {
        guard let value = value as? String, !value.isEmpty,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines)
        else { throw invalid("\(path) must be a non-empty string without surrounding whitespace.") }
        return value
    }

    private static func exactKeys(
        _ object: [String: Any], required: Set<String>, optional: Set<String>, at path: String
    ) throws {
        let keys = Set(object.keys)
        let missing = required.subtracting(keys).sorted()
        let unknown = keys.subtracting(required).subtracting(optional).sorted()
        guard missing.isEmpty, unknown.isEmpty else {
            var issues: [String] = []
            if !missing.isEmpty { issues.append("missing \(missing.joined(separator: ", "))") }
            if !unknown.isEmpty { issues.append("unknown \(unknown.joined(separator: ", "))") }
            throw invalid("\(path) keys are invalid (\(issues.joined(separator: "; "))).")
        }
    }
}
