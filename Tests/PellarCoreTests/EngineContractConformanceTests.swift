import PellarCore
import Foundation
import Testing

// Each test locks an engine contract rule by ID and drives the real engine against
// a real on-disk journal, so a behavior that only an adapter test covers cannot regress.

// MARK: - Fixture

/// Real journal bytes on a real filesystem, real artifact bytes, fake clock.
private struct ConformanceFixture {
    let directory: URL
    let plan: ReleasePlan
    let store: ReleaseJournalStore
    let clock: ManualClock
    let fingerprint: ReleaseArtifactFingerprint
    /// Stable, byte-identical postcondition evidence per step.
    let sealedEvidence: [String: [String: JSONValue]]

    static let runID = "11111111-2222-3333-4444-555555555555"
    static let otherRunID = "99999999-8888-7777-6666-555555555555"
    /// Fixed so re-observation stays byte-identical (O-2.1).
    static let buildUploadID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    static let remoteBuildID = "ffffffff-1111-2222-3333-444444444444"

    init(fileSystem: any ReleaseJournalFileSystem = LocalReleaseJournalFileSystem()) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "engine-contract-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let artifact = directory.appendingPathComponent("PellarSample.ipa")
        try Data("pellar-conformance-artifact".utf8).write(to: artifact)

        plan = try ReleasePlanFactory.create(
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
                    path: artifact.path,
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

        fingerprint = ReleaseArtifactFingerprint(
            path: artifact.path,
            sha256: try ArtifactHashing.sha256(of: artifact),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )

        var evidence: [String: [String: JSONValue]] = [:]
        for step in plan.steps {
            switch step.kind {
            case .archive:
                evidence[step.id] = [
                    "execution_path": .string("clean_build"),
                    "source_commit": .string(plan.source.commit),
                    "plan_hash": .string(plan.planHash),
                ]
            case .export:
                evidence[step.id] = [
                    "execution_path": .string("clean_build"),
                    "artifact_path": .string(plan.artifact.path),
                    "plan_hash": .string(plan.planHash),
                ]
            case .validateArtifact:
                evidence[step.id] = fingerprint.evidence
            // The journal requires these IDs and values to match across steps, not just to be present.
            case .upload:
                evidence[step.id] = [
                    "build_upload_id": .string(Self.buildUploadID),
                    "correlation_strength": .string("exact_build_upload_id"),
                    "remote_identity_kind": .string("build_upload"),
                ]
            case .waitForBuildProcessing:
                evidence[step.id] = [
                    "build_upload_id": .string(Self.buildUploadID),
                    "remote_build_id": .string(Self.remoteBuildID),
                    "processing_state": .string("VALID"),
                    "observed_at": .string("2026-08-09T00:10:00Z"),
                ]
            case .distributeTestFlight:
                let audience: ReleasePlan.TestFlightIntent.BetaGroup.Audience =
                    step.id == "distribute-internal-testflight" ? .internal : .external
                let targets = plan.testFlight.groups.filter { $0.audience == audience }
                var distribution: [String: JSONValue] = Dictionary(
                    uniqueKeysWithValues: step.requiredEvidence.map {
                        ($0, JSONValue.string("\(step.id)-\($0)"))
                    }
                )
                distribution["build_upload_id"] = .string(Self.buildUploadID)
                distribution["remote_build_id"] = .string(Self.remoteBuildID)
                distribution["group_visibility"] = .string("visible")
                distribution["group_ids"] = .array(targets.map { .string($0.id) })
                distribution["distribution_modes"] = .object(
                    Dictionary(
                        uniqueKeysWithValues: targets.map {
                            ($0.id, JSONValue.string($0.distribution.rawValue))
                        }
                    )
                )
                evidence[step.id] = distribution
            default:
                evidence[step.id] = Dictionary(
                    uniqueKeysWithValues: step.requiredEvidence.map {
                        ($0, JSONValue.string("\(step.id)-\($0)"))
                    }
                )
            }
        }
        sealedEvidence = evidence

        store = ReleaseJournalStore(url: directory.appendingPathComponent("journal.jsonl"), fileSystem: fileSystem)
        clock = ManualClock()
    }

    var journalURL: URL { store.url }
    /// `upload` — the first irreversible remote write in the canonical taxonomy.
    var irreversibleStep: ReleasePlan.ReleaseStep { plan.steps[3] }

    func allExcept(_ step: ReleasePlan.ReleaseStep) -> Set<String> {
        Set(plan.steps.filter { $0.id != step.id }.map(\.id))
    }

    func engine(
        adapter: ContractAdapter,
        applyAuthorizer: any ReleaseApplyAuthorizing = PermissiveReleaseApplyAuthorizer(),
        credentialIdentity: APICredentialIdentity? = nil,
        stepSigningEvidence: (@Sendable (ReleasePlan.StepKind) -> JSONValue)? = nil
    ) throws -> ReleaseExecutionEngine {
        ReleaseExecutionEngine(
            plan: plan, journal: store, adapters: try ReleaseAdapterSet([adapter]),
            clock: clock, applyAuthorizer: applyAuthorizer, credentialIdentity: credentialIdentity, stepSigningEvidence: stepSigningEvidence
        )
    }

    func loadJournal() throws -> ReleaseJournal { try store.load(boundTo: plan) }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

private final class ManualClock: ReleaseExecutionClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_787_760_000)
    private var sleeps: [Int] = []

    func now() -> Date { lock.withLock { date } }

    func sleep(seconds: Int) async throws {
        try Task.checkCancellation()
        lock.withLock {
            sleeps.append(seconds)
            date = date.addingTimeInterval(TimeInterval(seconds))
        }
    }

    var recordedSleeps: [Int] { lock.withLock { sleeps } }
}

private struct ConcurrentIntentAuthorizer: ReleaseApplyAuthorizing {
    let store: ReleaseJournalStore
    let clock: ManualClock

    func authorize(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?, journalEvents: [ReleaseJournalEvent]
    ) -> ReleaseApplyAuthorizationDecision {
        _ = try? store.append(
            ReleaseJournalAppend(
                kind: .applyStarted, stepID: step.id,
                attemptID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                evidence: ["replaySafety": .string("idempotent_by_attempt_id"), "_ops_signing_identity": .null]
            ), boundTo: plan, at: clock.now()
        )
        return .init(allowed: true, message: "authorized", recoverySuggestion: "reconcile")
    }
}

