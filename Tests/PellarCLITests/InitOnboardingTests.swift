import CryptoKit
import Foundation
import PellarASC
@testable import PellarCLI
import PellarCore
import PellarExecution
import Testing

private actor OnboardingRunner: CommandRunning {
    var specs: [CommandSpec] = []
    var bundle = "com.example.sample"
    func changeBundle() { bundle = "com.example.alternate" }
    let hasOrigin: Bool
    init(hasOrigin: Bool = true) { self.hasOrigin = hasOrigin }
    func run(_ spec: CommandSpec) async -> CommandResult {
        specs.append(spec)
        let output: String
        if spec.arguments.contains("--show-toplevel") { output = spec.workingDirectory }
        else if spec.arguments.contains("origin"), !hasOrigin {
            return .init(standardError: "error: No such remote 'origin'", exitCode: 2, durationMilliseconds: 0, terminationReason: .exited)
        }
        else if spec.arguments.contains("origin") { output = "git@github.com:example/sample.git" }
        else if spec.arguments.contains("HEAD") { output = String(repeating: "a", count: 40) }
        else if spec.arguments.contains("--porcelain") { output = " M pending.swift" }
        else if spec.arguments.contains("for-each-ref") && spec.arguments.last == "refs/tags" { output = "" }
        else if spec.arguments.contains("-showBuildSettings") {
            output = #"[{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_NAME":"Sample","DEVELOPMENT_TEAM":"ABCDE12345","MARKETING_VERSION":"1.0","PRODUCT_BUNDLE_IDENTIFIER":"\#(bundle)"}}]"#
        } else {
            Issue.record("Unexpected onboarding subprocess: \(spec.arguments)")
            return .init(exitCode: 1, durationMilliseconds: 0, terminationReason: .exited)
        }
        return .init(standardOutput: output, exitCode: 0, durationMilliseconds: 0, terminationReason: .exited)
    }
}

