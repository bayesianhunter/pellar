@testable import PellarCLI
import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Testing

private struct RunCLIResult {
    let exitCode: Int32
    let stdout: [String]
    let stderr: [String]

    func envelope() throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(stdout.joined().utf8))
    }
}

private final class RecoveryInterruptionTransport: ASCTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private let plan: ReleasePlan
    private let shouldInterrupt: @Sendable (ASCRequest) -> Bool
    private let cancel: @Sendable () throws -> Data
    private var requests: [ASCRequest] = []
    private var cancellationBytes: Data?
    private var patched = false

    init(plan: ReleasePlan, shouldInterrupt: @escaping @Sendable (ASCRequest) -> Bool,
         cancel: @escaping @Sendable () throws -> Data) {
        self.plan = plan; self.shouldInterrupt = shouldInterrupt; self.cancel = cancel
    }

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        try lock.withLock {
            requests.append(request)
            if cancellationBytes == nil && shouldInterrupt(request) { cancellationBytes = try cancel() }
            let data: Any
            if request.path.hasPrefix("/v1/buildUploads/") {
                data = ["type": "buildUploads", "id": "upload-1", "attributes": [
                    "cfBundleShortVersionString": plan.release.marketingVersion, "cfBundleVersion": plan.release.build, "platform": "IOS"
                ], "relationships": ["build": ["data": ["type": "builds", "id": "build-1"]]]]
            } else if request.path == "/v1/builds/build-1" {
                data = ["type": "builds", "id": "build-1", "attributes": ["version": plan.release.build,
                    "processingState": "VALID", "expired": false, "buildAudienceType": "APP_STORE_ELIGIBLE"]]
            } else if request.path.hasSuffix("/relationships/betaAppReviewSubmission") {
                data = NSNull()
            } else if request.path.hasSuffix("/buildBetaDetail") {
                data = ["type": "buildBetaDetails", "id": "build-detail", "attributes": ["externalBuildState": "READY_FOR_BETA_SUBMISSION"],
                    "relationships": ["build": ["data": ["type": "builds", "id": "build-1"]]]]
            } else if request.path.hasSuffix("/betaAppReviewDetail") {
                data = ["type": "betaAppReviewDetails", "id": "detail-1", "attributes": [
                    "contactFirstName": "PellarSample", "contactLastName": "Team", "contactEmail": "release@example.com",
                    "contactPhone": "+1-555-0100", "notes": "Review this build.", "demoAccountRequired": false]]
            } else if request.path.hasSuffix("/betaAppLocalizations") {
                data = [["type": "betaAppLocalizations", "id": "description-1", "attributes": ["locale": "en-US", "description": "Sample beta."]]]
            } else if request.path == "/v1/betaAppReviewSubmissions" {
                data = [Any]()
            } else if request.path.hasSuffix("/betaBuildLocalizations") || request.path.hasPrefix("/v1/betaBuildLocalizations/") {
                if request.method == "PATCH" { patched = true }
                let row: [String: Any] = ["type": "betaBuildLocalizations", "id": "what-1", "attributes": [
                    "locale": "en-US", "whatsNew": patched ? plan.testFlight.whatToTest[0].text : ""]]
                data = request.method == "PATCH" ? row : [row]
            } else {
                throw OpsError(code: .internalError, message: "Unexpected recovery fixture request: \(request.path)")
            }
            return .init(statusCode: 200, body: try JSONSerialization.data(withJSONObject: ["data": data]))
        }
    }

    func recorded() -> (requests: [ASCRequest], cancellationBytes: Data?) {
        lock.withLock { (requests, cancellationBytes) }
    }
}

private actor RunCompositionAdapter: ReleaseExecutionAdapter {
    nonisolated let supportedKinds: Set<ReleasePlan.StepKind>
    private var satisfied: Set<String>
    private var applyCalls: [String] = []
    private var observeCount = 0
    private var failFirstArchive: Bool
    private let evidence: @Sendable (ReleasePlan.ReleaseStep, ReleasePlan) -> [String: JSONValue]

    init(plan: ReleasePlan, satisfied: Set<String> = [], failFirstArchive: Bool = false,
         evidence: @escaping @Sendable (ReleasePlan.ReleaseStep, ReleasePlan) -> [String: JSONValue] = RunCommandTests.evidence) {
        supportedKinds = Set(plan.steps.map(\.kind))
        self.satisfied = satisfied
        self.failFirstArchive = failFirstArchive
        self.evidence = evidence
    }

    func markSatisfied(_ steps: [ReleasePlan.ReleaseStep]) { satisfied.formUnion(steps.map(\.id)) }
    nonisolated func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        .idempotentByAttemptID
    }

    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        observeCount += 1
        if satisfied.contains(step.id) {
            return .init(
                state: .satisfied,
                confidence: .definitive,
                evidence: evidence(step, plan)
            )
        }
        return .init(
            state: .notSatisfied,
            confidence: .definitive,
            evidence: ["fixture_state": .string("absent")]
        )
    }

    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        applyCalls.append(step.id)
        if step.kind == .archive && failFirstArchive {
            failFirstArchive = false
            return .init(state: .failedLocally, evidence: ["partial_artifact": .bool(false)],
                recoverySuggestion: "Repair the archive failure.")
        }
        satisfied.insert(step.id)
        return .init(state: .accepted, evidence: ["attempt_id": .string(attemptID)])
    }

    func counts() -> (observes: Int, applies: [String]) { (observeCount, applyCalls) }
}

private struct LocalReleaseGitRunner: CommandRunning {
    func run(_ spec: CommandSpec) async -> CommandResult {
        if spec.arguments.contains("get-url") {
            return .init(standardOutput: "https://github.com/example-owner/sample.git\n",
                         exitCode: 0, durationMilliseconds: 0, terminationReason: .exited)
        }
        return await SwiftSubprocessCommandRunner().run(spec)
    }
}

private func runReleaseCLI(_ arguments: [String]) async -> RunCLIResult {
    let stdout = OutputLines()
    let stderr = OutputLines()
    var environment = ASCOverrides.environment ?? ProcessInfo.processInfo.environment
    if let option = arguments.firstIndex(of: "--journal"), arguments.indices.contains(option + 1) {
        environment["PELLAR_RECORDS_DIRECTORY"] = URL(fileURLWithPath: arguments[option + 1])
            .deletingLastPathComponent().path + "/records"
    }
    let code = await ASCOverrides.$environment.withValue(environment) {
        await CLIRunner.run(
            root: PellarCommand.self, toolName: "pellar", arguments: arguments,
            channels: OutputChannels(out: stdout.append, err: stderr.append)
        )
    }
    return RunCLIResult(exitCode: code, stdout: stdout.lines, stderr: stderr.lines)
}

@Suite("run start/status CLI", .serialized)
struct RunCommandTests {
    fileprivate static func evidence(
        for step: ReleasePlan.ReleaseStep,
        plan: ReleasePlan
    ) -> [String: JSONValue] {
        Dictionary(uniqueKeysWithValues: step.requiredEvidence.map { key in
            let value: JSONValue
            switch key {
            case "execution_path": value = .string("clean_build")
            case "archive_path": value = .string(plan.archive.path)
            case "ipa_path", "artifact_path": value = .string(plan.artifact.path)
            case "source_commit": value = .string(plan.source.commit)
            case "bundle_id": value = .string(plan.app.bundleIdentifier)
            case "marketing_version": value = .string(plan.release.marketingVersion)
            case "build": value = .string(plan.release.build)
            case "plan_hash": value = .string(plan.planHash)
            default: value = .string("fixture-\(key)")
            }
            return (key, value)
        })
    }