private struct ConcurrentRecoveryAuthorizer: ReleaseApplyAuthorizing {
    let store: ReleaseJournalStore
    let clock: ManualClock

    func authorize(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?, journalEvents: [ReleaseJournalEvent]
    ) -> ReleaseApplyAuthorizationDecision {
        if let observed = journalEvents.last, observed.kind == .stepObserved,
            observed.evidence["_ops_recovery_attempt_id"] != nil,
            let started = journalEvents.last(where: { $0.stepID == step.id && $0.kind == .applyStarted }) {
            _ = try? store.append(
                .init(kind: .applyStarted, stepID: step.id, attemptID: started.attemptID,
                      evidence: started.evidence),
                boundTo: plan, at: clock.now(), expectedJournalHead: observed.eventHash
            )
        }
        return .init(allowed: true, message: "authorized", recoverySuggestion: "reconcile")
    }
}

// MARK: - Adapter

/// One configurable fake adapter. It models adapter mistakes the contract
/// forbids, so the engine consequence is observable.
private actor ContractAdapter: ReleaseExecutionAdapter {
    enum ObserveMode: Sendable {
        case normal
        case remoteReadFailure
        /// O-1 compliant: a missing *local* prerequisite reports `.unknown`.
        case localPrerequisiteMissingReportsUnknown
        /// O-1 violation: a missing local prerequisite reported as definitively unsatisfied.
        case localPrerequisiteMissingReportsNotSatisfiedDefinitive
    }

    enum ApplyMode: Sendable {
        case succeed
        /// The preflight the adapter should have reported at observe time.
        case preflightFailed
        case alwaysDeferred
        case abortedOnce
        case ambiguousCarryingBindingIdentity
        case ambiguousWithoutEvidence
        case lostResponse
        case ambiguousOnce
        case ambiguousThenDeferred
        case deferredThenUnconfirmed
        case failedLocallyOnce
        case failedLocallyAlways
        case failedLocallyWithoutArtifactEvidence
    }

    enum ProofMode: Sendable { case none, exact, wrongAttempt }

    nonisolated let supportedKinds: Set<ReleasePlan.StepKind>
    nonisolated let safety: ReleaseReplaySafety

    private let targetStepID: String?
    private let sealedEvidence: [String: [String: JSONValue]]
    private let observeMode: ObserveMode
    private let applyMode: ApplyMode
    private let proofMode: ProofMode
    /// O-2.2: does the adapter check authorization before or after the
    /// sealed-step short circuit?
    private let authorizationGateRunsBeforeSealShortCircuit: Bool
    /// Keys whose value is re-derived on every observe (O-2.1 probe).
    private let transientEvidenceKeys: Set<String>

    private var satisfied: Set<String>
    private var localPrerequisiteReady: Bool
    private var authorizationValid = true
    private var observeCalls: [String] = []
    private var applyCalls: [(step: String, attemptID: String)] = []
    private var pauseFirst = false
    private var release: CheckedContinuation<Void, Never>?
    func pauseFirstDispatch() { pauseFirst = true }
    func isDispatchBlocked() -> Bool { release != nil }
    func unblockDispatch() { release?.resume(); release = nil }
    private var observeRound = 0
    private var dispatchDates: [String] = []
    func observedDispatchDates() -> [String] { dispatchDates }

    init(
        plan: ReleasePlan,
        sealedEvidence: [String: [String: JSONValue]],
        targetStepID: String? = nil,
        safety: ReleaseReplaySafety = .idempotentByAttemptID,
        initiallySatisfied: Set<String> = [],
        observeMode: ObserveMode = .normal,
        applyMode: ApplyMode = .succeed,
        proofMode: ProofMode = .none,
        localPrerequisiteReady: Bool = true,
        authorizationGateRunsBeforeSealShortCircuit: Bool = false,
        transientEvidenceKeys: Set<String> = []
    ) {
        self.supportedKinds = Set(plan.steps.map(\.kind))
        self.sealedEvidence = sealedEvidence
        self.targetStepID = targetStepID
        self.safety = safety
        self.satisfied = initiallySatisfied
        self.observeMode = observeMode
        self.applyMode = applyMode
        self.proofMode = proofMode
        self.localPrerequisiteReady = localPrerequisiteReady
        self.authorizationGateRunsBeforeSealShortCircuit =
            authorizationGateRunsBeforeSealShortCircuit
        self.transientEvidenceKeys = transientEvidenceKeys
    }

    nonisolated func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        safety
    }

    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        observeCalls.append(step.id)
        observeRound += 1

        // O-2.2: checking the grant before the sealed short circuit halts read-only passes.
        if authorizationGateRunsBeforeSealShortCircuit, !authorizationValid {
            return ReleaseStepObservation(
                state: .unknown,
                confidence: .unknown,
                message: "release authorization expired",
                recoverySuggestion: "Re-authorize the run, then rerun reconcile."
            )
        }

        if satisfied.contains(step.id) {
            return ReleaseStepObservation(
                state: .satisfied,
                confidence: .definitive,
                evidence: evidence(for: step)
            )
        }

        if isTarget(step) {
            switch observeMode {
            case .normal:
                break
            case .remoteReadFailure:
                throw OpsError(code: .remoteStateError, message: "PRIVATE_VALUE", details: [
                    "httpStatus": .int(409), "path": .string("PRIVATE_PATH"),
                    "ascDiagnostics": .array([.object(["code": .string("STATE_ERROR"), "detail": .string("PRIVATE_VALUE")])]),
                ])
            case .localPrerequisiteMissingReportsUnknown where !localPrerequisiteReady:
                return ReleaseStepObservation(
                    state: .unknown,
                    confidence: .unknown,
                    message: "local release authorization is missing",
                    recoverySuggestion:
                        "Grant the release authorization, then rerun resume; no write was attempted."
                )
            case .localPrerequisiteMissingReportsNotSatisfiedDefinitive
            where !localPrerequisiteReady:
                return ReleaseStepObservation(
                    state: .notSatisfied,
                    confidence: .definitive,
                    evidence: ["missing_authorization": .bool(true)],
                    message: "local release authorization is missing"
                )
            default:
                break
            }
        }

        return ReleaseStepObservation(
            state: .notSatisfied,
            confidence: .definitive,
            evidence: ["remote_state": .string("absent")]
        )
    }

    func observe(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        if isTarget(step), let date = context.attemptStartedAt { dispatchDates.append(date) }
        let base = try await observe(plan: plan, step: step, artifactFingerprint: artifactFingerprint)
        guard isTarget(step), base.state == .notSatisfied,
            let attemptID = context.attemptID, proofMode != .none else { return base }
        let id = proofMode == .exact ? attemptID : "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        return .init(state: .notSatisfied, confidence: .definitive, evidence: base.evidence,
                     recoveryProof: .init(attemptID: id, evidence: ["safe": .bool(true)]))
    }

    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        applyCalls.append((step.id, attemptID))
        guard isTarget(step) else {
            satisfied.insert(step.id)
            return ReleaseStepApplication(state: .accepted)
        }
        if pauseFirst && applyCalls.count == 1 {
            await withCheckedContinuation { release = $0 }
        }
        switch applyMode {
        case .succeed:
            satisfied.insert(step.id)
            return ReleaseStepApplication(state: .accepted)
        case .preflightFailed:
            return ReleaseStepApplication(
                state: .failed,
                evidence: ["preflight": .string("missing_authorization")],
                message: "preflight rejected the write: no valid authorization",
                recoverySuggestion: "Grant the authorization and start a new run."
            )
        case .abortedOnce:
            if applyCalls.count == 1 {
                return ReleaseStepApplication(
                    state: .abortedBeforeWrite,
                    recoverySuggestion: "Repair the local prerequisite."
                )
            }
            satisfied.insert(step.id)
            return ReleaseStepApplication(state: .accepted)
        case .alwaysDeferred:
            return ReleaseStepApplication(
                state: .deferred,
                evidence: ["error_code": .string("rate_limited")],
                message: "HTTP 429",
                retryAfterSeconds: 1
            )
        case .ambiguousCarryingBindingIdentity:
            return ReleaseStepApplication(
                state: .unknown,
                evidence: [
                    "upload_request_id": .string("upload-request-1"),
                    "remote_build_id": .string("remote-build-1"),
                    "authorization_id": .string("authorization-1"),
                ],
                message: "the write timed out after the request was accepted",
                recoverySuggestion: "Reconcile using upload_request_id before any retry."
            )
        case .deferredThenUnconfirmed:
            return applyCalls.count < 3 ? .init(state: .deferred, retryAfterSeconds: 1) : .init(state: .accepted)
        case .ambiguousThenDeferred:
            if applyCalls.count == 1 {
                return .init(state: .unknown, recoverySuggestion: "Reconcile the original attempt.")
            }
            if applyCalls.count == 2 {
                return .init(state: .deferred, retryAfterSeconds: 1)
            }
            satisfied.insert(step.id)
            return .init(state: .accepted)
        case .ambiguousOnce:
            if applyCalls.count == 1 {
                return .init(state: .unknown, recoverySuggestion: "Reconcile the original attempt.")
            }
            satisfied.insert(step.id)
            return .init(state: .accepted)
        case .failedLocallyOnce where applyCalls.count > 1:
            satisfied.insert(step.id)
            return .init(state: .accepted)
        case .failedLocallyOnce, .failedLocallyAlways:
            return .init(state: .failedLocally, evidence: ["partial_artifact": .bool(false)],
                         message: "xcodebuild exited 65", recoverySuggestion: "Fix the build.")
        case .failedLocallyWithoutArtifactEvidence:
            return .init(state: .failedLocally, message: "xcodebuild exited 65",
                         recoverySuggestion: "Fix the build.")
        case .lostResponse:
            throw URLError(.timedOut)
        case .ambiguousWithoutEvidence:
            return ReleaseStepApplication(
                state: .unknown,
                message: "the write timed out",
                recoverySuggestion: "Reconcile before any retry."
            )
        }
    }

    private func isTarget(_ step: ReleasePlan.ReleaseStep) -> Bool {
        targetStepID == nil || targetStepID == step.id
    }

    private func evidence(for step: ReleasePlan.ReleaseStep) -> [String: JSONValue] {
        var base = sealedEvidence[step.id] ?? [:]
        for key in transientEvidenceKeys where base[key] != nil {
            base[key] = .string("observation-\(observeRound)")
        }
        return base
    }

    // Test control surface.
    func satisfyLocalPrerequisite() { localPrerequisiteReady = true }
    func expireAuthorization() { authorizationValid = false }
    func markSatisfied(_ stepID: String) { satisfied.insert(stepID) }
    func observedSteps() -> [String] { observeCalls }
    func applyAttempts() -> [(step: String, attemptID: String)] { applyCalls }
    func applyAttemptIDs() -> [String] { applyCalls.map(\.attemptID) }
}

