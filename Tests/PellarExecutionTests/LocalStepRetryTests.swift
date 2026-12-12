import PellarCore
@testable import PellarExecution
import Foundation
import Testing

/// Reports the archive only after Xcode "succeeded"; export never exists, so a
/// run stops at the export grant once the archive is sealed.
private final class ArchiveOnSuccessInspector: ReleaseBuildArtifactInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var archived = false

    func inspect(plan: ReleasePlan, executionPath: ReleaseArtifactExecutionPath,
                 requiresIPA: Bool) async throws -> ReleaseBuildArtifactEvidence {
        guard lock.withLock({ archived }), !requiresIPA else {
            throw ReleasePlanValidationError(issues: ["no planned artifact on disk"])
        }
        return BuildPipelineTestSupport.buildEvidence(plan: plan, includesIPA: false,
            exportOptionsSHA256: try ArtifactHashing.sha256(of: URL(fileURLWithPath: plan.export.optionsPath)))
    }

    func sealCleanBuildProvenance(plan: ReleasePlan, attemptID: String) async throws {
        lock.withLock { archived = true }
    }
}

private struct ArchiveOutputRunner: CommandRunning {
    let scripted: ScriptedCommandRunner
    let writeOutput: @Sendable () throws -> Void

    func run(_ spec: CommandSpec) async -> CommandResult {
        if spec.arguments.last == "archive" {
            do { try writeOutput() }
            catch { Issue.record("Could not create archive fixture: \(error)") }
        }
        return await scripted.run(spec)
    }
}

private struct PinnedArchiveLogProbe: CommandRunning {
    let scripted: ScriptedCommandRunner
    let subprocess: SwiftSubprocessCommandRunner

