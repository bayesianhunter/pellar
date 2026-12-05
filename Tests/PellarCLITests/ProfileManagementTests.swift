import PellarASC
@testable import PellarCLI
import PellarCore
import Foundation
import Testing

private final class ProfileReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    init(_ replies: [String]) { self.replies = replies }
    func next() -> String? { lock.withLock { replies.isEmpty ? nil : replies.removeFirst() } }
}

private struct ProfileHome {
    let root: URL
    var config: URL { root.appendingPathComponent(".config/pellar/config.json") }
    var credential: URL { root.appendingPathComponent(".appstoreconnect/pellar.json") }
    var environment: [String: String] { ["HOME": root.path] }
    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-profiles-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(directory.path, nil).map { String(cString: $0) } ?? directory.path)
        try addKey("RELEASEKEY")
        try JSONSerialization.data(withJSONObject: ["schemaVersion": "1.0.0","identity": ["kind": "team", "issuerID": "synthetic-issuer", "keyID": "RELEASEKEY"], "privateKeyPath": key("RELEASEKEY").path]).write(to: credential)
    }
    func key(_ id: String, label: String = "") -> URL {
        root.appendingPathComponent(".appstoreconnect/AuthKey_\(id)\(label.isEmpty ? "" : "_" + label).p8")
    }
    func addKey(_ id: String, label: String = "") throws {
        try FileManager.default.createDirectory(at: credential.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Injected transports never open these files; only metadata discovery sees them.
        try Data("synthetic unread credential fixture".utf8).write(to: key(id, label: label))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key(id, label: label).path)
    }
    func addCredential(_ id: String, fileName: String = "analytics", label: String = "") throws {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": "1.0.0","identity": ["kind": "team", "issuerID": "synthetic-issuer", "keyID": id], "privateKeyPath": key(id, label: label).path])
            .write(to: credential.deletingLastPathComponent().appendingPathComponent(fileName + ".json"))
    }
    func write(_ object: [String: Any]) throws {
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
    }
    func loaded() throws -> LocalConfiguration { try LocalConfiguration.decode(Data(contentsOf: config)) }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private struct ProfileWire: ASCTransporting {
    let analytics: Int
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        let status = request.path == "/v1/apps" ? 200 : analytics
        let body = request.path == "/v1/apps" ? #"{"data":[{"id":"6400000001","type":"apps"}]}"# : "{\"data\":[]}"
        return ASCResponse(statusCode: status, body: Data((status == 200 ? body : #"{"errors":[{"status":"403"}]}"#).utf8))
    }
}

private struct ProfileForbiddenWire: ASCTransporting {
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        Issue.record("Unexpected ASC access outside the injected key probe")
        throw URLError(.unsupportedURL)
    }
}

private func profileCLI(_ arguments: [String], home: ProfileHome, allAccess: Bool = false) async -> (Int32, Envelope?) {
    let output = OutputLines()
    let code = await ASCOverrides.$environment.withValue(home.environment) {
        await ASCOverrides.$transport.withValue(ProfileForbiddenWire()) {
          await KeychainPresence.$override.withValue({ _, _ in
            Issue.record("Unexpected Keychain presence lookup in profile-only tests")
            return false
          }) {
           await KeyProbe.$transport.withValue({ identity in ProfileWire(analytics: allAccess || identity.keyID != "RELEASEKEY" ? 200 : 403) }) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                arguments: arguments + ["--json", "--non-interactive"],
                channels: OutputChannels(out: output.append, err: { _ in }))
           }
          }
        }
    }
    return (code, try? JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8)))
}

private func profileData(_ envelope: Envelope?) -> [String: JSONValue] {
    if case .object(let value)? = envelope?.data { return value }; return [:]
}

private func profileSetup(_ envelope: Envelope?) -> [String: JSONValue] {
    if case .object(let value)? = profileData(envelope)["setup"] { return value }; return [:]
}