// MARK: - O-1

@Suite("docs/engine.md O-1 — a missing local prerequisite is .unknown, never .notSatisfied/.definitive")
struct EngineContractO1Tests {
    @Test("observation error journals safe code/status and never dispatches a write")
    func safeObservationFailure() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target), observeMode: .remoteReadFailure)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        let state = try await engine.resume()
        #expect(state.status == .unknown)
        let journal = try fixture.loadJournal()
        let event = try #require(journal.events.last)
        #expect(event.kind == .stepUnknown)
        #expect(event.message?.contains("remote_state_error (HTTP 409)") == true)
        #expect(event.evidence["httpStatus"] == .int(409))
        let text = String(decoding: try CanonicalJSON.data(for: event), as: UTF8.self)
        #expect(!text.contains("PRIVATE_"))
        #expect(!text.contains("OpsError error 1"))
        let retried = try await engine.resume()
        #expect(retried.status == .unknown)
        #expect(await adapter.applyAttempts().isEmpty)
    }
    @Test("O-1: .unknown for a missing local prerequisite keeps the run recoverable")
    func unknownKeepsRunRecoverable() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id,
            safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target),
            observeMode: .localPrerequisiteMissingReportsUnknown,
            localPrerequisiteReady: false
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        let blocked = try await engine.resume()
        #expect(blocked.status == .unknown)
        #expect(blocked.nextAction == .requireUserAction)
        #expect(blocked.currentStepID == target.id)
        #expect(blocked.recoverySuggestion?.contains("Grant the release authorization") == true)
        // No write was even attempted: the engine never reached apply.
        #expect(await adapter.applyAttempts().isEmpty)
        let blockedJournal = try fixture.loadJournal()
        #expect(blockedJournal.events.last?.kind == .stepUnknown)
        #expect(!blockedJournal.events.contains { $0.kind == .stepFailed })

        // Fixing the prerequisite lets the same run and journal make progress again.
        await adapter.satisfyLocalPrerequisite()
        let recovered = try await engine.resume()
        #expect(recovered.status == .completed)
        #expect(await adapter.applyAttemptIDs().count == 1)
        #expect(try fixture.loadJournal().events.last?.kind == .runCompleted)
    }

    @Test("O-1 counter-proof: .notSatisfied/.definitive for the same cause burns the run permanently")
    func notSatisfiedDefinitiveBurnsRun() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id,
            safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target),
            observeMode: .localPrerequisiteMissingReportsNotSatisfiedDefinitive,
            applyMode: .preflightFailed,
            localPrerequisiteReady: false
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        // .notSatisfied/.definitive reads as "please write", so the failed preflight becomes step_failed.
        let failed = try await engine.resume()
        #expect(failed.status == .failed)
        #expect(await adapter.applyAttemptIDs().count == 1)
        #expect(try fixture.loadJournal().events.last?.kind == .stepFailed)

        // Fixing the cause does not help: reconcile returns before observing.
        await adapter.satisfyLocalPrerequisite()
        let observedBefore = await adapter.observedSteps().count
        let stillFailed = try await engine.resume()
        #expect(stillFailed.status == .failed)
        #expect(await adapter.observedSteps().count == observedBefore)
        #expect(await adapter.applyAttemptIDs().count == 1)

        // Nor does a fresh runID: the journal is bound to one run for one plan.
        #expect(throws: ReleaseJournalError.self) {
            _ = try engine.start(runID: ConformanceFixture.otherRunID)
        }
    }
}

