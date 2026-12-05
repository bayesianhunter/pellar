import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("Crash-symbol gate before upload")
struct CrashSymbolGateTests {
    static let sentry = ReleasePlan.CrashSymbolsRequirement(
        provider: .sentry,
        organization: "example-org",
        project: "sample-ios",
        regionURL: "https://us.sentry.io"
    )

    struct FixedVerifier: CrashSymbolVerifying {
        let result: Result<CrashSymbolVerification, OpsError>

        func verify(
            plan: ReleasePlan,
            requirement: ReleasePlan.CrashSymbolsRequirement
        ) async throws -> CrashSymbolVerification {
            try result.get()
        }
    }

    struct SetLookup: CrashSymbolLookup {
        let present: Set<String>
        func hasDebugFile(debugID: String) async throws -> Bool { present.contains(debugID) }
    }

    @Test("archive passes only the opted-in provider destination from the sealed plan")
    func archiveUsesPlanDestination() throws {
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            configuration: try XcodeBuildAdapterConfiguration(
                projectDirectory: "/tmp", workspacePath: "/tmp/Sample.xcworkspace",
                executionPath: .cleanBuild, environment: [:]
            )
        )
        let gated = try BuildPipelineTestSupport.plan(crashSymbols: Self.sentry)
        let args = try adapter.archiveCommand(plan: gated).arguments
        #expect(args.contains("SENTRY_ORG=example-org"))
        #expect(args.contains("SENTRY_PROJECT=sample-ios"))
        #expect(args.contains("SENTRY_URL=https://us.sentry.io"))
        let plain = try adapter.archiveCommand(plan: BuildPipelineTestSupport.plan()).arguments
        #expect(!plain.contains { $0.hasPrefix("SENTRY_") })
    }

    private func observeValidation(
        plan: ReleasePlan,
        verifier: (any CrashSymbolVerifying)?
    ) async throws -> ReleaseStepObservation {
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: FixedBuildInspector(evidence: BuildPipelineTestSupport.buildEvidence(plan: plan)),
            configuration: try XcodeBuildAdapterConfiguration(
                projectDirectory: FileManager.default.temporaryDirectory.standardized.path,
                workspacePath: FileManager.default.temporaryDirectory
                    .appendingPathComponent("Explicit.xcworkspace").standardized.path,
                executionPath: .prebuiltAdoption,
                environment: [:]
            ),
            crashSymbolVerifier: verifier
        )
        let step = try #require(plan.steps.first { $0.kind == .validateArtifact })
        return try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil)
    }

    @Test("plan that opts in requires the crash-symbol evidence on validate-artifact")
    func planSealsGate() throws {
        let plain = try BuildPipelineTestSupport.plan(root: URL(fileURLWithPath: "/tmp/gate"))
        let gated = try BuildPipelineTestSupport.plan(root: URL(fileURLWithPath: "/tmp/gate"), crashSymbols: Self.sentry)
        let plainStep = try #require(plain.steps.first { $0.kind == .validateArtifact })
        let gatedStep = try #require(gated.steps.first { $0.kind == .validateArtifact })
        #expect(plainStep.requiredEvidence == ReleaseArtifactFingerprint.evidenceKeys)
        #expect(gatedStep.requiredEvidence
            == ReleaseArtifactFingerprint.evidenceKeys + ReleasePlan.CrashSymbolsRequirement.evidenceKeys)
        #expect(gated.planHash != plain.planHash)
        let encoded = try #require(String(data: CanonicalJSON.data(for: plain), encoding: .utf8))
        #expect(!encoded.contains("crashSymbols"))
    }

    @Test("all debug UUIDs present: satisfied with the verified IDs as evidence")
    func completeIsSatisfied() async throws {
        let plan = try BuildPipelineTestSupport.plan(crashSymbols: Self.sentry)
        let observation = try await observeValidation(
            plan: plan,
            verifier: FixedVerifier(result: .success(.complete(debugIDs: ["a", "b"])))
        )
        #expect(observation.state == .satisfied)
        #expect(observation.confidence == .definitive)
        #expect(observation.evidence["crash_symbols_provider"] == .string("sentry"))
        #expect(observation.evidence["crash_symbols_project"] == .string("example-org/sample-ios"))
        #expect(observation.evidence["crash_symbols_debug_ids"] == .array([.string("a"), .string("b")]))
        let step = try #require(plan.steps.first { $0.kind == .validateArtifact })
        #expect(step.requiredEvidence.allSatisfy { observation.evidence[$0] != nil })
    }

    @Test("missing debug UUID blocks upload as a recoverable wait, not a terminal failure")
    func missingWaits() async throws {
        let plan = try BuildPipelineTestSupport.plan(crashSymbols: Self.sentry)
        let observation = try await observeValidation(
            plan: plan,
            verifier: FixedVerifier(result: .success(
                .missing(debugIDs: ["a", "b"], missing: ["b (SampleApp.app.dSYM)"])
            ))
        )
        #expect(observation.state == .waiting)
        #expect(observation.confidence == .eventuallyConsistent)
        #expect((observation.retryAfterSeconds ?? -1) >= 0)
        #expect(observation.message?.contains("b (SampleApp.app.dSYM)") == true)
        #expect(observation.recoverySuggestion?.contains("sentry-cli debug-files upload") == true)
        #expect(observation.evidence["crash_symbols_debug_ids"] == nil)
    }

    @Test("a lookup that cannot answer is unknown, never treated as absence or success")
    func lookupFailureIsUnknown() async throws {
        let plan = try BuildPipelineTestSupport.plan(crashSymbols: Self.sentry)
        let observation = try await observeValidation(
            plan: plan,
            verifier: FixedVerifier(result: .failure(
                OpsError(code: .configurationError, message: "token rejected")
            ))
        )
        #expect(observation.state == .unknown)
        #expect(observation.recoverySuggestion?.contains("com.pellar.sentry.example-org") == true)
    }

    @Test("a gated plan without a configured verifier fails closed")
    func missingVerifierIsUnknown() async throws {
        let plan = try BuildPipelineTestSupport.plan(crashSymbols: Self.sentry)
        let observation = try await observeValidation(plan: plan, verifier: nil)
        #expect(observation.state == .unknown)
    }

    @Test("a plan without the gate never consults the verifier")
    func ungatedPlanUnchanged() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let observation = try await observeValidation(
            plan: plan,
            verifier: FixedVerifier(result: .failure(OpsError(code: .configurationError, message: "unused")))
        )
        #expect(observation.state == .satisfied)
        #expect(observation.evidence["crash_symbols_provider"] == nil)
    }

    @Test("every slice UUID of every archive dSYM is gated, lowercased")
    func archiveVerifierChecksEverySlice() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-symbols-\(UUID().uuidString)", isDirectory: true)
        let dSYMs = root.appendingPathComponent("PellarSample.xcarchive/dSYMs", isDirectory: true)
        for bundle in ["SampleApp.app.dSYM", "SampleWatchApp.app.dSYM"] {
            try FileManager.default.createDirectory(
                at: dSYMs.appendingPathComponent(bundle), withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root, crashSymbols: Self.sentry)
        let runner = ScriptedCommandRunner([
            CommandResult(
                standardOutput: "UUID: 11111111-AAAA-4AAA-8AAA-000000000001 (arm64) /x/SampleApp\n",
                exitCode: 0, durationMilliseconds: 1, terminationReason: .exited),
            CommandResult(
                standardOutput: """
                UUID: 11111111-AAAA-4AAA-8AAA-000000000002 (arm64) /x/SampleWatchApp
                UUID: 11111111-AAAA-4AAA-8AAA-000000000003 (arm64_32) /x/SampleWatchApp
                """,
                exitCode: 0, durationMilliseconds: 1, terminationReason: .exited),
        ])
        let verifier = ArchiveCrashSymbolVerifier(runner: runner) { _ in
            SetLookup(present: [
                "11111111-aaaa-4aaa-8aaa-000000000001",
                "11111111-aaaa-4aaa-8aaa-000000000002",
            ])
        }
        let result = try await verifier.verify(plan: plan, requirement: Self.sentry)
        #expect(result == .missing(
            debugIDs: [
                "11111111-aaaa-4aaa-8aaa-000000000001",
                "11111111-aaaa-4aaa-8aaa-000000000002",
                "11111111-aaaa-4aaa-8aaa-000000000003",
            ],
            missing: ["11111111-aaaa-4aaa-8aaa-000000000003 (SampleWatchApp.app.dSYM)"]
        ))
        let commands = await runner.commands()
        #expect(commands.map { $0.arguments.prefix(2) } == [["dwarfdump", "--uuid"], ["dwarfdump", "--uuid"]])
    }

    @Test("an archive whose dSYMs yield no debug UUID cannot pass the gate")
    func emptyArchiveThrows() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-symbols-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("PellarSample.xcarchive/dSYMs"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root, crashSymbols: Self.sentry)
        let verifier = ArchiveCrashSymbolVerifier(runner: ScriptedCommandRunner([])) { _ in
            SetLookup(present: [])
        }
        await #expect(throws: (any Error).self) {
            try await verifier.verify(plan: plan, requirement: Self.sentry)
        }
    }

    @Test("Sentry lookup: matching debugId, empty list, and a rejected token")
    func sentryLookupResponses() async throws {
        let id = "11111111-aaaa-4aaa-8aaa-000000000001"
        func lookup(status: Int, body: String) async throws -> SentryCrashSymbolLookup {
            try await SentryCrashSymbolLookup(
                requirement: Self.sentry,
                secretVault: SecretVault(),
                keychainLoader: { service in
                    #expect(service == "com.pellar.sentry.example-org")
                    return Data("sntrys_test_token".utf8)
                },
                fetch: { request in
                    #expect(request.url?.absoluteString
                        == "https://us.sentry.io/api/0/projects/example-org/sample-ios/files/dsyms/?debug_id=\(id)")
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sntrys_test_token")
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                    return (Data(body.utf8), response)
                }
            )
        }
        #expect(try await lookup(status: 200, body: #"[{"debugId":"\#(id)"}]"#).hasDebugFile(debugID: id))
        #expect(try await !lookup(status: 200, body: "[]").hasDebugFile(debugID: id))
        await #expect(throws: OpsError.self) {
            try await lookup(status: 401, body: "{}").hasDebugFile(debugID: id)
        }
    }

    @Test("dwarfdump parsing ignores non-UUID lines")
    func parsesDwarfdump() {
        #expect(ArchiveCrashSymbolVerifier.parseDwarfdumpUUIDs("""
            warning: something
            UUID: 761704F3-60F1-3BA4-B247-D08A8B5178EE (arm64) /x/Sentry
            UUID: not-a-uuid (arm64) /x
            """) == ["761704f3-60f1-3ba4-b247-d08a8b5178ee"])
    }
}

@Suite("Crash-symbol gate in the release engine")
struct CrashSymbolGateEngineTests {
    actor UploadProbe: ReleaseExecutionAdapter {
        nonisolated let supportedKinds: Set<ReleasePlan.StepKind> = [.upload]
        private(set) var observations = 0

        nonisolated func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
            .observeOnlyAfterAmbiguousWrite
        }

        func observe(
            plan: ReleasePlan,
            step: ReleasePlan.ReleaseStep,
            artifactFingerprint: ReleaseArtifactFingerprint?
        ) async throws -> ReleaseStepObservation {
            observations += 1
            return .init(state: .notSatisfied, confidence: .definitive)
        }

        func apply(
            plan: ReleasePlan,
            step: ReleasePlan.ReleaseStep,
            attemptID: String,
            artifactFingerprint: ReleaseArtifactFingerprint?
        ) async throws -> ReleaseStepApplication {
            Issue.record("upload must not be applied by reconcile")
            return .init(state: .failed, message: "unexpected")
        }
    }

    private func engine(
        plan: ReleasePlan,
        store: ReleaseJournalStore,
        verification: CrashSymbolVerification,
        upload: UploadProbe
    ) throws -> ReleaseExecutionEngine {
        try engine(
            plan: plan, store: store,
            verifier: CrashSymbolGateTests.FixedVerifier(result: .success(verification)),
            upload: upload
        )
    }

    private func engine(
        plan: ReleasePlan,
        store: ReleaseJournalStore,
        verifier: any CrashSymbolVerifying,
        upload: UploadProbe
    ) throws -> ReleaseExecutionEngine {
        ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                XcodeBuildExecutionAdapter(
                    runner: ScriptedCommandRunner([]),
                    inspector: FixedBuildInspector(evidence: BuildPipelineTestSupport.buildEvidence(
                        plan: plan, executionPath: .prebuiltAdoption)),
                    configuration: try XcodeBuildAdapterConfiguration(
                        projectDirectory: FileManager.default.temporaryDirectory.standardized.path,
                        workspacePath: FileManager.default.temporaryDirectory
                            .appendingPathComponent("Explicit.xcworkspace").standardized.path,
                        executionPath: .prebuiltAdoption,
                        environment: [:]
                    ),
                    crashSymbolVerifier: verifier
                ),
                upload,
            ]),
            artifactVerifier: PassingArtifactVerifier()
        )
    }

    @Test("missing symbols keep upload unreachable; after upload of symbols the same run proceeds")
    func blocksThenRecovers() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-symbol-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root, crashSymbols: CrashSymbolGateTests.sentry)
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        let upload = UploadProbe()

        let blocked = try engine(
            plan: plan, store: store,
            verification: .missing(debugIDs: ["a"], missing: ["a (SampleApp.app.dSYM)"]),
            upload: upload)
        _ = try blocked.start(runID: "11111111-2222-3333-4444-555555555555")
        let waiting = try await blocked.reconcile()
        #expect(waiting.status == .waiting)
        #expect(await upload.observations == 0)

        let repaired = try engine(
            plan: plan, store: store,
            verification: .complete(debugIDs: ["a"]),
            upload: upload)
        let ready = try await repaired.reconcile()
        #expect(ready.status != .failed && ready.status != .unknown)
        #expect(await upload.observations == 1)
        let journal = try store.load(boundTo: plan)
        let validated = try #require(journal.events.last {
            $0.stepID == "validate-artifact" && $0.kind == .stepSucceeded
        })
        #expect(validated.evidence["crash_symbols_debug_ids"] == .array([.string("a")]))
    }

    /// Two slices of one dSYM; the verifier asks Sentry for them in sorted order.
    private static let debugID = "11111111-aaaa-4aaa-8aaa-000000000001"
    private static let secondDebugID = "11111111-aaaa-4aaa-8aaa-000000000002"
    private static let bothPresent = #"[{"debugId":"\#(debugID)"},{"debugId":"\#(secondDebugID)"}]"#

    /// The production verifier with only the subprocess, Keychain and HTTP boundaries replaced.
    private func sentryVerifier(
        fetch: @escaping SentryCrashSymbolLookup.Fetch
    ) -> ArchiveCrashSymbolVerifier {
        ArchiveCrashSymbolVerifier(runner: ScriptedCommandRunner([
            CommandResult(
                standardOutput: """
                UUID: 11111111-AAAA-4AAA-8AAA-000000000001 (arm64) /x/SampleApp
                UUID: 11111111-AAAA-4AAA-8AAA-000000000002 (arm64_32) /x/SampleApp
                """,
                exitCode: 0, durationMilliseconds: 1, terminationReason: .exited),
        ])) { requirement in
            try await SentryCrashSymbolLookup(
                requirement: requirement,
                secretVault: SecretVault(),
                keychainLoader: { _ in Data("sntrys_fixture".utf8) },
                fetch: fetch
            )
        }
    }

    private static func sentryAnswer(_ body: String) -> SentryCrashSymbolLookup.Fetch {
        { request in
            (Data(body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static let sentryTimeout: SentryCrashSymbolLookup.Fetch = { _ in
        throw URLError(.timedOut)
    }

    private func archiveRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-symbol-sentry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("PellarSample.xcarchive/dSYMs/SampleApp.app.dSYM"),
            withIntermediateDirectories: true)
        return root
    }

    @Test("a Sentry timeout is not blamed on the Keychain token")
    func sentryTimeoutDoesNotBlameKeychain() async throws {
        let root = try archiveRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root, crashSymbols: CrashSymbolGateTests.sentry)
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        let gate = try engine(
            plan: plan, store: store,
            verifier: sentryVerifier(fetch: Self.sentryTimeout), upload: UploadProbe())
        _ = try gate.start(runID: "11111111-2222-3333-4444-555555555555")

        let state = try await gate.reconcile()
        #expect(state.status == .unknown)
        #expect(state.currentStepID == "validate-artifact")
        #expect(state.recoverySuggestion?.contains(CrashSymbolGateTests.sentry.keychainService) == false)
    }

    @Test("a sealed crash-symbol conclusion survives a timed-out re-check; a confirmed missing symbol still regresses")
    func sealedConclusionSurvivesTimedOutRecheck() async throws {
        let root = try archiveRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root, crashSymbols: CrashSymbolGateTests.sentry)
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        let upload = UploadProbe()

        let sealing = try engine(
            plan: plan, store: store,
            verifier: sentryVerifier(fetch: Self.sentryAnswer(Self.bothPresent)),
            upload: upload)
        _ = try sealing.start(runID: "11111111-2222-3333-4444-555555555555")
        #expect(try await sealing.reconcile().currentStepID == "upload")
        let sealedCount = try store.load(boundTo: plan).events.count

        let timedOut = try await engine(
            plan: plan, store: store,
            verifier: sentryVerifier(fetch: Self.sentryTimeout), upload: upload
        ).reconcile()
        #expect(timedOut.currentStepID == "upload")
        #expect(timedOut.status != .unknown)
        #expect(!(try store.load(boundTo: plan).events.dropFirst(sealedCount)
            .contains { $0.stepID == "validate-artifact" }))

        let missing = try await engine(
            plan: plan, store: store,
            verifier: sentryVerifier(fetch: Self.sentryAnswer("[]")), upload: upload
        ).reconcile()
        #expect(missing.status == .unknown)
        #expect(missing.currentStepID == "validate-artifact")
    }

    private func sealedGate(root: URL) async throws -> (ReleasePlan, ReleaseJournalStore) {
        let plan = try BuildPipelineTestSupport.plan(root: root, crashSymbols: CrashSymbolGateTests.sentry)
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        let sealing = try engine(
            plan: plan, store: store,
            verifier: sentryVerifier(fetch: Self.sentryAnswer(Self.bothPresent)),
            upload: UploadProbe())
        _ = try sealing.start(runID: "11111111-2222-3333-4444-555555555555")
        #expect(try await sealing.reconcile().currentStepID == "upload")
        return (plan, store)
    }

    @Test("a confirmed missing UUID regresses a sealed gate even when a later lookup times out")
    func confirmedMissingBeatsLaterTimeout() async throws {
        let root = try archiveRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, store) = try await sealedGate(root: root)

        let state = try await engine(
            plan: plan, store: store,
            verifier: sentryVerifier(fetch: { request in
                guard request.url?.query?.contains(Self.debugID) == true else {
                    throw URLError(.timedOut)
                }
                return (Data("[]".utf8), HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }),
            upload: UploadProbe()
        ).reconcile()
        #expect(state.status == .unknown)
        #expect(state.currentStepID == "validate-artifact")
    }

    @Test(
        "cancellation during a sealed gate's re-check is recorded as cancellation",
        arguments: [CancellationError() as any Error, URLError(.cancelled) as any Error]
    )
    func cancellationDuringRecheckIsNotSatisfied(_ cancellation: any Error) async throws {
        let root = try archiveRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, store) = try await sealedGate(root: root)

        let state = try await engine(
            plan: plan, store: store,
            verifier: sentryVerifier(fetch: { _ in throw cancellation }),
            upload: UploadProbe()
        ).reconcile()
        #expect(state.status == .cancelled)
        #expect(try store.load(boundTo: plan).events.last?.kind == .runCancelled)
    }
}