    func run(_ spec: CommandSpec) async -> CommandResult {
        guard spec.arguments.last == "archive" else { return await scripted.run(spec) }
        do {
            let probe = try CommandSpec(executable: .absolutePath("/usr/bin/perl"),
                arguments: ["-e", #"""
                    print "Build settings from configuration file:\n    CUSTOM_API_KEY = expanded-private-fixture\n";
                    print "Diagnostic repeats fixture-api-value\n";
                    print STDERR "Access key {x7Q} and https://private.example.test/path\n";
                    print STDERR "{\"value\":-0.53}\n";
                    print STDERR "error: Plugin 'FixturePlugin' must be enabled before it can be used.\n";
                    exit 65;
                    """#, "--"] + spec.arguments,
                workingDirectory: spec.workingDirectory, logDirectory: spec.logDirectory, logStem: spec.logStem)
            return await subprocess.run(probe)
        } catch {
            Issue.record("Could not prepare the archive log probe: \(error)")
            return .init(durationMilliseconds: 0, terminationReason: .notStarted)
        }
    }
}

private struct LoggedXcodeProbe: CommandRunning {
    let scripted: ScriptedCommandRunner
    let output: URL
    let exportLogs: URL?

    func run(_ spec: CommandSpec) async -> CommandResult {
        let matches = exportLogs == nil ? spec.arguments.last == "archive" : spec.arguments.contains("-exportArchive")
        guard matches else { return await scripted.run(spec) }
        do {
            let probe = try CommandSpec(executable: .absolutePath("/usr/bin/touch"), arguments: [output.path],
                workingDirectory: spec.workingDirectory, logDirectory: spec.logDirectory, logStem: spec.logStem)
            let result = await SwiftSubprocessCommandRunner().run(probe)
            guard result.succeeded, let exportLogs else { return result }
            return .init(standardError: "Created bundle at path \"\(exportLogs.path)\".",
                exitCode: 0, durationMilliseconds: result.durationMilliseconds, terminationReason: .exited)
        } catch {
            Issue.record("Could not create command probe: \(error)")
            return .init(durationMilliseconds: 0, terminationReason: .spawnFailed)
        }
    }
}

/// Drives the real engine, journal, Xcode adapter and run-bound authorization bundle.
private struct LocalRetryFixture {
    static let runID = "11111111-2222-4333-8444-555555555555"
    static let authorizedAt = "2026-08-08T00:00:00Z"
    static let expiresAt = "2026-08-15T00:00:00Z"

    let root: URL
    let plan: ReleasePlan
    let store: ReleaseJournalStore
    let clock = AppStoreFlowClock(ISO8601DateFormatter().date(from: "2026-08-08T00:30:00Z")!)
    let archive: ReleasePlan.ReleaseStep
    var provenanceURL: URL { URL(fileURLWithPath: plan.archive.path + ".pellar-provenance.json") }

    init(separateArtifacts: Bool = false) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-retry-\(UUID().uuidString)", isDirectory: true)
        let artifacts = separateArtifacts ? root.appendingPathComponent("artifacts", isDirectory: true) : root
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)
        plan = try BuildPipelineTestSupport.plan(root: artifacts)
        let options = try PropertyListSerialization.data(fromPropertyList: ["destination": "export"], format: .xml, options: 0)
        try options.write(to: URL(fileURLWithPath: plan.export.optionsPath))
        store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        _ = try store.start(plan: plan, runID: Self.runID, at: clock.now())
        archive = try #require(plan.steps.first { $0.kind == .archive })
    }

    func grant(runID: String = LocalRetryFixture.runID, includeExport: Bool = false) throws -> ReleaseAuthorizationBundle {
        var authorizations: [ReleaseAuthorizationArtifact.Entry] = [.init(
            authorizationID: "archive-grant", action: .archive, stepIDs: [archive.id],
            confirmationText: "Archive 1.8.0 (12) from the planned commit for this run?",
            authorizedAt: Self.authorizedAt, expiresAt: Self.expiresAt, binding: .init()
        )]
        if includeExport {
            let export = try #require(plan.steps.first { $0.kind == .export })
            authorizations.append(.init(authorizationID: "export-grant", action: .export, stepIDs: [export.id],
                confirmationText: "Export the sealed archive for this run?", authorizedAt: Self.authorizedAt,
                expiresAt: Self.expiresAt, binding: .init()))
        }
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: runID, authorizations: authorizations
        )
        let events = runID == Self.runID ? try store.load(boundTo: plan).events : []
        if runID == Self.runID {
            return try ReleaseAuthorizationBundle.validated(
                artifact: artifact, plan: plan, journalEvents: events, now: { clock.now() })
        }
        // Another run's grant, as resume would hold it after validating it
        // against that run's own journal.
        let other = ReleaseJournalStore(url: root.appendingPathComponent("other.jsonl"))
        let otherEvents = try other.start(plan: plan, runID: runID, at: clock.now()).events
        return try ReleaseAuthorizationBundle.validated(
            artifact: artifact, plan: plan, journalEvents: otherEvents, now: { clock.now() })
    }

    func engine(runner: any CommandRunning, inspector: (any ReleaseBuildArtifactInspecting)? = nil,
                executionPath: ReleaseArtifactExecutionPath = .cleanBuild,
                buildOverrides: XcodeBuildOverrides? = nil,
                grant: ReleaseAuthorizationBundle) throws -> ReleaseExecutionEngine {
        let adapter = XcodeBuildExecutionAdapter(
            runner: runner, inspector: inspector,
            configuration: try XcodeBuildAdapterConfiguration(
                projectDirectory: root.standardized.path,
                workspacePath: root.appendingPathComponent("App.xcworkspace").standardized.path,
                executionPath: executionPath, environment: [:], buildOverrides: buildOverrides),
            buildProcesses: { .init(processes: []) })
        return ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([adapter]),
                                      clock: clock, applyAuthorizer: grant)
    }

    func events() throws -> [ReleaseJournalEvent] { try store.load(boundTo: plan).events }
    func archiveStarts() throws -> [ReleaseJournalEvent] {
        try events().filter { $0.kind == .applyStarted && $0.stepID == archive.id }
    }
    func lastArchiveAttempt() throws -> String { try #require(try archiveStarts().last?.attemptID) }
    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func engineWithFailedArchiveSeal() async throws -> ReleaseExecutionEngine {
        try FileManager.default.createDirectory(at: provenanceURL, withIntermediateDirectories: false)
        let runner = ScriptedCommandRunner(Self.cleanSource() + [Self.archiveSucceeded])
        let writingRunner = ArchiveOutputRunner(scripted: runner) {
            let archive = URL(fileURLWithPath: plan.archive.path)
            let dSYMs = archive.appendingPathComponent("dSYMs", isDirectory: true)
            try FileManager.default.createDirectory(at: dSYMs, withIntermediateDirectories: true)
            let app = ["CFBundleIdentifier": plan.app.bundleIdentifier,
                       "CFBundleShortVersionString": plan.release.marketingVersion, "CFBundleVersion": plan.release.build]
            var properties = app
            properties["ApplicationPath"] = "Applications/PellarSample.app"
            let info = try PropertyListSerialization.data(fromPropertyList: ["ApplicationProperties": properties], format: .xml, options: 0)
            try info.write(to: archive.appendingPathComponent("Info.plist"))
            let appDir = archive.appendingPathComponent("Products/Applications/PellarSample.app", isDirectory: true)
            try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: app, format: .xml, options: 0)
                .write(to: appDir.appendingPathComponent("Info.plist"))
            let options = try PropertyListSerialization.data(fromPropertyList: ["method": "app-store-connect"], format: .xml, options: 0)
            try options.write(to: URL(fileURLWithPath: plan.export.optionsPath))
        }
        let engine = try engine(runner: writingRunner, grant: grant())
        let failed = try await engine.resume()
        try #require(failed.status == .unknown)
        try #require(failed.latestEvidence[archive.id]?["xcode_archive_output_sha256"] != nil)
        try FileManager.default.removeItem(at: provenanceURL)
        return engine
    }

    static func cleanSource(_ commit: String = BuildPipelineTestSupport.commit) -> [CommandResult] {
        [.init(standardOutput: commit + "\n", exitCode: 0, durationMilliseconds: 0, terminationReason: .exited),
         .init(exitCode: 0, durationMilliseconds: 0, terminationReason: .exited)]
    }
    static let archiveFailed = CommandResult(standardError: "** ARCHIVE FAILED **", exitCode: 65,
                                             durationMilliseconds: 10, terminationReason: .exited)
    static let archiveSucceeded = CommandResult(exitCode: 0, durationMilliseconds: 10, terminationReason: .exited)
}

@Suite("docs/engine.md A-5 — a definite local archive failure is retried in the same run")
struct LocalStepRetryTests {
    @Test("pinned xcconfig values are removed before stdout, stderr and archive journal evidence are written")
    func pinnedSettingsStayOutOfCommandEvidence() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let file = fixture.root.appendingPathComponent("Protected.xcconfig")
        try SecureLocalFile.writePrivate(Data("""
            CUSTOM_API_KEY = fixture-api-value
            ACCESS_KEY[sdk=iphoneos*] = "x7Q" // fixture
            UNRELATED = https:/$()/private.example.test/path
            NUMERIC = -0.53
            """.utf8), to: file.path)
        let overrides = XcodeBuildOverrides(configurationFile: .init(path: file.lastPathComponent,
            sha256: try ArtifactHashing.sha256(of: file)))
        let runner = PinnedArchiveLogProbe(scripted: .init(LocalRetryFixture.cleanSource()),
            subprocess: .init(pinnedArchiveValues: try overrides.sensitiveValues(in: fixture.root.path)))
        let engine = try fixture.engine(runner: runner, buildOverrides: overrides, grant: fixture.grant())
        let state = try await engine.resume()
        #expect(state.latestEvidence[fixture.archive.id]?["xcode_untrusted_package_plugin"] == .string("FixturePlugin"))
        let journal = try String(contentsOf: fixture.store.url, encoding: .utf8)
        let evidence = try #require(fixture.events().last { $0.evidence["command_stdout_log_path"] != nil }?.evidence)
        for channel in ["stdout", "stderr"] {
            guard case .string(let path)? = evidence["command_\(channel)_log_path"] else {
                Issue.record("Missing \(channel) log")
                continue
            }
            let log = try String(contentsOfFile: path, encoding: .utf8)
            #expect(log.contains("[REDACTED]"))
            #expect(evidence["command_\(channel)"] == .string(log))
            #expect(evidence["command_\(channel)_log_sha256"] == .string(try ArtifactHashing.sha256(of: URL(fileURLWithPath: path))))
            for value in ["fixture-api-value", "x7Q", "expanded-private-fixture", "https://private.example.test/path", "-0.53"] {
                #expect(!log.contains(value))
                #expect(!journal.contains(value))
            }
        }
        let exportProbe = try CommandSpec(executable: .absolutePath("/usr/bin/printf"),
            arguments: ["Fixture export diagnostic x7Q"], workingDirectory: fixture.root.path,
            logDirectory: fixture.root.appendingPathComponent("command-logs").path, logStem: "export-probe")
        #expect(await runner.subprocess.run(exportProbe).standardOutput == "Fixture export diagnostic x7Q")
    }

    @Test("invalid local export options stop archive dispatch and a corrected input resumes the same run")
    func rejectsOptionsBeforeArchiveDispatch() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let file = URL(fileURLWithPath: fixture.plan.export.optionsPath)
        let original = try Data(contentsOf: file)
        try PropertyListSerialization.data(fromPropertyList: ["destination": "upload"], format: .xml, options: 0).write(to: file)
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveFailed])
        let engine = try fixture.engine(runner: runner, grant: fixture.grant())
        _ = try await engine.reconcile()
        #expect(try fixture.events().contains { $0.message?.contains("A clean archive requires valid export options") == true })
        let blocked = try await engine.resume()
        #expect(blocked.nextAction == .requireUserAction)
        #expect(blocked.latestEvidence[fixture.archive.id]?["command_dispatched"] == false)
        #expect(try fixture.events().contains { $0.message?.contains("destination export") == true })
        #expect(await runner.commands().allSatisfy { $0.executable.value == "/usr/bin/git" })
        try original.write(to: file)
        _ = try await engine.resume()
        #expect(await runner.commands().filter { $0.arguments.last == "archive" }.count == 1)
    }
    @Test("A-5: a failed archive closes its attempt and the same grant retries it in the same run")
    func failedArchiveRetriesWithSameGrant() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let inspector = ArchiveOnSuccessInspector()
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveFailed]
            + LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveSucceeded])
        let grant = try fixture.grant()
        let engine = try fixture.engine(runner: runner, inspector: inspector, grant: grant)

        let failed = try await engine.resume()
        #expect(failed.status == .unknown)
        #expect(failed.nextAction == .requireUserAction)
        #expect(failed.currentStepID == fixture.archive.id)
        guard case .object(let record)? = failed.latestEvidence[fixture.archive.id]?["_ops_local_failure"] else {
            Issue.record("missing local failure record"); return
        }
        #expect(record["failure_number"] == .int(1))
        #expect(record["attempts_remaining"] == .int(2))
        #expect(record["attempt_limit"] == .int(ReleaseLocalRetryPolicy.maximumAttempts))
        #expect(failed.latestEvidence[fixture.archive.id]?["partial_artifact"] == .bool(false))
        #expect(try fixture.events().contains { $0.kind == .stepFailed } == false)

        let reconciled = try await engine.reconcile()
        #expect(reconciled.status == .unknown)
        #expect(reconciled.nextAction == .requireUserAction)
        #expect(reconciled.latestEvidence == failed.latestEvidence)
        #expect(ReleaseLocalRetryPolicy.recordedFailures(for: fixture.archive.id, in: try fixture.events()) == 1)

        let retried = try await engine.resume(reviewedArchiveAttemptID: fixture.lastArchiveAttempt())
        #expect(retried.currentStepID != fixture.archive.id)
        #expect(retried.evidence[fixture.archive.id] != nil)

        let starts = try fixture.archiveStarts()
        #expect(starts.count == 2)
        #expect(Set(starts.compactMap(\.attemptID)).count == 2)
        #expect(starts.allSatisfy { $0.evidence["authorization_id"] == .string("archive-grant") })
        #expect(starts[0].evidence["authorization_binding_sha256"] == starts[1].evidence["authorization_binding_sha256"])
        let first = try #require(starts.first?.attemptID)
        #expect(try fixture.events().contains {
            $0.kind == .stepWaiting && $0.attemptID == first && $0.retryAfterSeconds == 0
        })
        let archives = await runner.commands().filter { $0.arguments.last == "archive" }
        #expect(archives.count == 2)
    }

    @Test("archive reports the package plugin that needs trust and waits for reviewed retry",
          arguments: [false, true])
    func untrustedPluginRetriesOnlyAfterReview(useStdout: Bool) async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let diagnostic = useStdout
            ? #"xcodebuild: error: Target 'FixturePlugin' must be enabled before it can be used."#
            : "error: Plugin “FixturePlugin” from package “fixture-package” must be enabled before it can be used"
        let rejection = CommandResult(
            standardOutput: useStdout ? diagnostic : "",
            standardError: useStdout ? "" : diagnostic,
            exitCode: 65, durationMilliseconds: 10, terminationReason: .exited)
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + [rejection]
            + LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveSucceeded])
        let engine = try fixture.engine(runner: runner, inspector: ArchiveOnSuccessInspector(), grant: fixture.grant())

        let failed = try await engine.resume()
        #expect(failed.nextAction == .requireUserAction)
        #expect(failed.latestEvidence[fixture.archive.id]?["xcode_untrusted_package_plugin"] == .string("FixturePlugin"))
        #expect(failed.recoverySuggestion?.contains("Review the plugin and its source in Xcode") == true)
        let waitingForReview = try await engine.resume()
        #expect(waitingForReview.recoverySuggestion == failed.recoverySuggestion)
        #expect(failed.recoverySuggestion?.contains("--reviewed-archive-attempt") == true)
        #expect(try fixture.archiveStarts().count == 1)

        let retried = try await engine.resume(reviewedArchiveAttemptID: fixture.lastArchiveAttempt())
        #expect(retried.evidence[fixture.archive.id] != nil)
        #expect(try fixture.archiveStarts().count == 2)
    }

    @Test("A-5: the third local failure ends the run and no fourth attempt is dispatched")
    func attemptLimitEndsRun() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let failures = Array(repeating: LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveFailed], count: 4)
        let runner = ScriptedCommandRunner(failures.flatMap { $0 })
        let engine = try fixture.engine(runner: runner, inspector: ArchiveOnSuccessInspector(), grant: try fixture.grant())

        #expect(try await engine.resume().status == .unknown)
        #expect(try await engine.resume(reviewedArchiveAttemptID: fixture.lastArchiveAttempt()).status == .unknown)
        let ended = try await engine.resume(reviewedArchiveAttemptID: fixture.lastArchiveAttempt())
        #expect(ended.status == .failed)
        #expect(ended.recoverySuggestion?.contains("Reuse the sealed plan") == true)
        #expect(try await engine.resume().status == .failed)
        #expect(try fixture.archiveStarts().count == 3)
        #expect(await runner.commands().filter { $0.arguments.last == "archive" }.count == 3)
    }

    @Test("A-5: an expired grant refuses the retry before any new durable intent")
    func expiredGrantRefusesRetry() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveFailed])
        let engine = try fixture.engine(runner: runner, inspector: ArchiveOnSuccessInspector(), grant: try fixture.grant())
        #expect(try await engine.resume().status == .unknown)

        fixture.clock.advance(8 * 24 * 3600)
        let refused = try await engine.resume(reviewedArchiveAttemptID: fixture.lastArchiveAttempt())
        #expect(refused.nextAction == .requireUserAction)
        #expect(refused.recoverySuggestion?.contains("fresh authorization") == true)
        #expect(try engine.status().nextAction == .requireUserAction)
        #expect(try fixture.archiveStarts().count == 1)
        #expect(await runner.commands().filter { $0.arguments.last == "archive" }.count == 1)
    }

    @Test("A-5: a grant for another run never authorizes the retry")
    func otherRunGrantRefusesRetry() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveFailed])
        let inspector = ArchiveOnSuccessInspector()
        #expect(try await fixture.engine(runner: runner, inspector: inspector, grant: try fixture.grant())
            .resume().status == .unknown)

        let other = try fixture.grant(runID: UUID().uuidString.lowercased())
        let refused = try await fixture.engine(runner: runner, inspector: inspector, grant: other)
            .resume(reviewedArchiveAttemptID: fixture.lastArchiveAttempt())
        #expect(refused.nextAction == .requireUserAction)
        #expect(try fixture.archiveStarts().count == 1)
    }

    @Test("A-5: a changed plan cannot open the failed run's journal")
    func changedPlanCannotRetry() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveFailed])
        #expect(try await fixture.engine(runner: runner, inspector: ArchiveOnSuccessInspector(),
                                         grant: try fixture.grant()).resume().status == .unknown)
        let changed = try BuildPipelineTestSupport.plan(root: fixture.root, build: "13")
        let engine = ReleaseExecutionEngine(plan: changed, journal: fixture.store, adapters: try ReleaseAdapterSet([]),
                                            clock: fixture.clock)
        await #expect(throws: ReleaseJournalError.self) { try await engine.resume() }
        #expect(try fixture.archiveStarts().count == 1)
    }

    @Test("A-5: a changed source commit stops the retry before Xcode and does not use up an attempt")
    func changedCommitRefusesRetry() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveFailed]
            + LocalRetryFixture.cleanSource(String(repeating: "f", count: 40)))
        let engine = try fixture.engine(runner: runner, inspector: ArchiveOnSuccessInspector(), grant: try fixture.grant())
        #expect(try await engine.resume().status == .unknown)

        let drifted = try await engine.resume(reviewedArchiveAttemptID: fixture.lastArchiveAttempt())
        #expect(drifted.status == .unknown)
        #expect(drifted.latestEvidence[fixture.archive.id]?["command_dispatched"] == .bool(false))
        #expect(await runner.commands().filter { $0.arguments.last == "archive" }.count == 1)
        #expect(ReleaseLocalRetryPolicy.recordedFailures(for: fixture.archive.id, in: try fixture.events()) == 1)
        #expect(try fixture.events().contains { $0.kind == .stepFailed } == false)
    }

    @Test("A-5: a partial directory or dangling archive link keeps the original attempt unresolved", arguments: [false, true])
    func partialArchiveIsNotRetried(danglingLink: Bool) async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveFailed]
            + LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveSucceeded])
        let path = fixture.plan.archive.path
        let writingRunner = ArchiveOutputRunner(scripted: runner) {
            if danglingLink {
                try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "missing-archive")
            } else {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
        }
        let engine = try fixture.engine(runner: writingRunner, inspector: ArchiveOnSuccessInspector(), grant: try fixture.grant())
        let state = try await engine.resume()
        #expect(state.status == .unknown)
        #expect(state.latestEvidence[fixture.archive.id]?["partial_artifact"] == .bool(true))
        let pending = try await engine.resume()
        #expect(pending.status == .unknown)
        #expect(pending.recoverySuggestion?.contains("Move confirmed stale output and its sidecar aside") == true)
        await #expect(throws: OpsError(code: .usageError, message: "This run has no archive failure awaiting review.")) {
            try await engine.resume(reviewedArchiveAttemptID: fixture.lastArchiveAttempt())
        }
        #expect(try fixture.archiveStarts().count == 1)
        #expect(ReleaseLocalRetryPolicy.recordedFailures(for: fixture.archive.id, in: try fixture.events()) == 0)
    }

    @Test("a completed archive with a failed seal is reused only when its recorded bytes still match", arguments: [false, true])
    func completedArchiveRecovery(bytesChanged: Bool) async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let engine = try await fixture.engineWithFailedArchiveSeal()
        let plan = fixture.plan
        if bytesChanged {
            let changed = URL(fileURLWithPath: plan.archive.path).appendingPathComponent("changed")
            try Data("changed after command completion".utf8).write(to: changed)
        } else {
            try Data("unverified export".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
            try XcodeExportBuildUploadReservation.prepareForExport(artifactPath: plan.artifact.path, plan: plan,
                attemptID: UUID().uuidString.lowercased())
        }
        let recovered = try await engine.resume()
        #expect(recovered.currentStepID == (bytesChanged ? fixture.archive.id : "export"))
        #expect((recovered.evidence[fixture.archive.id] != nil) == !bytesChanged)
        #expect(FileManager.default.fileExists(atPath: fixture.provenanceURL.path) == !bytesChanged)
        #expect(try fixture.archiveStarts().count == 1)
    }

    @Test("archive recovery reuses the original attempt's provenance in a read-only directory")
    func archiveRecoveryReusesMatchingProvenance() async throws {
        let fixture = try LocalRetryFixture(separateArtifacts: true)
        defer { fixture.cleanUp() }
        let engine = try await fixture.engineWithFailedArchiveSeal()
        let inspector = XcodeReleaseBuildArtifactInspector(runner: ScriptedCommandRunner([]))
        try await inspector.sealCleanBuildProvenance(plan: fixture.plan, attemptID: fixture.lastArchiveAttempt())
        let provenance = fixture.provenanceURL
        let original = try Data(contentsOf: provenance)
        let originalInode = try #require(
            FileManager.default.attributesOfItem(atPath: provenance.path)[.systemFileNumber] as? NSNumber)
        let directory = provenance.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        let resumed = try await engine.resume()
        #expect(resumed.runID == LocalRetryFixture.runID)
        #expect(resumed.currentStepID == "export")
        #expect(resumed.evidence[fixture.archive.id] != nil)
        #expect(try fixture.archiveStarts().count == 1)
        #expect(try Data(contentsOf: provenance) == original)
        let currentInode = try FileManager.default.attributesOfItem(atPath: provenance.path)[.systemFileNumber] as? NSNumber
        #expect(currentInode == originalInode)
    }

    @Test("archive recovery preserves another plan's valid provenance at the same path")
    func archiveRecoveryPreservesOtherPlanProvenance() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let engine = try await fixture.engineWithFailedArchiveSeal()
        let otherPlan = try BuildPipelineTestSupport.plan(root: fixture.root, groupID: "other-internal-beta")
        try #require(otherPlan.planHash != fixture.plan.planHash && otherPlan.archive.path == fixture.plan.archive.path)
        let inspector = XcodeReleaseBuildArtifactInspector(runner: ScriptedCommandRunner([]))
        try await inspector.sealCleanBuildProvenance(plan: otherPlan, attemptID: UUID().uuidString.lowercased())
        let originalEvidence = try await inspector.inspect(plan: otherPlan, executionPath: .cleanBuild, requiresIPA: false)
        let original = try Data(contentsOf: fixture.provenanceURL)

        let resumed = try await engine.resume()
        #expect(resumed.status == .unknown)
        #expect(resumed.currentStepID == fixture.archive.id)
        #expect(resumed.evidence[fixture.archive.id] == nil)
        #expect(try fixture.archiveStarts().count == 1)
        #expect(try fixture.events().last?.message?.contains("Existing archive provenance conflicts") == true)
        #expect(try Data(contentsOf: fixture.provenanceURL) == original)
        let currentEvidence = try await inspector.inspect(plan: otherPlan, executionPath: .cleanBuild, requiresIPA: false)
        #expect(currentEvidence.archiveEvidence == originalEvidence.archiveEvidence)
    }

    @Test("repairing the real command-log directory resumes the same archive or export run",
        arguments: [ReleasePlan.StepKind.archive, .export])
    func repairCommandLogDirectory(_ kind: ReleasePlan.StepKind) async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let step = try #require(fixture.plan.steps.first { $0.kind == kind })
        let exporting = kind == .export
        let logDirectory = fixture.root.appendingPathComponent("command-logs")
        try Data("file blocking directory creation".utf8).write(to: logDirectory)
        let output = exporting ? URL(fileURLWithPath: fixture.plan.artifact.path)
            : fixture.root.appendingPathComponent("archive-probe-started")
        let exportLogs = exporting ? fixture.root.appendingPathComponent("PellarSample.xcdistributionlogs") : nil
        if let exportLogs {
            try FileManager.default.createDirectory(at: exportLogs, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try Data(ExportReservationLogFixture.valid.contents.utf8)
                .write(to: exportLogs.appendingPathComponent("ContentDelivery.log"))
        }
        let scripted = ScriptedCommandRunner(LocalRetryFixture.cleanSource()
            + (exporting ? [LocalRetryFixture.archiveSucceeded] : LocalRetryFixture.cleanSource()))
        let runner = LoggedXcodeProbe(scripted: scripted, output: output, exportLogs: exportLogs)
        let engine = try fixture.engine(runner: runner, inspector: ArchiveOnSuccessInspector(),
            grant: try fixture.grant(includeExport: exporting))

        let blocked = try await engine.resume()
        #expect(blocked.status == .unknown)
        #expect(blocked.currentStepID == step.id)
        #expect(blocked.latestEvidence[step.id]?["command_dispatched"] == .bool(false))
        #expect(blocked.latestEvidence[step.id]?["command_termination_reason"] == .string("not_started"))
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let blockedEvents = try fixture.events()
        let first = try #require(blockedEvents.last { $0.kind == .applyStarted && $0.stepID == step.id })
        #expect(blockedEvents.contains { $0.kind == .stepWaiting && $0.attemptID == first.attemptID })
        #expect(ReleaseLocalRetryPolicy.recordedFailures(for: step.id, in: blockedEvents) == 0)

        try FileManager.default.removeItem(at: logDirectory)
        let resumed = try await engine.resume()
        #expect(resumed.runID == blocked.runID)
        #expect(FileManager.default.fileExists(atPath: output.path))
        let events = try fixture.events()
        let attempts = events.filter { $0.kind == .applyStarted && $0.stepID == step.id }
        #expect(attempts.count == 2)
        let retryID = try #require(attempts.last?.attemptID)
        #expect(retryID != first.attemptID)
        if exporting {
            let originalArchive = try #require(blocked.evidence[fixture.archive.id])
            #expect(resumed.evidence[fixture.archive.id] == originalArchive)
            #expect(try fixture.archiveStarts().count == 1)
            let reservation = try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: fixture.plan.artifact.path, plan: fixture.plan)
            #expect(reservation?.exportAttemptID == retryID)
            #expect(reservation?.buildUploadID == "exact-reservation")
        } else {
            #expect(resumed.currentStepID != step.id)
            #expect(resumed.evidence[fixture.archive.id] != nil)
        }
    }

    @Test("export preparation can be repaired in the same run while a dispatched failure keeps its exact intent")
    func repairExportPreparationWithoutRebuilding() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let export = try #require(fixture.plan.steps.first { $0.kind == .export })
        let sidecar = fixture.root.appendingPathComponent(
            XcodeExportBuildUploadReservation.fileName(planHash: fixture.plan.planHash))
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: false)
        let runner = ScriptedCommandRunner(LocalRetryFixture.cleanSource() + [LocalRetryFixture.archiveSucceeded,
            .init(exitCode: 70, durationMilliseconds: 10, terminationReason: .exited)])
        let engine = try fixture.engine(runner: runner, inspector: ArchiveOnSuccessInspector(),
            grant: try fixture.grant(includeExport: true))

        let blocked = try await engine.resume()
        let archiveEvidence = try #require(blocked.evidence[fixture.archive.id])
        #expect(blocked.currentStepID == export.id)
        #expect(blocked.latestEvidence[export.id]?["command_dispatched"] == .bool(false))
        #expect(await runner.commands().allSatisfy { !$0.arguments.contains("-exportArchive") })

        try FileManager.default.removeItem(at: sidecar)
        let failed = try await engine.resume()
        #expect(failed.status == .unknown)
        #expect(failed.currentStepID == export.id)
        #expect(failed.evidence[fixture.archive.id] == archiveEvidence)
        #expect(failed.latestEvidence[export.id]?["command_exit_code"] == .int(70))
        #expect(try await engine.resume().status == .unknown)
        #expect(await runner.commands().filter { $0.arguments.contains("-exportArchive") }.count == 1)
        #expect(try fixture.archiveStarts().count == 1)
    }

    @Test("prebuilt adoption reconciles restored archive evidence in the original run")
    func restorePrebuiltArchive() async throws {
        let fixture = try LocalRetryFixture()
        defer { fixture.cleanUp() }
        let runner = ScriptedCommandRunner([])
        let grant = try fixture.grant()
        let missing = try fixture.engine(runner: runner, inspector: FailingBuildInspector(message: "archive missing"),
            executionPath: .prebuiltAdoption, grant: grant)
        #expect(try await missing.resume().status == .unknown)

        let evidence = BuildPipelineTestSupport.buildEvidence(plan: fixture.plan, executionPath: .prebuiltAdoption,
            includesIPA: false)
        let restored = try fixture.engine(runner: runner, inspector: FixedBuildInspector(evidence: evidence),
            executionPath: .prebuiltAdoption, grant: grant)
        let state = try await restored.reconcile()
        #expect(state.runID == LocalRetryFixture.runID)
        #expect(state.currentStepID == "export")
        #expect(state.evidence[fixture.archive.id] == evidence.archiveEvidence)
        #expect(await runner.commands().isEmpty)
    }
}