// MARK: - O-2

@Suite("docs/engine.md O-2 — re-observing a sealed step must be byte-stable")
struct EngineContractO2Tests {
    @Test("O-2: a sealed step re-observed after remote progress stays sealed when evidence is byte-identical")
    func byteIdenticalReobservationStaysSealed() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            initiallySatisfied: Set(fixture.plan.steps.map(\.id))
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        #expect(try await engine.reconcile().status == .completed)
        let afterFirst = try Data(contentsOf: fixture.journalURL)
        let observedOnce = await adapter.observedSteps()
        #expect(observedOnce.count == fixture.plan.steps.count)

        // The second pass re-observes every sealed step and must add nothing.
        #expect(try await engine.reconcile().status == .completed)
        let observedTwice = await adapter.observedSteps()
        #expect(observedTwice.count == fixture.plan.steps.count * 2)
        #expect(observedTwice.contains(fixture.plan.steps[0].id))
        #expect(try Data(contentsOf: fixture.journalURL) == afterFirst)
        #expect(await adapter.applyAttempts().isEmpty)
    }

    @Test("O-2: sealed evidence carrying a transient value halts the run on re-observation")
    func transientSealedEvidenceHaltsRun() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        // `observed_at` is required evidence for wait-for-build-processing and transient by construction.
        let waitStep = fixture.plan.steps[4]
        #expect(waitStep.requiredEvidence.contains("observed_at"))
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            initiallySatisfied: Set(fixture.plan.steps.map(\.id)),
            transientEvidenceKeys: ["observed_at"]
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        #expect(try await engine.reconcile().status == .completed)
        let halted = try await engine.reconcile()
        #expect(halted.status == .unknown)
        #expect(halted.currentStepID == waitStep.id)
        #expect(halted.recoverySuggestion?.contains("prior and current evidence") == true)
        #expect(try fixture.loadJournal().events.last?.kind == .stepUnknown)
        // The engine stopped rather than re-writing: no apply was attempted.
        #expect(await adapter.applyAttempts().isEmpty)
    }

    @Test("O-2 clause 2: the sealed short circuit must precede the authorization check")
    func sealShortCircuitPrecedesAuthorizationCheck() async throws {
        // Compliant: seal first, so an expired grant does not stop a read-only pass.
        let compliant = try ConformanceFixture()
        defer { compliant.cleanUp() }
        let compliantAdapter = ContractAdapter(
            plan: compliant.plan,
            sealedEvidence: compliant.sealedEvidence,
            initiallySatisfied: Set(compliant.plan.steps.map(\.id)),
            authorizationGateRunsBeforeSealShortCircuit: false
        )
        let compliantEngine = try compliant.engine(adapter: compliantAdapter)
        _ = try compliantEngine.start(runID: ConformanceFixture.runID)
        #expect(try await compliantEngine.reconcile().status == .completed)
        await compliantAdapter.expireAuthorization()
        #expect(try await compliantEngine.reconcile().status == .completed)

        // Violating: the gate runs first and halts a run with nothing to write.
        let violating = try ConformanceFixture()
        defer { violating.cleanUp() }
        let violatingAdapter = ContractAdapter(
            plan: violating.plan,
            sealedEvidence: violating.sealedEvidence,
            initiallySatisfied: Set(violating.plan.steps.map(\.id)),
            authorizationGateRunsBeforeSealShortCircuit: true
        )
        let violatingEngine = try violating.engine(adapter: violatingAdapter)
        _ = try violatingEngine.start(runID: ConformanceFixture.runID)
        #expect(try await violatingEngine.reconcile().status == .completed)
        await violatingAdapter.expireAuthorization()
        let halted = try await violatingEngine.reconcile()
        #expect(halted.status == .unknown)
        #expect(halted.currentStepID == violating.plan.steps[0].id)
    }
}

