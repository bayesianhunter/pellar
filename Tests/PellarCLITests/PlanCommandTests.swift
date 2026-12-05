@testable import PellarCLI
import PellarCore
import PellarASC
import Foundation
import Testing

private struct PlanCLIResult {
    let exitCode: Int32
    let stdout: [String]
    let stderr: [String]

    func envelope() throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(stdout.joined().utf8))
    }
}

private func runPlanCLI(_ arguments: [String]) async -> PlanCLIResult {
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
    return PlanCLIResult(exitCode: code, stdout: stdout.lines, stderr: stderr.lines)
}

@Suite("plan create/show/validate CLI", .serialized)
struct PlanCommandTests {
    private func draft(artifactPath: String = "/tmp/sample-export/PellarSample.ipa") -> ReleasePlanDraft {
        ReleasePlanDraft(
            createdAt: "2026-08-08T00:00:00Z",
            app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
            release: .init(marketingVersion: "1.8.0", build: "12"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: "/tmp/PellarSample.xcarchive"),
            export: .init(optionsPath: "/tmp/ExportOptions.plist"),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"), commit: "0123456789abcdef0123456789abcdef01234567", dirty: false),
            artifact: .init(
                path: artifactPath,
                sourceCommit: "0123456789abcdef0123456789abcdef01234567",
                bundleIdentifier: "com.example.SampleApp",
                marketingVersion: "1.8.0",
                build: "12"
            ),
            testFlight: .init(
                groups: [.init(id: "internal", audience: .internal, distribution: .automatic)],
                betaReviewIntent: .none
            )
        )
    }

    private func temporaryDirectory() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/plan-cli-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("create, validate, and show preserve one immutable plan")
    func roundTrip() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("draft.json")
        let output = directory.appendingPathComponent("plan.json")
        let futureArtifact = directory.appendingPathComponent("not-built-yet.ipa")
        #expect(!FileManager.default.fileExists(atPath: futureArtifact.path))
        try CanonicalJSON.data(for: draft(artifactPath: futureArtifact.path)).write(to: input)

        let created = await runPlanCLI([
            "plan", "create", "--input", input.path, "--output", output.path,
            "--json", "--non-interactive",
        ])
        #expect(created.exitCode == 0)
        #expect(created.stdout.count == 1)
        #expect(!FileManager.default.fileExists(atPath: futureArtifact.path))
        let createEnvelope = try created.envelope()
        #expect(createEnvelope.command == "pellar plan create")
        let plan = try ReleasePlanFile.readPlan(at: output)

        // Exact replay is a safe no-op, not an overwrite.
        let repeated = await runPlanCLI([
            "plan", "create", "--input", input.path, "--output", output.path, "--json",
        ])
        #expect(repeated.exitCode == 0)

        let validated = await runPlanCLI(["plan", "validate", output.path, "--json"])
        #expect(validated.exitCode == 0)
        #expect(try validated.envelope().command == "pellar plan validate")

