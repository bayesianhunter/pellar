import Foundation
import PellarCore
import PellarASC
import PellarExecution
import Testing
@testable import PellarCLI

@Suite("Unified release preflight")
struct ReleasePreflightTests {
    @Test("preflight is a discoverable release stage with explicit probe controls")
    func stageIsAccepted() throws {
        let command = try ReleaseIntentCommand.parse(["--project", "sample", "--stage", "preflight", "--probe-xcode", "--online"])
        #expect(command.stage == "preflight")
    }

    @Test("a missing project routes preflight back to setup before running probes")
    func missingProjectRoutesToSetup() async throws {
        let fixture = try PreflightFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let runner = PreflightRunner(directory: fixture.checkout.path)
        let report = await ReleasePreflight(runner: runner)
            .inspect(project: "unregistered", channel: .testflight, checkout: fixture.checkout.path,
                     registryDirectory: fixture.registry.path, outputDirectory: nil, appID: nil, probeXcode: true)
        #expect(report.status == .blocked)
        #expect(report.checks.first?.nextAction?.contains("pellar guide --topic setup") == true)
        #expect(await runner.recorded().isEmpty)
    }
}

private actor PreflightRunner: CommandRunning {
    let directory: String
    let dirty: Bool
    let gitFails: Bool
    let xcodeFails: Bool
    let bundle: String
    let version: String
    let extensionVersion: String?
    private var commands: [CommandSpec] = []
    init(directory: String, dirty: Bool = false, gitFails: Bool = false,
         xcodeFails: Bool = false, bundle: String = "com.example.PellarSample", version: String = "1.8.0",
         extensionVersion: String? = nil) {
        self.directory = directory; self.dirty = dirty; self.gitFails = gitFails
        self.xcodeFails = xcodeFails; self.bundle = bundle; self.version = version
        self.extensionVersion = extensionVersion
    }
    func run(_ spec: CommandSpec) async -> CommandResult {
        commands.append(spec)
        let output: String
        if spec.arguments.contains("-showBuildSettings") {
            if xcodeFails { return .init(exitCode: 1, durationMilliseconds: 1, terminationReason: .exited) }
            var entries = ["{\"buildSettings\":{\"WRAPPER_EXTENSION\":\"app\",\"PRODUCT_NAME\":\"PellarSample\",\"DEVELOPMENT_TEAM\":\"TEAM123456\",\"MARKETING_VERSION\":\"\(version)\",\"CURRENT_PROJECT_VERSION\":\"12\",\"PRODUCT_BUNDLE_IDENTIFIER\":\"\(bundle)\"}}"]
            if let extensionVersion {
                entries.append("{\"target\":\"Widget\",\"buildSettings\":{\"WRAPPER_EXTENSION\":\"appex\",\"MARKETING_VERSION\":\"\(extensionVersion)\",\"CURRENT_PROJECT_VERSION\":\"1\",\"PRODUCT_BUNDLE_IDENTIFIER\":\"\(bundle).widget\"}}")
            }
            output = "[\(entries.joined(separator: ","))]"
        } else {
            if gitFails { return .init(exitCode: 128, durationMilliseconds: 1, terminationReason: .exited) }
            if spec.arguments.contains("--show-toplevel") { output = directory }
            else if spec.arguments.contains("remote") { output = "https://github.com/example-owner/sample.git" }
            else if spec.arguments.contains("status") { output = dirty ? " M Changed.swift" : "" }
            else { output = "0123456789abcdef0123456789abcdef01234567" }
        }
        return .init(standardOutput: output, exitCode: 0, durationMilliseconds: 1, terminationReason: .exited)
    }
    func recorded() -> [CommandSpec] { commands }
}