// MARK: - A-1

@Suite("docs/engine.md A-1 — .failed is a permanent terminal state")
struct EngineContractA1Tests {
    @Test("A-1: step_failed freezes reconcile, the failed step's journal and the runID binding")
    func failedIsPermanent() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id,
            initiallySatisfied: fixture.allExcept(target),
            applyMode: .preflightFailed
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        let failed = try await engine.resume()
        #expect(failed.status == .failed)
        #expect(failed.nextAction == .requireUserAction)
        let frozenBytes = try Data(contentsOf: fixture.journalURL)

        // 1. reconcile() returns before observing anything.
        let observedBefore = await adapter.observedSteps().count
        #expect(try await engine.reconcile().status == .failed)
        #expect(await adapter.observedSteps().count == observedBefore)

        // 2. The journal refuses every append that names the failed step.
        for kind in [
            ReleaseJournalEvent.Kind.stepObserved, .stepUnknown, .stepSucceeded,
        ] {
            #expect(throws: ReleaseJournalError.self) {
                _ = try fixture.store.append(
                    ReleaseJournalAppend(
                        kind: kind,
                        stepID: target.id,
                        evidence: fixture.sealedEvidence[target.id] ?? [:],
                        message: "post-failure append",
                        recoverySuggestion: "post-failure append"
                    ),
                    boundTo: fixture.plan,
                    at: fixture.clock.now()
                )
            }
        }
        // ... and refuses to seal the run at all.
        #expect(throws: ReleaseJournalError.self) {
            _ = try fixture.store.append(
                ReleaseJournalAppend(kind: .runCompleted),
                boundTo: fixture.plan,
                at: fixture.clock.now()
            )
        }

        // 3. A different runID cannot rescue it: one journal, one run.
        #expect(throws: ReleaseJournalError.self) {
            _ = try engine.start(runID: ConformanceFixture.otherRunID)
        }

        #expect(try Data(contentsOf: fixture.journalURL) == frozenBytes)
    }

    @Test("A-1 boundary: the freeze is scoped, not a blanket append ban")
    func failedFreezeIsScoped() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id,
            initiallySatisfied: fixture.allExcept(target),
            applyMode: .preflightFailed
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .failed)

        // A step after the failed one is rejected by the prefix rule, not the failure rule.
        #expect(throws: ReleaseJournalError.self) {
            _ = try fixture.store.append(
                ReleaseJournalAppend(
                    kind: .stepObserved,
                    stepID: fixture.plan.steps[4].id,
                    message: "later step"
                ),
                boundTo: fixture.plan,
                at: fixture.clock.now()
            )
        }

        // A satisfied prefix step still accepts appends: A-1 bans only the failed step and run_completed.
        let extended = try fixture.store.append(
            ReleaseJournalAppend(
                kind: .stepObserved,
                stepID: fixture.plan.steps[0].id,
                message: "prefix step still writable after terminal failure"
            ),
            boundTo: fixture.plan,
            at: fixture.clock.now()
        )
        #expect(extended.events.last?.stepID == fixture.plan.steps[0].id)
        #expect(try await engine.reconcile().status == .failed)
        #expect(try engine.status().nextAction == .requireUserAction)
        #expect(throws: ReleaseJournalError.self) {
            _ = try fixture.store.append(
                ReleaseJournalAppend(kind: .runCompleted),
                boundTo: fixture.plan,
                at: fixture.clock.now()
            )
        }
    }
}

// MARK: - A-2