    private func fixture(
        testFlight: ReleasePlan.TestFlightIntent = .init(
            groups: [
                .init(id: "internal", audience: .internal, distribution: .automatic)
            ],
            betaReviewIntent: .none
        ),
        appStore: ReleasePlan.AppStoreIntent = .init(),
        sourceCommit: String = "0123456789abcdef0123456789abcdef01234567"
    ) throws -> (directory: URL, plan: URL, journal: URL) {
        let directory = URL(fileURLWithPath: "/private/tmp/run-cli-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let artifact = directory.appendingPathComponent("PellarSample.ipa")
        let plan = try ReleasePlanFactory.create(
            from: ReleasePlanDraft(
                createdAt: "2026-08-08T00:00:00Z",
                app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
                release: .init(marketingVersion: "1.8.0", build: "12"),
                build: .init(scheme: "PellarSample", configuration: "Release"),
                archive: .init(path: directory.appendingPathComponent("PellarSample.xcarchive").path),
                export: .init(
                    optionsPath: directory.appendingPathComponent("InputExportOptions.plist").path
                ),
                source: .init(
                    repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"),
                    commit: sourceCommit,
                    dirty: false
                ),
                artifact: .init(
                    path: artifact.path,
                    sourceCommit: sourceCommit,
                    bundleIdentifier: "com.example.SampleApp",
                    marketingVersion: "1.8.0",
                    build: "12"
                ),
                testFlight: testFlight,
                appStore: appStore
            )
        )
        let planURL = directory.appendingPathComponent("plan.json")
        try ReleasePlanFile.write(plan, to: planURL)
        return (directory, planURL, directory.appendingPathComponent("journal.jsonl"))
    }

    @Test("App Store release completion verifies beta, RC and final tags against the sealed source and reruns cleanly")
    func releaseTagWorkflow() async throws {
        let git = try TagFixture(worktreeName: "sample")
        defer { git.cleanup() }
        let source = try git.commit("Release source")
        let fixture = try fixture(appStore: .init(submission: .submit, releasePolicy: .automaticAfterApproval,
            readiness: .init(requiredLocales: ["en-US"])), sourceCommit: source)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let head = try git.commit("Later work")
        try git.push()
        try #require(head != source)
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let ipa = URL(fileURLWithPath: plan.artifact.path)
        try Data("synthetic IPA evidence".utf8).write(to: ipa)
        let artifactHash = try ArtifactHashing.sha256(of: ipa)
        let registry = fixture.directory.appendingPathComponent("registry")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let descriptor: JSONValue = .object([
            "schemaVersion": "pellar/1.0.0", "id": "sample", "repository": plan.source.repository.json,
            "xcode": .object(["kind": "project", "path": "PellarSample.xcodeproj", "scheme": .string(plan.build.scheme),
                "configuration": .string(plan.build.configuration)]),
            "expectedBundleIdentifier": .string(plan.app.bundleIdentifier), "expectedTeamID": "EXAMPLE123",
            "sourcePolicy": "AGENTS.md", "releaseEnabled": true, "crashSymbols": .null,
        ])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: descriptor), to: registry.appendingPathComponent("sample.json").path)
        let adapter = RunCompositionAdapter(plan: plan) { step, plan in
            Self.tagWorkflowEvidence(step, plan, artifactHash: artifactHash)
        }
        try await ASCOverrides.$environment.withValue([
            "HOME": fixture.directory.path, "PELLAR_CONFIG": fixture.directory.appendingPathComponent("config.json").path,
            "PELLAR_REGISTRY_DIR": registry.path, "PELLAR_CHECKOUTS_ROOT": git.root.path,
        ]) {
            try await ReleaseRunOverrides.$adapterFactory.withValue({ _, _ in try ReleaseAdapterSet([adapter]) }) {
                try await CompletionPlanCommand.$commandRunner.withValue(LocalReleaseGitRunner()) {
                    // Reconcile alone seals the review here, so Pellar never sent it: the milestones are outside Pellar.
                    let setup = await runReleaseCLI(["projects", "configure", "--project", "sample", "--section", "completion",
                        "--goal", "app-store", "--answer", "tag_scheme=prerelease_chain", "--answer", "outside_pellar=act",
                        "--answer", "github_release=disabled", "--answer", "permission=act", "--write", "--json"])
                    try #require(setup.exitCode == 0, Comment(rawValue: setup.stderr.joined()))
                    let paths = ["--plan", fixture.plan.path, "--journal", fixture.journal.path, "--json", "--non-interactive"]
                    let started = await runReleaseCLI(["run", "start"] + paths + ["--run-id", "11111111-2222-3333-4444-555555555555"])
                    try #require(started.exitCode == 0, Comment(rawValue: started.stderr.joined()))
                    let wanted: [(ReleasePlan.StepKind, String)] = [
                        (.distributeTestFlight, "v1.8.0-beta.1"), (.submitAppStoreReview, "v1.8.0-rc.1"), (.monitorAppStoreRelease, "v1.8.0"),
                    ]
                    let reconcile = ["run", "reconcile"] + paths + ["--project-directory", git.work,
                        "--project-path", git.work + "/PellarSample.xcodeproj"]
                    for (step, name) in wanted {
                        let end = try #require(plan.steps.firstIndex { $0.kind == step })
                        await adapter.markSatisfied(Array(plan.steps[...end]))
                        let result = await runReleaseCLI(reconcile)
                        let state = try result.envelope()
                        try #require(result.exitCode == 0, Comment(rawValue: result.stdout.joined()))
                        guard case .object(let data)? = state.data,
                              case .array(let command)? = data["completionCheck"] else {
                            Issue.record("Reached milestone omitted its completion command")
                            return
                        }
                        let pending = try await Self.tagWorkflowCompletion(command)
                        let writes = try #require(pending.first { $0["status"] == "ready" }?["commands"])
                        let commands = try JSONDecoder().decode([[String]].self, from: CanonicalJSON.data(for: writes))
                        #expect(commands.first?.suffix(2) == [name, source])
                        try git.execute(commands)
                        let verified = try await Self.tagWorkflowCompletion(command)
                        #expect(verified.filter { $0["kind"] == "tag" }.allSatisfy { $0["status"] == "done" && $0["commands"] == .array([]) })
                        #expect(try git.git(["rev-parse", "refs/tags/\(name)^{commit}"], in: git.remote) == source)
                    }
                    let before = try git.git(["show-ref", "--tags"], in: git.remote)
                    let replay = await runReleaseCLI(reconcile)
                    guard case .object(let data)? = try replay.envelope().data, case .object(let state)? = data["state"],
                          case .array(let command)? = data["completionCheck"] else {
                        Issue.record("Repeated release check omitted completion")
                        return
                    }
                    #expect(state["status"] == "completed")
                    let items = try await Self.tagWorkflowCompletion(command)
                    #expect(items.filter { $0["kind"] == "tag" }.count == 3)
                    #expect(items.allSatisfy { $0["commands"] == .array([]) })
                    #expect(try git.git(["show-ref", "--tags"], in: git.remote) == before)
                }
            }
        }
    }

    private static func tagWorkflowCompletion(_ command: [JSONValue]) async throws -> [[String: JSONValue]] {
        let arguments = try JSONDecoder().decode([String].self, from: CanonicalJSON.data(for: command))
        let result = await runReleaseCLI(Array(arguments.dropFirst()) + ["--json", "--non-interactive"])
        try #require(result.exitCode == 0, Comment(rawValue: result.stdout.joined()))
        guard case .object(let data)? = try result.envelope().data, let items = data["items"] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode([[String: JSONValue]].self, from: CanonicalJSON.data(for: items))
    }

    static func tagWorkflowEvidence(_ step: ReleasePlan.ReleaseStep, _ plan: ReleasePlan, artifactHash: String) -> [String: JSONValue] {
        var facts = evidence(for: step, plan: plan)
        let fingerprint = ReleaseArtifactFingerprint(path: plan.artifact.path, sha256: artifactHash,
            sourceCommit: plan.source.commit, bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion, build: plan.release.build, planHash: plan.planHash)
        if step.kind == .validateArtifact { return fingerprint.evidence }
        for (key, value) in ["build_upload_id": "upload-1", "remote_build_id": "build-1",
            "app_store_version_id": "version-1", "platform": plan.appStore.platform.rawValue,
            "release_type": plan.appStore.releasePolicy.ascReleaseType, "correlation_strength": "exact_build_upload_id",
            "remote_identity_kind": "build_upload", "processing_state": "VALID", "group_visibility": "visible",
            "testflight_terminal_step_id": "distribute-internal-testflight", "app_version_state": "PREPARE_FOR_SUBMISSION",
            "blocking_review_submission_observation": "none_blocking", "blocking_review_submission_id": "none",
            "review_submission_item_state": "READY_FOR_REVIEW", "review_approved_evidence": "exact_item_and_version_state",
            "submitted_date": "2026-08-08T00:00:00Z", "released_evidence": "exact_ready_for_distribution"] where facts[key] != nil {
            facts[key] = .string(value)
        }
        if step.kind == .monitorAppStoreReview { facts["remote_build_id"] = "build-1" }
        if step.kind == .monitorAppStoreRelease { facts["app_version_state"] = "READY_FOR_DISTRIBUTION" }
        if step.kind == .distributeTestFlight {
            facts["group_ids"] = .array(["internal"])
            facts["distribution_modes"] = .object(["internal": "automatic"])
        }
        if step.kind == .checkAppStoreReadiness {
            facts["build_upload_id"] = "upload-1"
            facts["readiness_blockers"] = .array([])
            facts["manual_gates"] = .array([])
        }
        return facts
    }

    private func invoke(
        _ arguments: [String],
        adapter: RunCompositionAdapter
    ) async throws -> RunCLIResult {
        let planIndex = try #require(arguments.firstIndex(of: "--plan"))
        let planURL = URL(fileURLWithPath: arguments[planIndex + 1])
        let plan = try ReleasePlanFile.readPlan(at: planURL)
        let directory = planURL.deletingLastPathComponent()
        let registry = directory.appendingPathComponent("registry")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let project: JSONValue = .object([
            "schemaVersion": "pellar/1.0.0", "id": "run-fixture", "repository": plan.source.repository.json,
            "xcode": .object(["kind": "project", "path": "PellarSample.xcodeproj",
                "scheme": .string(plan.build.scheme), "configuration": .string(plan.build.configuration)]),
            "expectedBundleIdentifier": .string(plan.app.bundleIdentifier), "expectedTeamID": "EXAMPLE123",
            "sourcePolicy": "AGENTS.md", "releaseEnabled": true, "crashSymbols": .null,
            "completion": .object(["githubRelease": "disabled"]),
        ])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: project), to: registry.appendingPathComponent("run-fixture.json").path)
        return await ASCOverrides.$environment.withValue([
            "HOME": directory.path, "PELLAR_CONFIG": directory.appendingPathComponent("config.json").path,
            "PELLAR_REGISTRY_DIR": registry.path,
        ]) {
            await ReleaseRunOverrides.$adapterFactory.withValue({ plan, _ in
                try ReleaseAdapterSet([adapter])
            }) {
                await runReleaseCLI(arguments)
            }
        }
    }

    @Test("TestFlight preview preserves verbatim copy and scopes one confirmation to one run")
    func testFlightDeliveryPreview() async throws {
        let copy = "检查计时器。\n第二行保留标点与换行。"
        let fixture = try fixture(testFlight: .init(
            groups: [.init(id: "external-exact", audience: .external, distribution: .manual)],
            betaReviewIntent: .submit,
            reviewNotes: "Use the supplied test account only.",
            reviewContact: .init(firstName: "Test", lastName: "Team", email: "review@example.com", phone: "+1-555-0100"),
            whatToTest: [.init(locale: "zh-Hans", text: copy)],
            reviewAccess: .init(demoAccountRequired: false)
        ))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let store = ReleaseJournalStore(url: fixture.journal)
        let journal = try store.start(plan: plan, runID: "11111111-2222-3333-4444-555555555555", at: Date())
        let result = await runReleaseCLI([
            "run", "authorization-template", "--plan", fixture.plan.path,
            "--journal", fixture.journal.path, "--json", "--non-interactive",
        ])
        let envelope = try result.envelope()
        #expect(result.exitCode == 0 && envelope.ok)
        guard case .object(let data)? = envelope.data,
              case .object(let template)? = data["authorizationTemplate"],
              case .object(let delivery)? = template["testFlightDelivery"],
              case .object(let scope)? = delivery["scope"],
              case .object(let intent)? = scope["testFlight"] else {
            Issue.record("missing structured delivery preview")
            return
        }
        #expect(delivery["available"] == .bool(true))
        #expect(delivery["acceptedAsAuthorization"] == .bool(false))
        #expect(scope["runID"] == .string(journal.runID))
        #expect(scope["planHash"] == .string(plan.planHash))
        #expect(intent["whatToTest"] == .array([.object(["locale": .string("zh-Hans"), "text": .string(copy)])]))
        let scopeHash = try CanonicalJSON.sha256(of: scope)
        #expect(delivery["scopeSHA256"] == .string(scopeHash))
        guard case .array(let actions)? = scope["actions"] else {
            Issue.record("missing delivery actions"); return
        }
        #expect(delivery["provisioningUpdates"] == .string(XcodeBuildExecutionAdapter.provisioningUpdatesDisclosure))
        #expect(actions.contains(.string("sync_beta_review_metadata")))
        #expect(actions.contains(.string("submit_beta_review")))
        #expect(actions.contains(.string("assign_beta_groups")))
        #expect(!actions.contains(.string("submit_app_store_review_flow")))
        #expect(try store.load(boundTo: plan).events.count == journal.events.count)

        let another = try ReleaseJournalStore(url: fixture.directory.appendingPathComponent("another.jsonl"))
            .start(plan: plan, runID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", at: Date())
        let anotherTemplate = try ReleaseAuthorizationTemplate.make(plan: plan, journal: another)
        guard case .object(let anotherDelivery)? = anotherTemplate["testFlightDelivery"] else {
            Issue.record("missing second preview"); return
        }
        #expect(anotherDelivery["scopeSHA256"] != delivery["scopeSHA256"])
    }

    @Test("delivery shortcut excludes App Store plans and unknown future actions")
    func testFlightPreviewCannotIncludeProduction() throws {
        let fixture = try fixture(appStore: .init(
            submission: .submit, platform: .iOS, releasePolicy: .manual,
            readiness: .init(requiredLocales: ["en-US"])
        ))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let journal = try ReleaseJournalStore(url: fixture.journal)
            .start(plan: plan, runID: "11111111-2222-3333-4444-555555555555", at: Date())
        let template = try ReleaseAuthorizationTemplate.make(plan: plan, journal: journal)
        guard case .object(let delivery)? = template["testFlightDelivery"] else {
            Issue.record("missing delivery availability"); return
        }
        #expect(delivery["available"] == .bool(false))
        #expect(delivery["scope"] == nil)

        let ordinary = try self.fixture()
        defer { try? FileManager.default.removeItem(at: ordinary.directory) }
        let ordinaryPlan = try ReleasePlanFile.readPlan(at: ordinary.plan)
        let ordinaryJournal = try ReleaseJournalStore(url: ordinary.journal)
            .start(plan: ordinaryPlan, runID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", at: Date())
        let unknown = try TestFlightDeliveryPreview.make(
            plan: ordinaryPlan, journal: ordinaryJournal,
            authorizations: [.object(["action": .string("future_unreviewed_effect")])]
        )
        #expect(unknown["available"] == .bool(false))
    }

    @Test("start and status return one stable machine-state envelope")
    func startStatus() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let runID = "11111111-2222-3333-4444-555555555555"
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        #expect(!FileManager.default.fileExists(atPath: plan.artifact.path))

        let started = await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--run-id", runID, "--json", "--non-interactive",
        ])
        #expect(started.exitCode == 0)
        #expect(started.stdout.count == 1)
        #expect(started.stderr.isEmpty)
        let startEnvelope = try started.envelope()
        #expect(startEnvelope.command == "pellar run start")
        guard case .object(let data)? = startEnvelope.data,
            case .object(let state)? = data["state"]
        else {
            Issue.record("expected data.state object")
            return
        }
        #expect(state["runID"] == .string(runID))
        #expect(state["schemaVersion"] == .string("pellar/2.0.0"))
        #expect(state["status"] == .string("ready"))
        #expect(state["nextAction"] == .string("reconcile"))
        #expect(state["currentStepID"] == .string("archive"))
        #expect(state["journalEventCount"] == .int(1))
        #expect(state["retryAfterSeconds"] == .null)
        #expect(state["recoverySuggestion"] == .null)
        #expect(state["evidence"] == .object([:]))
        #expect(state["latestEvidence"] == .object([:]))

        let beforeStatus = try Data(contentsOf: fixture.journal)
        let status = await runReleaseCLI([
            "run", "status", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--json",
        ])
        #expect(status.exitCode == 0)
        #expect(try status.envelope().command == "pellar run status")
        #expect(try Data(contentsOf: fixture.journal) == beforeStatus)

        let replay = await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--run-id", runID, "--json",
        ])
        #expect(replay.exitCode == 0)
        #expect(try Data(contentsOf: fixture.journal) == beforeStatus)
    }

    @Test("missing journal is configuration error while truncated journal is integrity error")
    func invalidJournal() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let missing = await runReleaseCLI([
            "run", "status", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--json",
        ])
        #expect(missing.exitCode == 78)
        #expect(try missing.envelope().command == "pellar run status")
        #expect(try missing.envelope().error?.code == "configuration_error")

        let runID = "11111111-2222-3333-4444-555555555555"
        #expect(
            await runReleaseCLI([
                "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
                "--run-id", runID, "--json",
            ]).exitCode == 0
        )
        var bytes = try Data(contentsOf: fixture.journal)
        bytes.removeLast()
        try bytes.write(to: fixture.journal)
        let original = try Data(contentsOf: fixture.journal)

        let truncated = await runReleaseCLI([
            "run", "status", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--json",
        ])
        #expect(truncated.exitCode == 81)
        #expect(try truncated.envelope().error?.code == "integrity_error")
        #expect(try Data(contentsOf: fixture.journal) == original)
    }

    @Test("run start records intent before the future IPA exists")
    func futureArtifact() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        #expect(!FileManager.default.fileExists(atPath: plan.artifact.path))

        let result = await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--json",
        ])
        #expect(result.exitCode == 0)
        #expect(try result.envelope().error == nil)
        #expect(FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(!FileManager.default.fileExists(atPath: plan.artifact.path))
    }

    @Test("export recovery refuses an unexecuted run and preserves its journal")
    func recoveryRequiresExactSuccessfulAttempt() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        try ReleaseJournalStore(url: fixture.journal).start(plan: plan, runID: "11111111-2222-3333-4444-555555555555", at: Date())
        let before = try Data(contentsOf: fixture.journal)
        let result = await runReleaseCLI([
            "run", "recover-export", "--plan", fixture.plan.path,
            "--journal", fixture.journal.path, "--json", "--non-interactive",
        ])
        #expect(result.exitCode != 0)
        #expect(try result.envelope().ok == false)
        #expect(try Data(contentsOf: fixture.journal) == before)
        #expect(!FileManager.default.fileExists(atPath: plan.artifact.path))
    }

    @Test("copy recovery accepts only an unresolved original intent and current grant", arguments: ["valid", "accepted", "attempt", "grant", "expiry", "succeeded", "deferred", "expiry-extension", "authorized-at-drift", "cancelled", "cancelled-before-write", "cancelled-after-write", "corrupt-after-write", "append-write-failure", "complete"])
    func copyRecoveryRequiresOriginalIntent(_ fault: String) async throws {
        let fixture = try fixture(testFlight: .init(groups: [], betaReviewIntent: .submit,
            reviewNotes: "Review this build.",
            reviewContact: .init(firstName: "PellarSample", lastName: "Team", email: "release@example.com", phone: "+1-555-0100"),
            whatToTest: [.init(locale: "en-US", text: "Exercise release flow.")],
            reviewAccess: .init(demoAccountRequired: false)))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let store = ReleaseJournalStore(url: fixture.journal)
        let now = Date(), formatter = ISO8601DateFormatter()
        let runID = "11111111-2222-3333-4444-555555555555"
        try store.start(plan: plan, runID: runID, at: now)
        try Data("fixture ipa".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = ReleaseArtifactFingerprint(path: plan.artifact.path, sha256: try ArtifactHashing.sha256(of: URL(fileURLWithPath: plan.artifact.path)),
            sourceCommit: plan.source.commit, bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion, build: plan.release.build, planHash: plan.planHash)
        for step in plan.steps.prefix(5) {
            let evidence: [String: JSONValue]
            switch step.kind {
            case .archive: evidence = ["execution_path": .string("clean_build"), "source_commit": .string(plan.source.commit), "plan_hash": .string(plan.planHash)]
            case .export: evidence = ["execution_path": .string("clean_build"), "artifact_path": .string(plan.artifact.path), "plan_hash": .string(plan.planHash)]
            case .validateArtifact: evidence = fingerprint.evidence
            case .upload: evidence = ["build_upload_id": .string("upload-1"), "correlation_strength": .string("exact_build_upload_id"), "remote_identity_kind": .string("build_upload")]
            case .waitForBuildProcessing: evidence = ["build_upload_id": .string("upload-1"), "remote_build_id": .string("build-1"), "processing_state": .string("VALID"), "observed_at": .string(formatter.string(from: now))]
            default: throw OpsError(code: .internalError, message: "Unexpected fixture predecessor.")
            }
            try store.append(.init(kind: .stepSucceeded, stepID: step.id, evidence: evidence), boundTo: plan, at: now)
        }
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let expires = now.addingTimeInterval(["expiry", "expiry-extension"].contains(fault) ? -1 : 3600)
        var artifact = ReleaseAuthorizationArtifact(planHash: plan.planHash, runID: runID, authorizations: [.init(
            authorizationID: "original-metadata-grant", action: .syncBetaReviewMetadata, stepIDs: [step.id],
            confirmationText: "Confirm this exact TestFlight metadata copy.",
            authorizedAt: formatter.string(from: now.addingTimeInterval(-3600)), expiresAt: formatter.string(from: expires),
            binding: .init(buildUploadID: "upload-1", buildID: "build-1", targetIDs: [plan.app.id, "build-1"].sorted(), metadataSHA256: try CanonicalJSON.sha256(of: plan.testFlight)))])
        let prior = try store.load(boundTo: plan)
        var bundle = try ReleaseAuthorizationBundle.validated(artifact: artifact, plan: plan, journalEvents: prior.events, now: { now.addingTimeInterval(-60) })
        let decision = bundle.authorize(plan: plan, step: step, artifactFingerprint: prior.artifactFingerprint, journalEvents: prior.events)
        #expect(decision.allowed)
        var intent = decision.authorizationEvidence
        intent["_ops_signing_identity"] = .null
        intent["authorization_id"] = .string(artifact.authorizations[0].authorizationID)
        intent["replaySafety"] = .string("observe_only_after_ambiguous_write")
        let copyScope: [String: JSONValue] = [
            "detail_id": .string("detail-1"),
            "targets": .object(["build_upload_id": .string("upload-1"), "build_id": .string("build-1"),
                "detail_id": .string("detail-1"), "locales": .object(["en-US": .string("what-1")]),
                "descriptions": .object(["description-1": .string(try CanonicalJSON.sha256(of: ["en-US", "Sample beta."]))]),
                "review": .string("none_ready")]),
            "values": .object(["en-US": .string(try CanonicalJSON.sha256(of: Optional("")))]),
        ]
        intent["_ops_initial_observation"] = .object(["beta_copy_scope": .object(copyScope)])
        if fault == "grant" { intent["authorization_id"] = .string("another-grant") }
        let attempt = "2aecdc66-134b-42d5-94de-01d6550181e6"
        try store.append(.init(kind: .applyStarted, stepID: step.id, attemptID: attempt, evidence: intent), boundTo: plan, at: now)
        if fault == "accepted" {
            try store.append(.init(kind: .applyAccepted, stepID: step.id, attemptID: attempt), boundTo: plan, at: now)
        } else if fault == "succeeded" {
            try store.append(.init(kind: .stepSucceeded, stepID: step.id, evidence: [
                "build_upload_id": .string("upload-1"), "remote_build_id": .string("build-1"),
                "planned_review_metadata_hash": .string(try CanonicalJSON.sha256(of: plan.testFlight)),
                "review_metadata_observation": .string("nonsecret_fields_matched"),
            ]), boundTo: plan, at: now)
        } else if fault == "deferred" {
            try store.append(.init(kind: .stepWaiting, stepID: step.id, attemptID: attempt,
                retryAfterSeconds: 30), boundTo: plan, at: now)
        }
        try store.append(.init(kind: .stepUnknown, stepID: step.id, evidence: ["attempt_id": .string(attempt)], recoverySuggestion: "Inspect exact pending intent."), boundTo: plan, at: now)
        if fault == "cancelled" {
            try store.append(.init(kind: .runCancelled, stepID: step.id, attemptID: attempt), boundTo: plan, at: now)
        }
        if ["expiry-extension", "authorized-at-drift"].contains(fault) {
            let original = artifact.authorizations[0]
            artifact = ReleaseAuthorizationArtifact(planHash: plan.planHash, runID: runID, authorizations: [.init(
                authorizationID: original.authorizationID, action: original.action, stepIDs: original.stepIDs,
                confirmationText: original.confirmationText,
                authorizedAt: fault == "authorized-at-drift" ? formatter.string(from: now.addingTimeInterval(-1800)) : original.authorizedAt,
                expiresAt: fault == "expiry-extension" ? formatter.string(from: now.addingTimeInterval(3600)) : original.expiresAt,
                binding: original.binding)])
            bundle = try ReleaseAuthorizationBundle.validated(artifact: artifact, plan: plan,
                journalEvents: store.load(boundTo: plan).events, now: { now })
        }
        let authURL = fixture.directory.appendingPathComponent("copy-auth.json")
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: artifact), to: authURL.path)
        let before = try Data(contentsOf: fixture.journal)
        if ["cancelled-before-write", "cancelled-after-write", "corrupt-after-write", "append-write-failure", "complete"].contains(fault) {
            let transport = RecoveryInterruptionTransport(plan: plan, shouldInterrupt: { request in
                if fault == "complete" { return false }
                if fault == "cancelled-before-write" {
                    guard request.method == "GET", let journal = try? store.load(boundTo: plan) else { return false }
                    return journal.events.last?.kind == .applyStarted
                        && journal.events.filter { $0.kind == .applyStarted && $0.stepID == step.id }.count == 2
                }
                return request.method == "PATCH"
            }) {
                if fault == "corrupt-after-write" {
                    try Data("corrupted journal\n".utf8).write(to: store.url)
                } else if fault == "append-write-failure" {
                    let lockURL = store.url.appendingPathExtension("lock")
                    try FileManager.default.removeItem(at: lockURL)
                    try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: false)
                } else {
                    try store.append(.init(kind: .runCancelled, stepID: step.id, attemptID: attempt), boundTo: plan, at: now)
                }
                return try Data(contentsOf: store.url)
            }
            let result = await ASCOverrides.$environment.withValue(["HOME": fixture.directory.path,
                "PELLAR_CONFIG": fixture.directory.appendingPathComponent("isolated-config.json").path]) {
                await ASCOverrides.$transport.withValue(transport) {
                await runReleaseCLI(["run", "recover-beta-copy", "--plan", fixture.plan.path,
                    "--journal", fixture.journal.path, "--authorization", authURL.path,
                    "--attempt-id", attempt, "--json", "--non-interactive"])
                }
            }
            let recorded = transport.recorded()
            let patchCount = fault == "cancelled-before-write" ? 0 : 1
            if fault == "complete" {
                #expect(result.exitCode == 0)
                #expect(recorded.requests.filter { $0.method == "PATCH" }.count == 1)
                #expect(recorded.requests.filter { $0.method == "POST" }.isEmpty)
                let events = try store.load(boundTo: plan).events.filter { $0.stepID == step.id }
                #expect(events.last?.kind == .stepSucceeded)
                #expect(Set(events.filter { $0.kind == .applyStarted }.compactMap(\.attemptID)) == [attempt])
                return
            }
            #expect(result.exitCode != 0)
            let cancellation = fault.hasPrefix("cancelled-")
            #expect(try result.envelope().error?.code == (cancellation ? "interaction_required" : "integrity_error"))
            #expect(recorded.requests.filter { $0.method != "GET" }.count == patchCount)
            #expect(try Data(contentsOf: store.url) == recorded.cancellationBytes)
            if cancellation {
                #expect(ReleaseMachineProjection.state(for: plan, journal: try store.load(boundTo: plan)).status == .cancelled)
            } else if fault == "append-write-failure" {
                #expect(try Data(contentsOf: store.url) == recorded.cancellationBytes)
                #expect(ReleaseMachineProjection.state(for: plan, journal: try store.load(boundTo: plan)).status == .unknown)
            }
            return
        }
        if ["valid", "accepted", "succeeded", "deferred", "expiry-extension", "authorized-at-drift", "cancelled"].contains(fault) {
            let loaded = try store.load(boundTo: plan)
            let started = try #require(loaded.events.last { $0.kind == .applyStarted })
            if ["valid", "accepted"].contains(fault) {
                try RunRecoverBetaCopyCommand.validateOriginalGrant(bundle: bundle, plan: plan,
                    step: step, journal: loaded, intent: started, now: now)
            } else {
                #expect(throws: OpsError.self) {
                    try RunRecoverBetaCopyCommand.validateOriginalGrant(bundle: bundle, plan: plan,
                        step: step, journal: loaded, intent: started, now: now)
                }
            }
            #expect(try Data(contentsOf: fixture.journal) == before)
            return
        }
        let result = await runReleaseCLI(["run", "recover-beta-copy", "--plan", fixture.plan.path,
            "--journal", fixture.journal.path, "--authorization", authURL.path,
            "--attempt-id", fault == "attempt" ? "11111111-2222-3333-4444-555555555555" : attempt,
            "--json", "--non-interactive"])
        #expect(result.exitCode != 0)
        #expect(try Data(contentsOf: fixture.journal) == before)
    }

    @Test("public reconcile is observe-only even without an authorization artifact")
    func publicReconcileNeverApplies() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        #expect(await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--json",
        ]).exitCode == 0)
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let adapter = RunCompositionAdapter(plan: plan)

        let result = try await invoke([
            "run", "reconcile", "--plan", fixture.plan.path,
            "--journal", fixture.journal.path,
            "--project-directory", fixture.directory.path,
            "--json", "--non-interactive",
        ], adapter: adapter)

        #expect(result.exitCode == 0)
        #expect(result.stdout.count == 1)
        #expect(try result.envelope().command == "pellar run reconcile")
        let counts = await adapter.counts()
        #expect(counts.observes > 0)
        #expect(counts.applies.isEmpty)
        let journal = try ReleaseJournalStore(url: fixture.journal).load(boundTo: plan)
        #expect(!journal.events.contains(where: { $0.kind == .applyStarted }))
    }

    @Test("public resume without an artifact fails closed before apply")
    func publicResumeWithoutAuthorization() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        #expect(await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--json",
        ]).exitCode == 0)
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let adapter = RunCompositionAdapter(plan: plan)

        let result = try await invoke([
            "run", "resume", "--plan", fixture.plan.path,
            "--journal", fixture.journal.path,
            "--project-directory", fixture.directory.path,
            "--json", "--non-interactive",
        ], adapter: adapter)

        #expect(result.exitCode == 0)
        #expect(result.stdout.count == 1)
        let envelope = try result.envelope()
        guard case .object(let data)? = envelope.data,
              case .object(let state)? = data["state"] else {
            Issue.record("expected machine state")
            return
        }
        #expect(state["nextAction"] == .string("require_user_action"))
        #expect((await adapter.counts()).applies.isEmpty)
    }

    @Test("public resume routes the exact grant and requires the reviewed attempt after an archive failure", arguments: [false, true])
    func publicResumeExactAuthorization(retry: Bool) async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        #expect(await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--json",
        ]).exitCode == 0)
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let archive = try #require(plan.steps.first(where: { $0.kind == .archive }))
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try ReleaseJournalStore(url: fixture.journal).load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: "archive-auth-1",
                action: .archive,
                stepIDs: [archive.id],
                confirmationText: "Archive this exact source; do not export or upload. Confirm?",
                authorizedAt: "2020-01-01T00:00:00Z",
                expiresAt: "2099-01-01T00:00:00Z"
            )]
        )
        let authorizationURL = fixture.directory.appendingPathComponent("authorization.json")
        try CanonicalJSON.data(for: artifact).write(to: authorizationURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: authorizationURL.path
        )
        let adapter = RunCompositionAdapter(plan: plan, failFirstArchive: retry)

        let arguments = [
            "run", "resume", "--plan", fixture.plan.path,
            "--journal", fixture.journal.path,
            "--authorization", authorizationURL.path,
            "--project-directory", fixture.directory.path,
            "--json", "--non-interactive",
        ]
        let result = try await invoke(arguments, adapter: adapter)

        #expect(result.exitCode == 0)
        #expect(result.stdout.count == 1)
        #expect((await adapter.counts()).applies == [archive.id])
        let started = try #require(
            try ReleaseJournalStore(url: fixture.journal).load(boundTo: plan).events.first(where: {
                $0.kind == .applyStarted && $0.stepID == archive.id
            })
        )
        #expect(started.evidence["authorization_id"] == .string("archive-auth-1"))
        if retry {
            let attemptID = try #require(started.attemptID)
            #expect(try await invoke(arguments, adapter: adapter).exitCode == 0)
            #expect((await adapter.counts()).applies == [archive.id])
            let resumed = try await invoke(arguments + ["--reviewed-archive-attempt", attemptID], adapter: adapter)
            #expect(resumed.exitCode == 0)
            #expect((await adapter.counts()).applies == [archive.id, archive.id])
        }
    }

    @Test("release accepts archive review only for resume")
    func archiveReviewReleaseOption() async throws {
        let attemptID = "3ca47abd-7f26-45bc-b499-10bef9236b07"
        let option = ["--project", "sample", "--reviewed-archive-attempt", attemptID]
        let resume = try ReleaseIntentCommand.parse(option + ["--stage", "resume"])
        #expect(resume.reviewedArchiveAttemptID == attemptID)
        let rejected = await runReleaseCLI(["release"] + option + ["--stage", "status", "--json"])
        #expect(try rejected.envelope().error?.code == "usage_error")
    }

    @Test("authorization-validate accepts --journal and uses real journal state")
    func authorizationValidateAcceptsJournal() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
            "--json", "--non-interactive",
        ])
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let archive = try #require(plan.steps.first(where: { $0.kind == .archive }))
        let url = fixture.directory.appendingPathComponent("journal-authorization.json")
        try CanonicalJSON.data(for: ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try ReleaseJournalStore(url: fixture.journal).load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: "archive-auth-journal",
                action: .archive,
                stepIDs: [archive.id],
                confirmationText: "Archive this exact source. Confirm?",
                authorizedAt: "2020-01-01T00:00:00Z",
                expiresAt: "2099-01-01T00:00:00Z"
            )]
        )).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        // The option was rejected outright before, so the strengthened
        // validation path had no way to be exercised at all.
        let withJournal = await runReleaseCLI([
            "run", "authorization-validate", "--plan", fixture.plan.path,
            "--journal", fixture.journal.path,
            "--authorization", url.path, "--json", "--non-interactive",
        ])
        #expect(withJournal.exitCode == 0)

        // A journal that is not the plan's own ledger must fail rather than be
        // silently ignored, which is what proves the argument is threaded.
        let foreign = fixture.directory.appendingPathComponent("foreign.jsonl")
        try Data("{\"not\":\"a journal\"}\n".utf8).write(to: foreign)
        let bad = await runReleaseCLI([
            "run", "authorization-validate", "--plan", fixture.plan.path,
            "--journal", foreign.path,
            "--authorization", url.path, "--json", "--non-interactive",
        ])
        #expect(bad.exitCode != 0)
    }

    @Test("authorization validate is a strict standalone preflight")
    func authorizationValidate() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = await runReleaseCLI(["run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path, "--json"])
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let archive = try #require(plan.steps.first(where: { $0.kind == .archive }))
        let confirmation = "Archive this exact source; do not export or upload. Confirm?"
        let url = fixture.directory.appendingPathComponent("authorization.json")
        try CanonicalJSON.data(for: ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try ReleaseJournalStore(url: fixture.journal).load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: "archive-auth-validate",
                action: .archive,
                stepIDs: [archive.id],
                confirmationText: confirmation,
                authorizedAt: "2020-01-01T00:00:00Z",
                expiresAt: "2099-01-01T00:00:00Z"
            )]
        )).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        let result = await runReleaseCLI([
            "run", "authorization-validate", "--plan", fixture.plan.path,
            "--authorization", url.path, "--journal", fixture.journal.path, "--json", "--non-interactive",
        ])

        #expect(result.exitCode == 0)
        #expect(result.stdout.count == 1)
        let envelope = try result.envelope()
        #expect(envelope.command == "pellar run authorization-validate")
        guard case .object(let data)? = envelope.data,
              case .array(let summaries)? = data["authorizations"],
              case .object(let summary)? = summaries.first
        else { Issue.record("missing authorization summaries"); return }
        #expect(summary["authorizationID"] == .string("archive-auth-validate"))
        #expect(summary["confirmationSHA256"] == .string(try CanonicalJSON.sha256(of: confirmation)))
        #expect(!EnvelopeEncoding.encode(envelope).contains(confirmation))
    }

    @Test("authorization template uses sealed success evidence after latest evidence is cleared")
    func authorizationTemplateUsesSealedEvidence() throws {
        let fixture = try fixture(testFlight: .init(
            groups: [
                .init(id: "external", audience: .external, distribution: .manual)
            ],
            betaReviewIntent: .submit,
            reviewNotes: "Review this release candidate.",
            reviewContact: .init(
                firstName: "PellarSample", lastName: "Team",
                email: "release@example.com", phone: "+1-555-0100"
            ),
            whatToTest: [.init(locale: "en-US", text: "Exercise release flow.")],
            reviewAccess: .init(demoAccountRequired: false)
        ))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let store = ReleaseJournalStore(url: fixture.journal)
        let date = ISO8601DateFormatter().date(from: "2026-08-08T00:00:00Z")!
        _ = try store.start(
            plan: plan,
            runID: "11111111-2222-3333-4444-555555555555",
            at: date
        )
        let fingerprint = ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: String(repeating: "a", count: 64),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )
        for step in plan.steps.prefix(5) {
            let evidence: [String: JSONValue]
            switch step.kind {
            case .archive:
                evidence = [
                    "execution_path": .string("clean_build"),
                    "source_commit": .string(plan.source.commit),
                    "plan_hash": .string(plan.planHash),
                ]
            case .export:
                evidence = [
                    "execution_path": .string("clean_build"),
                    "artifact_path": .string(plan.artifact.path),
                    "plan_hash": .string(plan.planHash),
                ]
            case .validateArtifact:
                evidence = fingerprint.evidence
            case .upload:
                evidence = [
                    "build_upload_id": .string("upload-1"),
                    "correlation_strength": .string("exact_build_upload_id"),
                    "remote_identity_kind": .string("build_upload"),
                ]
            case .waitForBuildProcessing:
                evidence = [
                    "build_upload_id": .string("upload-1"),
                    "remote_build_id": .string("build-1"),
                    "processing_state": .string("VALID"),
                    "observed_at": .string("2026-08-08T00:00:00Z"),
                ]
            default:
                Issue.record("unexpected fixture step \(step.id)")
                return
            }
            _ = try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                boundTo: plan,
                at: date
            )
        }
        let journal = try store.load(boundTo: plan)
        let state = ReleaseMachineProjection.state(for: plan, journal: journal)
        #expect(state.latestEvidence["wait-for-build-processing"] == nil)

        let template = try ReleaseAuthorizationTemplate.make(plan: plan, journal: journal)
        guard case .array(let entries)? = template["authorizations"],
              case .object(let assignment)? = entries.first(where: {
                  guard case .object(let value) = $0 else { return false }
                  return value["action"] == .string("assign_beta_groups")
              }),
              case .object(let binding)? = assignment["knownBinding"]
        else {
            Issue.record("missing TestFlight authorization template entry")
            return
        }
        #expect(binding["buildUploadID"] == .string("upload-1"))
        #expect(binding["buildID"] == .string("build-1"))
    }

    @Test("build and TestFlight milestones appear only when the project's tag scheme declares them")
    func declaredBuildAndTestFlightMilestones() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let store = ReleaseJournalStore(url: fixture.journal)
        let date = ISO8601DateFormatter().date(from: "2026-08-08T00:00:00Z")!
        _ = try store.start(plan: plan, runID: "11111111-2222-3333-4444-555555555555", at: date)
        let fingerprint = ReleaseArtifactFingerprint(
            path: plan.artifact.path, sha256: String(repeating: "a", count: 64), sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier, marketingVersion: plan.release.marketingVersion,
            build: plan.release.build, planHash: plan.planHash)
        let repository = try RepositoryIdentity(host: "github.com", path: "example-owner/sample")
        func tasks(_ milestones: Set<ReleaseAgentTask.Milestone>) throws -> [ReleaseAgentTask] {
            ReleaseAgentTasks.derive(plan: plan, journal: try store.load(boundTo: plan), binding: .init(
                project: "sample", repository: repository, rulesFile: "AGENTS.md",
                followUp: .init(testflightDistributed: .act, released: .act), tagPolicyDeclared: true, tagMilestones: milestones))
        }
        let all: Set<ReleaseAgentTask.Milestone> = [.buildProcessed, .testflightDistributed, .submittedForReview, .released]
        for step in plan.steps {
            let evidence: [String: JSONValue]
            switch step.kind {
            case .archive:
                evidence = ["execution_path": .string("clean_build"), "source_commit": .string(plan.source.commit), "plan_hash": .string(plan.planHash)]
            case .export:
                evidence = ["execution_path": .string("clean_build"), "artifact_path": .string(plan.artifact.path), "plan_hash": .string(plan.planHash)]
            case .validateArtifact:
                evidence = fingerprint.evidence
            case .upload:
                evidence = ["build_upload_id": .string("upload-1"), "correlation_strength": .string("exact_build_upload_id"),
                            "remote_identity_kind": .string("build_upload")]
                #expect(try tasks(all).isEmpty)
            case .waitForBuildProcessing:
                evidence = ["build_upload_id": .string("upload-1"), "remote_build_id": .string("build-1"),
                            "processing_state": .string("VALID"), "observed_at": .string("2026-08-08T00:00:00Z")]
            case .distributeTestFlight:
                #expect(try tasks(all).map(\.milestone) == [.buildProcessed])
                evidence = ["build_upload_id": .string("upload-1"), "remote_build_id": .string("build-1"),
                            "group_ids": .array([.string("internal")]), "group_visibility": .string("visible"),
                            "distribution_modes": .object(["internal": .string("automatic")])]
            default:
                Issue.record("unexpected step \(step.id)")
                return
            }
            _ = try store.append(.init(kind: .stepSucceeded, stepID: step.id, evidence: evidence), boundTo: plan, at: date)
        }
        let derived = try tasks(all)
        #expect(derived.map(\.milestone) == [.buildProcessed, .testflightDistributed])
        #expect(derived.map(\.stepID) == ["wait-for-build-processing", "distribute-internal-testflight"])
        #expect(derived.allSatisfy { $0.channel == "testflight" && $0.appleTimestamp == nil && $0.appleTimestampSource == "not_recorded" })
        #expect(derived.map(\.followUp.permission) == [.reportOnly, .act])
        #expect(try tasks([.submittedForReview, .released]).isEmpty)
        #expect(try tasks([.testflightDistributed]).map(\.milestone) == [.testflightDistributed])
    }

    @Test("App Store authorization template uses the observed review submission baseline")
    func authorizationTemplateUsesObservedSubmissionBaseline() throws {
        let fixture = try fixture(appStore: .init(submission: .submit))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let store = ReleaseJournalStore(url: fixture.journal)
        let date = ISO8601DateFormatter().date(from: "2026-08-08T00:00:00Z")!
        _ = try store.start(
            plan: plan,
            runID: "11111111-2222-3333-4444-555555555555",
            at: date
        )
        let create = try #require(plan.steps.first {
            $0.kind == .createAppStoreReviewSubmission
        })
        let fingerprint = ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: String(repeating: "a", count: 64),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )
        for predecessor in plan.steps.prefix(while: { $0.id != create.id }) {
            let evidence: [String: JSONValue]
            switch predecessor.kind {
            case .archive:
                evidence = [
                    "execution_path": .string("clean_build"),
                    "source_commit": .string(plan.source.commit),
                    "plan_hash": .string(plan.planHash),
                ]
            case .export:
                evidence = [
                    "execution_path": .string("clean_build"),
                    "artifact_path": .string(plan.artifact.path),
                    "plan_hash": .string(plan.planHash),
                ]
            case .validateArtifact:
                evidence = fingerprint.evidence
            case .upload:
                evidence = [
                    "build_upload_id": .string("upload-1"),
                    "correlation_strength": .string("exact_build_upload_id"),
                    "remote_identity_kind": .string("build_upload"),
                ]
            case .waitForBuildProcessing:
                evidence = [
                    "build_upload_id": .string("upload-1"),
                    "remote_build_id": .string("build-1"),
                    "processing_state": .string("VALID"),
                    "observed_at": .string("2026-08-08T00:00:00Z"),
                ]
            case .distributeTestFlight:
                evidence = [
                    "build_upload_id": .string("upload-1"),
                    "remote_build_id": .string("build-1"),
                    "group_ids": .array([.string("internal")]),
                    "group_visibility": .string("visible"),
                    "distribution_modes": .object(["internal": .string("automatic")]),
                ]
            case .checkAppStoreReadiness:
                evidence = [
                    "app_store_version_id": .string("version-1"),
                    "build_upload_id": .string("upload-1"),
                    "remote_build_id": .string("build-1"),
                    "platform": .string("IOS"),
                    "marketing_version": .string(plan.release.marketingVersion),
                    "app_version_state": .string("PREPARE_FOR_SUBMISSION"),
                    "release_type": .string("MANUAL"),
                    "phased_release_state": .string("DISABLED_BY_PLAN"),
                    "readiness_snapshot_hash": .string(String(repeating: "b", count: 64)),
                    "readiness_blockers": .array([]),
                    "manual_gates": .array([]),
                    "testflight_terminal_step_id": .string("distribute-internal-testflight"),
                    "testflight_terminal_evidence_hash": .string(String(repeating: "c", count: 64)),
                ]
            case .cancelBlockingReviewSubmission:
                evidence = [
                    "app_store_version_id": .string("version-1"),
                    "blocking_review_submission_id": .string("none"),
                    "blocking_review_submission_observation": .string("none_blocking"),
                ]
            default:
                Issue.record("unexpected predecessor \(predecessor.id)")
                return
            }
            _ = try store.append(
                .init(kind: .stepSucceeded, stepID: predecessor.id, evidence: evidence),
                boundTo: plan,
                at: date
            )
        }
        _ = try store.append(
            .init(
                kind: .stepObserved,
                stepID: create.id,
                evidence: [
                    "baseline_review_submission_ids": .array([
                        .string("historical-1"), .string("historical-2")
                    ])
                ],
                message: "Exact baseline observed."
            ),
            boundTo: plan,
            at: date
        )

        let template = try ReleaseAuthorizationTemplate.make(
            plan: plan,
            journal: try store.load(boundTo: plan)
        )
        guard case .array(let entries)? = template["authorizations"],
              case .object(let submission)? = entries.first(where: {
                  guard case .object(let value) = $0 else { return false }
                  return value["action"] == .string("submit_app_store_review_flow")
              }),
              case .object(let binding)? = submission["knownBinding"]
        else {
            Issue.record("missing App Store submission authorization template entry")
            return
        }
        #expect(binding["baselineReviewSubmissionIDs"] == .array([
            .string("historical-1"), .string("historical-2")
        ]))
    }


    @Test("upload authorization template binds the Xcode export reservation")
    func authorizationTemplateBindsXcodeExportReservation() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let store = ReleaseJournalStore(url: fixture.journal)
        let date = ISO8601DateFormatter().date(from: "2026-08-08T00:00:00Z")!
        _ = try store.start(
            plan: plan,
            runID: "11111111-2222-3333-4444-555555555555",
            at: date
        )
        let fingerprint = ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: String(repeating: "a", count: 64),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )
        let reservationID = "xcode-export-reservation"
        for step in plan.steps.prefix(3) {
            let evidence: [String: JSONValue]
            switch step.kind {
            case .archive:
                evidence = [
                    "execution_path": .string("clean_build"),
                    "source_commit": .string(plan.source.commit),
                    "plan_hash": .string(plan.planHash),
                ]
            case .export:
                evidence = [
                    "execution_path": .string("clean_build"),
                    "artifact_path": .string(plan.artifact.path),
                    "plan_hash": .string(plan.planHash),
                    "xcode_export_build_upload_id": .string(reservationID),
                ]
            case .validateArtifact:
                var value = fingerprint.evidence
                value["xcode_export_build_upload_id"] = .string(reservationID)
                evidence = value
            default:
                Issue.record("unexpected fixture step \(step.id)")
                return
            }
            _ = try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                boundTo: plan,
                at: date
            )
        }
        let template = try ReleaseAuthorizationTemplate.make(
            plan: plan, journal: try store.load(boundTo: plan)
        )
        guard case .array(let entries)? = template["authorizations"],
              case .object(let upload)? = entries.first(where: {
                  guard case .object(let value) = $0 else { return false }
                  return value["action"] == .string("upload")
              }),
              case .object(let binding)? = upload["knownBinding"],
              case .array(let required)? = upload["requiredReviewFields"] else {
            Issue.record("missing upload authorization template entry")
            return
        }
        #expect(binding["artifactSHA256"] == .string(fingerprint.sha256))
        #expect(binding["adoptExistingBuildUploadID"] == .string(reservationID))
        #expect(required.contains(.string("binding.adoptExistingBuildUploadID")))
    }
}

