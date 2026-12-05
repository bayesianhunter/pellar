import CryptoKit
import Foundation
import PellarASC
@testable import PellarCLI
import PellarCore
import Testing

/// Apple as one issuer/key pair sees it: 200 for the right issuer, 401 otherwise.
private struct IssuerWire: ASCTransporting {
    let accepted: Bool
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        guard accepted else { return ASCResponse(statusCode: 401, body: Data(#"{"errors":[{"status":"401","code":"NOT_AUTHORIZED"}]}"#.utf8)) }
        let app = #"{"type":"apps","id":"6400000001","attributes":{"bundleId":"com.example.app","name":"App"}}"#
        return ASCResponse(statusCode: 200, body: Data((request.path == "/v1/apps" ? #"{"data":[\#(app)]}"# : #"{"data":\#(app)}"#).utf8))
    }
}

private struct IssuerHome {
    static let wrong = "11111111-2222-3333-4444-555555555555"
    static let right = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    let root: URL
    var config: String { root.appendingPathComponent(".config/pellar/config.json").path }
    var environment: [String: String] { ["HOME": root.path] }

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-issuer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".appstoreconnect/private_keys"), withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(directory.path, nil).map { String(cString: $0) } ?? directory.path)
    }

    func key(_ name: String) throws -> String {
        let path = root.appendingPathComponent(".appstoreconnect/private_keys/" + name).path
        try P256.Signing.PrivateKey().pemRepresentation.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        return path
    }

    /// One profile named `default`, as a cold `init --no-probe` leaves it.
    func save(_ identity: APICredentialIdentity, status: LocalConfiguration.IssuerStatus = .unverified,
              extra: [String: LocalConfiguration.Profile] = [:]) throws -> LocalConfiguration {
        let prefix = identity.kind == .team ? "AuthKey" : "ApiKey"
        let path = try key("\(prefix)_\(identity.keyID).p8")
        let configuration = LocalConfiguration(
            profiles: extra.merging(["default": .inline(identity: identity, privateKeyPath: path, issuerStatus: status)]) { $1 },
            defaultProfile: "default", capabilityProfiles: [:], projects: [:], registryDirectories: [])
        _ = try configuration.commit(replacing: nil, at: config)
        return configuration
    }

    func saved() throws -> LocalConfiguration { try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: config))) }
    func bytes() throws -> Data { try Data(contentsOf: URL(fileURLWithPath: config)) }
    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func run(_ arguments: [String], acceptedIssuer: String? = right, revoked: Set<String> = []) async -> (code: Int32, envelope: Envelope?) {
        let out = OutputLines()
        let wire: @Sendable (APICredentialIdentity) -> any ASCTransporting = { identity in
            if case .team(let issuer, let keyID) = identity { return IssuerWire(accepted: issuer == acceptedIssuer && !revoked.contains(keyID)) }
            return IssuerWire(accepted: acceptedIssuer != nil)
        }
        let doctorWire = IssuerWire(accepted: false)
        let arguments = arguments.first == "pellar" ? Array(arguments.dropFirst()) : arguments
        let code = await ASCOverrides.$environment.withValue(environment) {
            await ASCOverrides.$transport.withValue(arguments.first == "doctor" ? doctorWire : nil) {
                await KeyProbe.$transport.withValue(wire) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                        arguments: arguments.contains("--json") ? arguments : arguments + ["--json", "--non-interactive"],
                        channels: OutputChannels(out: out.append, err: { _ in }))
                }
            }
        }
        return (code, try? JSONDecoder().decode(Envelope.self, from: Data(out.lines.joined(separator: "\n").utf8)))
    }
}

private extension Envelope {
    var fields: [String: JSONValue] {
        if case .object(let fields)? = data { return fields }
        return [:]
    }
    var setup: [String: JSONValue] {
        if case .object(let setup)? = fields["setup"] { return setup }
        if case .object(let details)? = error?.details, case .object(let setup)? = details["setup"] { return setup }
        return [:]
    }
    var action: [String: JSONValue] {
        if case .object(let action)? = setup["nextAction"] { return action }
        return [:]
    }
    var questions: [[String: JSONValue]] {
        guard case .array(let items)? = action["questions"] else { return [] }
        return items.compactMap { if case .object(let fields) = $0 { return fields }; return nil }
    }
    var command: [String] {
        guard case .array(let items)? = action["command"] else { return [] }
        return items.compactMap { if case .string(let value) = $0 { return value }; return nil }
    }
}

