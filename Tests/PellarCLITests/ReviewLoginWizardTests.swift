import Foundation
import PellarCore
import PellarExecution
@testable import PellarCLI
import Testing

@Suite("Plan-bound review login wizard")
struct ReviewLoginWizardTests {
    private final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var lines: [String] = []
        var writes: [(ReviewLoginRequirement, Data, Bool)] = []
        var hidden: [Bool] = []
        func line(_ text: String) { lock.withLock { lines.append(text) } }
        func write(_ need: ReviewLoginRequirement, _ data: Data, _ replace: Bool) {
            lock.withLock { writes.append((need, data, replace)) }
        }
        func asked(_ secret: Bool) { lock.withLock { hidden.append(secret) } }
        var text: String { lock.withLock { lines.joined(separator: "\n") } }
    }

    private func run(present: Bool = false, arguments: [String] = [],
                     input: @escaping ReviewLoginWizard.Prompt,
                     writer: ReviewLoginWizard.Writer? = nil) async throws -> (Int32, Recorder) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("plan with spaces.json")
        try ReleasePlanFile.write(ReviewLoginSetupTests.plan(demoAccount: true), to: path)
        let before = try Data(contentsOf: path)
        let output = Recorder()
        let code = await KeychainPresence.$override.withValue({ _, _ in present }) {
            await ReviewLoginWizard.$prompt.withValue({ question, hidden in
                output.asked(hidden)
                return try input(question, hidden)
            }) {
                await ReviewLoginWizard.$write.withValue(writer ?? output.write) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                        arguments: ["plan", "setup-review-logins", "--plan", path.path] + arguments,
                        channels: .init(out: output.line, err: output.line))
                }
            }
        }
        #expect(try Data(contentsOf: path) == before)
        return (code, output)
    }

    @Test("a plan with no review login completes without input even in non-interactive mode")
    func noDemoNeedsNoInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("plan.json")
        try ReleasePlanFile.write(ReviewLoginSetupTests.plan(demoAccount: false), to: path)
        let code = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
            arguments: ["plan", "setup-review-logins", "--plan", path.path, "--json", "--non-interactive"],
            channels: .init(out: { _ in }, err: { _ in }))
        #expect(code == 0)
    }

    @Test("hidden password entry creates strict runtime-compatible JSON without echoing either secret representation")
    func hiddenEntryStoresJSON() async throws {
        let password = " 密码\\\"with\nnewlines "
        let (code, output) = try await run { _, hidden in hidden ? password : "save" }
        #expect(code == 0 && output.writes.count == 1)
        #expect(output.hidden == [false, true])
        let (need, data, replacing) = try #require(output.writes.first)
        #expect(need.service == "com.pellar.review.com.example.PellarSample" && need.account == "pellar")
        #expect(!replacing)
        let value = try JSONDecoder().decode([String: String].self, from: data)
        #expect(value == ["name": "demo\"reviewer/qa", "password": password])
        let provider = RuntimeReviewSecretProvider(keychainLoader: { _ in data })
        let locator = try #require(ReviewLoginSetupTests.plan(demoAccount: true).testFlight.reviewAccess?.runtimeLogin)
        let account = try await provider.reviewAccount(for: locator)
        #expect(account.name == value["name"] && account.password == password)
        #expect(!output.text.contains(password))
        #expect(!output.text.contains(String(decoding: data, as: UTF8.self)))
        #expect(output.text.contains("/usr/bin/security") && output.text.contains("Any process running as your user"))
    }

    @Test("existing items skip all input and writes, including in machine mode")
    func existingIsSkipped() async throws {
        let (code, output) = try await run(present: true, arguments: ["--json", "--non-interactive"]) { _, _ in
            Issue.record("must not prompt for an existing item"); return nil
        }
        #expect(code == 0 && output.writes.isEmpty && output.hidden.isEmpty)
        #expect(output.text.contains("skipped"))
    }

    @Test("replacement requires an explicit flag and confirmation and preserves the target identity")
    func explicitReplacement() async throws {
        let (code, output) = try await run(present: true, arguments: ["--replace"]) { _, hidden in
            hidden ? "synthetic-password" : "save"
        }
        #expect(code == 0 && output.writes.count == 1 && output.writes.first?.2 == true)
        #expect(output.text.contains("existing access permissions stay unchanged"))
    }

    @Test("decline, interrupted input and an empty password never write", arguments: ["decline", "cancel", "empty"])
    func stoppingWritesNothing(_ stop: String) async throws {
        let (code, output) = try await run { _, hidden in
            if !hidden { return stop == "decline" ? "no" : "save" }
            return stop == "empty" ? "" : nil
        }
        #expect(code == 66 && output.writes.isEmpty)
    }

    @Test("non-interactive and JSON invocations never ask for or write a missing password", arguments: [["--non-interactive"], ["--json"]])
    func automationDoesNotPrompt(_ arguments: [String]) async throws {
        let (code, output) = try await run(arguments: arguments) { _, _ in
            Issue.record("automation must not prompt"); return nil
        }
        #expect(code == 66 && output.hidden.isEmpty && output.writes.isEmpty)
    }

    @Test("storage errors never publish the password")
    func failedWriteIsPrivate() async throws {
        let password = "synthetic-private-password"
        let (code, output) = try await run(input: { _, hidden in hidden ? password : "save" }, writer: { _, _, _ in
            throw OpsError(code: .configurationError, message: password)
        })
        #expect(code == 78 && !output.text.contains(password))
    }

    @Test("runtime size and one-account-per-item constraints are checked before saving")
    func payloadAndIdentityLimits() throws {
        #expect(throws: OpsError.self) {
            try ReviewLoginWizard.payload(name: "demo", password: String(repeating: "密", count: 6000))
        }
        #expect(throws: OpsError.self) {
            try ReviewLoginWizard.validate([
                .init(service: "com.example.review", account: "pellar", demoAccountName: "first"),
                .init(service: "com.example.review", account: "pellar", demoAccountName: "second"),
            ])
        }
    }
}
