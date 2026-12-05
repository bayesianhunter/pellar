import PellarCore
import Darwin
import Foundation

public struct ASCCredentialFlags: Sendable, Equatable {
    public var keyKind: APICredentialIdentity.Kind?
    public var issuerID: String?
    public var keyID: String?
    public var privateKeyPath: String?
    public var localProfile: ASCLocalProfile?
    fileprivate var usesEnvironment = true
    fileprivate var environment: [String: String] { usesEnvironment ? ASCOverrides.effectiveEnvironment : [:] }

    public init(keyKind: APICredentialIdentity.Kind? = nil, issuerID: String? = nil,
                keyID: String? = nil, privateKeyPath: String? = nil, localProfile: ASCLocalProfile? = nil) {
        self.keyKind = keyKind; self.issuerID = issuerID; self.keyID = keyID
        self.privateKeyPath = privateKeyPath; self.localProfile = localProfile
    }

    package init(exactProfile: ASCLocalProfile) {
        self.init(localProfile: exactProfile)
        usesEnvironment = false
    }
}

public struct ASCLocalProfile: Sendable, Equatable {
    public let name: String
    public let identity: APICredentialIdentity
    public let privateKeyPath: String
    public init(name: String, identity: APICredentialIdentity, privateKeyPath: String) {
        self.name = name; self.identity = identity; self.privateKeyPath = privateKeyPath
    }
    public static func load(name: String, configPath: String) throws -> Self {
        let profile = try ASCCredentialProfile.load(from: configPath)
        return .init(name: name, identity: profile.identity, privateKeyPath: profile.privateKeyPath)
    }
}

public struct ASCCredentials: Sendable {
    public enum Source: String, Sendable {
        case flag, environment = "env", configuration = "config", localConfiguration = "local_config", discovered
    }
    public let identity: APICredentialIdentity
    public let privateKeyPEM: String
    public let privateKeyPath: String
    public let kindSource: Source
    public let issuerSource: Source?
    public let keySource: Source
    public let privateKeySource: Source
    public init(identity: APICredentialIdentity, privateKeyPEM: String, privateKeyPath: String,
                kindSource: Source, issuerSource: Source?, keySource: Source, privateKeySource: Source) {
        self.identity = identity; self.privateKeyPEM = privateKeyPEM; self.privateKeyPath = privateKeyPath
        self.kindSource = kindSource; self.issuerSource = issuerSource; self.keySource = keySource
        self.privateKeySource = privateKeySource
    }
}