private struct PreflightFixture {
    let root: URL
    let checkout: URL
    let registry: URL
    let output: URL
    init(enabled: Bool = true, declaresSymbols: Bool = true, overrides: [String: Any]? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("preflight-\(UUID())")
        checkout = root.appendingPathComponent("checkout"); registry = root.appendingPathComponent("registry")
        output = root.appendingPathComponent("run")
        for path in [checkout.appendingPathComponent("PellarSample.xcodeproj"), registry, output] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        var xcode: [String: Any] = ["kind": "project", "path": "PellarSample.xcodeproj", "scheme": "PellarSample", "configuration": "Release"]
        if let overrides { xcode["buildOverrides"] = overrides }
        var descriptor: [String: Any] = ["schemaVersion": "pellar/1.0.0", "id": "sample", "repository": ["host": "github.com", "path": "example-owner/sample"], "xcode": xcode,
            "expectedBundleIdentifier": "com.example.PellarSample", "expectedTeamID": "TEAM123456", "sourcePolicy": "AGENTS.md", "releaseEnabled": enabled, "completion": ["githubRelease": "disabled"]]
        if declaresSymbols { descriptor["crashSymbols"] = NSNull() }
        let file = registry.appendingPathComponent("sample.json")
        try JSONSerialization.data(withJSONObject: descriptor).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func evaluate(runner: PreflightRunner, plan: Bool = false, xcode: Bool = false,
                  snapshot: XcodeBuildProcessSnapshot = .init(processes: []),
                  online: ReleasePreflight.OnlineRead? = nil, channel: ReleaseChannelOption = .testflight) async -> ReleasePreflightReport {
        await ReleasePreflight(runner: runner, buildProcesses: { snapshot }, onlineRead: online)
            .inspect(project: "sample", channel: channel, checkout: checkout.path, registryDirectory: registry.path,
                     outputDirectory: plan ? output.path : nil, appID: nil, probeXcode: xcode)
    }
    @discardableResult func sealPlan(promotion: Bool = false, sentry: Bool = false) throws -> ReleasePlan {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PellarCoreTests/Fixtures/pellar-release-plan-draft.json")
        let original = try ReleasePlanFile.decodeDraft(Data(contentsOf: source))
        let value: ReleasePlan
        if promotion {
            let gates = (ReleasePlan.AppStoreIntent.Readiness.defaultManualGates() + [.remoteBuildProvenanceAccepted]).sorted { $0.rawValue < $1.rawValue }
            let draft = ReleasePlanDraft(createdAt: original.createdAt, app: original.app, release: original.release, build: original.build,
                archive: original.archive, export: original.export, source: original.source, artifact: original.artifact,
                testFlight: .init(groups: [], betaReviewIntent: .none),
                appStore: .init(submission: .submit, readiness: .init(requiredLocales: ["en-US"], manualGates: gates)))
            let remote = RemoteBuildReference(buildID: "remote-1", appID: draft.app.id, bundleIdentifier: draft.app.bundleIdentifier,
                marketingVersion: draft.release.marketingVersion, build: draft.release.build, platform: "IOS", uploadedDate: "2026-11-01T00:00:00Z")
            value = try ReleasePlanFactory.create(from: draft, predecessor: nil, remoteBuild: remote)
        } else {
            let draft = sentry ? original.requiringCrashSymbols(.init(provider: .sentry,
                organization: "sample-org", project: "sample-app", regionURL: "https://sentry.io")) : original
            value = try ReleasePlanFactory.create(from: draft)
        }
        try CanonicalJSON.data(for: value).write(to: output.appendingPathComponent("release.release-plan.json"))
        _ = try ReleaseJournalStore(url: output.appendingPathComponent("release.release-journal.jsonl"))
            .start(plan: value, runID: UUID().uuidString.lowercased(), at: Date(timeIntervalSince1970: 1_785_000_000))
        return value
    }
}

extension ReleasePreflightTests {
    private func state(_ report: ReleasePreflightReport, _ id: String) -> ReleasePreflightReport.Status? {
        report.checks.first { $0.id == id }?.status
    }

