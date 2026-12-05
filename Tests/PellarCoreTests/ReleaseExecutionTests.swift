import PellarCore
import Foundation
import Testing

private struct TrustArtifactVerifier: ReleaseArtifactVerifying {
    func verifyArtifact(
        _ fingerprint: ReleaseArtifactFingerprint,
        against plan: ReleasePlan
    ) throws {}
}

private final class CountingArtifactVerifier: ReleaseArtifactVerifying, @unchecked Sendable {
    private let lock = NSLock()
    private let failingCall: Int?
    private var storage: [ReleaseArtifactFingerprint] = []

    init(failingCall: Int? = nil) { self.failingCall = failingCall }

    func verifyArtifact(
        _ fingerprint: ReleaseArtifactFingerprint,
        against plan: ReleasePlan
    ) throws {
        try fingerprint.validate(against: plan)
        let call = lock.withLock { () -> Int in
            storage.append(fingerprint)
            return storage.count
        }
        if call == failingCall {
            throw ReleasePlanValidationError(issues: ["artifact bytes changed"])
        }
    }

    var fingerprints: [ReleaseArtifactFingerprint] {
        lock.withLock { storage }
    }
}

private final class ManualExecutionClock: ReleaseExecutionClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    private var sleeps: [Int] = []

    init(date: Date = JournalFixture.date) { self.date = date }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func sleep(seconds: Int) async throws {
        try Task.checkCancellation()
        lock.withLock {
            sleeps.append(seconds)
            date = date.addingTimeInterval(TimeInterval(seconds))
        }
    }

    var recordedSleeps: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return sleeps
    }
}

private enum FakeAdapterError: Error { case interrupted }

private struct FixedApplyAuthorizer: ReleaseApplyAuthorizing {
    let decision: ReleaseApplyAuthorizationDecision

    func authorize(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        journalEvents: [ReleaseJournalEvent]
    ) -> ReleaseApplyAuthorizationDecision { decision }
}

