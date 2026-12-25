import ArgumentParser
import PellarASC
import PellarCLI
import PellarCore
import Foundation
import Testing

private struct CLIResult {
    var exitCode: Int32
    var stdout: [String]
    var stderr: [String]

    var stdoutText: String { stdout.joined(separator: "\n") }
    var stderrText: String { stderr.joined(separator: "\n") }

    func decodedEnvelope() throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(stdoutText.utf8))
    }
}

private func runCLI(
    _ root: ParsableCommand.Type,
    toolName: String,
    _ arguments: [String]
) async -> CLIResult {
    let out = OutputLines()
    let err = OutputLines()
    let exitCode = await CLIRunner.run(
        root: root,
        toolName: toolName,
        arguments: arguments,
        channels: OutputChannels(out: { out.append($0) }, err: { err.append($0) })
    )
    return CLIResult(exitCode: exitCode, stdout: out.lines, stderr: err.lines)
}

private func runRelease(_ arguments: [String]) async -> CLIResult {
    await runCLI(PellarCommand.self, toolName: "pellar", arguments)
}

private func runReports(_ arguments: [String]) async -> CLIResult {
    await runCLI(PellarCommand.self, toolName: "pellar", ["reports"] + arguments)
}

@Suite("version command")
struct VersionTests {
    @Test("human mode writes one stdout line, nothing on stderr")
    func humanMode() async {
        let result = await runRelease(["version"])
        #expect(result.exitCode == 0)
        #expect(result.stdout == ["pellar \(ContractInfo.version)"])
        #expect(result.stderr.isEmpty)
    }

    @Test("--json emits the frozen golden envelope")
    func jsonGolden() async {
        let result = await runRelease(["version", "--json"])
        #expect(result.exitCode == 0)
        #expect(
            result.stdout == [
                #"{"command":"pellar version","contractVersion":"\#(ContractInfo.version)","data":{"capabilities":{"acquisitionReports":"implemented","apiCatalog":"implemented","apiMutations":"implemented","apiProtectedPreparation":"implemented","apiRead":"implemented","apiValidation":"implemented","appStore":"implemented","appleAds":"implemented","assetLibrary":"implemented","availability":"implemented","betaDescriptions":"implemented","betaGroupManagement":"implemented","customProductPages":"implemented","marketDiscovery":"implemented","performance":"implemented","phasedReleases":"implemented","productPageExperiments":"implemented","productReview":"implemented","reports":"implemented","retentionMessaging":"implemented","storeResearch":"implemented","subscriptionMarkets":"implemented","subscriptionReportDiscovery":"implemented","testflight":"implemented"},"tool":"pellar","version":"\#(ContractInfo.version)"},"error":null,"ok":true}"#
            ]
        )
        #expect(result.stderr.isEmpty)
    }

    @Test("--json is accepted before the subcommand too")
    func jsonBeforeSubcommand() async throws {
        let result = await runRelease(["--json", "version"])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "pellar version")
    }

    @Test("--version flag on the root behaves like the subcommand")
    func versionFlag() async throws {
        let result = await runReports(["--version", "--json"])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "pellar version")
        #expect(
            envelope.data == .object([
                "tool": "pellar",
                "version": .string(ContractInfo.version),
                "capabilities": .object(PellarCommand.capabilities.mapValues { .string($0.rawValue) }),
            ])
        )
    }

    @Test("--version is position-independent: works after a subcommand")
    func versionAfterSubcommand() async throws {
        let result = await runRelease(["doctor", "--version", "--json"])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "pellar version")
    }

    @Test("--version before a subcommand short-circuits it")
    func versionBeforeSubcommand() async {
        let result = await runRelease(["--version", "doctor"])
        #expect(result.exitCode == 0)
        #expect(result.stdout == ["pellar \(ContractInfo.version)"])
    }

    @Test("--help wins over --version")
    func helpBeatsVersion() async {
        let result = await runRelease(["--version", "--help"])
        #expect(result.exitCode == 0)
        #expect(result.stdoutText.contains("USAGE"))
    }

    @Test("--non-interactive is accepted and harmless for version")
    func nonInteractiveAccepted() async {
        let result = await runRelease(["version", "--non-interactive"])
        #expect(result.exitCode == 0)
        #expect(result.stdout.count == 1)
    }

    @Test("--version short-circuit skips validation of other arguments (explicit promise)")
    func versionSkipsValidation() async {
        let result = await runRelease(["frobnicate", "--version"])
        #expect(result.exitCode == 0)
        #expect(result.stdout == ["pellar \(ContractInfo.version)"])
    }
}