    @Test("local preflight leaves unperformed probes unknown and never dispatches Xcode")
    func localOnly() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let runner = PreflightRunner(directory: f.checkout.path)
        let report = await f.evaluate(runner: runner)
        #expect(report.status == .unknown)
        #expect(state(report, "source") == .pass && state(report, "xcode_paths") == .pass)
        #expect(state(report, "xcode_identity") == .unknown && state(report, "apple_app_read") == .unknown)
        #expect(state(report, "sealed_plan") == .unknown)
        #expect(await runner.recorded().allSatisfy { !$0.arguments.contains("-showBuildSettings") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.output.path).isEmpty)
        #expect(report.json["remoteWrites"] == .bool(false) && report.json["createsRun"] == .bool(false))
    }

    @Test("independent blockers are collected in the same report")
    func multipleBlockers() async throws {
        let f = try PreflightFixture(enabled: false, declaresSymbols: false,
            overrides: ["derivedDataPath": "build/Shared", "packageCachePath": "build/Shared/Cache"])
        defer { f.remove() }
        let runner = PreflightRunner(directory: f.checkout.path, dirty: true)
        let report = await f.evaluate(runner: runner, xcode: true)
        #expect(report.status == .blocked)
        for id in ["release_policy", "crash_symbols_setup", "source", "xcode_paths"] { #expect(state(report, id) == .blocked) }
        #expect(state(report, "xcode_identity") == .unknown)
        #expect(await runner.recorded().allSatisfy { !$0.arguments.contains("-showBuildSettings") })
    }

    @Test("unavailable process or Git evidence never becomes a pass")
    func unavailableEvidence() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let processReport = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), snapshot: .init(processes: [], enumerationSucceeded: false))
        #expect(state(processReport, "xcode_paths") == .unknown)
        let gitReport = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path, gitFails: true), xcode: true)
        #expect(state(gitReport, "source") == .unknown)
        #expect(state(gitReport, "xcode_identity") == .unknown)
    }

    @Test("failed probes stay unknown while proven identity mismatches block")
    func identityOutcomes() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let failed = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path, xcodeFails: true), xcode: true)
        #expect(state(failed, "xcode_identity") == .unknown)
        let wrong = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path, bundle: "com.example.Wrong"), xcode: true)
        #expect(state(wrong, "xcode_identity") == .blocked)
    }

    @Test("selected plan and journal are validated without advancing either record")
    func existingRun() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        try f.sealPlan()
        let plan = f.output.appendingPathComponent("release.release-plan.json"), journal = f.output.appendingPathComponent("release.release-journal.jsonl")
        let before = try (Data(contentsOf: plan), Data(contentsOf: journal))
        let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), plan: true, xcode: true, online: { _ in "6400000001" })
        #expect(report.status == .pass)
        #expect(state(report, "sealed_plan") == .pass && state(report, "run_state") == .pass)
        #expect(try Data(contentsOf: plan) == before.0 && Data(contentsOf: journal) == before.1)
        #expect(!report.plannedStepKinds.isEmpty && report.json["authorizationGranted"] == .bool(false))
    }

    @Test("plan binding and Xcode marketing-version drift block preflight")
    func planDrift() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        try f.sealPlan()
        let mismatch = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path, version: "9.9"), plan: true, xcode: true)
        #expect(state(mismatch, "xcode_identity") == .blocked)
        let foreign = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), plan: true, channel: .appStore)
        #expect(state(foreign, "sealed_plan") == .blocked)
    }

    @Test("a selected existing-build plan needs no checkout or Xcode probe")
    func promotionSkipsBuild() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        try f.sealPlan(promotion: true)
        let runner = PreflightRunner(directory: f.checkout.path, dirty: true)
        let report = await f.evaluate(runner: runner, plan: true, xcode: true, channel: .appStore)
        #expect(state(report, "sealed_plan") == .pass)
        #expect(state(report, "source") == .pass && state(report, "xcode_identity") == .pass)
        #expect(await runner.recorded().isEmpty)
        #expect(!report.plannedStepKinds.contains("archive"))
    }

    @Test("online transport failure is unknown and rejected read access is blocked without leaking error prose")
    func onlineOutcomesAndPrivacy() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        for code in [OpsErrorCode.transportError, .authorizationError] {
            let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), online: { _ in
                throw OpsError(code: code, message: "sensitive-fixture-value", details: ["token": "sensitive-fixture-value"])
            })
            #expect(state(report, "apple_app_read") == (code == .transportError ? .unknown : .blocked))
            #expect(!(try CanonicalJSON.string(for: JSONValue.object(report.json))).contains("sensitive-fixture-value"))
        }
    }

    @Test("preflight probe controls cannot change another release stage")
    func flagsAreScoped() async throws {
        let command = try ReleaseIntentCommand.parse(["--project", "sample", "--stage", "inspect", "--online"])
        do { try await command.run(); Issue.record("expected usage error") }
        catch let error as OpsError { #expect(error.code == .usageError) }
    }

    @Test("a blocking report retains every check in the standard error envelope")
    func blockingEmission() throws {
        var report = ReleasePreflightReport(project: "sample", channel: "testflight", probeXcode: false, online: false)
        report.add("hold", .blocked, "held"); report.add("apple", .unknown, "not read"); report.add("schema", .pass, "valid")
        let error = #expect(throws: OpsError.self) { try report.emit() }
        #expect(error?.details?["status"] == .string("blocked"))
        #expect(error?.details?["counts"] == .object(["pass": 1, "blocked": 1, "unknown": 1]))
    }
}