private actor FakeReleaseAdapter: ReleaseExecutionAdapter {
    enum Behavior: Sendable {
        case succeed
        case crashBeforeOnce
        case crashAfterOnce
        case cancelBeforeOnce
        case eventual(polls: Int)
        case deferredOnce
        case failed
        case unknown
    }

    nonisolated let supportedKinds: Set<ReleasePlan.StepKind>
    nonisolated let safety: ReleaseReplaySafety
    private let targetStepID: String?
    private let providesRecoveryProof: Bool
    private var behavior: Behavior
    private var interrupted = false
    private var satisfied: Set<String>
    private var pendingPolls: [String: Int] = [:]
    private var attempts: [String] = []
    private var appliedFingerprints: [ReleaseArtifactFingerprint?] = []
    private var forcedObservations: [String: ReleaseStepObservation] = [:]

    init(
        plan: ReleasePlan,
        targetStepID: String? = nil,
        behavior: Behavior = .succeed,
        safety: ReleaseReplaySafety = .idempotentByAttemptID,
        providesRecoveryProof: Bool = false,
        initiallySatisfied: Set<String> = []
    ) {
        self.supportedKinds = Set(plan.steps.map(\.kind))
        self.targetStepID = targetStepID
        self.behavior = behavior
        self.providesRecoveryProof = providesRecoveryProof
        self.safety = safety
        self.satisfied = initiallySatisfied
    }

    nonisolated func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        safety
    }

    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws
        -> ReleaseStepObservation
    {
        if let forced = forcedObservations[step.id] { return forced }
        if let remaining = pendingPolls[step.id], remaining > 0 {
            let next = remaining - 1
            pendingPolls[step.id] = next
            if next == 0 { satisfied.insert(step.id) }
            return ReleaseStepObservation(
                state: .waiting,
                confidence: .eventuallyConsistent,
                evidence: ["remoteState": .string("processing")],
                message: "remote state is converging",
                retryAfterSeconds: 1
            )
        }
        if satisfied.contains(step.id) {
            return ReleaseStepObservation(
                state: .satisfied,
                confidence: .definitive,
                evidence: JournalFixture.evidence(for: step, plan: plan)
            )
        }
        return ReleaseStepObservation(
            state: .notSatisfied,
            confidence: .definitive,
            evidence: ["remoteState": .string("absent")]
        )
    }

    func observe(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        let observation = try await observe(plan: plan, step: step, artifactFingerprint: artifactFingerprint)
        guard providesRecoveryProof, observation.state == .notSatisfied,
            let attemptID = context.attemptID else { return observation }
        return .init(state: .notSatisfied, confidence: .definitive, evidence: observation.evidence,
                     recoveryProof: .init(attemptID: attemptID, evidence: ["equivalent_effect": .bool(true)]))
    }

    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        attempts.append(attemptID)
        appliedFingerprints.append(artifactFingerprint)
        let appliesBehavior = targetStepID == nil || targetStepID == step.id
        guard appliesBehavior else {
            satisfied.insert(step.id)
            return ReleaseStepApplication(state: .accepted)
        }
        switch behavior {
        case .succeed:
            satisfied.insert(step.id)
            return ReleaseStepApplication(state: .accepted)
        case .crashBeforeOnce where !interrupted:
            interrupted = true
            throw FakeAdapterError.interrupted
        case .crashAfterOnce where !interrupted:
            interrupted = true
            satisfied.insert(step.id)
            throw FakeAdapterError.interrupted
        case .cancelBeforeOnce where !interrupted:
            interrupted = true
            throw CancellationError()
        case .eventual(let polls):
            pendingPolls[step.id] = max(1, polls)
            return ReleaseStepApplication(state: .accepted)
        case .deferredOnce where !interrupted:
            interrupted = true
            return ReleaseStepApplication(
                state: .deferred,
                evidence: ["error_code": .string("rate_limited")],
                message: "fake rate limit",
                retryAfterSeconds: 3
            )
        case .failed:
            return ReleaseStepApplication(
                state: .failed,
                message: "fake terminal failure",
                recoverySuggestion: "fix fake input"
            )
        case .unknown:
            return ReleaseStepApplication(
                state: .unknown,
                evidence: ["response": .string("partial")],
                message: "fake partial response",
                recoverySuggestion: "query fake remote by attempt ID"
            )
        default:
            behavior = .succeed
            satisfied.insert(step.id)
            return ReleaseStepApplication(state: .accepted)
        }
    }

    func setObservation(_ observation: ReleaseStepObservation, for stepID: String) {
        forcedObservations[stepID] = observation
    }

    func markSatisfied(_ stepID: String) {
        satisfied.insert(stepID)
    }

    func attemptIDs() -> [String] { attempts }
    func fingerprintsPassedToApply() -> [ReleaseArtifactFingerprint?] { appliedFingerprints }
}

private final class EngineFixture {
    let directory: URL
    let plan: ReleasePlan
    let fileSystem: MemoryJournalFileSystem
    let store: ReleaseJournalStore
    let clock: ManualExecutionClock

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("engine-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        plan = try JournalFixture.plan()
        fileSystem = MemoryJournalFileSystem()
        store = ReleaseJournalStore(
            url: directory.appendingPathComponent("engine-journal.jsonl"),
            fileSystem: fileSystem
        )
        clock = ManualExecutionClock()
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func engine(
        adapter: FakeReleaseAdapter,
        artifactVerifier: any ReleaseArtifactVerifying = TrustArtifactVerifier(),
        applyAuthorizer: any ReleaseApplyAuthorizing = PermissiveReleaseApplyAuthorizer()
    ) throws -> ReleaseExecutionEngine {
        ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([adapter]),
            clock: clock,
            artifactVerifier: artifactVerifier,
            applyAuthorizer: applyAuthorizer
        )
    }
}

@Suite("recoverable release execution")
struct ReleaseExecutionTests {
    @Test("definitive write deferral closes the attempt and retries after observation")
    func deferredWriteRetry() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let initiallySatisfied = Set(
            fixture.plan.steps.filter { $0.id != target.id }.map(\.id)
        )
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .deferredOnce,
            safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: initiallySatisfied
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        let completed = try await engine.resume(maxWaitSeconds: 10)
        #expect(completed.status == .completed)
        #expect(fixture.clock.recordedSleeps == [3])
        let attempts = await adapter.attemptIDs()
        #expect(attempts.count == 2)
        #expect(Set(attempts).count == 2)