private actor ResumeSourceRunner: CommandRunning {
    let status: String
    let head: String
    private(set) var calls: [[String]] = []
    init(status: String, head: String = "0123456789abcdef0123456789abcdef01234567") {
        self.status = status; self.head = head
    }
    func run(_ spec: CommandSpec) async -> CommandResult {
        calls.append(spec.arguments)
        let output: String
        if spec.arguments.contains("remote") { output = "https://github.com/example-owner/sample.git" }
        else if spec.arguments.contains("status") { output = status }
        else { output = head }
        return .init(standardOutput: output, exitCode: 0, durationMilliseconds: 1, terminationReason: .exited)
    }
}

extension RunCommandTests {
    private func archiveGrant(
        fixture: (directory: URL, plan: URL, journal: URL)
    ) throws -> (URL, ReleasePlan.ReleaseStep) {
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let archive = try #require(plan.steps.first(where: { $0.kind == .archive }))
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try ReleaseJournalStore(url: fixture.journal).load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: "archive-auth-1", action: .archive, stepIDs: [archive.id],
                confirmationText: "Archive this exact source; do not export or upload. Confirm?",
                authorizedAt: "2020-01-01T00:00:00Z", expiresAt: "2099-01-01T00:00:00Z"
            )]
        )
        let url = fixture.directory.appendingPathComponent("authorization.json")
        try CanonicalJSON.data(for: artifact).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return (url, archive)
    }

    @Test("public resume refuses a dirty or wrong checkout before the archive step starts",
          arguments: [("?? Untracked.swift\n", "0123456789abcdef0123456789abcdef01234567"),
                      ("", "fedcba9876543210fedcba9876543210fedcba98")])
    func publicResumeChecksSourceFirst(status: String, head: String) async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        #expect(await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path, "--json",
        ]).exitCode == 0)
        let (grant, _) = try archiveGrant(fixture: fixture)
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let adapter = RunCompositionAdapter(plan: plan)
        let result = try await ReleaseRunOverrides.$sourceRunner.withValue(ResumeSourceRunner(status: status, head: head)) {
            try await invoke([
                "run", "resume", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
                "--authorization", grant.path, "--project-directory", fixture.directory.path,
                "--json", "--non-interactive",
            ], adapter: adapter)
        }
        #expect(result.exitCode == OpsErrorCode.configurationError.exitCode)
        #expect((await adapter.counts()).applies.isEmpty)
        #expect(!(try ReleaseJournalStore(url: fixture.journal).load(boundTo: plan).events
            .contains { $0.kind == .applyStarted }))
    }

    @Test("the resume source check counts untracked files the repository hides")
    func publicResumeSourceCheckShowsUntracked() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        #expect(await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path, "--json",
        ]).exitCode == 0)
        let (grant, _) = try archiveGrant(fixture: fixture)
        let runner = ResumeSourceRunner(status: "?? Untracked.swift\n")
        let result = try await ReleaseRunOverrides.$sourceRunner.withValue(runner) {
            try await invoke([
                "run", "resume", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
                "--authorization", grant.path, "--project-directory", fixture.directory.path,
                "--json", "--non-interactive",
            ], adapter: RunCompositionAdapter(plan: try ReleasePlanFile.readPlan(at: fixture.plan)))
        }
        #expect(result.exitCode == OpsErrorCode.configurationError.exitCode)
        #expect(result.stdout.joined().contains("untracked files"))
        #expect(await runner.calls.contains { $0.contains("status") && $0.contains("--untracked-files=normal") })
    }

    @Test("a resume that only reconciles an unresolved archive attempt skips the source check")
    func publicResumeReconcileSkipsSourceCheck() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        #expect(await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path, "--json",
        ]).exitCode == 0)
        let (grant, archive) = try archiveGrant(fixture: fixture)
        let plan = try ReleasePlanFile.readPlan(at: fixture.plan)
        let store = ReleaseJournalStore(url: fixture.journal)
        try store.append(.init(
            kind: .applyStarted, stepID: archive.id, attemptID: "8d1f9a54-2f0b-4c5e-9a43-3b2a7e61c0de",
            evidence: ["_ops_signing_identity": .null, "replaySafety": .string("idempotent_by_attempt_id")]
        ), boundTo: plan, at: Date())
        let runner = ResumeSourceRunner(status: " M Dirty.swift\n")
        let result = try await ReleaseRunOverrides.$sourceRunner.withValue(runner) {
            try await invoke([
                "run", "resume", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
                "--authorization", grant.path, "--project-directory", fixture.directory.path,
                "--json", "--non-interactive",
            ], adapter: RunCompositionAdapter(plan: plan))
        }
        #expect(result.exitCode != OpsErrorCode.configurationError.exitCode)
        #expect(await runner.calls.isEmpty)
    }

    @Test("public resume with a clean exact checkout reaches the archive step")
    func publicResumeCleanSourceProceeds() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        #expect(await runReleaseCLI([
            "run", "start", "--plan", fixture.plan.path, "--journal", fixture.journal.path, "--json",
        ]).exitCode == 0)
        let (grant, archive) = try archiveGrant(fixture: fixture)
        let adapter = RunCompositionAdapter(plan: try ReleasePlanFile.readPlan(at: fixture.plan))
        let result = try await ReleaseRunOverrides.$sourceRunner.withValue(ResumeSourceRunner(status: "")) {
            try await invoke([
                "run", "resume", "--plan", fixture.plan.path, "--journal", fixture.journal.path,
                "--authorization", grant.path, "--project-directory", fixture.directory.path,
                "--json", "--non-interactive",
            ], adapter: adapter)
        }
        #expect(result.exitCode == 0)
        #expect((await adapter.counts()).applies == [archive.id])
    }
}