@Suite("Profile naming and management", .serialized)
struct ProfileManagementTests {
    @Test func singleKeySuggestsDefault() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        let (code, envelope) = await profileCLI(["init"], home: home)
        #expect(code == 0)
        #expect(try home.loaded().defaultProfile == "default")
        #expect(try home.loaded().profiles["default"] == .ascConfig(path: home.credential.path))
        #expect(profileData(envelope)["configurationWritten"] == .bool(true))
    }

    @Test func untargetedProbeDoesNotInferGlobalAnalyticsRoute() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.addKey("ANALYTICS1", label: "SampleAnalyticsCLI")
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": ["team-main": ["ascConfigPath": home.credential.path]],
                        "defaultProfile": "team-main"])
        #expect(await profileCLI(["init"], home: home).0 == 0)
        let config = try home.loaded()
        #expect(config.defaultProfile == "team-main")
        #expect(config.capabilityProfiles.isEmpty)
        #expect(try config.credentialProfile(explicit: nil, project: nil, capability: .analyticsReports)?.identity.keyID == "RELEASEKEY")
    }

    @Test func unansweredDefaultWritesNothing() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.addKey("ANALYTICS1")
        try home.addCredential("ANALYTICS1")
        let (code, envelope) = await profileCLI(["init"], home: home)
        #expect(code == 0)
        #expect(profileSetup(envelope)["stage"] == "credentials" && profileSetup(envelope)["status"] == "needs_answer")
        #expect(profileData(envelope)["configurationWritten"] == .bool(false))
        #expect(!FileManager.default.fileExists(atPath: home.config.path))
    }

    @Test func expandedNamesAndReservedWords() throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        for name in ["Default", "123456789011_ReadOnly", "Team_Main", "Prod.v1", "None", "123456789"] {
            try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [name: ["ascConfigPath": home.credential.path]], "defaultProfile": name])
            #expect(try home.loaded().defaultProfile == name)
        }
        for name in ["none", "ABCDEFGHIJ", "1234567890", "-team", "a b", "a=b", "a/b", "a:b"] {
            try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [name: ["ascConfigPath": home.credential.path]]])
            #expect(throws: OpsError.self) { _ = try home.loaded() }
        }
    }
    @Test(arguments: ["123456789011_ReadOnly", "Team_Main", "Prod.v1", "Default", "NONE", "eyJLabel.a.b"])
    func customNamesRoundTrip(_ name: String) async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        let first = await profileCLI(["init", "--no-probe", "--answer", "name_RELEASEKEY=\(name)"], home: home)
        #expect(first.0 == 0)
        #expect(try home.loaded().defaultProfile == name)
        #expect(await profileCLI(["init", "--no-probe", "--answer", "default_profile=\(name)"], home: home).0 == 0)
        let before = try home.loaded()
        let renamed = "New_" + name + ".v2"
        let result = await profileCLI(["profiles", "rename", name, "--new-name", renamed], home: home)
        #expect(result.0 == 0)
        let after = try home.loaded()
        #expect(after.defaultProfile == renamed)
        #expect(after.profiles[renamed] == before.profiles[name])
        #expect(after.profiles[name] == nil)
        #expect(try after.credentialProfile(explicit: renamed, project: nil)?.identity.keyID == "RELEASEKEY")
    }

    @Test(arguments: ["", "a b", "a\tb", "a\nb", "a=b", "a/b", "a:b", "a~b", ".", "..", "-team", "_team", "none", "ABCDEFGHIJ", "1234567890", String(repeating: "a", count: 65)])
    func illegalNamesNeverWrite(_ name: String) async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        let created = await profileCLI(["init", "--no-probe", "--answer", "name_RELEASEKEY=" + name], home: home)
        #expect(created.0 == 64)
        #expect(!FileManager.default.fileExists(atPath: home.config.path))
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": ["original": ["ascConfigPath": home.credential.path]]])
        let before = try Data(contentsOf: home.config)
        let modified = try FileManager.default.attributesOfItem(atPath: home.config.path)[.modificationDate] as? Date
        #expect(await profileCLI(["profiles", "rename", "original", "--new-name=" + name], home: home).0 == 64)
        #expect(try Data(contentsOf: home.config) == before)
        #expect(try FileManager.default.attributesOfItem(atPath: home.config.path)[.modificationDate] as? Date == modified)
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [name: ["ascConfigPath": home.credential.path]]])
        #expect(await profileCLI(["profiles", "list"], home: home).0 == 78)
    }

    @Test(arguments: ["a", String(repeating: "a", count: 64), "123456789", "12345678901"])
    func nameLengthBoundaries(_ name: String) async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        #expect(await profileCLI(["init", "--no-probe", "--answer", "name_RELEASEKEY=" + name], home: home).0 == 0)
        #expect(try home.loaded().defaultProfile == name)
    }

    @Test func renameUpdatesEveryReferenceWithoutReadingKeys() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        let locators = [["purpose": "crash_symbols", "service": "com.pellar.sentry.synthetic", "account": "pellar"]]
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
            "Prod.v1": ["ascConfigPath": "/synthetic/missing-metadata.json"],
            "unrelated": ["ascConfigPath": home.credential.path]], "defaultProfile": "Prod.v1",
            "capabilityProfiles": ["analytics_reports": "Prod.v1"],
            "projects": ["app": ["profile": "Prod.v1", "checkout": "/synthetic/app", "keychainLocators": locators],
                         "other": ["profile": "unrelated"]], "registryDirectories": ["/synthetic/registry"]])
        let before = try home.loaded()
        let result = await profileCLI(["profiles", "rename", "Prod.v1", "--new-name", "Team_Main"], home: home)
        #expect(result.0 == 0)
        let after = try home.loaded()
        #expect(after.defaultProfile == "Team_Main")
        #expect(after.capabilityProfiles == [.analyticsReports: "Team_Main"])
        #expect(after.projects["app"]?.profile == "Team_Main")
        #expect(after.projects["app"]?.checkout == before.projects["app"]?.checkout)
        #expect(after.projects["app"]?.keychainLocators == before.projects["app"]?.keychainLocators)
        #expect(after.projects["other"] == before.projects["other"])
        #expect(after.registryDirectories == before.registryDirectories)
        #expect(after.profiles["Team_Main"] == before.profiles["Prod.v1"])
        #expect(after.profiles["unrelated"] == before.profiles["unrelated"])
        #expect(profileData(result.1)["updatedReferences"] == .array([
            .string("/capabilityProfiles/analytics_reports"), .string("/defaultProfile"), .string("/projects/app/profile")]))
        let bytes = try Data(contentsOf: home.config)
        #expect(await profileCLI(["profiles", "rename", "Team_Main", "--new-name", "unrelated"], home: home).0 == 78)
        #expect(try Data(contentsOf: home.config) == bytes)
    }

    @Test func caseSensitivityAndNoOp() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
            "Default": ["ascConfigPath": home.credential.path],
            "default": ["identity": ["kind": "team", "issuerID": "synthetic", "keyID": "ANALYTICS1"], "privateKeyPath": "/synthetic/unreadable.p8"]],
            "defaultProfile": "Default"])
        let local = try home.loaded()
        #expect(try local.credentialProfile(explicit: "Default", project: nil)?.identity.keyID == "RELEASEKEY")
        #expect(try local.credentialProfile(explicit: "default", project: nil)?.identity.keyID == "ANALYTICS1")
        let before = try Data(contentsOf: home.config)
        let modified = try FileManager.default.attributesOfItem(atPath: home.config.path)[.modificationDate] as? Date
        let noOp = await profileCLI(["profiles", "rename", "Default", "--new-name", "Default"], home: home)
        #expect(noOp.0 == 0 && profileData(noOp.1)["changed"] == .bool(false))
        #expect(try FileManager.default.attributesOfItem(atPath: home.config.path)[.modificationDate] as? Date == modified)
        #expect(await profileCLI(["profiles", "rename", "Default", "--new-name", "default"], home: home).0 == 78)
        #expect(try Data(contentsOf: home.config) == before)
        #expect(await profileCLI(["profiles", "delete", "default"], home: home).0 == 0)
        #expect(await profileCLI(["profiles", "rename", "Default", "--new-name", "default"], home: home).0 == 0)
        #expect(try home.loaded().defaultProfile == "default")
    }

    @Test func deleteRejectsAllReferencesAndKeepsCredentialFiles() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": ["used": ["ascConfigPath": home.credential.path]],
            "defaultProfile": "used", "capabilityProfiles": ["analytics_reports": "used"],
            "projects": ["app": ["profile": "used"]]])
        let before = try Data(contentsOf: home.config)
        let result = await profileCLI(["profiles", "delete", "used"], home: home)
        #expect(result.0 == 78)
        let details: [String: JSONValue]
        if case .object(let fields)? = result.1?.error?.details { details = fields } else { details = [:] }
        #expect(details["references"] == .array([
            .string("/capabilityProfiles/analytics_reports"), .string("/defaultProfile"), .string("/projects/app/profile")]))
        #expect(try Data(contentsOf: home.config) == before)
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": ["used": ["ascConfigPath": home.credential.path]]])
        let key = try Data(contentsOf: home.key("RELEASEKEY"))
        let metadata = try Data(contentsOf: home.credential)
        #expect(await profileCLI(["profiles", "delete", "used"], home: home).0 == 0)
        #expect(try home.loaded().profiles.isEmpty)
        #expect(try Data(contentsOf: home.key("RELEASEKEY")) == key)
        #expect(try Data(contentsOf: home.credential) == metadata)
        #expect(await profileCLI(["profiles", "delete", "used"], home: home).0 == 78)
        #expect(await profileCLI(["init", "--no-probe"], home: home).0 == 0)
        #expect(try home.loaded().profiles.count == 1)
    }

    @Test func listIsLocalAndReportsMetadataNotAccess() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        let absent = await profileCLI(["profiles", "list"], home: home)
        #expect(absent.0 == 0 && profileData(absent.1)["profiles"] == .array([]))
        #expect(!FileManager.default.fileExists(atPath: home.config.path))
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
            "Available": ["ascConfigPath": home.credential.path], "Missing": ["ascConfigPath": "/synthetic/missing.json"]],
            "defaultProfile": "Available", "capabilityProfiles": ["analytics_reports": "Missing"],
            "projects": ["explicit": ["profile": "Available", "capabilityProfiles": ["analyticsReportRequests_createInstance": "Available"]], "inherited": [:]]])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: home.key("RELEASEKEY").path)
        let before = try Data(contentsOf: home.config)
        let result = await profileCLI(["profiles", "list"], home: home)
        #expect(result.0 == 0)
        guard case .array(let items)? = profileData(result.1)["profiles"],
              case .object(let available) = items[0], case .object(let missing) = items[1] else {
            Issue.record("Missing profile metadata"); return
        }
        #expect(available["keyID"] == .string("RELEASEKEY"))
        #expect(available["issuerID"] == "synthetic-issuer")
        #expect(available["privateKeyPath"] == .string(home.key("RELEASEKEY").path))
        #expect(available["storageKind"] == "legacy_asc")
        #expect(available["roleStatus"] == "unverified" && available["permissionStatus"] == "not_probed")
        #expect(available["configuredUsesArePermissions"] == false)
        #expect(available["projectRoutes"] == .array(["explicit:analyticsReportRequests_createInstance"]))
        #expect(available["projects"] == .array([.string("explicit")]))
        #expect(missing["keyID"] == .null && missing["metadataStatus"] == .string("unavailable"))
        #expect(try Data(contentsOf: home.config) == before)
        #expect(await profileCLI(["profiles", "rename", "Available", "--new-name", "Renamed"], home: home).0 == 0)
        #expect(await profileCLI(["profiles", "delete", "Missing"], home: home).0 == 78)
    }

    @Test func routesUseNoneAndNamesBeforeIDs() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
            "default": ["ascConfigPath": home.credential.path],
            "abcdefghij": ["identity": ["kind": "team", "issuerID": "synthetic", "keyID": "ANALYTICS1"], "privateKeyPath": "/synthetic/other.p8"],
            "key-a": ["identity": ["kind": "team", "issuerID": "synthetic", "keyID": "ABCDEFGHIJ"], "privateKeyPath": "/synthetic/a.p8"]], "defaultProfile": "abcdefghij"])
        #expect(await profileCLI(["init", "--goal", "reports", "--app", "6400000001", "--no-probe", "--answer", "route_analytics_reports=default"], home: home).0 == 0)
        #expect(try home.loaded().capabilityProfiles == [.analyticsReports: "default"])
        #expect(await profileCLI(["init", "--goal", "reports", "--app", "6400000001", "--no-probe", "--answer", "route_analytics_reports=none"], home: home).0 == 0)
        #expect(try home.loaded().capabilityProfiles.isEmpty)
        #expect(await profileCLI(["init", "--no-probe", "--answer", "default_profile=ABCDEFGHIJ"], home: home).0 == 0)
        #expect(try home.loaded().defaultProfile == "key-a")
        #expect(await profileCLI(["init", "--no-probe", "--answer", "default_profile=abcdefghij"], home: home).0 == 0)
        #expect(try home.loaded().defaultProfile == "abcdefghij")
        let bytes = try Data(contentsOf: home.config)
        #expect(await profileCLI(["init", "--no-probe", "--answer", "default_profile=none"], home: home).0 == 64)
        #expect(try Data(contentsOf: home.config) == bytes)
    }

    @Test func duplicateIDsRequireAName() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
            "One": ["ascConfigPath": home.credential.path], "Two": ["ascConfigPath": home.credential.path]], "defaultProfile": "One"])
        let bytes = try Data(contentsOf: home.config)
        #expect(await profileCLI(["init", "--no-probe", "--answer", "default_profile=RELEASEKEY"], home: home).0 == 64)
        #expect(try Data(contentsOf: home.config) == bytes)
        #expect(await profileCLI(["init", "--no-probe", "--answer", "default_profile=Two"], home: home).0 == 0)
        #expect(try home.loaded().defaultProfile == "Two")
    }

    @Test func optionalTerminalNamesAndCancellation() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        let accepted = await InitCommand.$prompt.withValue({ _ in "" }) {
            await profileCLI(["init", "--no-probe"], home: home)
        }
        #expect(accepted.0 == 0 && profileSetup(accepted.1)["stage"] == "verification" && profileSetup(accepted.1)["status"] == "ready")
        #expect(try home.loaded().defaultProfile == "default")
        let another = try ProfileHome(); defer { another.cleanup() }
        let cancelled = await InitCommand.$prompt.withValue({ _ in nil }) {
            await profileCLI(["init", "--no-probe"], home: another)
        }
        #expect(cancelled.0 == 0 && profileSetup(cancelled.1)["stage"] == "credentials" && profileSetup(cancelled.1)["status"] == "blocked")
        #expect(!FileManager.default.fileExists(atPath: another.config.path))
    }

    @Test func explicitCollisionsAndNamingAnExistingKey() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.addKey("ANALYTICS1")
        try home.addCredential("ANALYTICS1")
        let duplicate = await profileCLI(["init", "--no-probe", "--answer", "default_profile=RELEASEKEY",
            "--answer", "name_RELEASEKEY=Team", "--answer", "name_ANALYTICS1=Team"], home: home)
        #expect(duplicate.0 == 64 && !FileManager.default.fileExists(atPath: home.config.path))
        #expect(duplicate.1?.error?.message == "Two keys cannot be given the same profile name.")
        #expect(await profileCLI(["init", "--no-probe", "--answer", "default_profile=RELEASEKEY", "--answer", "name_RELEASEKEY=Team"], home: home).0 == 0)
        let bytes = try Data(contentsOf: home.config)
        #expect(await profileCLI(["init", "--no-probe", "--answer", "name_RELEASEKEY=Other"], home: home).0 == 64)
        #expect(try Data(contentsOf: home.config) == bytes)
        #expect(await profileCLI(["init", "--no-probe", "--answer", "name_RELEASEKEY=Team", "--answer", "name_RELEASEKEY=Other"], home: home).0 == 64)
        #expect(await profileCLI(["init", "--no-probe", "--answer", "name_UNKNOWNKEY=Foo"], home: home).0 == 64)
    }

    @Test func pendingAnswersKeepExistingBytes() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.addKey("ANALYTICS1")
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
            "kept": ["ascConfigPath": home.credential.path],
            "analytics": ["identity": ["kind": "team", "issuerID": "synthetic-issuer", "keyID": "ANALYTICS1"], "privateKeyPath": home.key("ANALYTICS1").path]]])
        let before = try Data(contentsOf: home.config)
        let result = await profileCLI(["init"], home: home)
        #expect(result.0 == 0 && profileSetup(result.1)["stage"] == "credentials" && profileSetup(result.1)["status"] == "needs_answer")
        #expect(try Data(contentsOf: home.config) == before)
    }

    @Test func completeReadAccessDoesNotCreateARouteOrRenameOnRerun() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        #expect(await profileCLI(["init"], home: home, allAccess: true).0 == 0)
        let local = try home.loaded()
        #expect(local.profiles.count == 1 && local.defaultProfile == "default" && local.capabilityProfiles.isEmpty)
        let bytes = try Data(contentsOf: home.config)
        let modified = try FileManager.default.attributesOfItem(atPath: home.config.path)[.modificationDate] as? Date
        let again = await profileCLI(["init"], home: home, allAccess: true)
        #expect(again.0 == 0 && profileData(again.1)["configurationWritten"] == .bool(false))
        #expect(try Data(contentsOf: home.config) == bytes)
        #expect(try FileManager.default.attributesOfItem(atPath: home.config.path)[.modificationDate] as? Date == modified)
    }

    @Test func automaticCollisionsReserveSuffixSpaceAndExplainNames() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        let hint = String(repeating: "a", count: 64)
        let second = String(repeating: "a", count: 62) + "-2"
        try home.addKey("ANALYTICS1", label: hint)
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
            "main": ["ascConfigPath": home.credential.path],
            hint: ["ascConfigPath": "/synthetic/missing.json"], second: ["ascConfigPath": "/synthetic/missing.json"]],
            "defaultProfile": "main"])
        let result = await profileCLI(["init", "--no-probe", "--key", home.key("ANALYTICS1", label: hint).path], home: home)
        #expect(result.0 == 0)
        let expected = String(repeating: "a", count: 62) + "-3"
        #expect(try home.loaded().profiles[expected] != nil)
        guard case .array(let reports)? = profileData(result.1)["profileNames"] else { Issue.record("Missing names"); return }
        let entry = try #require(reports.compactMap { item -> [String: JSONValue]? in
            if case .object(let fields) = item, fields["name"] == .string(expected) { return fields }; return nil
        }.first)
        #expect(entry["collisionWith"] == .string(hint) && entry["suggestedName"] == .string(expected))
    }

    @Test func reservedFileHintAndPendingNamesHaveNoTemporaryAliases() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.addKey("ANALYTICS1", label: "NONE")
        try home.addCredential("ANALYTICS1", fileName: "NONE", label: "NONE")
        let pending = await profileCLI(["init", "--no-probe"], home: home)
        #expect(pending.0 == 0 && profileSetup(pending.1)["stage"] == "credentials" && profileSetup(pending.1)["status"] == "needs_answer")
        #expect(profileData(pending.1)["profiles"] == .array([]))
        guard case .array(let reports)? = profileData(pending.1)["profileNames"] else { Issue.record("Missing pending names"); return }
        #expect(reports.count == 2)
        for case .object(let fields) in reports { #expect(fields["name"] == .null && fields["status"] == .string("pending")) }
        #expect(await profileCLI(["init", "--no-probe", "--answer", "default_profile=RELEASEKEY"], home: home).0 == 0)
        #expect(try home.loaded().profiles["key-analytics1"] != nil)
        #expect(try home.loaded().profiles["none"] == nil)
    }

    @Test func ttyAcceptsCustomNamesRetriesAndLeavesRequiredQuestionsUnanswered() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        let replies = ProfileReplies(["none", "Typed_Name.v1"])
        let result = await InitCommand.$prompt.withValue({ _ in replies.next() }) {
            await profileCLI(["init", "--no-probe"], home: home)
        }
        #expect(result.0 == 0)
        #expect(try home.loaded().defaultProfile == "Typed_Name.v1")
        let pending = try ProfileHome(); defer { pending.cleanup() }
        try pending.addKey("ANALYTICS1")
        try pending.addCredential("ANALYTICS1")
        let stopped = await InitCommand.$prompt.withValue({ _ in "" }) {
            await profileCLI(["init", "--no-probe"], home: pending)
        }
        #expect(stopped.0 == 0 && profileSetup(stopped.1)["stage"] == "credentials" && profileSetup(stopped.1)["status"] == "needs_answer")
        #expect(!FileManager.default.fileExists(atPath: pending.config.path))
    }

    @Test func managementRejectsUnsafeFilesAndMissingNames() async throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": ["main": ["ascConfigPath": home.credential.path]]])
        let bytes = try Data(contentsOf: home.config)
        #expect(await profileCLI(["profiles", "rename", "absent", "--new-name", "absent"], home: home).0 == 78)
        #expect(await profileCLI(["profiles", "delete", "absent"], home: home).0 == 78)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: home.config.path)
        #expect(await profileCLI(["profiles", "list"], home: home).0 == 78)
        #expect(await profileCLI(["profiles", "rename", "main", "--new-name", "other"], home: home).0 == 78)
        #expect(try Data(contentsOf: home.config) == bytes)
        try FileManager.default.removeItem(at: home.config)
        try FileManager.default.createSymbolicLink(atPath: home.config.path, withDestinationPath: home.credential.path)
        #expect(await profileCLI(["profiles", "list"], home: home).0 == 78)
    }

    @Test func dottedLabelsDoNotRelaxSecretValueRejection() throws {
        let home = try ProfileHome(); defer { home.cleanup() }
        try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
            "eyJLabel.a.b": ["identity": ["kind": "team", "issuerID": "eyJSecret.payload.signature", "keyID": "RELEASEKEY"], "privateKeyPath": "/synthetic/key.p8"]],
            "defaultProfile": "eyJLabel.a.b"])
        #expect(throws: OpsError.self) { _ = try home.loaded() }
    }

}