        let journal = try fixture.store.load(boundTo: fixture.plan)
        let deferred = try #require(journal.events.first {
            $0.kind == .stepWaiting && $0.attemptID == attempts[0]
        })
        #expect(deferred.retryAfterSeconds == 3)
        #expect(deferred.evidence["error_code"] == .string("rate_limited"))
    }

    @Test("deferred retry cannot switch authorization binding")
    func deferredAttemptAuthorizationMismatch() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan, targetStepID: target.id, behavior: .deferredOnce,
            safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        )
        func authorizer(_ id: String) -> FixedApplyAuthorizer {
            .init(decision: .init(allowed: true, authorizationID: id,
                authorizationEvidence: ["binding": .string(id)],
                message: "authorized", recoverySuggestion: "use original"))
        }
        let first = try fixture.engine(adapter: adapter, applyAuthorizer: authorizer("original"))
        _ = try first.start(runID: JournalFixture.runID)
        #expect(try await first.resume().status == .waiting)
        try await fixture.clock.sleep(seconds: 3)
        let changed = try fixture.engine(adapter: adapter, applyAuthorizer: authorizer("changed"))
        let state = try await changed.resume()
        #expect(state.nextAction == .requireUserAction)
        #expect(await adapter.attemptIDs().count == 1)
    }

    @Test("authorization denial records no intent and never calls the adapter")
    func deniedAuthorizationHasNoSideEffect() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            initiallySatisfied: Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        )
        let engine = try fixture.engine(
            adapter: adapter,
            applyAuthorizer: FixedApplyAuthorizer(decision: .init(
                allowed: false,
                message: "authorization missing",
                recoverySuggestion: "provide exact authorization"
            ))
        )
        _ = try engine.start(runID: JournalFixture.runID)

        let result = try await engine.resume()

        #expect(result.status == .ready)
        #expect(result.nextAction == .requireUserAction)
        #expect(await adapter.attemptIDs().isEmpty)
        let journal = try fixture.store.load(boundTo: fixture.plan)
        #expect(!journal.events.contains(where: { $0.kind == .applyStarted }))
    }

    @Test("durable apply intent records the exact public authorization identity")
    func authorizationIdentityIsDurable() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            initiallySatisfied: Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        )
        let evidence: [String: JSONValue] = [
            "authorization_action": .string("upload"),
            "authorization_binding_sha256": .string(String(repeating: "a", count: 64)),
            "authorization_schema_version": .string("3.0.0"),
        ]
        let engine = try fixture.engine(
            adapter: adapter,
            applyAuthorizer: FixedApplyAuthorizer(decision: .init(
                allowed: true,
                authorizationID: "upload-auth-1",
                authorizationEvidence: evidence,
                message: "exact authorization present",
                recoverySuggestion: "refresh authorization"
            ))
        )
        _ = try engine.start(runID: JournalFixture.runID)

        _ = try await engine.resume()

        let started = try #require(
            try fixture.store.load(boundTo: fixture.plan).events.first(where: {
                $0.kind == .applyStarted && $0.stepID == target.id
            })
        )
        #expect(started.evidence["authorization_id"] == .string("upload-auth-1"))
        for (key, value) in evidence { #expect(started.evidence[key] == value) }
    }

    @Test("an unresolved repeatable attempt rejects changed authorization identity or binding")
    func unresolvedAttemptAuthorizationMismatch() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[0]
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .crashBeforeOnce,
            providesRecoveryProof: true,
            initiallySatisfied: Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        )
        func authorizer(_ id: String, digest: String) -> FixedApplyAuthorizer {
            FixedApplyAuthorizer(decision: .init(
                allowed: true,
                authorizationID: id,
                authorizationEvidence: [
                    "authorization_action": .string("upload"),
                    "authorization_binding_sha256": .string(digest),
                ],
                message: "authorized",
                recoverySuggestion: "refresh"
            ))
        }
        let first = try fixture.engine(
            adapter: adapter,
            applyAuthorizer: authorizer("upload-auth-1", digest: String(repeating: "a", count: 64))
        )
        _ = try first.start(runID: JournalFixture.runID)
        #expect(try await first.resume().status == .unknown)
        #expect((await adapter.attemptIDs()).count == 1)

        let changed = try fixture.engine(
            adapter: adapter,
            applyAuthorizer: authorizer("upload-auth-2", digest: String(repeating: "b", count: 64))
        )
        let result = try await changed.resume()

        #expect(result.status == .ready)
        #expect(result.nextAction == .requireUserAction)
        #expect(result.recoverySuggestion?.contains("cannot be reinterpreted") == true)
        #expect((await adapter.attemptIDs()).count == 1)
        #expect(
            try fixture.store.load(boundTo: fixture.plan).events.filter {
                $0.kind == .applyStarted && $0.stepID == target.id
            }.count == 1
        )
    }

    @Test("dangling apply_started crash matrix distinguishes before and after side effect")
    func danglingCrashMatrix() async throws {
        let attemptID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

        let before = try EngineFixture()
        let beforeTarget = before.plan.steps[3]
        let beforeSatisfied = Set(before.plan.steps.filter { $0.id != beforeTarget.id }.map(\.id))
        let beforeAdapter = FakeReleaseAdapter(
            plan: before.plan,
            targetStepID: beforeTarget.id,
            initiallySatisfied: beforeSatisfied
        )
        let beforeEngine = try before.engine(adapter: beforeAdapter)
        _ = try beforeEngine.start(runID: JournalFixture.runID)
        #expect(try await beforeEngine.reconcile().status == .ready)
        _ = try before.store.append(
            ReleaseJournalAppend(
                kind: .applyStarted,
                stepID: beforeTarget.id,
                attemptID: attemptID,
                evidence: ["replaySafety": .string("idempotent_by_attempt_id"), "_ops_signing_identity": .null]
            ),
            boundTo: before.plan,
            at: before.clock.now()
        )
        #expect(try await beforeEngine.resume().status == .unknown)
        #expect(await beforeAdapter.attemptIDs().isEmpty)

        let after = try EngineFixture()
        let afterTarget = after.plan.steps[3]
        let afterSatisfied = Set(after.plan.steps.filter { $0.id != afterTarget.id }.map(\.id))
        let afterAdapter = FakeReleaseAdapter(
            plan: after.plan,
            targetStepID: afterTarget.id,
            initiallySatisfied: afterSatisfied
        )
        let afterEngine = try after.engine(adapter: afterAdapter)
        _ = try afterEngine.start(runID: JournalFixture.runID)
        #expect(try await afterEngine.reconcile().status == .ready)
        _ = try after.store.append(
            ReleaseJournalAppend(
                kind: .applyStarted,
                stepID: afterTarget.id,
                attemptID: attemptID,
                evidence: ["replaySafety": .string("idempotent_by_attempt_id"), "_ops_signing_identity": .null]
            ),
            boundTo: after.plan,
            at: after.clock.now()
        )
        await afterAdapter.markSatisfied(afterTarget.id)
        #expect(try await afterEngine.resume().status == .completed)
        #expect(await afterAdapter.attemptIDs().isEmpty)
    }

    @Test("persisted replay safety cannot be silently reinterpreted by a new adapter")
    func replaySafetyDrift() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let initiallySatisfied = Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        let originalAdapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            safety: .idempotentByAttemptID,
            initiallySatisfied: initiallySatisfied
        )
        let originalEngine = try fixture.engine(adapter: originalAdapter)
        _ = try originalEngine.start(runID: JournalFixture.runID)
        #expect(try await originalEngine.reconcile().status == .ready)
        _ = try fixture.store.append(
            ReleaseJournalAppend(
                kind: .applyStarted,
                stepID: target.id,
                attemptID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                evidence: ["replaySafety": .string("idempotent_by_attempt_id"), "_ops_signing_identity": .null]
            ),
            boundTo: fixture.plan,
            at: fixture.clock.now()
        )

        let changedAdapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: initiallySatisfied
        )
        let changedEngine = try fixture.engine(adapter: changedAdapter)
        let state = try await changedEngine.resume()
        #expect(state.status == .unknown)
        #expect(state.recoverySuggestion?.contains("adapter change") == true)
        #expect(await changedAdapter.attemptIDs().isEmpty)
    }

    @Test("remote-complete local-missing reconcile records evidence without apply")
    func remoteAlreadyComplete() async throws {
        let fixture = try EngineFixture()
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            initiallySatisfied: Set(fixture.plan.steps.map(\.id))
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        let state = try await engine.reconcile()
        #expect(state.status == .completed)
        #expect(state.nextAction == .none)
        #expect(await adapter.attemptIDs().isEmpty)
        let journal = try fixture.store.load(boundTo: fixture.plan)
        #expect(journal.events.filter { $0.kind == .stepSucceeded }.count == fixture.plan.steps.count)
        #expect(journal.events.last?.kind == .runCompleted)
    }

    @Test("repeatable crash reuses a durable idempotent attempt")
    func crashBeforeSideEffect() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[0]
        let initiallySatisfied = Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .crashBeforeOnce,
            providesRecoveryProof: true,
            initiallySatisfied: initiallySatisfied
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        let interrupted = try await engine.resume()
        #expect(interrupted.status == .unknown)
        #expect(interrupted.nextAction == .requireUserAction)
        #expect((await adapter.attemptIDs()).count == 1)

        let recovered = try await engine.resume()
        #expect(recovered.status == .completed)
        let attempts = await adapter.attemptIDs()
        #expect(attempts.count == 2)
        #expect(Set(attempts).count == 1)
    }

    @Test("crash after side effect reconciles success without duplicate apply")
    func crashAfterSideEffect() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let initiallySatisfied = Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .crashAfterOnce,
            initiallySatisfied: initiallySatisfied
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        #expect(try await engine.resume().status == .unknown)
        #expect(try await engine.resume().status == .completed)
        #expect((await adapter.attemptIDs()).count == 1)
    }

    @Test("ambiguous irreversible attempt never replays without declared safety")
    func unsafeReplayFailsClosed() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let initiallySatisfied = Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .crashBeforeOnce,
            safety: .observeOnlyAfterAmbiguousWrite,
            initiallySatisfied: initiallySatisfied
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        #expect(try await engine.resume().status == .unknown)
        let second = try await engine.resume()
        #expect(second.status == .unknown)
        #expect(second.recoverySuggestion?.contains("cannot be replayed safely") == false)
        #expect((await adapter.attemptIDs()).count == 1)
    }

    @Test("eventual consistency waits with fake clock and applies only once")
    func eventualConsistency() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let initiallySatisfied = Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .eventual(polls: 2),
            initiallySatisfied: initiallySatisfied
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        let state = try await engine.resume(maxWaitSeconds: 10)
        #expect(state.status == .completed)
        #expect(await adapter.attemptIDs().count == 1)
        #expect(fixture.clock.recordedSleeps == [1, 1])
    }

    @Test("wait timeout remains non-success and records resumable recovery guidance")
    func waitTimeout() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let initiallySatisfied = Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            initiallySatisfied: initiallySatisfied
        )
        await adapter.setObservation(
            ReleaseStepObservation(
                state: .waiting,
                confidence: .eventuallyConsistent,
                evidence: ["remoteState": .string("processing")],
                retryAfterSeconds: 1
            ),
            for: target.id
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        let state = try await engine.resume(maxWaitSeconds: 3)
        #expect(state.status == .waiting)
        #expect(state.nextAction == .wait)
        #expect(state.recoverySuggestion?.contains("wait budget") == true)
        #expect(fixture.clock.recordedSleeps == [1, 1, 1])
        #expect(await adapter.attemptIDs().isEmpty)
    }

    @Test("a completed run detects later remote regression and can reseal after recovery")
    func completedRegression() async throws {
        let fixture = try EngineFixture()
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            initiallySatisfied: Set(fixture.plan.steps.map(\.id))
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)
        #expect(try await engine.reconcile().status == .completed)

        let regressed = fixture.plan.steps[0]
        await adapter.setObservation(
            ReleaseStepObservation(
                state: .waiting,
                confidence: .eventuallyConsistent,
                evidence: ["remoteState": .string("processing")],
                retryAfterSeconds: 1
            ),
            for: regressed.id
        )
        let unknown = try await engine.reconcile()
        #expect(unknown.status == .unknown)
        #expect(unknown.currentStepID == regressed.id)
        #expect(
            unknown.evidence[regressed.id]
                == JournalFixture.evidence(for: regressed, plan: fixture.plan)
        )
        #expect(unknown.latestEvidence[regressed.id]?["remoteState"] == .string("processing"))

        await adapter.setObservation(
            ReleaseStepObservation(
                state: .satisfied,
                confidence: .definitive,
                evidence: JournalFixture.evidence(for: regressed, plan: fixture.plan)
            ),
            for: regressed.id
        )
        let recovered = try await engine.reconcile()
        #expect(recovered.status == .completed)
        #expect(
            recovered.evidence[regressed.id]
                == JournalFixture.evidence(for: regressed, plan: fixture.plan)
        )
        #expect(recovered.latestEvidence[regressed.id] == nil)
        #expect(await adapter.attemptIDs().isEmpty)
        let journal = try fixture.store.load(boundTo: fixture.plan)
        #expect(journal.events.filter { $0.kind == .runCompleted }.count == 2)
    }

    @Test("cancellation is durable and resume observes without replay")
    func cancellationRecovery() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let initiallySatisfied = Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .cancelBeforeOnce,
            initiallySatisfied: initiallySatisfied
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        let cancelled = try await engine.resume()
        #expect(cancelled.status == .cancelled)
        #expect(cancelled.nextAction == .reconcile)
        let cancelledAttempts = await adapter.attemptIDs()
        #expect(cancelled.latestEvidence[target.id]?["attempt_id"] == .string(cancelledAttempts[0]))
        #expect(cancelled.latestEvidence[target.id]?["attempt_started_at"] != nil)
        let recovered = try await engine.resume()
        #expect(recovered.status == .unknown)
        let attempts = await adapter.attemptIDs()
        #expect(attempts.count == 1)
    }

    @Test("partial apply response and incomplete satisfied evidence fail closed with guidance")
    func ambiguousEvidence() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let initiallySatisfied = Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .unknown,
            initiallySatisfied: initiallySatisfied
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        let partial = try await engine.resume()
        #expect(partial.status == .unknown)
        #expect(partial.nextAction == .requireUserAction)
        #expect(partial.recoverySuggestion?.contains("attempt ID") == true)

        let secondFixture = try EngineFixture()
        let secondAdapter = FakeReleaseAdapter(plan: secondFixture.plan)
        await secondAdapter.setObservation(
            ReleaseStepObservation(
                state: .satisfied,
                confidence: .definitive,
                evidence: [:]
            ),
            for: secondFixture.plan.steps[0].id
        )
        let secondEngine = try secondFixture.engine(adapter: secondAdapter)
        _ = try secondEngine.start(runID: JournalFixture.runID)
        let incomplete = try await secondEngine.reconcile()
        #expect(incomplete.status == .unknown)
        #expect(incomplete.recoverySuggestion != nil)
    }

    @Test("run start does not require bytes and remote write revalidates journal binding")
    func artifactIntegrityGate() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            initiallySatisfied: Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        )
        let verifier = CountingArtifactVerifier(failingCall: 2)
        let engine = try fixture.engine(adapter: adapter, artifactVerifier: verifier)

        let started = try engine.start(runID: JournalFixture.runID)
        #expect(started.status == .ready)
        #expect(verifier.fingerprints.isEmpty)

        await #expect(throws: ReleasePlanValidationError.self) {
            _ = try await engine.resume()
        }
        #expect(verifier.fingerprints == [
            JournalFixture.fingerprint(for: fixture.plan),
            JournalFixture.fingerprint(for: fixture.plan),
        ])
        #expect(await adapter.attemptIDs().isEmpty)
        let journal = try fixture.store.load(boundTo: fixture.plan)
        #expect(journal.artifactFingerprint == JournalFixture.fingerprint(for: fixture.plan))
        #expect(!journal.events.contains(where: { $0.kind == .applyStarted && $0.stepID == target.id }))
    }

    @Test("terminal apply failure resolves the attempt and cannot replay")
    func failedAttemptIsTerminal() async throws {
        let fixture = try EngineFixture()
        let target = fixture.plan.steps[3]
        let adapter = FakeReleaseAdapter(
            plan: fixture.plan,
            targetStepID: target.id,
            behavior: .failed,
            initiallySatisfied: Set(fixture.plan.steps.filter { $0.id != target.id }.map(\.id))
        )
        let engine = try fixture.engine(adapter: adapter)
        _ = try engine.start(runID: JournalFixture.runID)

        let failed = try await engine.resume()
        #expect(failed.status == .failed)
        #expect((await adapter.attemptIDs()).count == 1)
        let repeated = try await engine.resume()
        #expect(repeated.status == .failed)
        #expect((await adapter.attemptIDs()).count == 1)

        let prefix = try #require(fixture.fileSystem.bytes(at: fixture.store.url))
        #expect(throws: ReleaseJournalError.self) {
            _ = try fixture.store.append(
                ReleaseJournalAppend(
                    kind: .applyStarted,
                    stepID: target.id,
                    attemptID: "ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee",
                    evidence: ["replaySafety": .string("idempotent_by_attempt_id"), "_ops_signing_identity": .null]
                ),
                boundTo: fixture.plan,
                at: fixture.clock.now()
            )
        }
        #expect(fixture.fileSystem.bytes(at: fixture.store.url) == prefix)
    }

    @Test("local verifier hashes the journal-bound bytes and detects later mutation")
    func localByteVerifier() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "artifact-verifier-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let artifact = directory.appendingPathComponent("PellarSample.ipa")
        try Data("exported-once".utf8).write(to: artifact)
        let plan = try JournalFixture.plan(artifactPath: artifact.path)
        let fingerprint = ReleaseArtifactFingerprint(
            path: artifact.path,
            sha256: try ArtifactHashing.sha256(of: artifact),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )

        try LocalReleaseArtifactVerifier().verifyArtifact(fingerprint, against: plan)
        try Data("mutated-after-binding".utf8).write(to: artifact)
        #expect(throws: ReleasePlanValidationError.self) {
            try LocalReleaseArtifactVerifier().verifyArtifact(fingerprint, against: plan)
        }
    }
}