private actor PreflightTransport: ASCTransporting {
    let status: Int
    let incomplete: Bool
    private var requests: [ASCRequest] = []
    init(status: Int = 200, incomplete: Bool = false) { self.status = status; self.incomplete = incomplete }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        #expect(request.method == "GET" && request.body == nil)
        let body = status == 403
            ? #"{"errors":[{"status":"403","code":"FORBIDDEN_ERROR","title":"Forbidden"}]}"#
            : incomplete
                ? #"{"data":[],"links":{"next":"https://api.appstoreconnect.apple.com/v1/apps?cursor=same"}}"#
                : #"{"data":{"type":"apps","id":"6400000001","attributes":{"bundleId":"com.example.PellarSample","name":"Sample"}}}"#
        return .init(statusCode: status, body: Data(body.utf8))
    }
    func recorded() -> [ASCRequest] { requests }
}

extension ReleasePreflightTests {
    @Test("online preflight preserves explicit individual identity without an issuer")
    func onlinePreservesIndividualKind() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        try f.sealPlan(promotion: true)
        let configPath = f.root.appendingPathComponent("config.json").path
        let unusedKey = f.root.appendingPathComponent("must-not-open.p8").path
        var config = LocalConfiguration.empty
        config.profiles["fallback"] = .inline(identity: .team(issuerID: "fallback-issuer", keyID: "FALLBACK01"), privateKeyPath: unusedKey)
        config.defaultProfile = "fallback"
        _ = try config.commit(replacing: nil, at: configPath)
        let wire = PreflightTransport(status: 403)
        let output = OutputLines()
        let (code, denials) = try await ASCOverrides.$environment.withValue([
            "HOME": f.root.path, "PELLAR_CONFIG": configPath, "ASC_ISSUER_ID": "ambient-team-issuer",
        ]) {
            try await ASCOverrides.$transport.withValue(wire) {
                let code = await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: [
                    "release", "--project", "sample", "--channel", "app-store", "--stage", "preflight",
                    "--registry-directory", f.registry.path, "--output-directory", f.output.path,
                    "--app", "6400000001", "--online", "--key-kind", "individual", "--key-id", "INDIVKEY01",
                    "--private-key", unusedKey, "--json", "--non-interactive",
                ], channels: .init(out: output.append, err: { _ in }))
                return (code, try OperationAccess.denials(app: "6400000001"))
            }
        }
        #expect(code != 0)
        #expect(denials.count == 1 && denials.first?.identity == .individual(keyID: "INDIVKEY01"))
        #expect(await wire.recorded().map(\.path) == ["/v1/apps/6400000001"])
        #expect(!FileManager.default.fileExists(atPath: unusedKey))
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(output.text.utf8))
        #expect(envelope.error?.code == "authorization_error")
    }

    @Test("the online probe reuses an exact app GET without sending a mutation")
    func onlineUsesExistingRead() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let transport = PreflightTransport()
        let result = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), online: { target in
            try await ReleaseIntentCommand.resolveAppID(client: ASCClient(transport: transport),
                expectedBundle: target.expectedBundleIdentifier, explicit: "6400000001")
        })
        #expect(state(result, "apple_app_read") == .pass)
        #expect(await transport.recorded().map(\.path) == ["/v1/apps/6400000001"])
    }

    @Test("an incomplete app lookup and URL failure remain unknown")
    func incompleteOnlineRead() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let transport = PreflightTransport(incomplete: true)
        let result = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), online: { target in
            try await ReleaseIntentCommand.resolveAppID(client: ASCClient(transport: transport),
                expectedBundle: target.expectedBundleIdentifier, explicit: nil)
        })
        #expect(state(result, "apple_app_read") == .unknown)
        let network = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), online: { _ in throw URLError(.timedOut) })
        #expect(state(network, "apple_app_read") == .unknown)
    }

    @Test("an unresolved journal intent stays unknown and is never replayed")
    func unresolvedIntent() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let plan = try f.sealPlan()
        let journal = f.output.appendingPathComponent("release.release-journal.jsonl")
        _ = try ReleaseJournalStore(url: journal).append(.init(kind: .applyStarted,
            stepID: plan.steps[0].id, attemptID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            evidence: ["_ops_signing_identity": .null, "replaySafety": .string("idempotent_by_attempt_id")]), boundTo: plan,
            at: Date(timeIntervalSince1970: 1_785_000_001))
        let before = try Data(contentsOf: journal)
        let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), plan: true)
        #expect(state(report, "run_state") == .unknown)
        #expect(try Data(contentsOf: journal) == before)
    }

    @Test("a cancelled run is resumable, and only a failed run blocks, with configuration_error when its step recorded no cause",
          arguments: [ReleaseJournalEvent.Kind.runCancelled, .stepFailed])
    func cancelledRunIsResumable(terminal: ReleaseJournalEvent.Kind) async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let plan = try f.sealPlan()
        let journal = ReleaseJournalStore(url: f.output.appendingPathComponent("release.release-journal.jsonl"))
        let attempt = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        _ = try journal.append(.init(kind: .applyStarted, stepID: plan.steps[0].id, attemptID: attempt,
            evidence: ["_ops_signing_identity": .null, "replaySafety": .string("idempotent_by_attempt_id")]), boundTo: plan,
            at: Date(timeIntervalSince1970: 1_785_000_001))
        _ = try journal.append(.init(kind: terminal, stepID: plan.steps[0].id,
            attemptID: terminal == .runCancelled ? attempt : nil,
            message: "fixture", recoverySuggestion: "fixture"), boundTo: plan,
            at: Date(timeIntervalSince1970: 1_785_000_002))
        let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), plan: true)
        let check = try #require(report.checks.first { $0.id == "run_state" })
        if terminal == .runCancelled {
            #expect(check.status == .unknown)
            #expect(check.evidence["nextAction"] == .string("reconcile"))
            #expect(check.nextAction?.contains("resume") == true)
            #expect(report.failureCode == nil)
        } else {
            #expect(check.status == .blocked)
            #expect(report.failureCode == .configurationError)
        }
    }

    @Test("a failed run is blocked with the cause its failed step recorded",
          arguments: [
            ([String: JSONValue](), OpsErrorCode.configurationError),
            (["error_code": .string("integrity_error")], .integrityError),
          ])
    func failedRunReportsRecordedCause(evidence: [String: JSONValue], code: OpsErrorCode) async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let plan = try f.sealPlan()
        let archive = try #require(plan.steps.first { $0.kind == .archive })
        let journal = ReleaseJournalStore(url: f.output.appendingPathComponent("release.release-journal.jsonl"))
        _ = try journal.append(.init(kind: .stepFailed, stepID: archive.id, evidence: evidence,
            message: "fixture", recoverySuggestion: "fixture"), boundTo: plan,
            at: Date(timeIntervalSince1970: 1_785_000_002))
        let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), plan: true)
        #expect(state(report, "run_state") == .blocked)
        #expect(report.failureCode == code)
    }

    @Test("a remote step failure is never reported as a local code",
          arguments: [
            (ReleasePlan.StepKind.waitForBuildProcessing, [String: JSONValue](), OpsErrorCode.remoteStateError),
            (.upload, ["failure_phase": .string("create"), "http_status": .int(422)], .remoteStateError),
            (.createAppStoreReviewSubmission, ["httpStatus": .int(404)], .remoteStateError),
            (.export, [:], .configurationError),
          ])
    func remoteFailureCode(kind: ReleasePlan.StepKind, evidence: [String: JSONValue], code: OpsErrorCode) {
        #expect(ReleasePreflight.recordedFailureCode(evidence: evidence, kind: kind) == code)
    }
}