private actor NativeDenialWire: ASCTransporting {
    var calls: [String] = []
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        calls.append(request.method + " " + request.path)
        return .init(statusCode: 403, body: Data(#"{"errors":[{"status":"403","code":"FORBIDDEN_ERROR"}]}"#.utf8))
    }
}

@Test func nativeSubmissionUsesConfiguredSignerOnce() async throws {
    let home = try ProfileHome()
    defer { home.cleanup() }
    try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
        "main": ["ascConfigPath": home.credential.path],
        "submit": ["identity": ["kind": "team", "issuerID": "synthetic-issuer", "keyID": "SUBMITKEY0"], "privateKeyPath": "/synthetic/unused.p8"]],
        "defaultProfile": "main", "capabilityProfiles": ["reviewSubmissions_updateInstance": "submit"]])
    let wire = NativeDenialWire()
    try await ASCOverrides.$environment.withValue(home.environment) {
        try await ASCOverrides.$transport.withValue(wire) {
            var forced = try ASCCredentialOptions.parse([])
            forced.profile = "main"
            let selected = try NativeOperationRouting(credentials: ASCCredentialOptions.parse([]), project: nil, app: "6400000001")
            let pinned = try NativeOperationRouting(credentials: forced, project: nil, app: "6400000001")
            #expect(selected.binding(for: .submitAppStoreReview) != pinned.binding(for: .submitAppStoreReview))
            #expect(selected.binding(for: .upload) == pinned.binding(for: .upload))
            for explicit in [nil, "main"] as [String?] {
                var options = try ASCCredentialOptions.parse([])
                options.profile = explicit
                let client = try ASCCommandSupport.makeClient(credentials: options)
                do {
                    _ = try await client.submitReviewSubmission(id: "review-1")
                    Issue.record("Expected explicit 403")
                } catch let error as OpsError {
                    #expect(error.details?["selectedProfile"] == .string(explicit ?? "submit"))
                    #expect(error.details?["keyID"] == .string(explicit == nil ? "SUBMITKEY0" : "RELEASEKEY"))
                }
            }
        }
    }
    #expect(await wire.calls == ["PATCH /v1/reviewSubmissions/review-1", "PATCH /v1/reviewSubmissions/review-1"])
}

