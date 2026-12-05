import PellarCLI
import PellarCore
import PellarASC
import Foundation
import Testing

// These rules live on the command surface, so they run the real CLI in-process.
// An agent must tell "I passed the wrong path" (exit 78, fixable) from
// "the ledger was tampered with" (exit 81, stop).

private struct ErrorClassResult {
    let exitCode: Int32
    let stdout: [String]

    func envelope() throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(stdout.joined().utf8))
    }
}

private func runReleaseCLI(_ arguments: [String]) async -> ErrorClassResult {
    let stdout = OutputLines()
    let stderr = OutputLines()
    var environment = ASCOverrides.environment ?? ProcessInfo.processInfo.environment
    let slot = arguments.firstIndex(of: "--journal") ?? arguments.firstIndex(of: "--predecessor-journal")
    if let slot, arguments.indices.contains(slot + 1) {
        environment["PELLAR_RECORDS_DIRECTORY"] = URL(fileURLWithPath: arguments[slot + 1])
            .deletingLastPathComponent().path + "/records"
    }
    let code = await ASCOverrides.$environment.withValue(environment) {
        await CLIRunner.run(
        root: PellarCommand.self,
        toolName: "pellar",
        arguments: arguments,
        channels: OutputChannels(out: stdout.append, err: stderr.append)
    )
    }
    return ErrorClassResult(exitCode: code, stdout: stdout.lines)
}

private struct ErrorClassFixture {
    let directory: URL
    let planURL: URL
    let journalURL: URL

    init() throws {
        directory = URL(fileURLWithPath: "/private/tmp/engine-contract-errors-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let plan = try ReleasePlanFactory.create(
            from: ReleasePlanDraft(
                createdAt: "2026-08-09T00:00:00Z",
                app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
                release: .init(marketingVersion: "1.8.0", build: "12"),
                build: .init(scheme: "PellarSample", configuration: "Release"),
                archive: .init(path: directory.appendingPathComponent("PellarSample.xcarchive").path),
                export: .init(
                    optionsPath: directory.appendingPathComponent("release-export-options.plist").path
                ),
                source: .init(
                    repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"),
                    commit: "0123456789abcdef0123456789abcdef01234567",
                    dirty: false
                ),
                artifact: .init(
                    path: directory.appendingPathComponent("PellarSample.ipa").path,
                    sourceCommit: "0123456789abcdef0123456789abcdef01234567",
                    bundleIdentifier: "com.example.SampleApp",
                    marketingVersion: "1.8.0",
                    build: "12"
                ),
                testFlight: .init(
                    groups: [
                        .init(
                            id: "49d4fd37-ce7e-48b3-9b03-6d01674ce6cf",
                            audience: .internal,
                            distribution: .automatic
                        )
                    ],
                    betaReviewIntent: .none
                )
            )
        )
        planURL = directory.appendingPathComponent("plan.json")
        try ReleasePlanFile.write(plan, to: planURL)
        journalURL = directory.appendingPathComponent("journal.jsonl")
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

@Suite("docs/engine.md E — error classification across command surfaces", .serialized)
struct EngineContractErrorClassTests {
    @Test("E-2: content-level integrity failure is integrity_error / 81")
    func corruptJournalIsIntegrityError() async throws {
        let fixture = try ErrorClassFixture()
        defer { fixture.cleanUp() }

        #expect(
            await runReleaseCLI([
                "run", "start", "--plan", fixture.planURL.path,
                "--journal", fixture.journalURL.path,
                "--run-id", "11111111-2222-3333-4444-555555555555", "--json",
            ]).exitCode == 0
        )
        var bytes = try Data(contentsOf: fixture.journalURL)
        bytes.removeLast()
        try bytes.write(to: fixture.journalURL)

        let truncated = await runReleaseCLI([
            "run", "status", "--plan", fixture.planURL.path,
            "--journal", fixture.journalURL.path, "--json",
        ])
        #expect(truncated.exitCode == 81)
        #expect(try truncated.envelope().error?.code == "integrity_error")
    }

    @Test("E-1: a missing input file is configuration_error / 78")
    func missingInputFileIsConfigurationError() async throws {
        let fixture = try ErrorClassFixture()
        defer { fixture.cleanUp() }

        // A journal path that was never created — a local input mistake the
        // caller can fix, not evidence of tampering.
        let missingJournal = await runReleaseCLI([
            "run", "status", "--plan", fixture.planURL.path,
            "--journal", fixture.journalURL.path, "--json",
        ])
        #expect(missingJournal.exitCode == 78)
        #expect(try missingJournal.envelope().error?.code == "configuration_error")

        // Same rule on the plan surface.
        let missingPlan = await runReleaseCLI([
            "plan", "show", fixture.directory.appendingPathComponent("absent.json").path,
            "--json",
        ])
        #expect(missingPlan.exitCode == 78)
        #expect(try missingPlan.envelope().error?.code == "configuration_error")
    }
}
