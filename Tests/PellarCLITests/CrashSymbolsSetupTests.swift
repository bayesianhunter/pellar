import Foundation
import PellarASC
import PellarCore
@testable import PellarCLI
import Testing

private struct SetupHome {
    let root: URL
    var registry: String { root.path + "/registry" }
    var file: String { registry + "/app.json" }
    var environment: [String: String] {
        ["HOME": root.path, "PELLAR_CONFIG": root.path + "/config.json", "PELLAR_REGISTRY_DIR": registry]
    }
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-onboarding-\(UUID().uuidString)").standardizedFileURL
        try FileManager.default.createDirectory(atPath: registry, withIntermediateDirectories: true)
        try write(Self.base)
    }
    static var base: [String: JSONValue] {
        ["schemaVersion": .string("pellar/1.0.0"), "id": .string("app"), "repository": .object(["host": .string("github.com"), "path": .string("example/app")]),
         "xcode": .object(["kind": .string("project"), "path": .string("App.xcodeproj"), "scheme": .string("App"), "configuration": .string("Release")]),
         "expectedBundleIdentifier": .string("com.example.app"), "expectedTeamID": .string("ABCDEFGHIJ"),
         "sourcePolicy": .string("AGENTS.md"), "releaseEnabled": .bool(false), "note": .string("keep policy")]
    }
    func write(_ object: [String: JSONValue]) throws {
        try CanonicalJSON.data(for: JSONValue.object(object)).write(to: URL(fileURLWithPath: file))
    }
    func read() throws -> [String: JSONValue] {
        guard case .object(let object) = try CanonicalJSON.value(from: Data(contentsOf: URL(fileURLWithPath: file))) else { throw CocoaError(.fileReadCorruptFile) }
        return object
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
    func run(_ answers: [String] = [], noProbe: Bool = false, present: Bool = false, json: Bool = true, errorOutput: OutputLines? = nil,
             probe: @escaping @Sendable (ReleasePlan.CrashSymbolsRequirement) async throws -> Void = { _ in Issue.record("unexpected provider call") }) async -> (Int32, [String: JSONValue], String) {
        let out = OutputLines()
        let code = await ASCOverrides.$environment.withValue(environment) {
            await KeychainPresence.$override.withValue({ _, _ in present }) {
                await CrashSymbolsSetup.$probe.withValue(probe) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                        arguments: ["projects", "configure", "--section", "crash-symbols", "--goal", "testflight", "--project", "app", "--write", "--non-interactive"] + (json ? ["--json"] : [])
                            + (noProbe ? [] : ["--online"]) + answers.flatMap { ["--answer", $0] },
                        channels: .init(out: out.append, err: { errorOutput?.append($0) }))
                }
            }
        }
        let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(out.text.utf8))
        let fields: [String: JSONValue]
        if case .object(let value)? = envelope?.data { fields = value } else { fields = [:] }
        return (code, fields, out.text)
    }
    static let allAnswers = ["crash_symbols=sentry", "sentry_organization=example-org", "sentry_project=sample-ios", "sentry_region=https://us.sentry.io", "sentry_sdk=done", "sentry_symbol_upload=done"]
}

@Suite("First-time optional crash-symbol onboarding")
struct CrashSymbolsSetupTests {
    func setupStage(_ data: [String: JSONValue]) -> String? {
        guard case .object(let setup)? = data["setup"], case .string(let stage)? = setup["stage"] else { return nil }
        return stage
    }

    func questions(_ data: [String: JSONValue]) -> [String] {
        guard case .object(let setup)? = data["setup"], case .object(let action)? = setup["nextAction"],
              case .array(let list)? = action["questions"] else { return [] }
        return list.compactMap { if case .object(let object) = $0, case .string(let id)? = object["id"] { id } else { nil } }
    }

