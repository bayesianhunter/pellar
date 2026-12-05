import PellarASC
@testable import PellarCLI
import PellarCore
import CryptoKit
import Foundation
import Testing

/// App Store Connect, answering only the reads doctor makes.
private final class DoctorWire: ASCTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ASCRequest] = []
    let bundleIdentifier: String
    let analyticsStatus: Int
    init(bundleIdentifier: String, analyticsStatus: Int = 200) { self.bundleIdentifier = bundleIdentifier; self.analyticsStatus = analyticsStatus }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        lock.withLock { stored.append(request) }
        let app = #"{"type":"apps","id":"6400000001","attributes":{"bundleId":"\#(bundleIdentifier)","name":"App"}}"#
        if request.path == "/v1/apps" { return ASCResponse(statusCode: 200, body: Data(#"{"data":[\#(app)]}"#.utf8)) }
        if request.path == "/v1/apps/6400000001" { return ASCResponse(statusCode: 200, body: Data(#"{"data":\#(app)}"#.utf8)) }
        if request.path == "/v1/apps/6400000001/analyticsReportRequests" {
            return ASCResponse(statusCode: analyticsStatus, body: Data((analyticsStatus == 200 ? #"{"data":[]}"# : "{\"errors\":[{\"status\":\"\(analyticsStatus)\"}]}").utf8))
        }
        return ASCResponse(statusCode: 404, body: Data(#"{"errors":[{"status":"404"}]}"#.utf8))
    }
    var requests: [ASCRequest] { lock.withLock { stored } }
}

/// A home directory with an ASC credential config, its key, and an
/// optional machine-local configuration.
private struct LocalHome {
    var root: URL
    var home: String { root.path }
    var credentialConfig: String { root.appendingPathComponent(".appstoreconnect/pellar.json").path }
    var configPath: String { root.appendingPathComponent(".config/pellar/config.json").path }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(root.path, nil).map { String(cString: $0) } ?? root.path)
        let asc = root.appendingPathComponent(".appstoreconnect")
        try FileManager.default.createDirectory(at: asc, withIntermediateDirectories: true)
        try Self.key(at: asc.appendingPathComponent("AuthKey_RELEASEKEY.p8"))
        try Self.key(at: asc.appendingPathComponent("AuthKey_ANALYTICS1_TeamAnalytics.p8"))
        let profile: [String: Any] = [
            "schemaVersion": "1.0.0","identity": ["kind": "team", "issuerID": "local-issuer", "keyID": "RELEASEKEY"],
            "privateKeyPath": asc.appendingPathComponent("AuthKey_RELEASEKEY.p8").path,
        ]
        try JSONSerialization.data(withJSONObject: profile).write(to: URL(fileURLWithPath: credentialConfig))
    }

    static func key(at url: URL) throws {
        try P256.Signing.PrivateKey().pemRepresentation.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func writeConfig(_ object: [String: Any], mode: Int16 = 0o600) throws {
        let url = URL(fileURLWithPath: configPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: configPath)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

/// App Store Connect as one issuer/key pair sees it: 401 for a wrong
/// issuer, otherwise the given statuses for apps and analytics reads.
private struct KeyWire: ASCTransporting {
    let apps: Int
    let analytics: Int
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        let app = #"{"type":"apps","id":"6400000001","attributes":{"bundleId":"com.example.app","name":"App"}}"#
        let (status, body): (Int, String) = request.path == "/v1/apps"
            ? (apps, #"{"data":[\#(app)]}"#)
            : request.path.hasSuffix("/analyticsReportRequests") ? (analytics, #"{"data":[]}"#) : (404, "")
        return ASCResponse(statusCode: status,
            body: Data((status == 200 ? body : #"{"errors":[{"status":"\#(status)"}]}"#).utf8))
    }
}

/// App Store Connect that never answers (a timeout or a dropped link).
private struct UnreachableWire: ASCTransporting {
    func send(_ request: ASCRequest) async throws -> ASCResponse { throw URLError(.timedOut) }
}

private typealias KeyWires = @Sendable (APICredentialIdentity) -> any ASCTransporting

private func run(
    _ arguments: [String], environment: [String: String], transport: (any ASCTransporting)? = nil,
    keys: KeyWires? = nil
) async -> (code: Int32, envelope: Envelope?, stdout: String) {
    let out = OutputLines()
    let code = await ASCOverrides.$environment.withValue(environment) {
        await ASCOverrides.$transport.withValue(transport) {
            await KeyProbe.$transport.withValue(keys) {
                await CLIRunner.run(
                    root: PellarCommand.self, toolName: "pellar", arguments: arguments + ["--json", "--non-interactive"],
                    channels: OutputChannels(out: out.append, err: { _ in }))
            }
        }
    }
    let text = out.lines.joined(separator: "\n")
    return (code, try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8)), text)
}

private func data(_ envelope: Envelope?) -> [String: JSONValue] {
    if case .object(let fields)? = envelope?.data { return fields }
    return [:]
}

private func questionIDs(_ envelope: Envelope?) -> [String] {
    guard case .object(let setup)? = data(envelope)["setup"],
          case .object(let action)? = setup["nextAction"],
          case .array(let items)? = action["questions"] else { return [] }
    return items.compactMap { item in
        guard case .object(let fields) = item, case .string(let id)? = fields["id"] else { return nil }
        return id
    }
}

private func doctorSetup(_ envelope: Envelope?) -> [String: JSONValue] {
    if case .object(let setup)? = data(envelope)["setup"] { return setup }
    if case .object(let details)? = envelope?.error?.details,
       case .object(let setup)? = details["setup"] { return setup }
    return [:]
}

private func checks(_ envelope: Envelope?) -> [String: (status: String, summary: String)] {
    guard case .array(let items)? = doctorSetup(envelope)["checks"] else { return [:] }
    var result: [String: (String, String)] = [:]
    for case .object(let item) in items {
        guard case .string(let id)? = item["id"], case .string(let status)? = item["status"] else { continue }
        var summary = ""
        if case .string(let text)? = item["summary"] { summary = text }
        result[id] = (status, summary)
    }
    return result
}

@Suite("Machine-local configuration", .serialized)
struct LocalConfigurationTests {
    @Test("reports doctor separates reads and creation; only a real permission denial proves denied", arguments: [200, 403, 429, 503])
    func reportsDoctorPermissionScope(status: Int) async throws {
        let home = try LocalHome(); defer { home.cleanup() }
        try home.writeConfig(["schemaVersion": "pellar/1.0.0", "profiles": ["release": ["ascConfigPath": home.credentialConfig]], "defaultProfile": "release"])
        let wire = DoctorWire(bundleIdentifier: "com.example.app", analyticsStatus: status)
        let result = await run(["reports", "doctor", "--app", "6400000001"], environment: ["HOME": home.home], transport: wire)
        #expect(status == 200 ? result.code == 0 : result.code != 0)
        let scope: JSONValue?
        if status == 200 { scope = data(result.envelope)["permissionScope"] }
        else if case .object(let details)? = result.envelope?.error?.details { scope = details["permissionScope"] }
        else { scope = nil }
        #expect(scope == CredentialPresentation.analyticsPermissions(readStatus: status == 200 ? "verified" : status == 403 ? "denied" : "unverified"))
        #expect(wire.requests.map(\.method) == ["GET", "GET"])
        #expect(wire.requests.map(\.path) == ["/v1/apps/6400000001", "/v1/apps/6400000001/analyticsReportRequests"])
    }
    @Test("reports routes to its capability profile, falls back to the default, and keeps explicit/environment priority")
    func reportsProfileSelection() async throws {
        let home = try LocalHome()
        defer { home.cleanup() }
        let profiles: [String: Any] = [
            "release": ["identity": ["kind": "team", "issuerID": "release-issuer", "keyID": "RELEASEKEY"], "privateKeyPath": "/synthetic/release.p8"],
            "analytics": ["identity": ["kind": "team", "issuerID": "analytics-issuer", "keyID": "ANALYTICS1"], "privateKeyPath": "/synthetic/analytics.p8"],
        ]
        try home.writeConfig(["schemaVersion": "pellar/1.0.0", "profiles": profiles,
            "defaultProfile": "release", "capabilityProfiles": ["analytics_reports": "analytics"]])
        try ASCOverrides.$environment.withValue(["HOME": home.home]) {
            let options = try ASCCredentialOptions.parse([])
            #expect(try options.flags(capability: .analyticsReports).localProfile?.identity.keyID == "ANALYTICS1")
            #expect(try options.flags().localProfile?.identity.keyID == "RELEASEKEY")
            let explicit = try ASCCredentialOptions.parse(["--profile", "release"])
            #expect(try explicit.flags(capability: .analyticsReports).localProfile?.identity.keyID == "RELEASEKEY")
        }
        try ASCOverrides.$environment.withValue(["HOME": home.home, "ASC_CONFIG_PATH": "/synthetic/override.json"]) {
            let overridden = try ASCCredentialOptions.parse([]).flags(capability: .analyticsReports)
            #expect(overridden.localProfile == nil)
        }
        let unrouted = try LocalConfiguration.decode(JSONSerialization.data(withJSONObject: [
            "schemaVersion": "pellar/1.0.0", "profiles": profiles, "defaultProfile": "release"]))
        #expect(try unrouted.credentialProfile(explicit: nil, project: nil, capability: .analyticsReports)?.identity.keyID == "RELEASEKEY")

        // A `defaultProfiles` map is outside the schema: rejected, never migrated.
        let legacy = try JSONSerialization.data(withJSONObject: ["schemaVersion": "pellar/1.0.0", "profiles": profiles,
            "defaultProfiles": ["pellar": "release", "reports": "analytics"]])
        #expect(throws: OpsError.self) { _ = try LocalConfiguration.decode(legacy) }
    }

    @Test("operation routes select one profile in specificity order")
    func projectOperationRoutePrecedence() throws {
        let names = ["explicit", "project-route", "global-route", "project", "fallback"]
        let profiles: [String: [String: Any]] = Dictionary(uniqueKeysWithValues: names.map { ($0, ["identity": ["kind": "team", "issuerID": "team", "keyID": $0], "privateKeyPath": "/synthetic/key.p8"]) })
        var object: [String: Any] = ["schemaVersion": "pellar/1.0.0", "profiles": profiles,
            "defaultProfile": "fallback", "capabilityProfiles": ["analytics_reports": "global-route"],
            "projects": ["one": ["profile": "project"]]]
        func read() throws -> LocalConfiguration {
            try LocalConfiguration.decode(JSONSerialization.data(withJSONObject: object))
        }
        #expect(try read().credentialProfileName(explicit: nil, project: "one", capability: .analyticsReports) == "global-route")
        #expect(try read().credentialProfileName(explicit: nil, project: "one", capability: nil) == "project")
        #expect(try read().credentialProfileName(explicit: nil, project: nil, capability: nil) == "fallback")
        object["projects"] = ["one": ["profile": "project", "capabilityProfiles": ["analytics_reports": "project-route"]]]
        let config = try read()
        #expect(config.credentialProfileName(explicit: nil, project: "one", capability: .analyticsReports) == "project-route")
        #expect(config.credentialProfileName(explicit: "explicit", project: "one", capability: .analyticsReports) == "explicit")
        #expect(try LocalConfiguration.decode(CanonicalJSON.data(for: config.jsonValue)) == config)
    }

    @Test("a local profile supplies credentials when nothing else does; ASC_CONFIG_PATH still replaces it")
    func localProfileResolvesCredentials() async throws {
        let home = try LocalHome()
        defer { home.cleanup() }
        try home.writeConfig([
            "schemaVersion": "pellar/1.0.0",
            "profiles": ["release": ["ascConfigPath": home.credentialConfig]],
            "defaultProfile": "release",
        ])
        let wire = DoctorWire(bundleIdentifier: "com.example.app")
        let local = await run(["doctor"], environment: ["HOME": home.home], transport: wire)
        #expect(local.code == 0)
        #expect(checks(local.envelope)["credentials"]?.summary.contains("keyId(local_config: RELEASEKEY)") == true)
        #expect(doctorSetup(local.envelope)["status"] == .string("complete"))
        #expect(data(local.envelope)["checks"] == nil && data(local.envelope)["status"] == nil)

        // An explicit ASC_CONFIG_PATH profile is used whole, never mixed.
        let other = home.root.appendingPathComponent("other.json")
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": "1.0.0","identity": ["kind": "team", "issuerID": "other-issuer", "keyID": "ANALYTICS1"],
            "privateKeyPath": home.root.appendingPathComponent(".appstoreconnect/AuthKey_ANALYTICS1_TeamAnalytics.p8").path,
        ]).write(to: other)
        let explicit = await run(["doctor"], environment: ["HOME": home.home, "ASC_CONFIG_PATH": other.path], transport: wire)
        #expect(explicit.code == 0)
        #expect(checks(explicit.envelope)["credentials"]?.summary.contains("keyId(config: ANALYTICS1)") == true)
    }

    @Test("a local configuration readable by others is refused even when the environment has credentials")
    func insecureConfigurationRefused() async throws {
        let home = try LocalHome()
        defer { home.cleanup() }
        try home.writeConfig(["schemaVersion": "pellar/1.0.0"], mode: 0o644)
        let result = await run(["doctor"], environment: [
            "HOME": home.home, "ASC_ISSUER_ID": "env-issuer", "ASC_KEY_ID": "RELEASEKEY",
            "ASC_PRIVATE_KEY_PATH": home.root.appendingPathComponent(".appstoreconnect/AuthKey_RELEASEKEY.p8").path,
        ], transport: DoctorWire(bundleIdentifier: "com.example.app"))
        #expect(result.code == 78 && result.envelope?.error?.code == "configuration_error")
    }

    @Test("run commands resolve a plan's project by bundle ID; a local registry shadows the organization's")
    func projectResolvedByBundleIdentifier() throws {
        let home = try LocalHome()
        defer { home.cleanup() }
        func descriptor(_ id: String, repository: String, bundle: String) -> [String: Any] {
            ["schemaVersion": "pellar/1.0.0", "id": id, "repository": ["host": "github.com", "path": repository],
             "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "App", "configuration": "Release"],
             "expectedBundleIdentifier": bundle, "expectedTeamID": "ABCDE12345", "sourcePolicy": "AGENTS.md",
             "releaseEnabled": false]
        }
        let organization = home.root.appendingPathComponent("org-registry")
        let personal = home.root.appendingPathComponent("my-registry")
        for directory in [organization, personal] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try JSONSerialization.data(withJSONObject: descriptor("app", repository: "org/app", bundle: "com.example.app"))
            .write(to: organization.appendingPathComponent("app.json"))
        try JSONSerialization.data(withJSONObject: descriptor("app", repository: "me/app-fork", bundle: "com.example.app"))
            .write(to: personal.appendingPathComponent("app.json"))
        try JSONSerialization.data(withJSONObject: descriptor("twin", repository: "org/twin", bundle: "com.example.twin"))
            .write(to: organization.appendingPathComponent("twin.json"))
        try JSONSerialization.data(withJSONObject: descriptor("twin2", repository: "org/twin2", bundle: "com.example.twin"))
            .write(to: organization.appendingPathComponent("twin2.json"))

        let environment = ["HOME": home.home, "PELLAR_REGISTRY_DIR": organization.path]
        try ASCOverrides.$environment.withValue(environment) { () throws in
            #expect(try ReleaseProjectRegistry.project(bundleIdentifier: "com.example.app")?.repository == (try! RepositoryIdentity(host: "github.com", path: "org/app")))
            // Two projects claim one bundle: no binding rather than a guess.
            #expect(try ReleaseProjectRegistry.project(bundleIdentifier: "com.example.twin") == nil)
        }
        try home.writeConfig(["schemaVersion": "pellar/1.0.0", "registryDirectories": [personal.path]])
        try ASCOverrides.$environment.withValue(environment) { () throws in
            let binding = try ReleaseProjectRegistry.project(bundleIdentifier: "com.example.app")?.binding
            #expect(binding?.repository == (try! RepositoryIdentity(host: "github.com", path: "me/app-fork")))
            #expect(binding?.followUp == nil && binding?.tagPolicyDeclared == true)
        }
    }

    @Test("init rejects retired configuration without rewriting it")
    func initRejectsLegacyConfiguration() async throws {
        let home = try LocalHome()
        defer { home.cleanup() }
        try home.writeConfig(["schemaVersion": "pellar/1.0.0", "profiles": [
            "release": ["ascConfigPath": home.credentialConfig],
        ], "defaultProfiles": ["pellar": "release"]])
        let before = try Data(contentsOf: URL(fileURLWithPath: home.configPath))
        let result = await run(["init", "--no-probe"], environment: ["HOME": home.home])
        #expect(result.code == 78)
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.configPath)) == before)
    }

    @Test("init moves a downloaded key into place on consent, asks for its issuer, and keeps a wrong one out")
    func initAdoptsDownloadedKey() async throws {
        var root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-init-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Downloads"), withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(root.path, nil).map { String(cString: $0) } ?? root.path)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloaded = root.appendingPathComponent("Downloads/AuthKey_NEWKEY0001 (1).p8")
        try LocalHome.key(at: downloaded)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: downloaded.path)
        let environment = ["HOME": root.path]
        let issuer = "11111111-2222-4333-8444-555555555555"
        let keys: KeyWires = { identity in identity == .team(issuerID: issuer, keyID: "NEWKEY0001") ? KeyWire(apps: 200, analytics: 200) : KeyWire(apps: 401, analytics: 401) }

        let first = await run(["init"], environment: environment, keys: keys)
        #expect(questionIDs(first.envelope) == ["key_NEWKEY0001"])
        #expect(FileManager.default.fileExists(atPath: downloaded.path))

        let moved = await run(["init", "--answer", "key_NEWKEY0001=move"], environment: environment, keys: keys)
        #expect(questionIDs(moved.envelope) == ["issuer_NEWKEY0001"])
        let target = root.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_NEWKEY0001.p8").path
        var metadata = stat()
        #expect(lstat(target, &metadata) == 0 && metadata.st_mode & 0o777 == 0o600)
        #expect(!FileManager.default.fileExists(atPath: downloaded.path))

        let wrong = await run(["init", "--answer", "issuer_NEWKEY0001=99999999-2222-4333-8444-555555555555"],
                              environment: environment, keys: keys)
        #expect(questionIDs(wrong.envelope) == ["issuer_NEWKEY0001"])

        let done = await run(["init", "--answer", "issuer_NEWKEY0001=\(issuer)"], environment: environment, keys: keys)
        #expect(done.code == 0 && questionIDs(done.envelope).isEmpty)
        let configuration = try LocalConfiguration.decode(Data(try String(
            contentsOfFile: root.appendingPathComponent(".config/pellar/config.json").path, encoding: .utf8).utf8))
        #expect(configuration.profiles["default"] == .inline(identity: .team(issuerID: issuer, keyID: "NEWKEY0001"), privateKeyPath: target, issuerStatus: .verified))
        #expect(configuration.defaultProfile == "default" && configuration.capabilityProfiles.isEmpty)
    }

    @Test("init keeps an existing profile of the same name, takes only an issuer Apple answered, and leaves a kept key's mode")
    func initAddsKeyWithoutSideEffects() async throws {
        var root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-init-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Downloads"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".appstoreconnect/private_keys"),
                                                withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(root.path, nil).map { String(cString: $0) } ?? root.path)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = "11111111-2222-4333-8444-555555555555"
        let second = "22222222-2222-4333-8444-555555555555"
        let existingKey = root.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_OLDKEY0001.p8").path
        try LocalHome.key(at: URL(fileURLWithPath: existingKey))
        let downloaded = root.appendingPathComponent("Downloads/AuthKey_NEWKEY0001.p8")
        try LocalHome.key(at: downloaded)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: downloaded.path)
        let configPath = root.appendingPathComponent(".config/pellar/config.json")
        try FileManager.default.createDirectory(at: configPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": "pellar/1.0.0", "defaultProfile": "key-newkey0001", "capabilityProfiles": [String: String](),
            "profiles": ["key-newkey0001": ["identity": ["kind": "team", "issuerID": first, "keyID": "OLDKEY0001"], "privateKeyPath": existingKey]],
        ]).write(to: configPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath.path)
        // The first known issuer times out for the new key; the second answers.
        let keys: KeyWires = { identity in
            if identity == .team(issuerID: first, keyID: "NEWKEY0001") { return UnreachableWire() }
            return KeyWire(apps: 200, analytics: 200)
        }

        let result = await run(["init", "--key", downloaded.path, "--answer", "key_NEWKEY0001=keep"],
                               environment: ["HOME": root.path, "ASC_ISSUER_ID": second], keys: keys)
        #expect(result.code == 0 && questionIDs(result.envelope).isEmpty)
        let configuration = try LocalConfiguration.decode(Data(try String(contentsOf: configPath, encoding: .utf8).utf8))
        #expect(configuration.defaultProfile == "key-newkey0001")
        #expect(configuration.profiles["key-newkey0001"] == .inline(identity: .team(issuerID: first, keyID: "OLDKEY0001"), privateKeyPath: existingKey, issuerStatus: .verified))
        #expect(configuration.profiles["key-newkey0001-2"] == .inline(identity: .team(issuerID: second, keyID: "NEWKEY0001"), privateKeyPath: downloaded.path, issuerStatus: .verified))
        var metadata = stat()
        #expect(lstat(downloaded.path, &metadata) == 0 && metadata.st_mode & 0o777 == 0o400)
    }

    private func coldStartProject(_ home: LocalHome) throws -> (TagFixture, String) {
        let fixture = try TagFixture()
        try fixture.git(["remote", "set-url", "origin", "git@github.com:org/app.git"])
        _ = try fixture.commit("initial")
        let registry = home.root.appendingPathComponent("registry")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": "pellar/1.0.0", "id": "app", "repository": ["host": "github.com", "path": "org/app"],
            "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "App", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.app", "expectedTeamID": "ABCDE12345", "sourcePolicy": "AGENTS.md",
            "ascAppID": "6400000001",
            "crashSymbols": ["provider": "sentry", "organization": "org", "project": "app", "regionURL": "https://us.sentry.io"],
            "releaseEnabled": false,
        ]).write(to: registry.appendingPathComponent("app.json"))
        return (fixture, registry.path)
    }

    @Test("init saves the resolved registry and reuses it without the environment override")
    func initPersistsResolvedRegistry() async throws {
        let home = try LocalHome(); defer { home.cleanup() }
        let (fixture, registry) = try coldStartProject(home); defer { fixture.cleanup() }
        let empty = home.root.appendingPathComponent("empty-registry").path
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        try home.writeConfig(["schemaVersion": "pellar/1.0.0", "registryDirectories": [empty]])
        let first = await run(["init", "--no-probe", "--answer", "default_profile=RELEASEKEY", "--project", "app", "--checkout", fixture.work],
            environment: ["HOME": home.home, "PELLAR_REGISTRY_DIR": registry])
        #expect(first.code == 0)
        let configuration = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.configPath)))
        #expect(configuration.registryDirectories == [empty, registry])
        let repeated = await run(["init", "--no-probe", "--project", "app"], environment: ["HOME": home.home])
        #expect(repeated.code == 0 && questionIDs(repeated.envelope).isEmpty)
        #expect(data(repeated.envelope)["configurationWritten"] == false)
    }

    @Test("configure init does not query or add optional Keychain locators")
    func initDoesNotExpandKeychainScope() async throws {
        let home = try LocalHome(); defer { home.cleanup() }
        let (fixture, registry) = try coldStartProject(home); defer { fixture.cleanup() }
        let environment = ["HOME": home.home, "PELLAR_REGISTRY_DIR": registry]
        let queried = OutputLines()
        let first = await KeychainPresence.$override.withValue({ service, account in
            queried.append(service + "|" + account); return true
        }) {
            await run(["init", "--no-probe", "--answer", "default_profile=RELEASEKEY", "--project", "app", "--checkout", fixture.work], environment: environment)
        }
        #expect(first.code == 0 && queried.lines.isEmpty)
        let configuration = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.configPath)))
        #expect(configuration.projects["app"]?.keychainLocators.isEmpty == true)
    }

    @Test("configure init leaves provider and completion choices untouched")
    func initDefersReleaseOnlyChoices() async throws {
        let home = try LocalHome(); defer { home.cleanup() }
        let (fixture, registry) = try coldStartProject(home); defer { fixture.cleanup() }
        let entry = URL(fileURLWithPath: registry + "/app.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: entry)) as? [String: Any])
        object.removeValue(forKey: "crashSymbols")
        try JSONSerialization.data(withJSONObject: object).write(to: entry)
        let before = try Data(contentsOf: entry)
        let environment = ["HOME": home.home, "PELLAR_REGISTRY_DIR": registry]
        let initialized = await run(["init", "--no-probe", "--answer", "default_profile=RELEASEKEY", "--project", "app", "--checkout", fixture.work], environment: environment)
        #expect(initialized.code == 0 && questionIDs(initialized.envelope).isEmpty)
        guard case .object(let setup)? = data(initialized.envelope)["setup"] else { Issue.record("Missing setup"); return }
        #expect(setup["stage"] == "verification" && setup["status"] == "ready")
        #expect(data(initialized.envelope)["complete"] == nil && data(initialized.envelope)["projectSetup"] == nil)
        #expect(try Data(contentsOf: entry) == before)
    }

    @Test("configure doctor checks project and app identity while release doctor retains its policy and Keychain gates")
    func doctorProjectChecks() async throws {
        let home = try LocalHome()
        defer { home.cleanup() }
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        try fixture.git(["remote", "set-url", "origin", "git@github.com:org/app.git"])
        try FileManager.default.createDirectory(atPath: fixture.work + "/App.xcodeproj", withIntermediateDirectories: true)
        _ = try fixture.commit("initial")
        let registry = home.root.appendingPathComponent("registry")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": "pellar/1.0.0", "id": "app", "repository": ["host": "github.com", "path": "org/app"],
            "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "App", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.app", "expectedTeamID": "ABCDE12345", "sourcePolicy": "AGENTS.md",
            "ascAppID": "6400000001",
            "crashSymbols": ["provider": "sentry", "organization": "org", "project": "app", "regionURL": "https://us.sentry.io"],
            "releaseEnabled": false,
        ]).write(to: registry.appendingPathComponent("app.json"))
        try home.writeConfig([
            "schemaVersion": "pellar/1.0.0",
            "profiles": ["release": ["ascConfigPath": home.credentialConfig]],
            "projects": ["app": [
                "checkout": fixture.work, "profile": "release",
                "keychainLocators": [["purpose": "review_demo_account",
                                      "service": "com.pellar.review.com.example.app", "account": "pellar"]],
            ]],
        ])
        let environment = ["HOME": home.home, "PELLAR_REGISTRY_DIR": registry.path]
        let queried = OutputLines()
        let result = await KeychainPresence.$override.withValue({ service, account in
            queried.append("\(service)|\(account)")
            return service.contains(".review.")
        }) {
            await run(["doctor", "--project", "app"], environment: environment,
                      transport: DoctorWire(bundleIdentifier: "com.example.app"))
        }
        let found = checks(result.envelope)
        #expect(found["credentials"]?.status == "pass" && found["credentials"]?.summary.contains("local_config") == true)
        #expect(found["local_config"]?.status == "pass")
        #expect(found["project_policy"]?.status == "pass")
        #expect(found["asc_app"]?.status == "pass")
        #expect(found["project_identity"]?.status == "pass")
        #expect(found["keychain_review_demo_account"] == nil && found["keychain_crash_symbols"] == nil)
        #expect(found["checkout"] == nil && found["release_policy"] == nil)
        #expect(found["crash_symbols_setup"] == nil && found["completion_policy"] == nil)
        #expect(result.code == 0 && doctorSetup(result.envelope)["status"] == .string("complete"))
        #expect(queried.lines.isEmpty)
        if case .object(let identity)? = doctorSetup(result.envelope)["identity"],
           case .object(let app)? = identity["appID"], case .object(let team)? = identity["signingTeamID"] {
            #expect(app["value"] == .string("6400000001") && app["provenance"] == .string("observed"))
            #expect(team["provenance"] == .string("configured"))
        } else { Issue.record("Missing scoped identity facts") }

        let release = await KeychainPresence.$override.withValue({ service, account in
            queried.append("\(service)|\(account)")
            return service.contains(".review.")
        }) {
            await run(["doctor", "--project", "app", "--goal", "testflight"], environment: environment,
                      transport: DoctorWire(bundleIdentifier: "com.example.app"))
        }
        let releaseChecks = checks(release.envelope)
        #expect(releaseChecks["keychain_review_demo_account"]?.status == "pass")
        #expect(releaseChecks["keychain_crash_symbols"]?.status == "blocked")
        #expect(releaseChecks["checkout"]?.status == "pass")
        #expect(releaseChecks["release_policy"]?.status == "blocked")
        #expect(release.code == 78 && release.envelope?.error?.code == "configuration_error")
        #expect(doctorSetup(release.envelope)["status"] == .string("blocked"))
        #expect(queried.lines.sorted() == [
            "com.pellar.review.com.example.app|pellar", "com.pellar.sentry.org|pellar",
        ])
    }
}
