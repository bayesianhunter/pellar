import Foundation
import PellarCore
import PellarASC
@testable import PellarExecution
@testable import PellarCLI
import Testing

@Suite("Archive repository source binding")
struct RepositorySourceBindingTests {
    @Test("newcomer N1 keeps individual GitLab identity and the original local run before any archive authority")
    func newcomerN1() async throws {
        let home = try NewcomerCLIReplay(bundle: "com.example.SampleApp")
        defer { try? home.save("n1", facts: ["completed": false]); home.cleanup() }
        let original = try BuildPipelineTestSupport.plan(root: home.root)
        let plan = try ReleasePlanFactory.create(from: ReleasePlanDraft(createdAt: original.createdAt,
            app: original.app, release: original.release, build: original.build, archive: original.archive, export: original.export,
            source: .init(repository: RepositoryIdentity(host: "gitlab.example.com", path: "division/mobile/app"),
                          commit: original.source.commit, dirty: false),
            artifact: original.artifact, testFlight: original.testFlight, appStore: original.appStore))
        let runner = ScriptedCommandRunner([], origin: "git@gitlab.example.com:division/mobile/app.git")
        let observed = try await RepositoryObservation.read(runner: runner, directory: home.root.path)
        #expect(observed == plan.source.repository && observed.githubRepository == nil)
        let selected = try ASCOverrides.$environment.withValue(home.environment) {
            try ASCCredentialsResolver.identity(flags: ASCCredentialOptions.parse(["--profile", "chosen"]).flags(project: "scenario"))
        }
        #expect(selected == home.identity)
        let report = await ASCOverrides.$environment.withValue(home.environment) {
            await ReleasePreflight(runner: runner, buildProcesses: { .init(processes: []) })
                .inspect(project: "scenario", channel: .testflight, checkout: home.root.path,
                         registryDirectory: home.registry.path, outputDirectory: nil, appID: nil, probeXcode: false)
        }
        #expect(report.status != .pass)
        let wire = NewcomerNoNetwork()
        try await ReleaseRecordArchive.$root.withValue(home.records.path) {
            let planPath = home.root.appendingPathComponent("release.release-plan.json").path
            let journalPath = home.root.appendingPathComponent("release.release-journal.jsonl").path
            _ = try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: plan), at: planPath, replacingExisting: false)
            _ = try await home.invoke(["run", "start", "--plan", planPath, "--journal", journalPath], wire: wire)
            let store = ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
            let before = try store.load(boundTo: plan)
            let status = try await home.invoke(["run", "status", "--plan", planPath, "--journal", journalPath], wire: wire)
            guard case .object(let state)? = NewcomerCLIReplay.data(status)["state"] else { Issue.record("Missing release state"); return }
            #expect(state["runID"] == .string(before.runID))
            let template = try await home.invoke(["run", "authorization-template", "--plan", planPath, "--journal", journalPath], wire: wire)
            #expect(NewcomerCLIReplay.data(template)["authorizationTemplate"] != nil)
            #expect(try store.load(boundTo: plan).runID == before.runID)
        }
        let wrongRunner = ScriptedCommandRunner([], origin: "https://github.com/owner/app.git")
        let configuration = try XcodeBuildAdapterConfiguration(projectDirectory: home.root.path,
            projectPath: home.root.appendingPathComponent("App.xcodeproj").path, executionPath: .cleanBuild, environment: [:])
        let adapter = XcodeBuildExecutionAdapter(runner: wrongRunner, configuration: configuration, buildProcesses: { .init(processes: []) })
        let step = try #require(plan.steps.first { $0.kind == .archive })
        let refused = try await adapter.apply(plan: plan, step: step, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil)
        #expect(refused.state == .abortedBeforeWrite)
        let commands = await wrongRunner.commands()
        #expect(commands.count == 1 && commands.allSatisfy { $0.executable.value == "/usr/bin/git" })
        #expect(await wire.count == 0)
        try home.save("n1", facts: ["completed": true, "identity": selected.json, "repository": observed.json,
            "preflight": .object(report.json), "archiveMismatchBlockedBeforeXcode": true,
            "boundary": "Preflight/source/local-run continuation only; no successful archive, upload or TestFlight delivery was combined into this scenario."])
    }
    @Test("an origin mismatch or ambiguity cannot start archive", arguments: [
        ("https://gitlab.com/owner/app.git", "Current Git origin does not match the sealed repository identity."),
        ("ssh://git@github.com:2222/owner/app.git", "Current Git origin does not match the sealed repository identity."),
        ("https://github.com/owner/app.git\nhttps://gitlab.com/owner/app.git", "multiple different repository identities"),
        ("https://user:PRIVATE_PASSWORD@github.com/owner/app.git", "Current Git origin cannot identify the sealed repository"),
        ("git@github.com-work:owner/app.git", "SSH host github.com-work looks like an SSH config alias"),
    ])
    func mismatchBlocksArchive(origin: String, reason: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-repository-source-\(UUID())").standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let runner = ScriptedCommandRunner([], origin: origin)
        let configuration = try XcodeBuildAdapterConfiguration(projectDirectory: root.path,
            projectPath: root.appendingPathComponent("App.xcodeproj").path, executionPath: .cleanBuild, environment: [:])
        let adapter = XcodeBuildExecutionAdapter(runner: runner, configuration: configuration,
            buildProcesses: { .init(processes: []) })
        let step = try #require(plan.steps.first { $0.kind == .archive })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil)
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.message?.contains(reason) == true)
        #expect(result.message?.contains("PRIVATE_PASSWORD") == false)
        #expect(result.evidence == ["command_dispatched": .bool(false)])
        let commands = await runner.commands()
        #expect(commands.count == 1 && commands.first?.executable.value == "/usr/bin/git")
    }

    @Test("a plan sealed to an SSH alias host names the alias and the rebinding")
    func aliasBoundPlanNamesRebinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-repository-source-\(UUID())").standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try BuildPipelineTestSupport.plan(root: root)
        let plan = try ReleasePlanFactory.create(from: ReleasePlanDraft(createdAt: original.createdAt,
            app: original.app, release: original.release, build: original.build, archive: original.archive, export: original.export,
            source: .init(repository: RepositoryIdentity(host: "github.com-work", path: "owner/app"),
                          commit: original.source.commit, dirty: false),
            artifact: original.artifact, testFlight: original.testFlight, appStore: original.appStore))
        let runner = ScriptedCommandRunner([], origin: "git@github.com:owner/app.git")
        let configuration = try XcodeBuildAdapterConfiguration(projectDirectory: root.path,
            projectPath: root.appendingPathComponent("App.xcodeproj").path, executionPath: .cleanBuild, environment: [:])
        let adapter = XcodeBuildExecutionAdapter(runner: runner, configuration: configuration,
            buildProcesses: { .init(processes: []) })
        let step = try #require(plan.steps.first { $0.kind == .archive })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil)
        #expect(result.state == .failed)
        #expect(result.message?.contains("alias host github.com-work") == true && result.message?.contains("probably github.com") == true
            && result.message?.contains("seal a new plan") == true)
        #expect(await runner.commands().count == 1)
    }

    @Test("an HTTPS host with a hyphenated final label is not treated as an alias")
    func hyphenatedHTTPSHostPassesSourceCheck() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-repository-source-\(UUID())").standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try BuildPipelineTestSupport.plan(root: root)
        let plan = try ReleasePlanFactory.create(from: ReleasePlanDraft(createdAt: original.createdAt,
            app: original.app, release: original.release, build: original.build, archive: original.archive, export: original.export,
            source: .init(repository: RepositoryIdentity(host: "git.example.corp-internal", path: "owner/app"),
                          commit: original.source.commit, dirty: false),
            artifact: original.artifact, testFlight: original.testFlight, appStore: original.appStore))
        let runner = ScriptedCommandRunner([], origin: "https://git.example.corp-internal/owner/app.git")
        let configuration = try XcodeBuildAdapterConfiguration(projectDirectory: root.path,
            projectPath: root.appendingPathComponent("App.xcodeproj").path, executionPath: .cleanBuild, environment: [:])
        let adapter = XcodeBuildExecutionAdapter(runner: runner, configuration: configuration,
            buildProcesses: { .init(processes: []) })
        let step = try #require(plan.steps.first { $0.kind == .archive })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil)
        #expect(result.message?.contains("alias") != true && result.message?.contains("does not match the sealed repository") != true)
        #expect(await runner.commands().count > 1)
    }
}

private actor NewcomerNoNetwork: ASCTransporting {
    var count = 0
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        count += 1
        throw OpsError(code: .internalError, message: "The local source scenario must not make any ASC request.")
    }
}