@Suite("docs/engine.md A-2 — an ambiguous write must be self-sufficient")
struct EngineContractA2Tests {
    @Test("A-2: an ambiguous write carrying binding identity keeps the durable recovery path usable")
    func ambiguousWriteWithIdentityIsRecoverable() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id,
            safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target),
            applyMode: .ambiguousCarryingBindingIdentity
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        let ambiguous = try await engine.resume()
        #expect(ambiguous.status == .unknown)
        #expect(ambiguous.nextAction == .requireUserAction)

        // The identity survives in the durable journal and in machine state,
        // which is what an operator/agent reconciles the remote side with.
        let latest = try #require(ambiguous.latestEvidence[target.id])
        #expect(latest["upload_request_id"] == .string("upload-request-1"))
        #expect(latest["remote_build_id"] == .string("remote-build-1"))
        #expect(latest["authorization_id"] == .string("authorization-1"))
        let event = try #require(fixture.loadJournal().events.last)
        #expect(event.kind == .stepUnknown)
        #expect(event.evidence["upload_request_id"] == .string("upload-request-1"))
    }

    @Test("A-2: ambiguous writes retain durable attempt identity and never blindly replay")
    func ambiguousWriteWithoutRemoteIdentityRemainsTraceable() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .idempotentByAttemptID,
            initiallySatisfied: fixture.allExcept(target), applyMode: .ambiguousWithoutEvidence
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        let state = try await engine.resume()
        let attempts = await adapter.applyAttemptIDs()
        #expect(attempts.count == 1)
        let latest = try #require(state.latestEvidence[target.id])
        #expect(latest["attempt_id"] == .string(attempts[0]))
        #expect(latest["attempt_started_at"] != nil)
        #expect(latest["remote_build_id"] == nil)
        #expect(try await engine.reconcile().status == .unknown)
        #expect(try await engine.resume().status == .unknown)
        #expect(await adapter.applyAttemptIDs() == attempts)
    }

    @Test("A-2: matching positive proof resumes the original irreversible attempt")
    func proofResumesSameAttempt() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target), applyMode: .ambiguousOnce, proofMode: .exact
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .unknown)
        #expect(try await engine.resume().status == .completed)
        let ids = await adapter.applyAttemptIDs()
        #expect(ids.count == 2)
        #expect(Set(ids).count == 1)
        let starts = try fixture.loadJournal().events.filter { $0.kind == .applyStarted && $0.stepID == target.id }
        #expect(starts.count == 2)
        #expect(starts[0].evidence == starts[1].evidence)
        #expect(starts[0].evidence["_ops_initial_observation"] == .object(["remote_state": .string("absent")]))
    }

    @Test func inFlightDispatchHasOneOwner() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, initiallySatisfied: fixture.allExcept(target), applyMode: .ambiguousOnce, proofMode: .exact)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        await adapter.pauseFirstDispatch()
        let owner = Task { try await engine.resume() }
        while !(await adapter.isDispatchBlocked()) { await Task.yield() }
        let contender = await Task { try await engine.resume() }.result
        #expect(throws: ReleaseJournalError.self) { try contender.get() }
        await adapter.unblockDispatch()
        _ = await owner.result
        #expect(await adapter.applyAttemptIDs().count == 1)
    }

    @Test("A-2: concurrent recovery claims cannot both consume one proof")
    func recoveryProofClaimIsAtomic() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target), applyMode: .ambiguousOnce, proofMode: .exact
        )
        let engine = try fixture.engine(adapter: adapter, applyAuthorizer:
            ConcurrentRecoveryAuthorizer(store: fixture.store, clock: fixture.clock))
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .unknown)
        await #expect(throws: ReleaseJournalError.self) { try await engine.resume() }
        #expect(await adapter.applyAttemptIDs().count == 1)
        let events = try fixture.loadJournal().events
        #expect(events.filter { $0.kind == .applyStarted && $0.stepID == target.id }.count == 2)
    }

    @Test("A-3: deferral during recovery never closes the earlier ambiguous call")
    func deferredRecoveryRemainsUnresolved() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target), applyMode: .ambiguousThenDeferred,
            proofMode: .exact
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .unknown)
        #expect(try await engine.resume().status == .waiting)
        let events = try fixture.loadJournal().events
        let deferred = try #require(events.last { $0.kind == .stepWaiting && $0.stepID == target.id })
        #expect(deferred.attemptID == nil)
        #expect(await adapter.applyAttemptIDs().count == 2)
        try await fixture.clock.sleep(seconds: 1)
        #expect(try await engine.resume().status == .completed)
        let ids = await adapter.applyAttemptIDs()
        #expect(ids.count == 3)
        #expect(Set(ids).count == 1)
    }

    @Test("A-2: a proof for another attempt cannot authorize recovery")
    func wrongAttemptProofIsRejected() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target), applyMode: .ambiguousOnce, proofMode: .wrongAttempt
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .unknown)
        #expect(try await engine.resume().status == .unknown)
        #expect(await adapter.applyAttemptIDs().count == 1)
    }

    @Test("A-2: credential identity changes block observation of an unresolved attempt")
    func changedIdentityBlocksObservation() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, initiallySatisfied: fixture.allExcept(target),
            applyMode: .ambiguousOnce, proofMode: .exact
        )
        let original = APICredentialIdentity.team(issuerID: "issuer-a", keyID: "key-a")
        let changed = APICredentialIdentity.team(issuerID: "issuer-b", keyID: "key-b")
        let first = try fixture.engine(adapter: adapter, credentialIdentity: original)
        _ = try first.start(runID: ConformanceFixture.runID)
        #expect(try await first.resume().status == .unknown)
        await adapter.markSatisfied(target.id)
        let count = await adapter.observedSteps().filter { $0 == target.id }.count
        let second = try fixture.engine(adapter: adapter, credentialIdentity: changed)
        #expect(try await second.reconcile().status == .unknown)
        #expect(await adapter.observedSteps().filter { $0 == target.id }.count == count)
        #expect(await adapter.applyAttemptIDs().count == 1)
    }

    @Test
    func changedOperationRouteStopsBeforeReadingOrWriting() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, initiallySatisfied: fixture.allExcept(target),
            applyMode: .ambiguousOnce, proofMode: .exact
        )
        let first = try fixture.engine(adapter: adapter, stepSigningEvidence: { _ in .object(["default": .object(["kind": "team", "issuerID": "issuer", "keyID": "A"]), "operations": .object([:])]) })
        _ = try first.start(runID: ConformanceFixture.runID)
        #expect(try await first.resume().status == .unknown)
        await adapter.markSatisfied(target.id)
        let count = await adapter.observedSteps().count
        let second = try fixture.engine(adapter: adapter, stepSigningEvidence: { _ in .object(["default": .object(["kind": "team", "issuerID": "issuer", "keyID": "B"]), "operations": .object([:])]) })
        #expect(try await second.reconcile().status == .unknown)
        #expect(await adapter.observedSteps().count == count)
        #expect(await adapter.applyAttemptIDs().count == 1)
    }

    @Test("A-3: credential identity changes block observation of deferred attempts")
    func deferredIdentityBlocksObservation() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, initiallySatisfied: fixture.allExcept(target), applyMode: .alwaysDeferred
        )
        let first = try fixture.engine(adapter: adapter,
            credentialIdentity: .team(issuerID: "issuer-a", keyID: "key-a"))
        _ = try first.start(runID: ConformanceFixture.runID)
        #expect(try await first.resume().status == .waiting)
        let count = await adapter.observedSteps().filter { $0 == target.id }.count
        let second = try fixture.engine(adapter: adapter,
            credentialIdentity: .team(issuerID: "issuer-a", keyID: "key-b"))
        #expect(try await second.resume().status == .unknown)
        #expect(await adapter.observedSteps().filter { $0 == target.id }.count == count)
    }

    @Test("A-2: a lost response retains attempt identity and cannot be resent")
    func lostResponseRemainsTraceable() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .idempotentByAttemptID,
            initiallySatisfied: fixture.allExcept(target), applyMode: .lostResponse
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        let state = try await engine.resume()
        let attempts = await adapter.applyAttemptIDs()
        #expect(attempts.count == 1)
        #expect(state.latestEvidence[target.id]?["attempt_id"] == .string(attempts[0]))
        #expect(try await engine.resume().status == .unknown)
        #expect(await adapter.applyAttemptIDs() == attempts)
    }

}

// MARK: - A-3