@Suite("usage errors")
struct UsageErrorTests {
    @Test("unknown option in human mode: exit 64, stdout empty, stderr has usage")
    func unknownOptionHuman() async {
        let result = await runRelease(["version", "--wat"])
        #expect(result.exitCode == 64)
        #expect(result.stdout.isEmpty)
        #expect(result.stderrText.contains("--wat"))
        #expect(result.stderrText.contains("Usage"))
    }

    @Test("unknown option in --json mode keeps the resolved subcommand path")
    func unknownOptionJSON() async throws {
        let result = await runRelease(["version", "--wat", "--json"])
        #expect(result.exitCode == 64)
        let envelope = try result.decodedEnvelope()
        #expect(!envelope.ok)
        #expect(envelope.command == "pellar version")
        #expect(envelope.data == nil)
        #expect(envelope.error?.code == "usage_error")
        #expect(!result.stderr.isEmpty)
    }

    @Test("bare invocation is a usage error attributed to the executable")
    func bareInvocation() async {
        let result = await runRelease([])
        #expect(result.exitCode == 64)
        #expect(result.stdout.isEmpty)
        #expect(result.stderrText.contains("Missing subcommand"))
    }

    @Test("bare invocation with --json yields a usage_error envelope")
    func bareInvocationJSON() async throws {
        let result = await runRelease(["--json"])
        #expect(result.exitCode == 64)
        let envelope = try result.decodedEnvelope()
        #expect(!envelope.ok)
        #expect(envelope.command == "pellar")
        #expect(envelope.error?.code == "usage_error")
    }

    @Test("unknown subcommand is a usage error attributed to the executable")
    func unknownSubcommand() async throws {
        let result = await runReports(["frobnicate", "--json"])
        #expect(result.exitCode == 64)
        let envelope = try result.decodedEnvelope()
        #expect(!envelope.ok)
        #expect(envelope.command == "pellar reports")
    }

    @Test("tokens after -- never toggle modes: human usage error, empty stdout")
    func terminatorHuman() async {
        let result = await runRelease(["version", "--", "--json"])
        #expect(result.exitCode == 64)
        #expect(result.stdout.isEmpty)
        #expect(!result.stderr.isEmpty)
    }

    @Test("tokens after -- become positionals: usage_error envelope in --json mode")
    func terminatorJSON() async throws {
        let result = await runRelease(["version", "--json", "--", "--non-interactive"])
        #expect(result.exitCode == 64)
        let envelope = try result.decodedEnvelope()
        #expect(!envelope.ok)
        #expect(envelope.command == "pellar version")
        #expect(envelope.error?.code == "usage_error")
    }
}

@Suite("doctor through the CLI")
struct DoctorCLITests {
    @Test("missing credentials: blocked setup checks in configuration_error, exit 78")
    func doctorMissingCredentialsJSON() async throws {
        let result = await ASCOverrides.$environment.withValue([:]) {
            await runRelease(["doctor", "--json"])
        }
        #expect(result.exitCode == 78)
        let envelope = try result.decodedEnvelope()
        #expect(!envelope.ok)
        #expect(envelope.command == "pellar doctor")
        #expect(envelope.data == nil)
        #expect(envelope.error?.code == "configuration_error")
        guard case .object(let details)? = envelope.error?.details,
            case .object(let setup)? = details["setup"],
            case .array(let checks)? = setup["checks"]
        else {
            Issue.record("expected error.details.setup.checks, got \(String(describing: envelope.error?.details))")
            return
        }
        #expect(details["checks"] == nil)
        #expect(setup["goal"] == .string("configure"))
        #expect(setup["status"] == .string("blocked"))
        let states = Dictionary(uniqueKeysWithValues: checks.compactMap { value -> (String, String)? in
            guard case .object(let fields) = value,
                  case .string(let id)? = fields["id"],
                  case .string(let status)? = fields["status"] else { return nil }
            return (id, status)
        })
        #expect(states == ["credential_identity": "blocked", "connectivity": "unknown"])
        #expect(!result.stderr.isEmpty)
    }