@Test func projectRoutesReachReportsAndOfficialAPIEntryPoints() async throws {
    let home = try ProfileHome()
    defer { home.cleanup() }
    let catalog = try OfficialAPICatalog.bundled()
    let read = try #require(catalog.operations.first { $0.method == "GET" && $0.path == "/v1/apps/{id}/analyticsReportRequests" })
    let create = "analyticsReportRequests_createInstance"
    try home.write(["schemaVersion": "pellar/1.0.0", "profiles": [
        "main": ["ascConfigPath": home.credential.path],
        "reports": ["identity": ["kind": "team", "issuerID": "synthetic-issuer", "keyID": "REPORTKEY0"], "privateKeyPath": "/synthetic/unused.p8"]],
        "defaultProfile": "main", "projects": ["sample": ["capabilityProfiles": [
            "analytics_reports": "reports", read.operationID: "reports", create: "reports"]]]])
    let wire = NativeDenialWire()
    func invoke(_ args: [String]) async throws -> Envelope {
        let lines = OutputLines()
        _ = await ASCOverrides.$environment.withValue(home.environment) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: args + ["--json", "--non-interactive"],
                    channels: .init(out: lines.append, err: { _ in }))
            }
        }
        return try JSONDecoder().decode(Envelope.self, from: Data(lines.text.utf8))
    }
    func file(_ name: String) -> String { home.root.appendingPathComponent(name).path }
    let readInput = APIOperationInput(operationID: read.operationID, path: ["id": "6400000001"])
    try SecureLocalFile.writePrivate(CanonicalJSON.data(for: readInput), to: file("read.json"))
    for args in [
        ["reports", "requests", "list", "--app", "6400000001"],
        ["api", "read", "--input", file("read.json"), "--output", file("response.json")],
    ] {
        let result = try await invoke(args + ["--project", "sample"])
        #expect(!result.ok)
        guard case .object(let details)? = result.error?.details else { Issue.record("Missing denial details"); continue }
        #expect(details["selectedProfile"] == .string("reports"))
        #expect(details["configuredRoute"] == .string("reports"))
        #expect(details["keyID"] == .string("REPORTKEY0"))
        #expect(details["path"] == .string("/v1/apps/6400000001/analyticsReportRequests"))
        #expect(details["ascErrors"] == nil)
        #expect(details["ascDiagnostics"] != nil)
    }
    let input = APIOperationInput(operationID: create, body: ["data": ["type": "analyticsReportRequests",
        "attributes": ["accessType": "ONGOING"], "relationships": ["app": ["data": ["type": "apps", "id": "6400000001"]]]]])
    try SecureLocalFile.writePrivate(CanonicalJSON.data(for: input), to: file("create.json"))
    #expect(try await invoke(["api", "plan", "create", "--project", "sample", "--input", file("create.json"), "--output", file("plan.json")]).ok)
    let plan = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: file("plan.json")), builder: catalog.requestBuilder())
    #expect(plan.draft.account.keyID == "REPORTKEY0")
    let encoded = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file("plan.json")))) as? [String: Any]
    #expect((encoded?["draft"] as? [String: Any])?["routingProject"] as? String == "sample")
    #expect(await wire.calls.count == 2)
}