@Suite("docs/engine.md A-3 — .deferred must not replay an irreversible write")
struct EngineContractA3Tests {
    @Test("A-3: a concurrent durable intent rejects a stale protected dispatch")
    func concurrentIntentRejectsStaleDispatch() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .idempotentByAttemptID,
            initiallySatisfied: fixture.allExcept(target)
        )
        let engine = try fixture.engine(
            adapter: adapter,
            applyAuthorizer: ConcurrentIntentAuthorizer(store: fixture.store, clock: fixture.clock)
        )
        _ = try engine.start(runID: ConformanceFixture.runID)
        await #expect(throws: ReleaseJournalError.self) { try await engine.resume() }
        #expect(await adapter.applyAttemptIDs().isEmpty)
        #expect(try fixture.loadJournal().events.last?.kind == .applyStarted)
        #expect(try await engine.resume().status == .unknown)
        #expect(await adapter.applyAttemptIDs().isEmpty)
    }

    @Test("A-4: a proven unsent attempt permits a fresh resume after local repair")
    func provenUnsentAttemptCanResume() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target), applyMode: .abortedOnce
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume(maxWaitSeconds: 10).status == .unknown)
        let first = await adapter.applyAttemptIDs()
        #expect(first.count == 1)
        #expect(try await engine.resume().status == .completed)
        let attempts = await adapter.applyAttemptIDs()
        #expect(attempts.count == 2)
        #expect(Set(attempts).count == 2)
    }

    @Test("A-3: retry delay survives separate resumes and each deferral closes its attempt")
    func deferredDelayAcrossResumes() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, initiallySatisfied: fixture.allExcept(target),
            applyMode: .alwaysDeferred
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .waiting)
        #expect(try await engine.resume().status == .waiting)
        #expect(await adapter.applyAttemptIDs().count == 1)
        try await fixture.clock.sleep(seconds: 1)
        #expect(try await engine.resume().status == .waiting)
        let ids = await adapter.applyAttemptIDs()
        #expect(ids.count == 2)
        #expect(Set(ids).count == 2)
    }

    @Test func unconfirmedThirdDispatchPersistsUnknown() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, initiallySatisfied: fixture.allExcept(target),
            applyMode: .deferredThenUnconfirmed, proofMode: .exact)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        let result = try await engine.resume(maxWaitSeconds: 8)
        #expect(await adapter.applyAttemptIDs().count == 3)
        #expect(result.status == .unknown)
        #expect(try engine.status() == result)
    }

    @Test func observationWindowStartsAtLatestDispatch() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, initiallySatisfied: fixture.allExcept(target),
            applyMode: .ambiguousThenDeferred, proofMode: .exact)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .unknown)
        try await fixture.clock.sleep(seconds: 61)
        #expect(try await engine.resume().status == .waiting)
        _ = try await engine.reconcile()
        let dates = await adapter.observedDispatchDates()
        let latest = try #require(fixture.loadJournal().events.last { $0.kind == .applyStarted && $0.stepID == target.id })
        #expect(dates.last == latest.occurredAt)
    }

    @Test("A-3: deferred retries respect delay and cap at three calls per resume")
    func deferredRetryBudget() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan, sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id, safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: fixture.allExcept(target), applyMode: .alwaysDeferred
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume(maxWaitSeconds: 8).status == .waiting)
        let attempts = await adapter.applyAttemptIDs()
        #expect(attempts.count == 3)
        #expect(Set(attempts).count == 3)
        #expect(fixture.clock.recordedSleeps == [1, 1])
    }

}

// MARK: - P-1

@Suite("docs/engine.md P-1 — declared preconditions are advisory by decision")
struct EngineContractP1Tests {
    @Test("P-1: an unmet declared precondition does not stop the engine; the adapter's preflight decides")
    func unmetPreconditionIsLeftToAdapterPreflight() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        #expect(target.advisoryPreconditions == ["artifact_fingerprint_bound_to_plan"])
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id,
            initiallySatisfied: fixture.allExcept(target),
            observeMode: .localPrerequisiteMissingReportsNotSatisfiedDefinitive,
            applyMode: .preflightFailed,
            localPrerequisiteReady: false
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        let state = try await engine.resume()

        #expect(await adapter.applyAttemptIDs().count == 1)
        #expect(state.status == .failed)
        #expect(state.recoverySuggestion == "Grant the authorization and start a new run.")
    }
}

// MARK: - G-1 / G-2

@Suite("docs/engine.md G — authorization hierarchy")
struct EngineContractGTests {
    @Test("G-1: the engine's default composition installs no authorization gate")
    func defaultCompositionHasNoAuthorizationGate() async throws {
        // Pins the permissive default, which is why the CLI must install `ReleaseAuthorizationBundle`.
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id,
            initiallySatisfied: fixture.allExcept(target),
            applyMode: .succeed
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        let state = try await engine.resume()

        #expect(state.status == .completed)
        #expect(target.irreversible)
        #expect(await adapter.applyAttemptIDs().count == 1)
    }

    @Test("G-1: an installed gate denies the irreversible write before the adapter")
    func installedGateBlocksIrreversibleApply() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let target = fixture.irreversibleStep
        let adapter = ContractAdapter(
            plan: fixture.plan,
            sealedEvidence: fixture.sealedEvidence,
            targetStepID: target.id,
            initiallySatisfied: fixture.allExcept(target),
            applyMode: .succeed
        )
        let engine = try fixture.engine(
            adapter: adapter, applyAuthorizer: DenyingApplyAuthorizer()
        )
        _ = try engine.start(runID: ConformanceFixture.runID)

        let state = try await engine.resume()

        // The gate runs before the adapter: nothing was applied, and the run
        // stops asking for the operator rather than failing terminally.
        #expect(state.status != .completed)
        #expect(await adapter.applyAttemptIDs().isEmpty)
    }
}

private struct DenyingApplyAuthorizer: ReleaseApplyAuthorizing, Sendable {
    func authorize(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        journalEvents: [ReleaseJournalEvent]
    ) -> ReleaseApplyAuthorizationDecision {
        .init(
            allowed: false,
            message: "No exact grant covers this step.",
            recoverySuggestion: "Obtain an authorization bound to this exact plan and step."
        )
    }
}

// MARK: - A-5