    @Test("an unanswered choice changes no registry bytes")
    func firstQuestionIsReadOnly() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let before = try Data(contentsOf: URL(fileURLWithPath: home.file))
        let (code, data, _) = await home.run()
        #expect(code == 0)
        #expect(questions(data) == ["crash_symbols"])
        #expect(setupStage(data) == "crash_symbols")
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.file)) == before)
    }

    @Test("Sentry answers before the first choice are refused, not silently dropped")
    func answersBeforeChoiceAreRefused() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let before = try Data(contentsOf: URL(fileURLWithPath: home.file))
        let (code, _, _) = await home.run(["sentry_organization=example-org"])
        #expect(code == 64)
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.file)) == before)
    }

    @Test("pending Sentry setup can still be stopped with none alone")
    func pendingSetupCanChooseNone() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        #expect(await home.run(["crash_symbols=sentry"]).0 == 0)
        #expect(await home.run(["crash_symbols=none", "sentry_project=sample-ios"]).0 == 64)
        let (code, data, _) = await home.run(["crash_symbols=none"])
        #expect(code == 0 && setupStage(data) == "completion")
        let saved = try home.read()
        #expect(saved["crashSymbols"] == .null && saved["crashSymbolsSetup"] == nil)
        #expect(saved["releaseEnabled"] == .bool(false) && saved["note"] == .string("keep policy"))
    }

    @Test("none is durable, skips Sentry, and preserves the release hold and all policy")
    func declineIsDurable() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, data, _) = await home.run(["crash_symbols=none"])
        #expect(code == 0 && setupStage(data) == "completion")
        var expected = SetupHome.base; expected["crashSymbols"] = .null
        #expect(try home.read() == expected)
        let (_, again, _) = await home.run()
        #expect(questions(again).isEmpty && setupStage(again) == "completion")
        let descriptor = try ReleaseProjectRegistry.load(id: "app", from: home.registry)
        try descriptor.requireCrashSymbolsReady(goal: .testflight)
        #expect(descriptor.crashSymbols == nil && !descriptor.releaseEnabled)
    }

    @Test("selected Sentry persists and asks only missing fields on rerun")
    func partialProgress() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, first, _) = await home.run(["crash_symbols=sentry", "sentry_organization=example-org"])
        #expect(code == 0 && setupStage(first) == "crash_symbols")
        #expect(!questions(first).contains("crash_symbols"))
        let (_, again, _) = await home.run()
        #expect(!questions(again).contains("crash_symbols"))
        #expect(!questions(again).contains("sentry_organization"))
        #expect(questions(again).contains("sentry_project"))
        #expect(throws: OpsError.self) {
            try ReleaseProjectRegistry.load(id: "app", from: home.registry).requireCrashSymbolsReady(goal: .testflight)
        }
        #expect(try home.read()["releaseEnabled"] == .bool(false))
    }

    @Test("missing token guides Keychain creation without a token answer or probe")
    func missingCredential() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, data, text) = await home.run(SetupHome.allAnswers)
        #expect(code == 0 && setupStage(data) == "crash_symbols")
        #expect(text.contains("create_keychain_item"))
        #expect(text.contains("com.pellar.sentry.example-org"))
        #expect(try home.read()["crashSymbols"] == nil)
    }

    @Test("human output includes the actual Keychain setup instructions")
    func humanCredentialInstructions() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, _, text) = await home.run(SetupHome.allAnswers, json: false)
        #expect(code == 0)
        #expect(text.contains("com.pellar.sentry.example-org"))
        #expect(text.contains("org:ci") && text.contains("Keychain Access"))
        #expect(text.contains("action account: pellar"))
    }

    @Test("interactive integration questions carry concrete integration instructions")
    func instructionsPrecedeQuestions() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let errors = OutputLines()
        _ = await InitCommand.$prompt.withValue({ question in
            if question.id == "sentry_sdk" { #expect(question.prompt.contains("SDK initialization")) }
            if question.id == "sentry_symbol_upload" { #expect(question.prompt.contains("archive-only dSYM upload")) }
            return "pending"
        }) {
            await home.run(SetupHome.allAnswers.filter { !$0.hasPrefix("sentry_sdk=") && !$0.hasPrefix("sentry_symbol_upload=") }, json: false, errorOutput: errors)
        }
    }

    @Test("no-probe keeps setup pending even when the token exists")
    func noProbeNeverMarksReady() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, data, text) = await home.run(SetupHome.allAnswers, noProbe: true, present: true)
        #expect(code == 0 && setupStage(data) == "crash_symbols")
        #expect(text.contains("unknown"))
        #expect(try home.read()["crashSymbols"] == nil)
    }

    @Test("pending app integration is not marked complete or probed")
    func appIntegrationRemainsPending() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let answers = SetupHome.allAnswers.filter { !$0.hasPrefix("sentry_sdk=") } + ["sentry_sdk=pending"]
        let (code, data, text) = await home.run(answers, present: true)
        #expect(code == 0 && setupStage(data) == "crash_symbols")
        #expect(questions(data).isEmpty)
        #expect(text.contains("integrate_sdk"))
        #expect(try home.read()["crashSymbols"] == nil)
    }

    @Test("unknown and pending setup block prepare before any Xcode or ASC work", arguments: [false, true])
    func setupBlocksPrepare(pending: Bool) async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        if pending { _ = await home.run(["crash_symbols=sentry"]) }
        let out = OutputLines()
        let code = await ASCOverrides.$environment.withValue(home.environment) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                arguments: ["release", "--project", "app", "--channel", "testflight", "--stage", "prepare", "--checkout", "/nonexistent", "--json", "--non-interactive"],
                channels: .init(out: out.append, err: { _ in }))
        }
        #expect(code != 0 && out.text.contains("Crash-symbol setup is incomplete"))
    }

    @Test("successful setup activates the exact provider only after integrations and read verification")
    func completesWithoutReasking() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, data, text) = await home.run(SetupHome.allAnswers, present: true) { requirement in
            #expect(requirement.organization == "example-org")
            #expect(requirement.project == "sample-ios")
            #expect(requirement.regionURL == "https://us.sentry.io")
        }
        #expect(code == 0 && setupStage(data) == "completion")
        #expect(text.contains("declared_complete") && text.contains("signing_permission"))
        let object = try home.read()
        #expect(object["crashSymbolsSetup"] == nil && object["crashSymbols"] != nil)
        #expect(object["releaseEnabled"] == .bool(false) && object["note"] == .string("keep policy"))
        let (_, again, _) = await home.run(present: true)
        #expect(setupStage(again) == "completion" && questions(again).isEmpty)
        let (replayed, _, _) = await home.run(SetupHome.allAnswers, present: true)
        #expect(replayed == 0)
        let before = try home.read()
        let (rejected, _, _) = await home.run(["crash_symbols=none"])
        #expect(rejected != 0)
        #expect(try home.read() == before)
    }

    @Test("existing provider with a missing machine credential does not ask the provider choice again")
    func existingProviderMissingCredential() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        _ = await home.run(SetupHome.allAnswers, present: true) { _ in }
        let before = try home.read()
        let (code, data, text) = await home.run()
        #expect(code == 0 && setupStage(data) == "crash_symbols")
        #expect(questions(data).isEmpty && text.contains("create_keychain_item"))
        #expect(try home.read() == before)
    }

    @Test("provider failures retain the selected provider and do not fall back to none", arguments: [401, 403, 404])
    func failedProbeIsResumable(status: Int) async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, data, text) = await home.run(SetupHome.allAnswers, present: true) { _ in
            throw OpsError(code: .authorizationError, message: "private provider body must not appear", details: ["httpStatus": .int(status)])
        }
        #expect(code == 0 && setupStage(data) == "crash_symbols")
        #expect(!text.contains("private provider body"))
        #expect(try home.read()["crashSymbolsSetup"] != nil)
        let (_, retry, _) = await home.run(present: true) { _ in }
        #expect(setupStage(retry) == "completion")
    }

    @Test("invalid or secret-shaped answers write nothing", arguments: ["sentry_token=secret", "crash_symbols=maybe", "sentry_region=http://example.invalid", "sentry_sdk=yes"])
    func rejectsInvalidAnswers(answer: String) async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let before = try Data(contentsOf: URL(fileURLWithPath: home.file))
        let args = answer.hasPrefix("crash_symbols=") ? [answer] : ["crash_symbols=sentry", answer]
        let (code, _, _) = await home.run(args)
        #expect(code != 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.file)) == before)
    }

    @Test("a concurrently changed registry is not overwritten")
    func concurrentPolicyChange() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, _, _) = await ProjectSetupStore.$beforeCommit.withValue({
            var object = SetupHome.base; object["note"] = .string("new owner policy")
            try home.write(object)
        }) { await home.run(["crash_symbols=none"]) }
        #expect(code != 0)
        #expect(try home.read()["note"] == .string("new owner policy"))
        #expect(try home.read()["crashSymbols"] == nil)
    }

    @Test("terminal pending answers return actions without repeatedly asking the same question")
    func terminalPendingStops() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let asked = OutputLines()
        let (code, data, _) = await InitCommand.$prompt.withValue({ question in
            asked.append(question.id)
            switch question.id {
            case "crash_symbols": return "sentry"
            case "sentry_organization": return "example-org"
            case "sentry_project": return "sample-ios"
            case "sentry_region": return "https://us.sentry.io"
            default: return "pending"
            }
        }) { await home.run() }
        #expect(code == 0 && setupStage(data) == "crash_symbols")
        #expect(asked.text.split(separator: "\n").filter { $0 == "sentry_sdk" }.count == 1)
        #expect(asked.text.split(separator: "\n").filter { $0 == "crash_symbols" }.count == 1)
    }

    @Test("terminal interruption retains the non-secret answers already given")
    func terminalPartialProgress() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let (code, _, _) = await InitCommand.$prompt.withValue({ question in
            if question.id == "crash_symbols" { return "sentry" }
            if question.id == "sentry_organization" { return "example-org" }
            return nil
        }) { await home.run() }
        #expect(code == 0)
        let pending = try #require(home.read()["crashSymbolsSetup"])
        if case .object(let fields) = pending { #expect(fields["organization"] == .string("example-org")) }
        else { Issue.record("missing pending setup") }
    }

    @Test("a registry update cannot exceed the bounded reader's size")
    func refusesOversizedResult() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        var object = SetupHome.base
        object["note"] = .string("")
        let emptySize = try CanonicalJSON.data(for: JSONValue.object(object)).count
        object["note"] = .string(String(repeating: "x", count: 65_530 - emptySize))
        try home.write(object)
        let before = try Data(contentsOf: URL(fileURLWithPath: home.file))
        let (code, _, _) = await home.run(["crash_symbols=none"])
        #expect(code != 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: home.file)) == before)
    }

    @Test("a symlinked registry is refused")
    func refusesSymlink() async throws {
        let home = try SetupHome(); defer { home.cleanup() }
        let real = home.root.appendingPathComponent("real.json")
        try FileManager.default.moveItem(atPath: home.file, toPath: real.path)
        try FileManager.default.createSymbolicLink(atPath: home.file, withDestinationPath: real.path)
        let before = try Data(contentsOf: real)
        let (code, _, _) = await home.run(["crash_symbols=none"])
        #expect(code != 0)
        #expect(try Data(contentsOf: real) == before)
    }
}