/// `SealedEvidence` must answer "what did an earlier step seal?" in plan order, never by journal sequence.
@Suite("sealed evidence")
struct SealedEvidenceTests {
    private let sealed = SealedEvidence(
        own: ["mine": .string("own-value")],
        predecessors: [
            ("first", ["shared": .string("from-first"), "only_first": .string("a")]),
            ("second", ["shared": .string("from-second")]),
        ]
    )

    @Test("nearest reads in plan order, not journal order")
    func nearestUsesPlanOrder() {
        #expect(sealed.nearest("shared")?["shared"] == "from-second")
        #expect(sealed.nearest("shared")?.sourceStepID == "second")
        #expect(sealed.nearest("only_first")?.sourceStepID == "first")
    }

    @Test("re-sealing an earlier step cannot shadow a later one")
    func resealCannotShadow() {
        let resealed = SealedEvidence(
            predecessors: [
                ("first", ["shared": .string("from-first")]),
                ("second", ["shared": .string("from-second")]),
                // Same step id as `first`, sealed again later in the journal.
                ("first", ["shared": .string("from-first-again")]),
            ]
        )
        // The re-seal wins only because it is last in the plan order the engine supplies.
        #expect(resealed.from("first")["shared"] == .string("from-first-again"))
        #expect(resealed.from("second")["shared"] == .string("from-second"))
    }