@Suite("docs/engine.md A-5 — a definite local failure closes its attempt within a per-run limit")
struct EngineContractA5Tests {
    private func adapter(_ fixture: ConformanceFixture, target: ReleasePlan.ReleaseStep,
                         mode: ContractAdapter.ApplyMode) -> ContractAdapter {
        ContractAdapter(plan: fixture.plan, sealedEvidence: fixture.sealedEvidence, targetStepID: target.id,
                        safety: .safeToRepeat, initiallySatisfied: fixture.allExcept(target), applyMode: mode)
    }

    @Test("A-5: only resume with the exact reviewed failure starts a fresh archive attempt")
    func localFailureRetriesInSameRun() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let archive = fixture.plan.steps[0]
        let adapter = adapter(fixture, target: archive, mode: .failedLocallyOnce)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        let failed = try await engine.resume(maxWaitSeconds: 60)
        #expect(failed.status == .unknown)
        #expect(failed.nextAction == .requireUserAction)
        #expect(await adapter.applyAttemptIDs().count == 1)
        let kinds = try fixture.loadJournal().events.suffix(3).map(\.kind)
        #expect(kinds == [.applyStarted, .stepWaiting, .stepUnknown])

        let failedAttempt = try #require(try fixture.loadJournal().events.last { $0.kind == .applyStarted }?.attemptID)
        let reconciled = try await engine.reconcile()
        #expect(reconciled.status == .unknown)
        #expect(reconciled.latestEvidence == failed.latestEvidence)
        #expect(try await engine.resume().status == .unknown)
        await #expect(throws: OpsError(code: .usageError,
            message: "--reviewed-archive-attempt must name the most recent local archive failure: \(failedAttempt).")) {
            try await engine.resume(reviewedArchiveAttemptID: UUID().uuidString.lowercased())
        }
        #expect(await adapter.applyAttemptIDs().count == 1)
        #expect(try await engine.resume(reviewedArchiveAttemptID: failedAttempt).status == .completed)
        let attempts = await adapter.applyAttemptIDs()
        #expect(attempts.count == 2)
        #expect(Set(attempts).count == 2)
        #expect(try fixture.loadJournal().events.filter { $0.kind == .applyStarted }.count == 2)
    }

    @Test("A-5: the attempt limit turns the last local failure into step_failed")
    func attemptLimitIsTerminal() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let archive = fixture.plan.steps[0]
        let adapter = adapter(fixture, target: archive, mode: .failedLocallyAlways)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .unknown)
        let first = try #require(await adapter.applyAttemptIDs().last)
        #expect(try await engine.resume(reviewedArchiveAttemptID: first).status == .unknown)
        let second = try #require(await adapter.applyAttemptIDs().last)
        await #expect(throws: OpsError(code: .usageError,
            message: "--reviewed-archive-attempt must name the most recent local archive failure: \(second).")) {
            try await engine.resume(reviewedArchiveAttemptID: first)
        }
        #expect(await adapter.applyAttemptIDs().count == 2)
        #expect(try await engine.resume(reviewedArchiveAttemptID: second).status == .failed)
        #expect(try await engine.resume().status == .failed)
        #expect(await adapter.applyAttemptIDs().count == ReleaseLocalRetryPolicy.maximumAttempts)
    }

    @Test("A-5: interruption after publishing the close never loses a failure from the retry budget")
    func interruptionAfterCloseCountsFailure() async throws {
        let fixture = try ConformanceFixture(fileSystem: StopAfterClosingArchiveAttempt())
        defer { fixture.cleanUp() }
        let archive = fixture.plan.steps[0]
        let adapter = adapter(fixture, target: archive, mode: .failedLocallyAlways)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)

        await #expect(throws: ReleaseJournalError.self) { try await engine.resume() }
        let first = try #require(await adapter.applyAttemptIDs().last)
        #expect(ReleaseLocalRetryPolicy.recordedFailures(for: archive.id, in: try fixture.loadJournal().events) == 1)
        #expect(try engine.status().status == .unknown)
        #expect(try await engine.resume(reviewedArchiveAttemptID: first).status == .unknown)
        let second = try #require(await adapter.applyAttemptIDs().last)
        #expect(try await engine.resume(reviewedArchiveAttemptID: second).status == .failed)
        #expect(await adapter.applyAttemptIDs().count == 3)
    }

    @Test("A-5: an irreversible step cannot close an attempt as a local failure")
    func irreversibleStepStaysUnresolved() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let adapter = adapter(fixture, target: fixture.irreversibleStep, mode: .failedLocallyAlways)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .unknown)
        #expect(try fixture.loadJournal().events.contains { $0.kind == .stepWaiting } == false)
        #expect(try await engine.resume().status == .unknown)
        #expect(await adapter.applyAttemptIDs().count == 1)
    }

    @Test("A-5: without explicit no-partial-artifact evidence the attempt stays unresolved")
    func missingArtifactEvidenceStaysUnresolved() async throws {
        let fixture = try ConformanceFixture()
        defer { fixture.cleanUp() }
        let archive = fixture.plan.steps[0]
        let adapter = adapter(fixture, target: archive, mode: .failedLocallyWithoutArtifactEvidence)
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: ConformanceFixture.runID)
        #expect(try await engine.resume().status == .unknown)
        #expect(try await engine.resume().status == .unknown)
        #expect(await adapter.applyAttemptIDs().count == 1)
        #expect(ReleaseLocalRetryPolicy.recordedFailures(for: archive.id, in: try fixture.loadJournal().events) == 0)
    }
}

private final class StopAfterClosingArchiveAttempt: ReleaseJournalFileSystem, @unchecked Sendable {
    private let storage = MemoryJournalFileSystem()
    private let lock = NSLock()
    private var interrupted = false

    func readIfPresent(at url: URL) throws -> Data? { try storage.readIfPresent(at: url) }

    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        try lock.withLock {
            try storage.compareAndSwap(at: url, expected: expected, replacement: replacement)
            let tail = replacement.split(separator: 0x0A).suffix(2)
            if !interrupted, try tail.contains(where: {
                let event = try JSONDecoder().decode(ReleaseJournalEvent.self, from: Data($0))
                return event.kind == .stepWaiting && event.attemptID != nil
            }) {
                interrupted = true
                throw ReleaseJournalError(issues: ["Interrupted after publishing the archive closure"], fault: .conflict)
            }
        }
    }
}