    @Test("missing credentials, human mode: exit 78, stdout empty, stderr explains")
    func doctorMissingCredentialsHuman() async {
        let result = await ASCOverrides.$environment.withValue([:]) {
            await runReports(["doctor"])
        }
        #expect(result.exitCode == 78)
        #expect(result.stdout.isEmpty)
        #expect(result.stderrText.contains("configuration_error"))
    }

    @Test("release and reports doctors retain distinct command attribution")
    func doctorOnBothExecutables() async throws {
        for (run, tool) in [(runRelease, "pellar"), (runReports, "pellar reports")] {
            let result = await ASCOverrides.$environment.withValue([:]) {
                await run(["doctor", "--json"])
            }
            let envelope = try result.decodedEnvelope()
            #expect(envelope.command == "\(tool) doctor")
            #expect(envelope.error?.code == "configuration_error")
        }
    }
}

@Suite("help output")
struct HelpTests {
    @Test("--help prints usage on stdout and exits 0")
    func helpHuman() async {
        let result = await runRelease(["--help"])
        #expect(result.exitCode == 0)
        #expect(result.stdoutText.contains("USAGE"))
        #expect(result.stdoutText.contains("version"))
        #expect(result.stdoutText.contains("doctor"))
        #expect(result.stderr.isEmpty)
    }

    @Test("--json --help delivers the help text inside an envelope")
    func helpJSON() async throws {
        let result = await runReports(["--json", "--help"])
        #expect(result.exitCode == 0)
        #expect(result.stdout.count == 1)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "pellar reports")
        guard case .object(let data)? = envelope.data, case .string(let help)? = data["help"] else {
            Issue.record("expected data.help string, got \(String(describing: envelope.data))")
            return
        }
        #expect(help.contains("USAGE"))
    }

    @Test("subcommand help in --json mode reports the subcommand path")
    func subcommandHelpJSON() async throws {
        let result = await runRelease(["version", "--help", "--json"])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "pellar version")
    }

    @Test("help <subcommand> is attributed to the target command")
    func helpSubcommandAttribution() async throws {
        let result = await runRelease(["help", "version", "--json"])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "pellar version")
    }

    @Test("--help position never changes the rendered help or attribution (--json)")
    func helpPositionConsistencyJSON() async throws {
        let flagBefore = await runRelease(["--help", "version", "--json"])
        let flagAfter = await runRelease(["version", "--help", "--json"])
        #expect(flagBefore.exitCode == 0)
        #expect(flagAfter.exitCode == 0)
        #expect(flagBefore.stdout == flagAfter.stdout)
        let envelope = try flagBefore.decodedEnvelope()
        #expect(envelope.command == "pellar version")
        guard case .object(let data)? = envelope.data, case .string(let help)? = data["help"] else {
            Issue.record("expected data.help string, got \(String(describing: envelope.data))")
            return
        }
        #expect(help.contains("USAGE: pellar version"))
    }

    @Test("--help position never changes the rendered help (human)")
    func helpPositionConsistencyHuman() async {
        let flagBefore = await runRelease(["--help", "version"])
        let flagAfter = await runRelease(["version", "--help"])
        #expect(flagBefore.exitCode == 0)
        #expect(flagAfter.exitCode == 0)
        #expect(flagBefore.stdout == flagAfter.stdout)
        #expect(flagBefore.stdoutText.contains("USAGE: pellar version"))
    }

    @Test("help <unknown> returns root help, exit 0 (documented ArgumentParser behavior)")
    func helpUnknownTarget() async throws {
        let result = await runRelease(["help", "frobnicate", "--json"])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "pellar")
        guard case .object(let data)? = envelope.data, case .string(let help)? = data["help"] else {
            Issue.record("expected data.help string, got \(String(describing: envelope.data))")
            return
        }
        #expect(help.contains("SUBCOMMANDS"))
    }
}

// MARK: - Async dispatch