extension ReleasePreflightTests {
    @Test("a sealed Sentry requirement survives a registry change to none")
    func sealedSentrySurvivesRegistryChange() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        try f.sealPlan(sentry: true)
        let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), plan: true, xcode: true,
            online: { _ in "6400000001" })
        #expect(state(report, "crash_symbols_access") == .unknown)
        #expect(report.status == .unknown)
    }

    @Test("an explicit HTTP rejection of the app listing is blocked")
    func explicitReadRejection() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        let transport = PreflightTransport(status: 400)
        let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), online: { target in
            try await ReleaseIntentCommand.resolveAppID(client: ASCClient(transport: transport),
                expectedBundle: target.expectedBundleIdentifier, explicit: nil)
        })
        #expect(state(report, "apple_app_read") == .blocked)
        #expect(report.status == .blocked)
        #expect(report.checks.first { $0.id == "apple_app_read" }?.evidence["httpStatus"] == .int(400))
    }
}

extension ReleasePreflightTests {
    @Test("registry Sentry cannot add a requirement to a sealed provider-free run")
    func registryDoesNotChangeSealedProvider() async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        try f.sealPlan()
        let file = f.registry.appendingPathComponent("sample.json")
        var descriptor = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        descriptor["crashSymbols"] = ["provider": "sentry", "organization": "sample-org", "project": "sample-app", "regionURL": "https://sentry.io"]
        try JSONSerialization.data(withJSONObject: descriptor).write(to: file)
        let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path), plan: true, xcode: true, online: { _ in "6400000001" })
        #expect(state(report, "crash_symbols_access") == nil)
        #expect(report.status == .pass)
    }

    @Test("embedded marketing-version drift blocks source_version without duplicating xcode_identity", arguments: [false, true])
    func embeddedDriftBlocksSourceVersion(withPlan: Bool) async throws {
        let f = try PreflightFixture(); defer { f.remove() }
        if withPlan { try f.sealPlan() }
        let report = await f.evaluate(runner: PreflightRunner(directory: f.checkout.path, extensionVersion: "1.7.0"), plan: withPlan, xcode: true)
        #expect(report.status == .blocked)
        #expect(report.checks.filter { $0.id == "xcode_identity" }.map(\.status) == [.pass])
        #expect(report.checks.filter { $0.id == "source_version" }.map(\.status) == [.blocked])
    }
}