        let shown = await runPlanCLI(["plan", "show", output.path, "--json"])
        #expect(shown.exitCode == 0)
        guard case .object(let data)? = try shown.envelope().data,
            case .object(let shownPlan)? = data["plan"]
        else {
            Issue.record("expected data.plan object")
            return
        }
        #expect(shownPlan["planHash"] == .string(plan.planHash))
    }

    @Test("secret-bearing draft fails with integrity_error before writing")
    func secretRejected() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("draft.json")
        let output = directory.appendingPathComponent("plan.json")
        var object = try #require(
            JSONSerialization.jsonObject(with: CanonicalJSON.data(for: draft())) as? [String: Any])
        object["apiToken"] = "eyJabc.def.ghi"
        try JSONSerialization.data(withJSONObject: object).write(to: input)

        let result = await runPlanCLI([
            "plan", "create", "--input", input.path, "--output", output.path, "--json",
        ])
        #expect(result.exitCode == 81)
        #expect((try result.envelope()).error?.code == "integrity_error")
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test("tampered plan fails validation and remains attributed to nested command")
    func tamperFails() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let planURL = directory.appendingPathComponent("plan.json")
        let plan = try ReleasePlanFactory.create(from: draft())
        var object = try #require(
            JSONSerialization.jsonObject(with: CanonicalJSON.data(for: plan)) as? [String: Any])
        object["createdAt"] = "later"
        try JSONSerialization.data(withJSONObject: object).write(to: planURL)

        let result = await runPlanCLI(["plan", "validate", planURL.path, "--json"])
        #expect(result.exitCode == 81)
        let envelope = try result.envelope()
        #expect(envelope.command == "pellar plan validate")
        #expect(envelope.error?.code == "integrity_error")
    }

    @Test("unsupported but identifiable plan schema is configuration_error")
    func unsupportedSchemaIsConfigurationError() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let planURL = directory.appendingPathComponent("old-plan.json")
        let plan = try ReleasePlanFactory.create(from: draft())
        var object = try #require(
            JSONSerialization.jsonObject(with: CanonicalJSON.data(for: plan)) as? [String: Any]
        )
        object["schemaVersion"] = "5.0.0"
        try JSONSerialization.data(withJSONObject: object).write(to: planURL)

        let result = await runPlanCLI(["plan", "validate", planURL.path, "--json"])

        #expect(result.exitCode == 78)
        let envelope = try result.envelope()
        #expect(envelope.error?.code == "configuration_error")
        guard case .object(let details)? = envelope.error?.details else {
            Issue.record("expected structured schema compatibility details")
            return
        }
        #expect(details["schemaVersion"] == .string("5.0.0"))
        #expect(details["currentSchemaVersion"] == .string("pellar/1.0.0"))
        #expect(details["document"] == .string("plan"))
    }

    // MARK: - Post-upload promotion

    /// Seals a predecessor run through `wait-for-build-processing`, the point
    /// a real release reaches before TestFlight copy is confirmed.
    private func sealedPredecessor(in directory: URL) throws -> (plan: URL, journal: URL) {
        let planURL = directory.appendingPathComponent("predecessor.plan.json")
        let journalURL = directory.appendingPathComponent("predecessor.journal.jsonl")
        let plan = try ReleasePlanFactory.create(from: draft())
        try ReleasePlanFile.write(plan, to: planURL)
        let store = ReleaseJournalStore(url: journalURL)
        try store.start(
            plan: plan,
            runID: "11111111-2222-3333-4444-555555555555",
            at: Date(timeIntervalSince1970: 0)
        )
        for step in plan.steps where step.kind != .distributeTestFlight {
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
                evidence = ReleaseArtifactFingerprint(
                    path: plan.artifact.path,
                    sha256: String(repeating: "b", count: 64),
                    sourceCommit: plan.source.commit,
                    bundleIdentifier: plan.app.bundleIdentifier,
                    marketingVersion: plan.release.marketingVersion,
                    build: plan.release.build,
                    planHash: plan.planHash
                ).evidence
            case .upload:
                evidence = [
                    "build_upload_id": .string("upload-9"),
                    "correlation_strength": .string("exact_build_upload_id"),
                    "remote_identity_kind": .string("build_upload"),
                ]
            default:
                evidence = [
                    "build_upload_id": .string("upload-9"),
                    "remote_build_id": .string("build-9"),
                    "processing_state": .string("VALID"),
                    "observed_at": .string("2026-08-10T01:00:00Z"),
                ]
            }
            try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                boundTo: plan,
                at: Date(timeIntervalSince1970: 1)
            )
        }
        return (planURL, journalURL)
    }

    @Test("a promotion plan binds sealed predecessor identity and drops every build step")
    func promotionPlanCreate() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let predecessor = try sealedPredecessor(in: directory)
        let input = directory.appendingPathComponent("draft.json")
        let output = directory.appendingPathComponent("promotion.plan.json")
        try CanonicalJSON.data(for: draft()).write(to: input)

        let created = await runPlanCLI([
            "plan", "create", "--input", input.path, "--output", output.path,
            "--predecessor-plan", predecessor.plan.path,
            "--predecessor-journal", predecessor.journal.path,
            "--json", "--non-interactive",
        ])
        #expect(created.exitCode == 0)
        guard case .object(let data)? = try created.envelope().data,
            case .object(let binding)? = data["predecessor"]
        else {
            Issue.record("expected data.predecessor object")
            return
        }
        #expect(data["isPromotion"] == .bool(true))
        // The IDs come out of sealed evidence; no agent typed them.
        #expect(binding["buildUploadID"] == .string("upload-9"))
        #expect(binding["buildID"] == .string("build-9"))
        #expect(binding["stepID"] == .string("wait-for-build-processing"))
        #expect(binding["artifactSHA256"] == .string(String(repeating: "b", count: 64)))

        let plan = try ReleasePlanFile.readPlan(at: output)
        #expect(plan.isPromotion)
        #expect(plan.steps.map(\.kind) == [.adoptPredecessorBuild, .distributeTestFlight])
    }

    @Test("a missing predecessor journal is a configuration_error, not a tampered ledger")
    func promotionMissingPredecessorInput() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let predecessor = try sealedPredecessor(in: directory)
        let input = directory.appendingPathComponent("draft.json")
        let output = directory.appendingPathComponent("promotion.plan.json")
        try CanonicalJSON.data(for: draft()).write(to: input)

        let result = await runPlanCLI([
            "plan", "create", "--input", input.path, "--output", output.path,
            "--predecessor-plan", predecessor.plan.path,
            "--predecessor-journal", directory.appendingPathComponent("absent.jsonl").path,
            "--json",
        ])
        #expect(result.exitCode == 78)
        #expect(try result.envelope().error?.code == "configuration_error")
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test("an unsealed predecessor run is an integrity_error and creates no plan")
    func promotionUnsealedPredecessor() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let predecessor = try sealedPredecessor(in: directory)
        let input = directory.appendingPathComponent("draft.json")
        let output = directory.appendingPathComponent("promotion.plan.json")
        try CanonicalJSON.data(for: draft()).write(to: input)

        // Drop the sealed processing evidence: the run no longer proves a
        // remote build, so nothing may be promoted from it.
        let lines = try String(contentsOf: predecessor.journal, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        try (lines.dropLast().joined(separator: "\n") + "\n")
            .write(to: predecessor.journal, atomically: true, encoding: .utf8)

        let result = await runPlanCLI([
            "plan", "create", "--input", input.path, "--output", output.path,
            "--predecessor-plan", predecessor.plan.path,
            "--predecessor-journal", predecessor.journal.path,
            "--json",
        ])
        #expect(result.exitCode == 81)
        #expect(try result.envelope().error?.code == "integrity_error")
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    /// A driver passes the same predecessor flags to every run command, so
    /// `run start` accepts them and verifies the sealed predecessor before any journal
    /// exists.
    @Test("run start accepts and verifies the predecessor of a promotion plan")
    func runStartVerifiesPredecessor() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let predecessor = try sealedPredecessor(in: directory)
        let input = directory.appendingPathComponent("draft.json")
        let output = directory.appendingPathComponent("promotion.plan.json")
        try CanonicalJSON.data(for: draft()).write(to: input)
        let created = await runPlanCLI([
            "plan", "create", "--input", input.path, "--output", output.path,
            "--predecessor-plan", predecessor.plan.path,
            "--predecessor-journal", predecessor.journal.path, "--json", "--non-interactive",
        ])
        #expect(created.exitCode == 0)

        let journal = directory.appendingPathComponent("promotion.journal.jsonl")
        let started = await runPlanCLI([
            "run", "start", "--plan", output.path, "--journal", journal.path,
            "--predecessor-plan", predecessor.plan.path,
            "--predecessor-journal", predecessor.journal.path, "--json", "--non-interactive",
        ])
        #expect(started.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: journal.path))

        // A predecessor that no longer proves the build is refused before
        // the run exists.
        let lines = try String(contentsOf: predecessor.journal, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        try (lines.dropLast().joined(separator: "\n") + "\n")
            .write(to: predecessor.journal, atomically: true, encoding: .utf8)
        let refusedJournal = directory.appendingPathComponent("refused.journal.jsonl")
        let refused = await runPlanCLI([
            "run", "start", "--plan", output.path, "--journal", refusedJournal.path,
            "--predecessor-plan", predecessor.plan.path,
            "--predecessor-journal", predecessor.journal.path, "--json", "--non-interactive",
        ])
        #expect(refused.exitCode != 0)
        #expect(!FileManager.default.fileExists(atPath: refusedJournal.path))
    }

    @Test("release prepare adopts a predecessor only for the commit its build came from")
    func releasePredecessorMatchesCheckout() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let predecessor = try sealedPredecessor(in: directory)
        let (sealed, _) = try ReleasePlanFile.readSealedPredecessorPlan(at: predecessor.plan)
        let resolved = try #require(try ReleaseIntentCommand.predecessor(plan: predecessor.plan.path,
            journal: predecessor.journal.path, repository: sealed.source.repository, sourceCommit: sealed.source.commit))
        #expect(resolved.build == sealed.release.build)
        #expect(throws: OpsError.self) {
            _ = try ReleaseIntentCommand.predecessor(plan: predecessor.plan.path, journal: predecessor.journal.path,
                repository: sealed.source.repository, sourceCommit: String(repeating: "f", count: 40))
        }
        #expect(throws: OpsError.self) {
            _ = try ReleaseIntentCommand.predecessor(plan: predecessor.plan.path, journal: predecessor.journal.path,
                repository: RepositoryIdentity(host: "gitlab.example.com", path: sealed.source.repository.path),
                sourceCommit: sealed.source.commit)
        }
    }

    @Test("half a predecessor reference is a usage_error")
    func promotionRequiresBothPredecessorOptions() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let predecessor = try sealedPredecessor(in: directory)
        let input = directory.appendingPathComponent("draft.json")
        let output = directory.appendingPathComponent("promotion.plan.json")
        try CanonicalJSON.data(for: draft()).write(to: input)

        let result = await runPlanCLI([
            "plan", "create", "--input", input.path, "--output", output.path,
            "--predecessor-plan", predecessor.plan.path, "--json",
        ])
        #expect(result.exitCode == 64)
        #expect(try result.envelope().error?.code == "usage_error")
    }
}