    /// An upload ID and a build ID from two different steps could describe two binaries.
    @Test("a tuple must come from a single step")
    func tupleIsAllOrNothingFromOneStep() {
        let split = SealedEvidence(predecessors: [
            ("upload", ["build_upload_id": .string("u-1")]),
            ("processing", ["remote_build_id": .string("b-1")]),
        ])
        #expect(split.nearestTuple(["build_upload_id", "remote_build_id"]) == nil)

        let together = SealedEvidence(predecessors: [
            ("upload", ["build_upload_id": .string("u-1")]),
            ("processing", [
                "build_upload_id": .string("u-1"), "remote_build_id": .string("b-1"),
            ]),
        ])
        let fact = together.nearestTuple(["build_upload_id", "remote_build_id"])
        #expect(fact?.sourceStepID == "processing")
        #expect(fact?["remote_build_id"] == "b-1")
    }

    /// `own` must never be satisfied by a predecessor that emits the same key.
    @Test("own is this step's seal only")
    func ownIsNotPredecessorEvidence() {
        #expect(sealed.own["mine"] == .string("own-value"))
        #expect(sealed.own["shared"] == nil)
        #expect(SealedEvidence(predecessors: [("first", ["x": .string("y")])]).own.isEmpty)
    }

    @Test("empty strings are not sealed facts")
    func emptyStringsDoNotCount() {
        let blank = SealedEvidence(predecessors: [("first", ["k": .string("")])])
        #expect(blank.nearest("k") == nil)
    }
}