private actor OnboardingWire: ASCTransporting {
    var requests: [ASCRequest] = []
    var rejectLookup = false

    func rejectProjectLookup() { rejectLookup = true }

    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        guard request.method == "GET" else { Issue.record("Onboarding attempted a remote write"); throw URLError(.unsupportedURL) }
        let app = #"{"type":"apps","id":"6400000001","attributes":{"bundleId":"com.example.sample","name":"Sample"}}"#
        if request.path == "/v1/apps" {
            if rejectLookup, request.query["filter[bundleId]"] != nil {
                return .init(statusCode: 401, body: Data(#"{"errors":[{"status":"401","code":"AUTHENTICATION_ERROR"}]}"#.utf8))
            }
            return .init(statusCode: 200, body: Data("{\"data\":[\(app)]}".utf8))
        }
        if request.path == "/v1/apps/6400000001" { return .init(statusCode: 200, body: Data("{\"data\":\(app)}".utf8)) }
        if request.path == "/v1/apps/6400000001/analyticsReportRequests" { return .init(statusCode: 200, body: Data(#"{"data":[]}"#.utf8)) }
        Issue.record("Unexpected onboarding read: \(request.path)")
        throw URLError(.unsupportedURL)
    }
}

private struct OnboardingRejectedKey: ASCTransporting {
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        .init(statusCode: 401, body: Data(#"{"errors":[{"status":"401","code":"AUTHENTICATION_ERROR"}]}"#.utf8))
    }
}

private final class AskedQuestions: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ id: String) { lock.withLock { values.append(id) } }
    var ids: [String] { lock.withLock { values } }
}

private typealias OnboardingKeyTransport = @Sendable (APICredentialIdentity) -> any ASCTransporting

private struct OnboardingResult {
    let code: Int32
    let envelope: Envelope
    var data: [String: JSONValue] {
        guard case .object(let fields)? = envelope.data else { return [:] }
        return fields
    }
    var setup: [String: JSONValue] {
        if case .object(let setup)? = data["setup"] { return setup }
        if case .object(let details)? = envelope.error?.details,
           case .object(let setup)? = details["setup"] { return setup }
        return [:]
    }
    var action: [String: JSONValue] {
        guard case .object(let action)? = setup["nextAction"] else { return [:] }
        return action
    }
    func command() throws -> [String] {
        guard case .array(let items)? = action["command"] else { throw OpsError(code: .internalError, message: "No continuation argv.") }
        return try items.map { value in
            guard case .string(let argument) = value else { throw OpsError(code: .internalError, message: "Malformed continuation argv.") }
            return argument
        }
    }
    var questions: [[String: JSONValue]] {
        guard case .array(let items)? = action["questions"] else { return [] }
        return items.compactMap { guard case .object(let fields) = $0 else { return nil }; return fields }
    }
}

private struct OnboardingHome {
    let root: URL
    let wire = OnboardingWire()
    let runner: OnboardingRunner
    var config: String { root.appendingPathComponent(".config/pellar/config.json").path }
    var registry: String { root.appendingPathComponent(".config/pellar/projects").path }
    var projectFile: String { registry + "/sample.json" }

    init(schemes: [String] = ["Shipping"], hasOrigin: Bool = true) throws {
        runner = OnboardingRunner(hasOrigin: hasOrigin)
        let location = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-onboarding-flow-\(UUID())")
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        root = location.resolvingSymlinksInPath()
        for scheme in schemes {
            try write("\(scheme).xcodeproj/xcshareddata/xcschemes/\(scheme).xcscheme", text: """
                <Scheme><BuildAction><BuildActionEntries><BuildActionEntry buildForArchiving="YES"/>
                </BuildActionEntries></BuildAction><ArchiveAction buildConfiguration="Release"/></Scheme>
                """)
        }
        let key = root.appendingPathComponent(".appstoreconnect/AuthKey_ABCDEFGHIJ.p8")
        try write(".appstoreconnect/AuthKey_ABCDEFGHIJ.p8", text: P256.Signing.PrivateKey().pemRepresentation)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let credential: JSONValue = ["schemaVersion": "1.0.0","identity": ["kind": "team", "issuerID": "11111111-2222-4333-8444-555555555555", "keyID": "ABCDEFGHIJ"], "privateKeyPath": .string(key.path)]
        try write(".appstoreconnect/credential.json", text: String(decoding: CanonicalJSON.data(for: credential), as: UTF8.self))
    }

    func write(_ path: String, text: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func run(_ command: [String], answers: [String] = [], keyTransport: OnboardingKeyTransport? = nil) async throws -> OnboardingResult {
        let output = OutputLines()
        let wire = self.wire, runner = self.runner
        let argv = Array(command.first == "pellar" ? command.dropFirst() : command[...]) + answers.flatMap { ["--answer", $0] }
        let code = await ASCOverrides.$environment.withValue(["HOME": root.path]) {
            await ASCOverrides.$transport.withValue(wire) {
                await KeyProbe.$transport.withValue(keyTransport ?? { _ in wire }) {
                    await KeychainPresence.$override.withValue({ _, _ in false }) {
                        await InitCommand.$commandRunner.withValue(runner) {
                            await ProjectsConfigureCommand.$commandRunner.withValue(runner) {
                                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: argv,
                                    channels: .init(out: output.append, err: { _ in }))
                            }
                        }
                    }
                }
            }
        }
        return try .init(code: code, envelope: output.envelope())
    }

    func interactive(_ command: [String], reply: @escaping @Sendable (InitQuestion) -> String?) async throws -> OnboardingResult {
        try await InitCommand.$prompt.withValue(reply) { try await run(command) }
    }

    /// No configured or discoverable key, so `init` starts from `key_path`.
    func removeKeys() throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent(".appstoreconnect"))
    }

    func key(_ path: String, mode: Int = 0o600) throws -> String {
        try write(path, text: "synthetic unread key")
        let file = root.appendingPathComponent(path).path
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file)
        return file
    }

    func start(goal: String = "configure", noProbe: Bool = false, answers: [String] = []) async throws -> OnboardingResult {
        try await run(["init", "--goal", goal, "--project", "sample", "--checkout", root.path, "--json", "--non-interactive"]
            + (noProbe ? ["--no-probe"] : []), answers: answers)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Init goal onboarding through returned CLI continuations")
struct InitOnboardingTests {
    @Test("a moved explicit key remains in CLI continuation until its issuer and profile are saved")
    func movedKeyReentryKeepsIntent() async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        let issuer = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let keyPath = home.root.appendingPathComponent(".appstoreconnect/AuthKey_ABCDEFGHIJ.p8").path
        let baseline = LocalConfiguration(profiles: [
            "primary": .inline(identity: .team(issuerID: "11111111-2222-4333-8444-555555555555", keyID: "ABCDEFGHIJ"), privateKeyPath: keyPath),
            "secondary": .inline(identity: .team(issuerID: issuer, keyID: "OTHERKEY01"), privateKeyPath: home.root.appendingPathComponent("secondary.p8").path)
        ], defaultProfile: "primary", capabilityProfiles: [:], projects: [:], registryDirectories: [])
        try home.write(".config/pellar/config.json", text: String(decoding: CanonicalJSON.data(for: baseline.jsonValue), as: UTF8.self))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: home.config)
        let downloaded = home.root.appendingPathComponent("Downloads/AuthKey_NEWKEY0001.p8").path
        try home.write("Downloads/AuthKey_NEWKEY0001.p8", text: "synthetic unread key")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: downloaded)
        let wire = home.wire
        let transport: OnboardingKeyTransport = { identity in
            if identity.keyID == "NEWKEY0001", identity != .team(issuerID: issuer, keyID: "NEWKEY0001") { return OnboardingRejectedKey() }
            return wire
        }
        let found = try await home.run(["init", "--key", downloaded, "--json", "--non-interactive"], keyTransport: transport)
        #expect(found.code == 0 && found.questions.first?["id"] == "key_NEWKEY0001")
        let moved = try await home.run(found.command(), answers: ["key_NEWKEY0001=move"], keyTransport: transport)
        #expect(moved.code == 0 && moved.questions.first?["id"] == "issuer_NEWKEY0001")
        let destination = home.root.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_NEWKEY0001.p8").path
        #expect(moved.data["keyFilesMoved"] == [["keyID": "NEWKEY0001", "from": .string(downloaded), "to": .string(destination)]])
        #expect(moved.data["secretsWritten"] == false && found.data["keyFilesMoved"] == [])
        let continuation = try moved.command()
        #expect(continuation.contains(destination) && !continuation.contains(downloaded))
        #expect(!continuation.contains("key_NEWKEY0001=move"))
        #expect(FileManager.default.fileExists(atPath: destination) && !FileManager.default.fileExists(atPath: downloaded))
        #expect(try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config))) == baseline)
        let completed = try await home.run(continuation, answers: ["issuer_NEWKEY0001=" + issuer], keyTransport: transport)
        #expect(completed.code == 0 && completed.setup["status"] == "ready")
        let configuration = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config)))
        #expect(configuration.defaultProfile == baseline.defaultProfile && configuration.profiles.count == 3)
        var probed = baseline
        probed.recordIssuer(.verified, profile: "primary")
        for (name, profile) in probed.profiles { #expect(configuration.profiles[name] == profile) }
        let imported = configuration.profiles.values.compactMap { value -> String? in
            guard case .inline(let identity, let path, _) = value, identity == .team(issuerID: issuer, keyID: "NEWKEY0001") else { return nil }
            return path
        }
        #expect(imported == [destination])
    }

    @Test("a move that fails after another succeeded still reports the completed move, and a bad answer moves nothing")
    func partialMovesAreReported() async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        try home.removeKeys()
        let first = try home.key("Downloads/AuthKey_MOVEKEY001.p8")
        let second = try home.key("Downloads/AuthKey_MOVEKEY002.p8")
        _ = try home.key(".appstoreconnect/private_keys/AuthKey_MOVEKEY002.p8")
        let invalid = try await home.run(["init", "--key", first, "--key", second, "--json", "--non-interactive"],
            answers: ["key_MOVEKEY001=move", "key_MOVEKEY002=chmod"])
        #expect(invalid.code == OpsErrorCode.usageError.exitCode && FileManager.default.fileExists(atPath: first))
        let failed = try await home.run(["init", "--key", first, "--key", second, "--json", "--non-interactive"],
            answers: ["key_MOVEKEY001=move", "key_MOVEKEY002=move"])
        #expect(failed.code == OpsErrorCode.configurationError.exitCode && FileManager.default.fileExists(atPath: second))
        let destination = home.root.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_MOVEKEY001.p8").path
        guard case .object(let details)? = failed.envelope.error?.details else { Issue.record("No error details"); return }
        #expect(details["keyFilesMoved"] == [["keyID": "MOVEKEY001", "from": .string(first), "to": .string(destination)]])
    }

    @Test("a key_path answer for a moved key is replaced by the moved --key path")
    func movedKeyPathReentry() async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        try home.removeKeys()
        let issuer = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let first = try await home.run(["init", "--json", "--non-interactive"])
        #expect(first.code == 0 && first.questions.first?["id"] == "key_path")
        let downloaded = try home.key("Work/AuthKey_PATHKEY001.p8")
        let found = try await home.run(first.command(), answers: ["key_path=" + downloaded])
        #expect(found.code == 0 && found.questions.first?["id"] == "key_PATHKEY001")
        let moved = try await home.run(found.command(), answers: ["key_PATHKEY001=move"])
        #expect(moved.code == 0 && moved.questions.first?["id"] == "issuer_PATHKEY001")
        let destination = home.root.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_PATHKEY001.p8").path
        let continuation = try moved.command()
        #expect(continuation.contains(destination))
        #expect(!continuation.contains { $0.hasPrefix("key_path=") || $0.hasPrefix("key_PATHKEY001=") })
        let completed = try await home.run(continuation, answers: ["issuer_PATHKEY001=" + issuer])
        #expect(completed.code == 0 && completed.setup["status"] == "ready")
        let configuration = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config)))
        #expect(configuration.profiles.values.contains(.inline(identity: .team(issuerID: issuer, keyID: "PATHKEY001"), privateKeyPath: destination, issuerStatus: .verified)))
    }

    @Test("individual keys and a stray chmod choice survive the continuation")
    func individualAndChmodReentry() async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        try home.removeKeys()
        let issuer = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let personal = try home.key("Downloads/ApiKey_INDIV00001.p8", mode: 0o644)
        let team = try home.key("Downloads/AuthKey_TEAMKEY001.p8")
        let first = try await home.run(["init", "--key", personal, "--key", team, "--json", "--non-interactive"],
            answers: ["key_INDIV00001=chmod", "key_TEAMKEY001=keep"])
        #expect(first.code == 0 && first.questions.map { $0["id"] } == ["issuer_TEAMKEY001"])
        let continuation = try first.command()
        #expect(continuation.contains(personal) && continuation.contains(team))
        #expect(continuation.contains("key_INDIV00001=keep") && continuation.contains("key_TEAMKEY001=keep"))
        let second = try await home.run(continuation, answers: ["issuer_TEAMKEY001=" + issuer])
        #expect(second.code == 0 && second.questions.map { $0["id"] } == ["default_profile"])
        let done = try await home.run(second.command(), answers: ["default_profile=INDIV00001"])
        #expect(done.code == 0 && done.setup["status"] == "ready")
        let configuration = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config)))
        #expect(configuration.profiles.count == 2)
        #expect(configuration.profiles.values.contains(.inline(identity: .individual(keyID: "INDIV00001"), privateKeyPath: personal)))
        #expect(configuration.profiles.values.contains(.inline(identity: .team(issuerID: issuer, keyID: "TEAMKEY001"), privateKeyPath: team, issuerStatus: .verified)))
    }

    @Test("a standard key restricted by chmod drops its answer from the continuation")
    func standardChmodReentry() async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        try home.removeKeys()
        let path = try home.key(".appstoreconnect/private_keys/AuthKey_LOOSEKEY01.p8", mode: 0o644)
        let first = try await home.run(["init", "--key", path, "--json", "--non-interactive"], answers: ["key_LOOSEKEY01=chmod"])
        #expect(first.code == 0 && first.questions.map { $0["id"] } == ["issuer_LOOSEKEY01"])
        let continuation = try first.command()
        #expect(continuation.contains(path) && !continuation.contains { $0.hasPrefix("key_LOOSEKEY01=") })
    }

    @Test("an interactive move keeps asking about the moved file, not the old path")
    func interactiveMove() async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        try home.removeKeys()
        let downloaded = try home.key("Work/AuthKey_LOOPKEY001.p8")
        let replies: [String: String] = ["key_path": downloaded, "key_LOOPKEY001": "move",
                                         "issuer_LOOPKEY001": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"]
        let result = try await home.interactive(["init", "--json", "--non-interactive"]) { question in
            question.id.hasPrefix("name_") ? "" : replies[question.id]
        }
        #expect(result.code == 0 && result.setup["status"] == "ready")
        #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_LOOPKEY001.p8").path))
    }

    @Test("an interactive chmod of a discovered download is not asked again")
    func interactiveDiscoveredChmod() async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        try home.removeKeys()
        let downloaded = try home.key("Downloads/AuthKey_LOOSEKEY02.p8", mode: 0o644)
        let replies: [String: String] = ["key_LOOSEKEY02": "chmod", "issuer_LOOSEKEY02": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"]
        let asked = AskedQuestions()
        let result = try await home.interactive(["init", "--json", "--non-interactive"]) { question in
            asked.append(question.id)
            return question.id.hasPrefix("name_") ? "" : replies[question.id]
        }
        #expect(result.code == 0 && result.setup["status"] == "ready")
        #expect(asked.ids.filter { $0 == "key_LOOSEKEY02" }.count == 1)
        var metadata = stat()
        #expect(lstat(downloaded, &metadata) == 0 && metadata.st_mode & 0o077 == 0)
    }

    @Test("a checkout without origin blocks with the git command that adds it, in the error and the next action")
    func missingOriginNamesRecovery() async throws {
        let home = try OnboardingHome(hasOrigin: false); defer { home.cleanup() }
        let result = try await home.start(noProbe: true)
        #expect(result.code == OpsErrorCode.configurationError.exitCode && result.setup["status"] == "blocked")
        let message = try #require(result.envelope.error?.message)
        #expect(message.contains("git remote add origin <url>"))
        #expect(result.action["reason"] == .string(message))
    }

    @Test("an ambiguous project saves confirmed credentials and the returned answer command advances to doctor")
    func ambiguousProjectReentry() async throws {
        let home = try OnboardingHome(schemes: ["One", "Two"]); defer { home.cleanup() }
        let first = try await home.start()
        #expect(first.code == 0 && first.setup["stage"] == "project" && first.setup["status"] == "needs_answer")
        #expect(first.data["configurationWritten"] == true)
        #expect(FileManager.default.fileExists(atPath: home.config) && !FileManager.default.fileExists(atPath: home.projectFile))
        let saved = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config)))
        let question = try #require(first.questions.first)
        guard case .array(let options)? = question["options"], case .string(let choice)? = options.first else { Issue.record("Missing candidates"); return }
        let selected = try await home.run(first.command(), answers: ["xcode_candidate=" + choice])
        #expect(selected.code == 0 && selected.setup["stage"] == "verification" && selected.setup["status"] == "ready")
        let rebound = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config)))
        #expect(rebound.profiles == saved.profiles && rebound.defaultProfile == saved.defaultProfile)
        #expect(rebound.projects["sample"]?.checkout == home.root.path)
        let target = try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: Data(contentsOf: URL(fileURLWithPath: home.projectFile)))
        #expect(!target.releaseEnabled && !target.hasCrashSymbolsChoice && target.completion == nil)
        let checked = try await home.run(selected.command())
        #expect(checked.code == 0 && checked.setup["status"] == "complete" && checked.setup["nextAction"] == .null)
        #expect(await home.runner.specs.allSatisfy { !$0.arguments.contains("--porcelain") })
        for key in ["complete", "keySetupComplete", "projectSetup", "questions", "nextCommand"] { #expect(selected.data[key] == nil) }
        if case .object(let facts)? = selected.data["projectConfiguration"] { #expect(facts["setup"] == nil) }
    }

    @Test("release continuations retain an early nonsecret answer, save none and completion, then stop at the explicit hold")
    func releaseChoicesAndHold() async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        let first = try await home.start(goal: "testflight", answers: ["github_release=disabled"])
        #expect(first.code == 0 && first.setup["stage"] == "crash_symbols")
        #expect(first.questions.first?["id"] == "crash_symbols")
        #expect(try first.command().contains("github_release=disabled"))
        let provider = try await home.run(first.command(), answers: ["crash_symbols=none"])
        #expect(provider.code == 0 && provider.setup["stage"] == "completion")
        #expect(provider.questions.map { $0["id"] } == ["permission", "tag_scheme"])
        let completed = try await home.run(provider.command(), answers: ["permission=report_only", "tag_scheme=release_candidate"])
        #expect(completed.code == 0 && completed.setup["status"] == "blocked" && completed.action["kind"] == "blocked")
        let target = try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: Data(contentsOf: URL(fileURLWithPath: home.projectFile)))
        #expect(target.hasCrashSymbolsChoice && target.crashSymbols == nil && target.completion?.githubRelease == .disabled)
        #expect(!target.releaseEnabled && target.followUp?.released == .reportOnly)
        #expect(target.effectiveTagPolicy.scheme == .releaseCandidate && target.tags?.adoptedAt.isEmpty == true)
        let review = try await home.run(completed.command())
        #expect(review.code == 0 && review.setup["status"] == "needs_answer")
        #expect(review.questions.first?["id"] == "release_enabled")
        #expect(await home.wire.requests.allSatisfy { $0.method == "GET" && !$0.path.contains("analyticsReportRequests") })
    }

    @Test("new project waits offline and the supplied command registers and verifies it after consent")
    func offlineProjectReentry() async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        let first = try await home.start(noProbe: true)
        #expect(first.code == 0 && first.setup["status"] == "unknown" && first.action["kind"] == "blocked")
        guard case .string(let reason)? = first.action["reason"], case .array(let checks)? = first.setup["checks"] else {
            Issue.record("Missing identity verification evidence"); return
        }
        #expect(reason.contains("after the owner allows online reads"))
        #expect(checks.contains { value in
            guard case .object(let check) = value else { return false }
            return check["id"] == "project_configuration" && check["status"] == "unknown"
        })
        #expect(!FileManager.default.fileExists(atPath: home.projectFile))
        #expect(FileManager.default.fileExists(atPath: home.config))
        #expect(await home.wire.requests.isEmpty)

        let approved = try first.command()
        #expect(!approved.contains("--no-probe"))
        #expect(approved.contains("--profile"))
        #expect(approved.contains { $0.hasPrefix("app_lookup_credential=") })
        let registered = try await home.run(approved)
        #expect(registered.code == 0 && registered.setup["status"] == "ready")
        #expect(FileManager.default.fileExists(atPath: home.projectFile))
        let registrationReads = await home.wire.requests
        #expect(registrationReads.map(\.path) == ["/v1/apps"])
        #expect(registrationReads.first?.query == ["filter[bundleId]": "com.example.sample", "limit": "2"])
        let doctor = try await home.run(registered.command())
        #expect(doctor.setup["status"] == "complete")
        let requests = await home.wire.requests
        #expect(!requests.isEmpty && requests.allSatisfy { $0.method == "GET" })
    }

    @Test("a reviewed lookup cannot register a changed Xcode target")
    func changedTargetStopsBeforeReadingASC() async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        let preview = try await home.start(noProbe: true)
        await home.runner.changeBundle()
        let result = try await home.run(preview.command())
        #expect(result.envelope.error?.code == "configuration_error")
        #expect(try result.command().contains("--no-probe"))
        #expect(await home.wire.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.projectFile))
    }

    @Test("changing the credential behind a saved profile requires new approval before any ASC read")
    func lookupRejectsCredentialChange() async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        let first = try await home.start(noProbe: true)
        let approved = try first.command()
        let keyPath = home.root.appendingPathComponent(".appstoreconnect/AuthKey_ABCDEFGHIJ.p8").path
        let changed: JSONValue = ["schemaVersion": "1.0.0", "identity": ["kind": "team",
            "issuerID": "11111111-2222-4333-8444-555555555555", "keyID": "ALTERNATE1"], "privateKeyPath": .string(keyPath)]
        try home.write(".appstoreconnect/credential.json", text: String(decoding: CanonicalJSON.data(for: changed), as: UTF8.self))

        let refused = try await home.run(approved)
        #expect(refused.envelope.error?.code == "configuration_error")
        #expect(refused.envelope.error?.message.contains("credential changed") == true)
        let retry = try refused.command()
        #expect(retry.contains("--no-probe"))
        #expect(!retry.contains { $0.hasPrefix("app_lookup_credential=") })
        #expect(await home.wire.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.projectFile))
    }

    @Test("a 401 from the first scoped lookup keeps issuer correction and returns to offline review")
    func firstLookupIssuerCorrection() async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        let key = home.root.appendingPathComponent(".appstoreconnect/AuthKey_ABCDEFGHIJ.p8").path
        var config = LocalConfiguration.empty
        config.profiles["default"] = .inline(identity: .team(issuerID: "11111111-2222-4333-8444-555555555555", keyID: "ABCDEFGHIJ"),
                                            privateKeyPath: key)
        config.defaultProfile = "default"
        _ = try config.commit(replacing: nil, at: home.config)
        let offline = try await home.start(noProbe: true)
        await home.wire.rejectProjectLookup()
        let rejected = try await home.run(offline.command())
        #expect(rejected.setup["status"] == "needs_answer")
        #expect(rejected.questions.first?["id"] == "issuer_ABCDEFGHIJ")
        let retry = try rejected.command()
        #expect(retry.contains("--no-probe"))
        #expect(!retry.contains { $0.hasPrefix("app_lookup_credential=") })
        let reads = await home.wire.requests
        #expect(reads.count == 1 && reads.first?.query["filter[bundleId]"] == "com.example.sample")
        let persisted = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config)))
        #expect(persisted.profiles["default"]?.issuerStatus == .rejected)
        #expect(!FileManager.default.fileExists(atPath: home.projectFile))
    }

    @Test("either project setup entry can verify an exact App ID without fetching the app list",
          arguments: ["init", "projects configure"])
    func exactAppLookup(command: String) async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        _ = try await home.start(noProbe: true)
        let arguments = command.split(separator: " ").map(String.init) + ["--project", "sample", "--checkout", home.root.path,
            "--app", "6400000001", "--json", "--non-interactive"] + (command == "init" ? [] : ["--online", "--write"])
        let result = try await home.run(arguments)
        #expect(result.code == 0 && FileManager.default.fileExists(atPath: home.projectFile))
        #expect(await home.wire.requests.map(\.path) == ["/v1/apps/6400000001"])
        let target = try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: Data(contentsOf: URL(fileURLWithPath: home.projectFile)))
        #expect(target.ascAppID == "6400000001")
    }

    @Test("a registry-selected project stays selected in doctor and a shadowed binding is never written")
    func registrySelectionAcrossSetup() async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        let first = try await home.start()
        #expect(first.code == 0)
        let other = home.root.appendingPathComponent("other-registry").path
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: home.projectFile))) as? [String: Any])
        object["ascAppID"] = "6500000002"
        object["expectedBundleIdentifier"] = "com.example.other"
        let second = other + "/sample.json"
        try SecureLocalFile.writePrivate(JSONSerialization.data(withJSONObject: object), to: second)
        let saved = try Data(contentsOf: URL(fileURLWithPath: home.config))
        let args = ["init", "--goal", "reports", "--project", "sample", "--registry-directory", other,
                    "--no-probe", "--json", "--non-interactive"]
        let shadowed = try await home.run(args)
        #expect(shadowed.code != 0 && shadowed.envelope.error?.code == "configuration_error")
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.config)) == saved)

        var config = try LocalConfiguration.decode(saved)
        config.registryDirectories = [other, home.registry]
        try config.commit(replacing: LocalConfiguration.decode(saved), at: home.config)
        let selected = try await home.run(args)
        let doctor = try selected.command()
        #expect(doctor.contains("--registry-directory") && doctor.contains(other))
        let beforeReorder = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config)))
        config = beforeReorder
        config.registryDirectories = [home.registry, other]
        try config.commit(replacing: beforeReorder, at: home.config)
        let verified = try await home.run(doctor)
        #expect(verified.code == 0 && verified.setup["status"] == "unknown")
        let retry = try verified.command()
        #expect(retry.contains(other) && retry.contains("--json") && retry.contains("--non-interactive"))
        #expect(try await home.run(retry).code == 0)
    }

    @Test("project configuration replays explicit credential flags and machine mode through the write step")
    func configureCredentialContinuation() async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        let key = try home.key("other.p8")
        let credentials = ["--key-kind", "team", "--issuer-id", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                           "--key-id", "ALTKEY0001", "--private-key", key]
        let base = ["projects", "configure", "--project", "sample", "--checkout", home.root.path]
        var result = try await home.run(["--json", "--non-interactive"] + base + credentials)
        for flag in ["--online", "--write"] {
            let command = try result.command()
            #expect(command.contains(flag) && command.contains("--json") && command.contains("--non-interactive"))
            for index in stride(from: 0, to: credentials.count, by: 2) {
                let position = try #require(command.firstIndex(of: credentials[index]))
                #expect(command[position + 1] == credentials[index + 1])
            }
            result = try await home.run(command)
            #expect(result.code == 0)
        }
        #expect(FileManager.default.fileExists(atPath: home.projectFile))
        let policy = try await home.run(base + credentials + ["--section", "release", "--goal", "testflight",
                                                             "--release-enabled", "false", "--json", "--non-interactive"])
        let nextSection = try policy.command()
        #expect(nextSection.contains("crash-symbols") && nextSection.contains(key))
        #expect(nextSection.contains("--json") && nextSection.contains("--non-interactive"))
        let symbols = try await home.run(nextSection)
        #expect(symbols.code == 0 && symbols.questions.contains { $0["id"] == "crash_symbols" })

        let marker = "-----BEGIN PRIVATE KEY-----\nsynthetic-inline-material\n-----END PRIVATE KEY-----"
        for flags in [["--private-key", marker], ["--private-key=" + marker]] {
            let invalid = try await home.run(base + flags + ["--json"])
            #expect(invalid.code != 0 && invalid.envelope.error?.code == "usage_error")
            let output = String(decoding: try JSONEncoder().encode(invalid.envelope), as: UTF8.self)
            #expect(!output.contains("synthetic-inline-material"))
        }
    }

    @Test("reports app selection reenters offline doctor without creating or reading an Xcode registry")
    func reportsWithoutRegistry() async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        let first = try await home.run(["init", "--goal", "reports", "--no-probe", "--json", "--non-interactive"])
        #expect(first.code == 0 && first.questions.first?["id"] == "app")
        let selected = try await home.run(first.command(), answers: ["app=6400000001"])
        #expect(selected.code == 0 && selected.setup["status"] == "ready")
        #expect(Array(try selected.command().prefix(4)) == ["pellar", "doctor", "--goal", "reports"])
        #expect(try selected.command().contains("--no-probe"))
        let checked = try await home.run(selected.command())
        #expect(checked.code == 0 && checked.setup["status"] == "unknown")
        let commands = await home.runner.specs
        let reads = await home.wire.requests
        #expect(commands.isEmpty && reads.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.registry))
        let machine = try LocalConfiguration.decode(Data(contentsOf: URL(fileURLWithPath: home.config)))
        #expect(machine.projects.isEmpty && machine.registryDirectories.isEmpty)
    }

    @Test("an invalid existing entry is rejected without creating a shadow or rewriting its bytes")
    func invalidRegistryIsNotMissing() async throws {
        let home = try OnboardingHome(); defer { home.cleanup() }
        try home.write(".config/pellar/projects/sample.json", text: "invalid registry")
        let before = try Data(contentsOf: URL(fileURLWithPath: home.projectFile))
        let result = try await home.run(["init", "--project", "sample", "--registry-directory", home.registry,
                                      "--checkout", home.root.path, "--json", "--non-interactive"])
        #expect(result.code != 0 && result.setup["status"] == "blocked")
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.projectFile)) == before)
        let reads = await home.wire.requests
        let commands = await home.runner.specs
        #expect(reads.isEmpty && commands.isEmpty)
    }

    @Test("invalid app flags and answers fail before any credential probe", arguments: ["", "../apps", "１２３", "6400000001/analyticsReportRequests"])
    func invalidAppDoesNotProbe(app: String) async throws {
        let home = try OnboardingHome(schemes: []); defer { home.cleanup() }
        for selection in [["--app", app], ["--answer", "app=" + app]] {
            let result = try await home.run(["init", "--goal", "reports", "--json", "--non-interactive"] + selection)
            #expect(result.code == 64 && result.envelope.error?.code == "usage_error")
            #expect(!FileManager.default.fileExists(atPath: home.config))
        }
        let reads = await home.wire.requests
        let commands = await home.runner.specs
        #expect(reads.isEmpty && commands.isEmpty)
    }
}