/// Test-only async subcommand proving the runner dispatches
/// `AsyncParsableCommand.run()` (every network command relies on this).
private struct AsyncPingCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "async-ping")

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        await Task.yield()
        let context = OpsContext.current
        if context.mode.json {
            let envelope = Envelope.success(
                command: "\(context.toolName) async-ping",
                data: ["pong": .bool(true)]
            )
            context.channels.out(EnvelopeEncoding.encode(envelope))
        } else {
            context.channels.out("pong")
        }
    }
}

private struct TestBoom: Error {}

/// Test-only command throwing a non-OpsError, locking the internal_error
/// (exit 70) mapping end to end.
private struct BoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "boom")

    @OptionGroup var global: GlobalOptions

    func run() throws {
        throw TestBoom()
    }
}

/// Test-only nested tree locking the "deepest resolved subcommand"
/// attribution promise ahead of S2's real nested commands.
private struct LeafCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "leaf")

    @OptionGroup var global: GlobalOptions

    func run() throws {
        OpsContext.current.channels.out("leaf-ok")
    }
}

private struct GroupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "group",
        subcommands: [LeafCommand.self]
    )

    @OptionGroup var global: GlobalOptions
}

private struct AsyncTestRoot: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "test-tool",
        subcommands: [AsyncPingCommand.self, BoomCommand.self, GroupCommand.self]
    )

    @OptionGroup var global: GlobalOptions
}

@Suite("async command dispatch")
struct AsyncDispatchTests {
    @Test("async subcommand run() is awaited, human mode")
    func asyncHuman() async {
        let result = await runCLI(AsyncTestRoot.self, toolName: "test-tool", ["async-ping"])
        #expect(result.exitCode == 0)
        #expect(result.stdout == ["pong"])
        #expect(result.stderr.isEmpty)
    }

    @Test("async subcommand run() is awaited, --json mode")
    func asyncJSON() async throws {
        let result = await runCLI(AsyncTestRoot.self, toolName: "test-tool", ["async-ping", "--json"])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "test-tool async-ping")
        #expect(envelope.data == .object(["pong": true]))
    }
}

@Suite("nested subcommand attribution")
struct NestedAttributionTests {
    @Test("parse error deep in a nested tree is attributed to the deepest resolved subcommand")
    func nestedUsageError() async throws {
        let result = await runCLI(AsyncTestRoot.self, toolName: "test-tool", ["group", "leaf", "--wat", "--json"])
        #expect(result.exitCode == 64)
        let envelope = try result.decodedEnvelope()
        #expect(!envelope.ok)
        #expect(envelope.command == "test-tool group leaf")
        #expect(envelope.error?.code == "usage_error")
    }

    @Test("--help on a nested command is attributed to the full path")
    func nestedHelp() async throws {
        let result = await runCLI(AsyncTestRoot.self, toolName: "test-tool", ["group", "leaf", "--help", "--json"])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        #expect(envelope.command == "test-tool group leaf")
    }
}

@Suite("internal errors")
struct InternalErrorTests {
    @Test("non-OpsError from run(): exit 70, stdout empty, stderr explains (human)")
    func internalErrorHuman() async {
        let result = await runCLI(AsyncTestRoot.self, toolName: "test-tool", ["boom"])
        #expect(result.exitCode == 70)
        #expect(result.stdout.isEmpty)
        #expect(!result.stderr.isEmpty)
    }

    @Test("non-OpsError from run(): internal_error envelope, exit 70 (--json)")
    func internalErrorJSON() async throws {
        let result = await runCLI(AsyncTestRoot.self, toolName: "test-tool", ["boom", "--json"])
        #expect(result.exitCode == 70)
        let envelope = try result.decodedEnvelope()
        #expect(!envelope.ok)
        #expect(envelope.command == "test-tool boom")
        #expect(envelope.data == nil)
        #expect(envelope.error?.code == "internal_error")
    }
}