public enum ASCCredentialsResolver {
    public static let kindEnvironmentKey = "ASC_KEY_KIND"
    public static let issuerEnvironmentKey = "ASC_ISSUER_ID"
    public static let keyEnvironmentKey = "ASC_KEY_ID"
    public static let privateKeyPathEnvironmentKey = "ASC_PRIVATE_KEY_PATH"
    public static let configurationPathEnvironmentKey = "ASC_CONFIG_PATH"
    public static let discoveryDirectory = ".appstoreconnect/private_keys"
    private struct Profile {
        let identity: APICredentialIdentity
        let privateKeyPath: String
        let source: ASCCredentials.Source
    }
    private struct SelectedIdentifiers {
        let identity: APICredentialIdentity
        let kindSource: ASCCredentials.Source
        let issuerSource: ASCCredentials.Source?
        let keySource: ASCCredentials.Source
        let profile: Profile?
    }
    public static func identity(flags: ASCCredentialFlags) throws -> APICredentialIdentity {
        try selectIdentifiers(flags: flags).identity
    }
    private static func selectIdentifiers(flags: ASCCredentialFlags) throws -> SelectedIdentifiers {
        let environment = flags.environment
        var profile: Profile?
        if let configPath = environment[configurationPathEnvironmentKey], !configPath.isEmpty {
            let loaded = try ASCCredentialProfile.load(from: configPath)
            profile = .init(identity: loaded.identity, privateKeyPath: loaded.privateKeyPath, source: .configuration)
        } else if let local = flags.localProfile {
            profile = .init(identity: try local.identity.validated(), privateKeyPath: local.privateKeyPath, source: .localConfiguration)
        }
        let flagOrEnvironmentKey = pick(flags.keyID, environment[keyEnvironmentKey])
        let issuerGiven = pick(flags.issuerID, environment[issuerEnvironmentKey])
        let kind: APICredentialIdentity.Kind
        let kindSource: ASCCredentials.Source
        if let explicit = flags.keyKind { kind = explicit; kindSource = .flag }
        else if let value = environment[kindEnvironmentKey], !value.isEmpty {
            guard let parsed = APICredentialIdentity.Kind(rawValue: value) else {
                throw OpsError(code: .configurationError, message: "ASC_KEY_KIND must be team or individual.")
            }
            if parsed == .individual, environment[issuerEnvironmentKey]?.isEmpty == false {
                throw OpsError(code: .configurationError, message: "ASC_KEY_KIND=individual conflicts with ASC_ISSUER_ID; an individual key has no issuer. Unset ASC_ISSUER_ID or use ASC_KEY_KIND=team.")
            }
            kind = parsed; kindSource = .environment
        } else if let profile { kind = profile.identity.kind; kindSource = profile.source }
        else if let issuerGiven {
            // An issuer means team, but an Apple `ApiKey_` file is an individual key and would sign a rejected JWT.
            if let key = flagOrEnvironmentKey,
               filenameKind(keyID: key.value, privateKeyPath: pick(flags.privateKeyPath, environment[privateKeyPathEnvironmentKey])?.value,
                            home: environment["HOME"]) == .individual {
                let fix = issuerGiven.source == .flag ? "Drop --issuer-id" : "Unset \(issuerEnvironmentKey)"
                throw OpsError(code: .configurationError,
                    message: "Key \(key.value) is an individual key (ApiKey_\(key.value).p8), but an issuer was given, which selects a team key. \(fix), or pass --key-kind to choose the kind explicitly.")
            }
            kind = .team; kindSource = issuerGiven.source
        }
        else if let key = flagOrEnvironmentKey {
            guard let filenameKind = filenameKind(keyID: key.value, privateKeyPath: pick(flags.privateKeyPath, environment[privateKeyPathEnvironmentKey])?.value,
                                                  home: environment["HOME"]) else {
                throw OpsError(code: .configurationError, message: "Missing credential key kind for key \(key.value). Choose --key-kind team|individual, set ASC_ISSUER_ID for a team key, or name the key file AuthKey_\(key.value).p8 (team) or ApiKey_\(key.value).p8 (individual) in ~/\(discoveryDirectory); an individual key is never inferred from a missing issuer.")
            }
            kind = filenameKind; kindSource = .discovered
        } else {
            throw missingCredentials()
        }
        if let selected = profile, selected.identity.kind != kind {
            guard flagOrEnvironmentKey != nil,
                  pick(flags.privateKeyPath, environment[privateKeyPathEnvironmentKey]) != nil else {
                throw OpsError(code: .configurationError, message: "Changing key kind requires an explicit key ID and private-key path; credentials cannot be mixed across kinds.")
            }
            profile = nil
        }
        guard let key = flagOrEnvironmentKey ?? profile.map({ ($0.identity.keyID, $0.source) }) else {
            throw missingCredentials()
        }
        let identity: APICredentialIdentity
        var issuerSource: ASCCredentials.Source?
        switch kind {
        case .individual:
            guard flags.issuerID?.isEmpty != false else {
                throw OpsError(code: .configurationError, message: "An individual key cannot use --issuer-id.")
            }
            identity = .individual(keyID: key.value)
        case .team:
            let inherited: (String, ASCCredentials.Source)? = profile.flatMap {
                if case .team(let issuer, _) = $0.identity { return (issuer, $0.source) }; return nil
            }
            guard let issuer = pick(flags.issuerID, environment[issuerEnvironmentKey]) ?? inherited else {
                let missing = "issuerId (--issuer-id or \(issuerEnvironmentKey))"
                throw OpsError(code: .configurationError,
                    message: "Missing \(missing) for team key \(key.value). Pass it, or run pellar init to record the key's issuer.",
                    details: ["missing": .array([.string(missing)])])
            }
            identity = .team(issuerID: issuer.0, keyID: key.value); issuerSource = issuer.1
        }
        return .init(identity: try identity.validated(), kindSource: kindSource, issuerSource: issuerSource,
                     keySource: key.source, profile: profile)
    }
    public static func resolve(flags: ASCCredentialFlags) throws -> ASCCredentials {
        let selected = try selectIdentifiers(flags: flags)
        let keyPath = try privateKeyLocation(flags: flags, selected: selected, environment: flags.environment)
        let expanded = keyPath.path
        let pem: String
        do {
            pem = try readPrivateKeySecurely(at: expanded)
        } catch {
            var ops = error as? OpsError ?? OpsError(code: .configurationError,
                message: "Private key file at \(expanded) is not readable: \(error.localizedDescription)")
            ops.details = (ops.details ?? [:]).merging(["privateKeyPath": .string(expanded)]) { current, _ in current }
            throw ops
        }
        OpsContext.current.secretVault.register(pem)
        return .init(identity: selected.identity, privateKeyPEM: pem, privateKeyPath: expanded,
                     kindSource: selected.kindSource, issuerSource: selected.issuerSource,
                     keySource: selected.keySource, privateKeySource: keyPath.source)
    }

