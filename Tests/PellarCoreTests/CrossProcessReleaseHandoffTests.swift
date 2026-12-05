import Foundation
import PellarCore
import Testing

private struct HandoffEffects: Codable {
    var completed: Set<String> = []
    var applications: [String: Int] = [:]
}

private actor HandoffAdapter: ReleaseExecutionAdapter {
    nonisolated let supportedKinds: Set<ReleasePlan.StepKind>
    private let effectsURL: URL
    private let paused: Bool
    private let ambiguous: Bool

    init(plan: ReleasePlan, effectsURL: URL, paused: Bool, ambiguous: Bool) {
        supportedKinds = Set(plan.steps.map(\.kind))
        self.effectsURL = effectsURL
        self.paused = paused
        self.ambiguous = ambiguous
    }

    nonisolated func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        .observeOnlyAfterAmbiguousWrite
    }

    private func effects() throws -> HandoffEffects {
        try JSONDecoder().decode(HandoffEffects.self, from: Data(contentsOf: effectsURL))
    }

    func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep,
                 artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepObservation {
        if try effects().completed.contains(step.id) {
            return .init(state: .satisfied, confidence: .definitive,
                         evidence: try Self.evidence(plan: plan, step: step))
        }
        if paused && step.kind == .export {
            return .init(state: .waiting, confidence: .eventuallyConsistent,
                         retryAfterSeconds: 1)
        }
        return .init(state: .notSatisfied, confidence: .definitive)
    }

    func apply(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String,
               artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepApplication {
        var effects = try effects()
        effects.applications[step.id, default: 0] += 1
        if ambiguous && step.kind == .upload {
            try JSONEncoder().encode(effects).write(to: effectsURL, options: .atomic)
            return .init(state: .unknown, evidence: ["synthetic_attempt": .string(attemptID)],
                         recoverySuggestion: "Observe the exact synthetic attempt; no replay proof exists.")
        }
        effects.completed.insert(step.id)
        try JSONEncoder().encode(effects).write(to: effectsURL, options: .atomic)
        return .init(state: .accepted, evidence: ["attempt_id": .string(attemptID)])
    }

    private static func evidence(plan: ReleasePlan, step: ReleasePlan.ReleaseStep) throws -> [String: JSONValue] {
        if step.kind == .validateArtifact {
            return ReleaseArtifactFingerprint(path: plan.artifact.path,
                sha256: try ArtifactHashing.sha256(of: URL(fileURLWithPath: plan.artifact.path)),
                sourceCommit: plan.source.commit, bundleIdentifier: plan.app.bundleIdentifier,
                marketingVersion: plan.release.marketingVersion, build: plan.release.build,
                planHash: plan.planHash).evidence
        }
        var result = Dictionary(uniqueKeysWithValues: step.requiredEvidence.map { ($0, JSONValue.string("synthetic-" + $0)) })
        switch step.kind {
        case .archive:
            result["execution_path"] = .string("clean_build")
            result["source_commit"] = .string(plan.source.commit)
            result["plan_hash"] = .string(plan.planHash)
        case .export:
            result["execution_path"] = .string("clean_build")
            result["artifact_path"] = .string(plan.artifact.path)
            result["plan_hash"] = .string(plan.planHash)
        case .upload:
            result["build_upload_id"] = .string("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
            result["correlation_strength"] = .string("exact_build_upload_id")
            result["remote_identity_kind"] = .string("build_upload")
        case .waitForBuildProcessing:
            result["build_upload_id"] = .string("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
            result["remote_build_id"] = .string("ffffffff-1111-2222-3333-444444444444")
            result["processing_state"] = .string("VALID")
            result["observed_at"] = .string("2026-08-09T00:10:00Z")
        case .distributeTestFlight:
            result["build_upload_id"] = .string("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
            result["remote_build_id"] = .string("ffffffff-1111-2222-3333-444444444444")
            result["group_visibility"] = .string("visible")
            result["group_ids"] = .array(plan.testFlight.groups.map { .string($0.id) })
            result["distribution_modes"] = .object(Dictionary(uniqueKeysWithValues:
                plan.testFlight.groups.map { ($0.id, JSONValue.string($0.distribution.rawValue)) }))
        default: break
        }
        return result
    }
}

@Suite("Persistent release handoff", .serialized)
struct CrossProcessReleaseHandoffTests {
    private static let scenarios = [("intact", "12"), ("lost", "13"), ("unknown", "14")]

    @Test("new engines discover the same runs, resume restored history and never replay an unknown attempt")
    func persistentHandoff() async throws {
        let environment = ProcessInfo.processInfo.environment
        let suppliedRoot = environment["PELLAR_HANDOFF_ROOT"]
        let root = suppliedRoot ?? "/private/tmp/pellar-handoff-" + UUID().uuidString.lowercased()
        defer { if suppliedRoot == nil { try? FileManager.default.removeItem(atPath: root) } }
        try ReleaseRecordArchive.directory(root)
        try await ReleaseRecordArchive.$root.withValue(root + "/records") {
            switch environment["PELLAR_HANDOFF_PHASE"] {
            case "prepare": try await prepare(root)
            case "continue": try await resumeDiscovered(root)
            default:
                try await prepare(root)
                try FileManager.default.removeItem(atPath: root + "/original-lost")
                let record = try #require(ReleaseRecordArchive.records().first { $0["build"] == .string("13") })
                guard case .string(let runID)? = record["runID"] else { Issue.record("Missing durable run ID"); return }
                _ = try ReleaseRecordArchive.restore(runID: runID, output: root + "/restored/lost")
                try await resumeDiscovered(root)
            }
        }
    }

    private func prepare(_ root: String) async throws {
        try CanonicalJSON.data(for: JSONValue.object(["pid": .int(Int(ProcessInfo.processInfo.processIdentifier))]))
            .write(to: URL(fileURLWithPath: root + "/prepare-process.json"))
        try ReleaseRecordArchive.directory(root + "/effects")
        for (scenario, build) in Self.scenarios {
            let original = root + "/original-" + scenario
            try ReleaseRecordArchive.directory(original)
            let artifact = root + "/effects/" + scenario + ".ipa"
            try Data("synthetic artifact".utf8).write(to: URL(fileURLWithPath: artifact))
            let plan = try ReleasePlanFactory.create(from: .init(
                createdAt: "2026-08-09T00:00:00Z",
                app: .init(id: "1234567890", bundleIdentifier: "com.example.Handoff"),
                release: .init(marketingVersion: "1.0.0", build: build),
                build: .init(scheme: "Handoff", configuration: "Release"),
                archive: .init(path: original + "/Handoff.xcarchive"),
                export: .init(optionsPath: original + "/ExportOptions.plist"),
                source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"), commit: "0123456789abcdef0123456789abcdef01234567", dirty: false),
                artifact: .init(path: artifact, sourceCommit: "0123456789abcdef0123456789abcdef01234567",
                    bundleIdentifier: "com.example.Handoff", marketingVersion: "1.0.0", build: build),
                testFlight: .init(groups: [.init(id: "internal", audience: .internal, distribution: .automatic)], betaReviewIntent: .none)))
            try ReleasePlanFile.write(plan, to: URL(fileURLWithPath: original + "/release.release-plan.json"))
            let effectsURL = URL(fileURLWithPath: root + "/effects/" + scenario + ".json")
            try JSONEncoder().encode(HandoffEffects()).write(to: effectsURL)
            let adapter = HandoffAdapter(plan: plan, effectsURL: effectsURL, paused: scenario != "unknown", ambiguous: scenario == "unknown")
            let engine = ReleaseExecutionEngine(plan: plan,
                journal: .init(url: URL(fileURLWithPath: original + "/release.release-journal.jsonl")),
                adapters: try .init([adapter]))
            _ = try engine.start()
            let state = try await engine.resume()
            #expect(state.status == (scenario == "unknown" ? .unknown : .waiting))
            #expect(state.evidence["archive"] != nil)
            let effects = try JSONDecoder().decode(HandoffEffects.self, from: Data(contentsOf: effectsURL))
            #expect(effects.applications["archive"] == 1)
            if scenario == "unknown" { #expect(effects.applications["upload"] == 1) }
            try JSONEncoder().encode(state).write(to: URL(fileURLWithPath: root + "/" + scenario + "-before-state.json"))
            try Data(contentsOf: effectsURL).write(to: URL(fileURLWithPath: root + "/" + scenario + "-before-effects.json"))
        }
    }

    private func resumeDiscovered(_ root: String) async throws {
        try CanonicalJSON.data(for: JSONValue.object(["pid": .int(Int(ProcessInfo.processInfo.processIdentifier))]))
            .write(to: URL(fileURLWithPath: root + "/continue-process.json"))
        let records = try ReleaseRecordArchive.records()
        #expect(records.count == 3)
        for (scenario, build) in Self.scenarios {
            let record = try #require(records.first { $0["build"] == .string(build) })
            guard case .string(let journalPath)? = record["originalJournalPath"],
                  case .string(let runID)? = record["runID"] else { Issue.record("Missing discoverable paths"); return }
            let journalURL = URL(fileURLWithPath: journalPath)
            let plan = try ReleasePlanFile.readPlan(at: journalURL.deletingLastPathComponent().appendingPathComponent("release.release-plan.json"))
            let effectsURL = URL(fileURLWithPath: root + "/effects/" + scenario + ".json")
            let before = try JSONDecoder().decode(HandoffEffects.self,
                from: Data(contentsOf: URL(fileURLWithPath: root + "/" + scenario + "-before-effects.json")))
            let beforeState = try JSONDecoder().decode(ReleaseMachineState.self,
                from: Data(contentsOf: URL(fileURLWithPath: root + "/" + scenario + "-before-state.json")))
            let adapter = HandoffAdapter(plan: plan, effectsURL: effectsURL, paused: false, ambiguous: scenario == "unknown")
            let engine = ReleaseExecutionEngine(plan: plan, journal: .init(url: journalURL), adapters: try .init([adapter]))
            #expect(try engine.status().runID == beforeState.runID)
            let state = try await engine.resume()
            let after = try JSONDecoder().decode(HandoffEffects.self, from: Data(contentsOf: effectsURL))
            #expect(state.runID == runID && runID == beforeState.runID)
            #expect(state.status == (scenario == "unknown" ? .unknown : .completed))
            for stepID in before.completed { #expect(after.applications[stepID] == before.applications[stepID]) }
            if scenario == "unknown" {
                #expect(after.applications == before.applications)
                #expect(after.applications["upload"] == 1)
                #expect(state.nextAction == .requireUserAction)
            } else {
                #expect(after.applications["export"] == 1)
            }
            try JSONEncoder().encode(state).write(to: URL(fileURLWithPath: root + "/" + scenario + "-after-state.json"))
            try Data(contentsOf: effectsURL).write(to: URL(fileURLWithPath: root + "/" + scenario + "-after-effects.json"))
        }
    }
}