@Suite("Pellar offline release inspection")
struct AppReleaseLocalInspectionTests {
    @Test("sealed run status needs no checkout, clean HEAD, Xcode or Apple credentials")
    func statusWithMissingWorktree() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-offline-run-\(UUID().uuidString)", isDirectory: true)
        let registry = root.appendingPathComponent("registry", isDirectory: true)
        let run = root.appendingPathComponent("run", isDirectory: true)
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("PellarCoreTests/Fixtures/pellar-release-plan-draft.json")
        let draft = try ReleasePlanFile.readDraft(at: fixture)
        let appJSON = """
        {"schemaVersion":"pellar/1.0.0","id":"sample",
         "repository":\(try CanonicalJSON.string(for: draft.source.repository)),
         "xcode":{"kind":"workspace","path":"Sample.xcworkspace",
                  "scheme":"PellarSample","configuration":"Release"},
         "expectedBundleIdentifier":"\(draft.app.bundleIdentifier)",
         "expectedTeamID":"EXAMPLE123",
         "sourcePolicy":"AGENTS.md","releaseEnabled":false}
        """
        try appJSON.write(
            to: registry.appendingPathComponent("sample.json"),
            atomically: true, encoding: .utf8
        )
        let plan = try ReleasePlanFactory.create(from: draft)
        try ReleasePlanFile.write(plan, to: run.appendingPathComponent("release.release-plan.json"))
        _ = try ReleaseJournalStore(url: run.appendingPathComponent("release.release-journal.jsonl"))
            .start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())

        let result = await runRelease([
            "release", "--project", "sample", "--channel", "testflight",
            "--stage", "status", "--registry-directory", registry.path,
            "--output-directory", run.path, "--json", "--non-interactive"
        ])
        #expect(result.exitCode == 0)
        let envelope = try result.decodedEnvelope()
        #expect(envelope.ok)
        guard case .object(let data)? = envelope.data else {
            Issue.record("missing offline status"); return
        }
        #expect(data["stage"] == .string("status"))
        #expect(data["projectID"] == .string("sample"))
    }

    @Test("low-level run writes honor the registry release hold before touching the checkout or credentials",
          arguments: ["resume", "recover-beta-copy"], ["sample.json", "README.json"])
    func runResumeHonorsReleaseHold(_ subcommand: String, _ filename: String) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-held-run-\(UUID().uuidString)", isDirectory: true)
        let registry = root.appendingPathComponent("registry", isDirectory: true)
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = try ReleasePlanFile.readDraft(at: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("PellarCoreTests/Fixtures/pellar-release-plan-draft.json"))
        let held = """
        {"schemaVersion":"pellar/1.0.0","id":"sample","repository":{"host":"github.com","path":"example-owner/sample-app"},
         "xcode":{"kind":"workspace","path":"Sample.xcworkspace","scheme":"PellarSample","configuration":"Release"},
         "expectedBundleIdentifier":"\(draft.app.bundleIdentifier)","expectedTeamID":"EXAMPLE123",
         "sourcePolicy":"AGENTS.md","releaseEnabled":false}
        """
        try held.write(to: registry.appendingPathComponent(filename), atomically: true, encoding: .utf8)
        let plan = try ReleasePlanFactory.create(from: draft)
        let planURL = root.appendingPathComponent("plan.json"), journalURL = root.appendingPathComponent("journal.jsonl")
        try ReleasePlanFile.write(plan, to: planURL)
        _ = try ReleaseJournalStore(url: journalURL).start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())

        let result = await ASCOverrides.$environment.withValue(["HOME": root.path, "PELLAR_REGISTRY_DIR": registry.path]) {
            await runRelease(["run", subcommand, "--plan", planURL.path, "--journal", journalURL.path]
                + (subcommand == "resume"
                    ? ["--project-directory", root.appendingPathComponent("missing-checkout").path]
                    : ["--authorization", root.appendingPathComponent("missing-grant.json").path,
                       "--attempt-id", UUID().uuidString.lowercased()])
                + ["--json", "--non-interactive"])
        }
        let envelope = try result.decodedEnvelope()
        #expect(result.exitCode == 78 && envelope.error?.code == "configuration_error")
        if filename == "README.json" {
            guard case .object(let details) = envelope.error?.details else {
                Issue.record("missing invalid registry entry")
                return
            }
            #expect(details["filename"] == .string(filename))
        } else {
            #expect(envelope.error?.message.contains("releaseEnabled=false") == true)
        }
    }
}