    /// The key file an `ASC_CONFIG_PATH` credential config names, if it can be read.
    package static func privateKeyPath(credentialConfig path: String) -> String? {
        try? ASCCredentialProfile.load(from: path).privateKeyPath
    }

    package static func privateKeyPath(flags: ASCCredentialFlags) throws -> String {
        try privateKeyLocation(flags: flags, selected: selectIdentifiers(flags: flags), environment: flags.environment).path
    }

    private static func privateKeyLocation(flags: ASCCredentialFlags, selected: SelectedIdentifiers,
                                           environment: [String: String]) throws -> (path: String, source: ASCCredentials.Source) {
        let keyPath: (path: String, source: ASCCredentials.Source)
        if let explicit = flags.privateKeyPath, !explicit.isEmpty { keyPath = (explicit, .flag) }
        else if let value = environment[privateKeyPathEnvironmentKey], !value.isEmpty { keyPath = (value, .environment) }
        else if let profile = selected.profile { keyPath = (profile.privateKeyPath, profile.source) }
        else if let home = environment["HOME"], !home.isEmpty {
            let prefix = selected.identity.kind == .team ? "AuthKey" : "ApiKey"
            keyPath = ((home as NSString).appendingPathComponent(discoveryDirectory) + "/\(prefix)_\(selected.identity.keyID).p8", .discovered)
        } else { throw OpsError(code: .configurationError, message: "Missing private key path.") }
        return ((keyPath.path as NSString).expandingTildeInPath, keyPath.source)
    }

    /// The error that sends a caller to `pellar init`; `details.missing` marks it.
    private static func missingCredentials() -> OpsError {
        let missing = "keyId (--key-id, \(keyEnvironmentKey) or a credential profile)"
        return OpsError(code: .configurationError,
            message: "Missing App Store Connect credentials: \(missing). Run pellar init to find and set up a key.",
            details: ["missing": .array([.string(missing)])])
    }

    /// Apple's download names fix the kind: `AuthKey_` is a team key and `ApiKey_` an
    /// individual key. Looks at names and file types only; key bytes are not read.
    private static func filenameKind(keyID: String, privateKeyPath: String?, home: String?) -> APICredentialIdentity.Kind? {
        func kind(ofName name: String) -> APICredentialIdentity.Kind? {
            name == "AuthKey_\(keyID).p8" ? .team : name == "ApiKey_\(keyID).p8" ? .individual : nil
        }
        if let privateKeyPath { return kind(ofName: (privateKeyPath as NSString).lastPathComponent) }
        guard let home, !home.isEmpty else { return nil }
        let directory = (home as NSString).appendingPathComponent(discoveryDirectory)
        let present = [APICredentialIdentity.Kind.team, .individual].filter { candidate in
            var metadata = stat()
            let name = candidate == .team ? "AuthKey_\(keyID).p8" : "ApiKey_\(keyID).p8"
            return lstat(directory + "/" + name, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
        }
        return present.count == 1 ? present[0] : nil
    }

    /// Flag beats environment; empty strings count as absent.
    private static func pick(
        _ flag: String?,
        _ environment: String?
    ) -> (value: String, source: ASCCredentials.Source)? {
        if let flag, !flag.isEmpty { return (flag, .flag) }
        if let environment, !environment.isEmpty { return (environment, .environment) }
        return nil
    }

    private static func readPrivateKeySecurely(at path: String) throws -> String {
        let maximumByteCount = 65_536
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path else {
            throw OpsError(
                code: .configurationError,
                message: "Private key path must be absolute and normalized."
            )
        }
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw OpsError(
                code: .configurationError,
                message: "Private key file at \(path) was not found or could not be opened without following a symbolic link."
            )
        }
        defer { Darwin.close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG else {
            throw OpsError(code: .configurationError, message: "Private key must be a regular file.")
        }
        guard metadata.st_uid == getuid() else {
            throw OpsError(
                code: .configurationError,
                message: "Private key file must be owned by the current user."
            )
        }
        guard metadata.st_mode & 0o077 == 0 else {
            throw OpsError(
                code: .configurationError,
                message: "Private key permissions must deny group/other access (use chmod 600)."
            )
        }
        guard metadata.st_size >= 0, metadata.st_size <= maximumByteCount else {
            throw OpsError(
                code: .configurationError,
                message: "Private key file exceeds the 64 KiB safety limit."
            )
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw OpsError(
                    code: .configurationError,
                    message: "Private key changed or became unreadable during secure read."
                )
            }
            guard data.count + count <= maximumByteCount else {
                throw OpsError(
                    code: .configurationError,
                    message: "Private key file exceeds the 64 KiB safety limit."
                )
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let pem = String(data: data, encoding: .utf8) else {
            throw OpsError(
                code: .configurationError,
                message: "Private key file is not valid UTF-8."
            )
        }
        return pem
    }
}