@Suite("Issuer ID correction")
struct IssuerCorrectionTests {
    @Test("a 401 asks the issuer again, and the corrected answer is saved and verified")
    func rejectedIssuerIsAskedAgain() async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        _ = try home.save(.team(issuerID: IssuerHome.wrong, keyID: "COLDTEST01"))

        let rejected = try #require(await home.run(["init", "--profile", "default"]).envelope)
        #expect(rejected.setup["status"] == "needs_answer" && rejected.setup["stage"] == "credentials")
        let question = try #require(rejected.questions.first)
        #expect(rejected.questions.count == 1 && question["id"] == "issuer_COLDTEST01")
        guard case .string(let prompt)? = question["prompt"] else { Issue.record("The issuer question has no prompt"); return }
        #expect(prompt.contains(IssuerHome.wrong) && prompt.contains("rejected key COLDTEST01") && prompt.contains("--key"))
        #expect(!rejected.command.contains { $0.hasPrefix("issuer_") })
        #expect(try home.saved().profiles["default"]?.issuerStatus == .rejected)

        let corrected = try #require(await home.run(rejected.command + ["--answer", "issuer_COLDTEST01=" + IssuerHome.right]).envelope)
        #expect(corrected.error == nil && corrected.setup["status"] == "ready")
        guard case .inline(let identity, _, let status)? = try home.saved().profiles["default"] else { Issue.record("Profile lost"); return }
        #expect(identity == .team(issuerID: IssuerHome.right, keyID: "COLDTEST01") && status == .verified)
    }

    @Test("an answer replaces an unprobed issuer offline, also beside an explicit --key for the configured key", arguments: [false, true])
    func unprobedIssuerTakesAnswer(explicitKey: Bool) async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        let before = try home.save(.team(issuerID: IssuerHome.wrong, keyID: "COLDTEST01"))
        guard case .inline(_, let path, _)? = before.profiles["default"] else { return }
        let result = await home.run(["init", "--no-probe"] + (explicitKey ? ["--key", path] : [])
            + ["--answer", "issuer_COLDTEST01=" + IssuerHome.right])
        #expect(result.code == 0 && result.envelope?.fields["configurationWritten"] == true)
        #expect(try home.saved().profiles["default"] == .inline(identity: .team(issuerID: IssuerHome.right, keyID: "COLDTEST01"), privateKeyPath: path))
    }

    @Test("a verified issuer is never replaced by an answer; the error names the explicit command")
    func verifiedIssuerRefusesAnswer() async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        _ = try home.save(.team(issuerID: IssuerHome.right, keyID: "COLDTEST01"), status: .verified)
        let before = try home.bytes()
        let result = await home.run(["init", "--no-probe", "--answer", "issuer_COLDTEST01=" + IssuerHome.wrong])
        #expect(result.code == OpsErrorCode.usageError.exitCode)
        #expect(result.envelope?.error?.message.contains("pellar profiles update default --issuer-id \(IssuerHome.wrong)") == true)
        #expect(try home.bytes() == before)
        let same = await home.run(["init", "--no-probe", "--answer", "issuer_COLDTEST01=" + IssuerHome.right])
        #expect(same.code == 0 && same.envelope?.fields["configurationWritten"] == false)
    }

    @Test("an issuer answer for an unknown, individual or malformed target fails without writing",
          arguments: ["issuer_ZZZZZZZZZZ=\(IssuerHome.right)", "issuer_PERSONAL01=\(IssuerHome.right)", "issuer_COLDTEST01=not-a-uuid"])
    func strayIssuerAnswersFail(answer: String) async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        let personal = try home.key("ApiKey_PERSONAL01.p8")
        _ = try home.save(.team(issuerID: IssuerHome.wrong, keyID: "COLDTEST01"),
                          extra: ["personal": .inline(identity: .individual(keyID: "PERSONAL01"), privateKeyPath: personal)])
        let before = try home.bytes()
        let result = await home.run(["init", "--no-probe", "--answer", answer])
        #expect(result.code == OpsErrorCode.usageError.exitCode)
        #expect(try home.bytes() == before)
    }

    @Test("a 401 for an individual key or a once-verified team key points to a new key, never an issuer question",
          arguments: [APICredentialIdentity.individual(keyID: "PERSONAL01"), .team(issuerID: IssuerHome.right, keyID: "COLDTEST01")])
    func deadKeyNeedsReplacement(identity: APICredentialIdentity) async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        _ = try home.save(identity, status: identity.kind == .team ? .verified : .unverified)
        let before = try home.bytes()
        let result = try #require(await home.run(["init"], acceptedIssuer: nil).envelope)
        #expect(result.setup["status"] == "blocked" && result.questions.isEmpty && result.action["command"] == .null)
        guard case .string(let reason)? = result.action["reason"] else { Issue.record("No reason"); return }
        #expect(reason.contains("rejected") && reason.contains("pellar init --key"))
        #expect(try home.bytes() == before)
    }

    @Test("the command printed after a 401 waits for placement and selects the downloaded replacement",
          arguments: [APICredentialIdentity.individual(keyID: "PERSONAL01"), .team(issuerID: IssuerHome.right, keyID: "COLDTEST01")],
                     [APICredentialIdentity.Kind.team, .individual])
    func replacementKeyRecovers(dead: APICredentialIdentity, kind: APICredentialIdentity.Kind) async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        _ = try home.save(dead, status: dead.kind == .team ? .verified : .unverified)
        let rejected = try #require(await home.run(["init"], acceptedIssuer: nil).envelope)
        guard case .string(let reason)? = rejected.action["reason"],
              let template = reason.split(separator: "`").first(where: { $0.hasPrefix("pellar init --key ") }) else {
            Issue.record("Missing replacement command after rejection"); return
        }
        let prefix = kind == .team ? "AuthKey" : "ApiKey"
        let downloads = home.root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let file = downloads.appendingPathComponent("\(prefix)_FRESHKEY01.p8")
        try SecureLocalFile.writePrivate(Data("synthetic replacement input".utf8), to: file.path)
        let before = try home.bytes()
        let args = template.split(separator: " ").map { word in
            String(word).replacingOccurrences(of: "<path-to-new.p8>", with: file.path)
                .replacingOccurrences(of: "<NEW_KEY_ID>", with: "FRESHKEY01")
        }
        var result = try #require(await home.run(args, revoked: [dead.keyID]).envelope)
        #expect(result.error == nil && result.questions.map { $0["id"] } == ["key_FRESHKEY01"])
        #expect(result.command.contains(file.path) && result.command.contains("default_profile=FRESHKEY01"))
        #expect(try home.bytes() == before && FileManager.default.fileExists(atPath: file.path))
        result = try #require(await home.run(result.command + ["--answer", "key_FRESHKEY01=keep"], revoked: [dead.keyID]).envelope)
        if kind == .team && dead.kind == .individual {
            #expect(result.questions.map { $0["id"] } == ["issuer_FRESHKEY01"])
            #expect(result.command.contains(file.path) && result.command.contains("key_FRESHKEY01=keep"))
            #expect(result.command.contains("default_profile=FRESHKEY01"))
            result = try #require(await home.run(result.command + ["--answer", "issuer_FRESHKEY01=" + IssuerHome.right], revoked: [dead.keyID]).envelope)
        }
        #expect(result.error == nil && result.setup["status"] == "ready")
        let saved = try home.saved()
        let selected = try #require(saved.defaultProfile)
        guard case .inline(let identity, let path, let status)? = saved.profiles[selected] else { Issue.record("Replacement key missing"); return }
        #expect(identity.kind == kind && identity.keyID == "FRESHKEY01" && path == file.path)
        #expect(kind == .individual || status == .verified)
    }

    @Test("doctor turns a 401 into the issuer question for init and writes nothing")
    func doctorProjectsIssuerQuestion() async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        _ = try home.save(.team(issuerID: IssuerHome.wrong, keyID: "COLDTEST01"))
        let before = try home.bytes()
        let result = try #require(await home.run(["doctor", "--goal", "configure"]).envelope)
        #expect(result.error?.code == OpsErrorCode.authenticationError.rawValue && result.setup["status"] == "needs_answer")
        #expect(result.questions.first?["id"] == "issuer_COLDTEST01")
        #expect(Array(result.command.prefix(2)) == ["pellar", "init"] && !result.command.contains("--no-probe"))
        #expect(try home.bytes() == before)
    }

    @Test("doctor attributes a 401 to the explicit file instead of a saved profile with the same identifiers")
    func doctorRejectsExplicitKeyFile() async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        _ = try home.save(.team(issuerID: IssuerHome.wrong, keyID: "COLDTEST01"))
        let before = try home.bytes()
        let alternate = try home.key("alternate.p8")
        let result = try #require(await home.run(["doctor", "--profile", "default", "--private-key", alternate]).envelope)
        #expect(result.error?.code == "authentication_error" && result.error?.message.contains(alternate) == true)
        #expect(result.setup["status"] == "blocked" && result.command.contains(alternate))
        #expect(result.questions.isEmpty && !result.command.contains("init"))
        #expect(try home.bytes() == before)
    }

    @Test("doctor recognizes the saved key file reached through a linked folder")
    func doctorMatchesKeyFileIdentity() async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        _ = try home.save(.team(issuerID: IssuerHome.wrong, keyID: "COLDTEST01"))
        let link = home.root.appendingPathComponent("keys").path
        try FileManager.default.createSymbolicLink(atPath: link,
            withDestinationPath: home.root.appendingPathComponent(".appstoreconnect/private_keys").path)
        let result = try #require(await home.run(["doctor", "--profile", "default", "--private-key", link + "/AuthKey_COLDTEST01.p8"]).envelope)
        #expect(result.setup["status"] == "needs_answer" && result.questions.first?["id"] == "issuer_COLDTEST01")
    }

    @Test("profiles update replaces the issuer and resets the pairing", arguments: [LocalConfiguration.IssuerStatus.verified, .rejected])
    func profilesUpdate(status: LocalConfiguration.IssuerStatus) async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        let before = try home.save(.team(issuerID: IssuerHome.wrong, keyID: "COLDTEST01"), status: status)
        let result = try #require(await home.run(["profiles", "update", "default", "--issuer-id", IssuerHome.right]).envelope)
        #expect(result.fields["changed"] == true && result.fields["previousIssuerID"] == .string(IssuerHome.wrong))
        #expect(result.fields["issuerStatus"] == "unverified" && result.fields["keyID"] == "COLDTEST01")
        var expected = before
        try expected.replaceIssuer(IssuerHome.right, profile: "default")
        #expect(try home.saved() == expected && expected.defaultProfile == "default")
        let again = try #require(await home.run(["profiles", "update", "default", "--issuer-id", IssuerHome.right]).envelope)
        #expect(again.fields["changed"] == false)
        let listed = try #require(await home.run(["profiles", "list"]).envelope)
        guard case .array(let profiles)? = listed.fields["profiles"], case .object(let entry)? = profiles.first else {
            Issue.record("profiles list lost the profile"); return
        }
        #expect(entry["issuerStatus"] == "unverified" && entry["issuerID"] == .string(IssuerHome.right))
    }

    @Test("profiles update refuses unknown profiles, individual keys, external credential files and malformed IDs")
    func profilesUpdateRefusals() async throws {
        let home = try IssuerHome(); defer { home.cleanup() }
        let personal = try home.key("ApiKey_PERSONAL01.p8")
        _ = try home.save(.team(issuerID: IssuerHome.wrong, keyID: "COLDTEST01"), extra: [
            "personal": .inline(identity: .individual(keyID: "PERSONAL01"), privateKeyPath: personal),
            "external": .ascConfig(path: home.root.appendingPathComponent(".appstoreconnect/team.json").path),
        ])
        let before = try home.bytes()
        for (arguments, code) in [(["missing", "--issuer-id", IssuerHome.right], OpsErrorCode.configurationError),
                                  (["personal", "--issuer-id", IssuerHome.right], .usageError),
                                  (["external", "--issuer-id", IssuerHome.right], .configurationError),
                                  (["default", "--issuer-id", "11111111"], .usageError)] {
            let result = await home.run(["profiles", "update"] + arguments)
            #expect(result.envelope?.error?.code == code.rawValue, "\(arguments)")
        }
        #expect(try home.bytes() == before)
    }
}
