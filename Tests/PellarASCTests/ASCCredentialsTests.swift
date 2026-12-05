import PellarASC
import PellarCore
import Foundation
import Testing

@Suite("Credential resolution")
struct ASCCredentialsTests {
    @discardableResult private func withEnvironment<T>(
        _ environment: [String: String],
        _ body: () throws -> T
    ) rethrows -> T {
        try ASCOverrides.$environment.withValue(environment, operation: body)
    }

    private func makeProfile(
        issuerID: String = "profile-issuer",
        keyID: String = "PROFILEKEY1"
    ) throws -> (root: URL, config: URL, key: URL, pem: String) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("asc-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = root.appendingPathComponent("AuthKey_\(keyID).p8")
        let pem = ASCTestSupport.makeKeyPEM()
        try pem.write(to: key, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let config = root.appendingPathComponent("asc-credentials.json")
        let object: [String: Any] = [
            "schemaVersion": "1.0.0","identity": ["kind": "team", "issuerID": issuerID, "keyID": keyID],
            "privateKeyPath": key.path,
        ]
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: config)
        return (root, config, key, pem)
    }

    @Test("missing credentials point to pellar init")
    func missingAll() {
        withEnvironment([:]) {
            #expect {
                _ = try ASCCredentialsResolver.resolve(flags: ASCCredentialFlags())
            } throws: { error in
                guard let ops = error as? OpsError else { return false }
                return ops.code == .configurationError
                    && ops.message.contains("Run pellar init")
                    && ops.details?["missing"] != nil
            }
        }
    }

    private func discoveryHome(_ names: [String]) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("asc-kind-\(UUID().uuidString)")
        let directory = home.appendingPathComponent(".appstoreconnect/private_keys")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in names {
            let url = directory.appendingPathComponent(name)
            try ASCTestSupport.makeKeyPEM().write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        return home
    }

    @Test("an environment issuer infers a team key like the flag does")
    func environmentIssuerInfersTeam() throws {
        let home = try discoveryHome(["AuthKey_ENVTEAM001.p8"])
        defer { try? FileManager.default.removeItem(at: home) }
        try withEnvironment(["HOME": home.path, "ASC_ISSUER_ID": "env-issuer", "ASC_KEY_ID": "ENVTEAM001"]) { () throws in
            let resolved = try ASCCredentialsResolver.resolve(flags: .init())
            #expect(resolved.identity == .team(issuerID: "env-issuer", keyID: "ENVTEAM001"))
            #expect(resolved.kindSource == .environment && resolved.privateKeySource == .discovered)
        }
        try withEnvironment(["HOME": home.path, "ASC_ISSUER_ID": "env-issuer"]) { () throws in
            #expect(try ASCCredentialsResolver.identity(flags: .init(keyID: "ENVTEAM001")) == .team(issuerID: "env-issuer", keyID: "ENVTEAM001"))
        }
    }

    @Test("without kind or issuer the discovered key filename decides the kind", arguments: [
        ("AuthKey_FILEKEY001.p8", APICredentialIdentity.Kind.team),
        ("ApiKey_FILEKEY001.p8", APICredentialIdentity.Kind.individual),
    ])
    func filenameKind(name: String, kind: APICredentialIdentity.Kind) throws {
        let home = try discoveryHome([name])
        defer { try? FileManager.default.removeItem(at: home) }
        try withEnvironment(["HOME": home.path, "ASC_KEY_ID": "FILEKEY001"]) { () throws in
            if kind == .team {
                #expect {
                    _ = try ASCCredentialsResolver.identity(flags: .init())
                } throws: { ($0 as? OpsError)?.message.contains("Missing issuerId") == true && ($0 as? OpsError)?.details?["missing"] != nil }
            } else {
                let resolved = try ASCCredentialsResolver.resolve(flags: .init())
                #expect(resolved.identity == .individual(keyID: "FILEKEY001") && resolved.kindSource == .discovered)
                #expect(resolved.privateKeyPath.hasSuffix("/ApiKey_FILEKEY001.p8"))
            }
        }
        try withEnvironment(["HOME": home.path, "ASC_KEY_ID": "FILEKEY001", "ASC_ISSUER_ID": "env-issuer"]) { () throws in
            if kind == .team {
                #expect(try ASCCredentialsResolver.identity(flags: .init()).kind == .team)
            } else {
                #expect {
                    _ = try ASCCredentialsResolver.identity(flags: .init())
                } throws: { error in
                    let error = error as? OpsError
                    return error?.message.contains("individual key") == true && error?.message.contains("Unset ASC_ISSUER_ID") == true
                        && error?.details?["missing"] == nil
                }
            }
        }
    }

    @Test("an issuer flag conflicts with an explicit ApiKey_ path but not with --key-kind team")
    func issuerFlagWithIndividualPath() throws {
        try withEnvironment([:]) { () throws in
            #expect {
                _ = try ASCCredentialsResolver.identity(flags: .init(issuerID: "flag-issuer", keyID: "PATHKEY001",
                    privateKeyPath: "/keys/ApiKey_PATHKEY001.p8"))
            } throws: { ($0 as? OpsError)?.message.contains("Drop --issuer-id") == true }
            #expect(try ASCCredentialsResolver.identity(flags: .init(keyKind: .team, issuerID: "flag-issuer", keyID: "PATHKEY001",
                privateKeyPath: "/keys/ApiKey_PATHKEY001.p8")) == .team(issuerID: "flag-issuer", keyID: "PATHKEY001"))
            #expect(try ASCCredentialsResolver.identity(flags: .init(issuerID: "flag-issuer", keyID: "PATHKEY001",
                privateKeyPath: "/keys/renamed.p8")) == .team(issuerID: "flag-issuer", keyID: "PATHKEY001"))
        }
    }

    @Test("an explicit key path's Apple filename decides the kind")
    func explicitPathKind() throws {
        try withEnvironment([:]) { () throws in
            #expect(try ASCCredentialsResolver.identity(flags: .init(keyID: "PATHKEY001", privateKeyPath: "/keys/ApiKey_PATHKEY001.p8"))
                == .individual(keyID: "PATHKEY001"))
            #expect(throws: OpsError.self) {
                try ASCCredentialsResolver.identity(flags: .init(keyID: "PATHKEY001", privateKeyPath: "/keys/renamed.p8"))
            }
        }
    }

    @Test("both or neither discovered key file still requires an explicit kind", arguments: [
        ["AuthKey_BOTHKEY001.p8", "ApiKey_BOTHKEY001.p8"], [],
    ])
    func ambiguousFilenameKind(names: [String]) throws {
        let home = try discoveryHome(names)
        defer { try? FileManager.default.removeItem(at: home) }
        withEnvironment(["HOME": home.path, "ASC_KEY_ID": "BOTHKEY001"]) {
            #expect {
                _ = try ASCCredentialsResolver.identity(flags: .init())
            } throws: { ($0 as? OpsError)?.message.contains("Missing credential key kind") == true }
        }
    }

    @Test("ASC_KEY_KIND=individual with ASC_ISSUER_ID is rejected")
    func environmentIndividualWithIssuer() {
        withEnvironment(["ASC_KEY_KIND": "individual", "ASC_ISSUER_ID": "env-issuer", "ASC_KEY_ID": "INDIVKEY01"]) {
            #expect {
                _ = try ASCCredentialsResolver.identity(flags: .init())
            } throws: { ($0 as? OpsError)?.message.contains("ASC_ISSUER_ID") == true }
        }
    }

    @Test("explicit flags beat environment values")
    func flagPrecedence() throws {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: "FLAGKEY99")
        defer { try? FileManager.default.removeItem(at: home) }
        let credentials = try withEnvironment([
            "HOME": home.path,
            ASCCredentialsResolver.issuerEnvironmentKey: "env-issuer",
            ASCCredentialsResolver.keyEnvironmentKey: "ENVKEY",
        ]) {
            try ASCCredentialsResolver.resolve(
                flags: ASCCredentialFlags(issuerID: "flag-issuer", keyID: "FLAGKEY99")
            )
        }
        #expect(credentials.identity == .team(issuerID: "flag-issuer", keyID: credentials.identity.keyID))
        #expect(credentials.identity.keyID == "FLAGKEY99")
        #expect(credentials.issuerSource == .flag)
        #expect(credentials.keySource == .flag)
        #expect(credentials.privateKeySource == .discovered)
    }

    @Test("environment supplies identifiers and discovery finds the standard key path")
    func environmentAndDiscovery() throws {
        let (home, pem) = try ASCTestSupport.makeDiscoverableKey(keyID: "ENVKEY42")
        defer { try? FileManager.default.removeItem(at: home) }
        let credentials = try withEnvironment([
            "HOME": home.path,
            ASCCredentialsResolver.kindEnvironmentKey: "team",
            ASCCredentialsResolver.issuerEnvironmentKey: "env-issuer",
            ASCCredentialsResolver.keyEnvironmentKey: "ENVKEY42",
        ]) {
            try ASCCredentialsResolver.resolve(flags: ASCCredentialFlags())
        }
        #expect(credentials.issuerSource == .environment)
        #expect(credentials.privateKeySource == .discovered)
        #expect(credentials.privateKeyPEM == pem)
        #expect(credentials.privateKeyPath.hasSuffix(".appstoreconnect/private_keys/AuthKey_ENVKEY42.p8"))
    }

    @Test("explicit config profile supplies portable non-secret credential metadata")
    func configurationProfile() throws {
        let fixture = try makeProfile()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let credentials = try withEnvironment([
            ASCCredentialsResolver.configurationPathEnvironmentKey: fixture.config.path,
        ]) {
            try ASCCredentialsResolver.resolve(flags: .init())
        }
        #expect(credentials.identity == .team(issuerID: "profile-issuer", keyID: credentials.identity.keyID))
        #expect(credentials.identity.keyID == "PROFILEKEY1")
        #expect(credentials.privateKeyPath == fixture.key.path)
        #expect(credentials.privateKeyPEM == fixture.pem)
        #expect(credentials.issuerSource == .configuration)
        #expect(credentials.keySource == .configuration)
        #expect(credentials.privateKeySource == .configuration)
    }

    @Test("flags and environment override config fields without changing established precedence")
    func explicitSourcesBeatConfiguration() throws {
        let fixture = try makeProfile()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let environmentKey = fixture.root.appendingPathComponent("environment.p8")
        try ASCTestSupport.makeKeyPEM().write(
            to: environmentKey, atomically: true, encoding: .utf8
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: environmentKey.path
        )

        let credentials = try withEnvironment([
            ASCCredentialsResolver.configurationPathEnvironmentKey: fixture.config.path,
            ASCCredentialsResolver.issuerEnvironmentKey: "environment-issuer",
            ASCCredentialsResolver.keyEnvironmentKey: "ENVIRONMENTKEY",
            ASCCredentialsResolver.privateKeyPathEnvironmentKey: environmentKey.path,
        ]) {
            try ASCCredentialsResolver.resolve(flags: .init(issuerID: "flag-issuer"))
        }
        #expect(credentials.identity == .team(issuerID: "flag-issuer", keyID: credentials.identity.keyID))
        #expect(credentials.identity.keyID == "ENVIRONMENTKEY")
        #expect(credentials.privateKeyPath == environmentKey.path)
        #expect(credentials.issuerSource == .flag)
        #expect(credentials.keySource == .environment)
        #expect(credentials.privateKeySource == .environment)
    }

    @Test("a selected invalid config fails closed even when flags are complete")
    func invalidSelectedConfigurationDoesNotFallBack() throws {
        let fixture = try makeProfile()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try Data(#"{"schemaVersion":"1.0.0","identity":{"kind":"team","issuerID":"profile","keyID":"KEY"},"privateKeyPath":"/tmp/key.p8","privateKeyPEM":"secret"}"#.utf8)
            .write(to: fixture.config)

        #expect {
            _ = try withEnvironment([
                ASCCredentialsResolver.configurationPathEnvironmentKey: fixture.config.path,
            ]) {
                try ASCCredentialsResolver.resolve(flags: .init(
                    issuerID: "flag-issuer",
                    keyID: "FLAGKEY",
                    privateKeyPath: fixture.key.path
                ))
            }
        } throws: { error in
            guard let ops = error as? OpsError else { return false }
            return ops.code == .configurationError
                && ops.message.contains("unknown keys: privateKeyPEM")
        }
    }

    @Test("config schema, field types, and private key path are strict")
    func strictConfigurationShape() throws {
        let fixture = try makeProfile()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let invalidObjects: [[String: Any]] = [
            [
                "schemaVersion": "pellar/2.0.0","identity": ["kind": "team", "issuerID": "issuer", "keyID": "key"],
                "privateKeyPath": fixture.key.path,
            ],
            [
                "schemaVersion": "1.0.0","identity": ["kind": "team", "issuerID": 42, "keyID": "key"],
                "privateKeyPath": fixture.key.path,
            ],
            [
                "schemaVersion": "1.0.0","identity": ["kind": "team", "issuerID": "issuer", "keyID": "key"],
                "privateKeyPath": "relative/AuthKey_key.p8",
            ],
        ]

        for object in invalidObjects {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
                .write(to: fixture.config)
            #expect {
                _ = try withEnvironment([
                    ASCCredentialsResolver.configurationPathEnvironmentKey: fixture.config.path,
                ]) {
                    try ASCCredentialsResolver.resolve(flags: .init())
                }
            } throws: { ($0 as? OpsError)?.code == .configurationError }
        }
    }

    @Test("config path must be absolute normalized regular and bounded")
    func secureConfigurationFileBoundary() throws {
        let fixture = try makeProfile()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        #expect {
            _ = try withEnvironment([
                ASCCredentialsResolver.configurationPathEnvironmentKey: "relative/config.json",
            ]) {
                try ASCCredentialsResolver.resolve(flags: .init())
            }
        } throws: { ($0 as? OpsError)?.message.contains("absolute and normalized") == true }

        let link = fixture.root.appendingPathComponent("linked-config.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.config)
        #expect {
            _ = try withEnvironment([
                ASCCredentialsResolver.configurationPathEnvironmentKey: link.path,
            ]) {
                try ASCCredentialsResolver.resolve(flags: .init())
            }
        } throws: { ($0 as? OpsError)?.message.contains("symbolic link") == true }

        try Data(repeating: 0x20, count: 65_537).write(to: fixture.config)
        #expect {
            _ = try withEnvironment([
                ASCCredentialsResolver.configurationPathEnvironmentKey: fixture.config.path,
            ]) {
                try ASCCredentialsResolver.resolve(flags: .init())
            }
        } throws: { ($0 as? OpsError)?.message.contains("64 KiB") == true }
    }

    @Test("legacy Markdown credential indexes are never auto-discovered")
    func ignoresLegacyMarkdownIndex() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-no-legacy-index-\(UUID().uuidString)", isDirectory: true)
        let configDirectory = home.appendingPathComponent(".appstoreconnect", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let key = configDirectory.appendingPathComponent("AuthKey_LEGACYID.p8")
        try ASCTestSupport.makeKeyPEM().write(to: key, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let text = """
        ## Legacy Release
        | 项 | 值 |
        | --- | --- |
        | Issuer ID | `legacy-issuer` |
        | Key ID | `LEGACYID` |
        | 别名文件 | `~/.appstoreconnect/AuthKey_LEGACYID.p8` |
        """
        try text.write(to: configDirectory.appendingPathComponent("README.md"),
                       atomically: true, encoding: .utf8)
        #expect(throws: OpsError.self) {
            try withEnvironment(["HOME": home.path]) {
                try ASCCredentialsResolver.resolve(flags: .init())
            }
        }
    }

    @Test("explicit private key path wins over discovery")
    func explicitKeyPath() throws {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: "KEYID123")
        defer { try? FileManager.default.removeItem(at: home) }
        let explicit = home.appendingPathComponent("explicit.p8")
        let explicitPEM = ASCTestSupport.makeKeyPEM()
        try explicitPEM.write(to: explicit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: explicit.path
        )
        let credentials = try withEnvironment(["HOME": home.path]) {
            try ASCCredentialsResolver.resolve(
                flags: ASCCredentialFlags(
                    issuerID: "issuer",
                    keyID: "KEYID123",
                    privateKeyPath: explicit.path
                )
            )
        }
        #expect(credentials.privateKeySource == .flag)
        #expect(credentials.privateKeyPEM == explicitPEM)
    }

    @Test("a missing key file is configuration_error naming the resolved path")
    func missingKeyFile() {
        withEnvironment([:]) {
            #expect {
                _ = try ASCCredentialsResolver.resolve(
                    flags: ASCCredentialFlags(
                        issuerID: "issuer",
                        keyID: "KEYID123",
                        privateKeyPath: "/nonexistent/AuthKey_KEYID123.p8"
                    )
                )
            } throws: { error in
                guard let ops = error as? OpsError else { return false }
                return ops.code == .configurationError
                    && ops.message.contains("/nonexistent/AuthKey_KEYID123.p8")
                    && ops.details?["privateKeyPath"] == .string("/nonexistent/AuthKey_KEYID123.p8")
            }
        }
    }

    @Test("no HOME and no explicit path is configuration_error, not a crash")
    func noHomeNoPath() {
        withEnvironment([:]) {
            #expect {
                _ = try ASCCredentialsResolver.resolve(
                    flags: ASCCredentialFlags(issuerID: "issuer", keyID: "KEYID123")
                )
            } throws: { error in
                (error as? OpsError)?.code == .configurationError
            }
        }
    }

    @Test("loaded key material is registered with the invocation's secret vault")
    func keyRegisteredAsSecret() throws {
        let (home, pem) = try ASCTestSupport.makeDiscoverableKey(keyID: "VAULTKEY1")
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = SecretVault()
        let context = OpsContextValue(
            toolName: "pellar",
            mode: GlobalMode(json: true, nonInteractive: true),
            channels: OutputChannels(out: { _ in }, err: { _ in }),
            secretVault: vault
        )
        try OpsContext.$current.withValue(context) {
            _ = try withEnvironment(["HOME": home.path]) {
                try ASCCredentialsResolver.resolve(
                    flags: ASCCredentialFlags(issuerID: "issuer", keyID: "VAULTKEY1")
                )
            }
        }
        let bodyLine = try #require(
            pem.split(whereSeparator: \.isNewline).dropFirst().first.map(String.init)
        )
        #expect(vault.redact("leak: \(bodyLine)") == "leak: [REDACTED]")
    }

    @Test("group-readable and symlinked private keys fail closed")
    func privateKeyFileSecurity() throws {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: "SECUREKEY1")
        defer { try? FileManager.default.removeItem(at: home) }
        let key = home.appendingPathComponent(
            ".appstoreconnect/private_keys/AuthKey_SECUREKEY1.p8"
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640],
            ofItemAtPath: key.path
        )
        #expect {
            _ = try withEnvironment(["HOME": home.path]) {
                try ASCCredentialsResolver.resolve(
                    flags: .init(issuerID: "issuer", keyID: "SECUREKEY1")
                )
            }
        } throws: { ($0 as? OpsError)?.message.contains("chmod 600") == true }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: key.path
        )
        let link = home.appendingPathComponent("linked.p8")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: key)
        #expect {
            _ = try withEnvironment([:]) {
                try ASCCredentialsResolver.resolve(
                    flags: .init(
                        issuerID: "issuer",
                        keyID: "SECUREKEY1",
                        privateKeyPath: link.path
                    )
                )
            }
        } throws: { ($0 as? OpsError)?.message.contains("symbolic link") == true }
    }
}
