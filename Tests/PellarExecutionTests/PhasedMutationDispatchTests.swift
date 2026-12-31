import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Testing

private final class PhasedDispatchClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    func now() -> Date { lock.withLock { value } }
    func advance() { lock.withLock { value = value.addingTimeInterval(601) } }
}

private actor PhasedReadBarrier {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var opened = false
    private(set) var arrivals = 0
    func wait() async {
        arrivals += 1
        if arrivals == 2 { open(); return }
        guard !opened else { return }
        // Bound a failing test instead of leaving its first apply suspended forever.
        Task { try? await Task.sleep(nanoseconds: 2_000_000_000); open() }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func open() {
        opened = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

/// Only this test transport accepts writes; its read side is the same synthetic
/// ASC state used by the protected preparation tests. No service is contacted.
private actor PhasedDispatchWire: ASCTransporting {
    let reader: PhasedWire
    let action: PhasedReleaseAction
    private(set) var requests: [ASCRequest] = []
    private(set) var mutations: [ASCRequest] = []
    private var failure = "none"
    private var readBarrier: PhasedReadBarrier?
    private var afterPhaseRead: (@Sendable () -> Void)?
    init(_ action: PhasedReleaseAction) { self.action = action; reader = PhasedWire(action) }
    func resetRequests() { requests.removeAll(); mutations.removeAll() }
    func fail(_ failure: String) { self.failure = failure }
    func synchronizeReads(_ barrier: PhasedReadBarrier) { readBarrier = barrier }
    func expireDuringRead(_ action: @escaping @Sendable () -> Void) { afterPhaseRead = action }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        if request.method == "GET" {
            let response = try await reader.send(request)
            if request.path.hasSuffix("/appStoreVersionPhasedRelease") {
                if let readBarrier { await readBarrier.wait() }
                afterPhaseRead?()
            }
            return response
        }
        mutations.append(request)
        if failure == "lost" { throw URLError(.networkConnectionLost) }
        if failure == "http" { return .init(statusCode: 500) }
        if action == .cancelUnstarted {
            await reader.change("resource_null")
            return .init(statusCode: 204)
        }
        await reader.change("already")
        let body: JSONValue = ["data": ["type": "appStoreVersionPhasedReleases", "id": "phase-1",
            "attributes": ["phasedReleaseState": action.desiredState.map(JSONValue.string) ?? .null]], "links": ["self": "https://example.invalid/synthetic"]]
        return .init(statusCode: action == .configureInactive ? 201 : 200,
            headers: ["content-type": "application/json"], body: try CanonicalJSON.data(for: body))
    }
}

private struct PhasedDispatchFixture: Sendable {
    let directory: URL
    let wire: PhasedDispatchWire
    let policy: PhasedPolicy
    let clock: PhasedDispatchClock
    let catalog: OfficialAPICatalog
    let plan: APIMutationPlan
    let store: APIMutationJournalStore
    let grant: APIMutationAuthorization
    func engine(provider: Bool = true, identity: APICredentialIdentity? = nil) -> OfficialAPIMutationExecution {
        if !provider {
            return .init(transport: wire, identity: identity ?? plan.draft.account, catalog: catalog, now: clock.now)
        }
        return .init(transport: wire, identity: identity ?? plan.draft.account, catalog: catalog,
            projectPolicy: policy, now: clock.now)
    }
}

@Suite("Synthetic protected phased mutation dispatch", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct PhasedMutationDispatchTests {
    private let date = Date(timeIntervalSince1970: 1_790_000_000)
    private func fixture(_ action: PhasedReleaseAction = .pause) async throws -> PhasedDispatchFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let wire = PhasedDispatchWire(action), policy = PhasedPolicy(), clock = PhasedDispatchClock(date)
        let context = try await PhasedReleaseExecution(client: ASCClient(transport: wire), projectPolicy: policy, now: clock.now)
            .prepare(projectID: "synthetic", versionID: "version-1", action: action)
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let plan = try APIMutationPlan.create(input: context.operationInput(), account: .team(issuerID: "synthetic", keyID: "SYNTHKEY01"),
            policyContext: .phasedRelease(context), at: date, builder: builder)
        let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
        let journal = try store.start(plan: plan, at: date), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID,
            authorizationID: "synthetic-exact-consent", confirmationText: "Apply this exact synthetic phased action once",
            authorizedAt: formatter.string(from: date), expiresAt: formatter.string(from: date.addingTimeInterval(600)))
        await wire.resetRequests()
        return .init(directory: directory, wire: wire, policy: policy, clock: clock, catalog: catalog, plan: plan, store: store, grant: grant)
    }
    private func assertNoIntent(_ f: PhasedDispatchFixture) async throws {
        let journal = try f.store.load(plan: f.plan)
        #expect(journal.status == "awaiting_authorization" && journal.intent == nil && journal.events.count == 1)
        #expect(await f.wire.mutations.isEmpty)
    }

    @Test("all five actions reach the fake wire with exact POST/PATCH/DELETE bodies", arguments: [PhasedReleaseAction.configureInactive, .pause, .resume, .complete, .cancelUnstarted])
    func dispatch(_ action: PhasedReleaseAction) async throws {
        let f = try await fixture(action)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        #expect(f.plan.draft.schemaVersion == "pellar/1.1.0")
        try f.plan.validate(builder: f.catalog.requestBuilder())
        let result = try await f.engine().apply(plan: f.plan, authorization: f.grant, store: f.store)
        #expect(result.journal.status == "http_succeeded")
        #expect(result.journal.events.filter { $0.kind == .intent }.count == 1)
        #expect(result.journal.intent?.effectID == f.plan.draft.input.operationID)
        let writes = await f.wire.mutations, request = try #require(writes.first)
        #expect(writes.count == 1 && request.query.isEmpty)
        let expectedMethod = action == .configureInactive ? "POST" : action == .cancelUnstarted ? "DELETE" : "PATCH"
        #expect(request.method == expectedMethod)
        #expect(request.path == (action == .configureInactive ? "/v1/appStoreVersionPhasedReleases" : "/v1/appStoreVersionPhasedReleases/phase-1"))
        let expectedOperation = action == .configureInactive ? "appStoreVersionPhasedReleases_createInstance" : action == .cancelUnstarted ? "appStoreVersionPhasedReleases_deleteInstance" : "appStoreVersionPhasedReleases_updateInstance"
        #expect(f.plan.draft.input.operationID == expectedOperation)
        if action == .cancelUnstarted { #expect(request.body == nil) }
        else {
            let expected: JSONValue
            if action == .configureInactive {
                expected = ["data": ["type": "appStoreVersionPhasedReleases", "attributes": ["phasedReleaseState": "INACTIVE"],
                    "relationships": ["appStoreVersion": ["data": ["type": "appStoreVersions", "id": "version-1"]]]]]
            } else {
                expected = ["data": ["type": "appStoreVersionPhasedReleases", "id": "phase-1",
                    "attributes": ["phasedReleaseState": action.desiredState.map(JSONValue.string) ?? .null]]]
            }
            #expect(request.body == (try CanonicalJSON.data(for: expected)))
        }
        let observed = try await OfficialMutationObservation.read(plan: f.plan, identity: f.plan.draft.account, transport: f.wire, catalog: f.catalog)
        #expect(observed["state"] == "matched" && observed["writes"] == 0)
        await #expect(throws: OpsError.self) { _ = try await f.engine().apply(plan: f.plan, authorization: f.grant, store: f.store) }
        #expect(await f.wire.mutations.count == 1)
    }

    @Test("invalid plan hash, authorization and identity stop before policy or ASC reads", arguments: ["plan_hash", "wrong_plan", "wrong_run", "expired", "account"])
    func authorization(_ scenario: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let before = await f.policy.calls
        let grant = APIMutationAuthorization(planHash: scenario == "wrong_plan" ? String(repeating: "0", count: 64) : f.grant.planHash,
            runID: scenario == "wrong_run" ? UUID().uuidString.lowercased() : f.grant.runID,
            authorizationID: f.grant.authorizationID, confirmationText: f.grant.confirmationText,
            authorizedAt: f.grant.authorizedAt, expiresAt: f.grant.expiresAt)
        if scenario == "expired" { f.clock.advance() }
        let identity: APICredentialIdentity? = scenario == "account" ? .team(issuerID: "other", keyID: "SYNTHKEY01") : nil
        let dispatchPlan: APIMutationPlan
        if scenario == "plan_hash" {
            var object = try CanonicalJSON.object(from: f.plan)
            object["planHash"] = .string(String(repeating: "0", count: 64))
            dispatchPlan = try JSONDecoder().decode(APIMutationPlan.self, from: CanonicalJSON.data(for: object))
        } else { dispatchPlan = f.plan }
        await #expect(throws: OpsError.self) { _ = try await f.engine(identity: identity).apply(plan: dispatchPlan, authorization: grant, store: f.store) }
        #expect(await f.policy.calls == before)
        #expect(await f.wire.requests.isEmpty)
        try await assertNoIntent(f)
    }

    @Test("missing provider, current hold and stale observations produce no intent", arguments: ["no_provider", "hold", "baseline", "policy"])
    func policyAndBaseline(_ scenario: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let before = await f.policy.calls
        if scenario == "hold" { await f.policy.change(enabled: false) }
        if scenario == "baseline" { await f.wire.reader.change("pause_duration_drift") }
        if scenario == "policy" { await f.policy.change(team: "OTHERTEAM1") }
        await #expect(throws: OpsError.self) { _ = try await f.engine(provider: scenario != "no_provider").apply(plan: f.plan, authorization: f.grant, store: f.store) }
        if scenario == "no_provider" { #expect(await f.policy.calls == before) }
        if scenario == "no_provider" || scenario == "hold" { #expect(await f.wire.requests.isEmpty) }
        try await assertNoIntent(f)
    }

    @Test("lost responses and HTTP failure stay unknown and never dispatch again", arguments: ["lost", "http"])
    func unknown(_ failure: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        await f.wire.fail(failure)
        await #expect(throws: OpsError.self) { _ = try await f.engine().apply(plan: f.plan, authorization: f.grant, store: f.store) }
        let journal = try f.store.load(plan: f.plan)
        #expect(journal.status == "unknown" && journal.events.last?.kind == .unknown)
        #expect(journal.events.filter { $0.kind == .intent }.count == 1)
        let requests = await f.wire.requests.count, policies = await f.policy.calls
        await #expect(throws: OpsError.self) { _ = try await f.engine().apply(plan: f.plan, authorization: f.grant, store: f.store) }
        #expect(await f.wire.mutations.count == 1)
        #expect(await f.wire.requests.count == requests)
        #expect(await f.policy.calls == policies)
    }

    @Test("concurrent fresh observations can claim only one durable dispatch")
    func concurrentApply() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let barrier = PhasedReadBarrier()
        await f.wire.synchronizeReads(barrier)
        let successes = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do { _ = try await f.engine().apply(plan: f.plan, authorization: f.grant, store: f.store); return true }
                    catch { return false }
                }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        #expect(await barrier.arrivals == 2)
        let mutationCount = await f.wire.mutations.count
        #expect(successes == 1 && mutationCount == 1)
        let journal = try f.store.load(plan: f.plan)
        #expect(journal.status == "http_succeeded" && journal.events.filter { $0.kind == .intent }.count == 1)
    }

    @Test("the original grant expiring during read-only guard leaves zero intent")
    func expirationDuringObservation() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        await f.wire.expireDuringRead(f.clock.advance)
        await #expect(throws: OpsError.self) { _ = try await f.engine().apply(plan: f.plan, authorization: f.grant, store: f.store) }
        #expect(await f.wire.requests.contains { $0.path.hasSuffix("/appStoreVersionPhasedRelease") })
        try await assertNoIntent(f)
    }

    @Test("a newly contradictory inactive counter prevents cancellation before intent", arguments: ["inactive_day", "inactive_pause"])
    func inactiveCounterDrift(_ scenario: String) async throws {
        let f = try await fixture(.cancelUnstarted)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        await f.wire.reader.change(scenario)
        await #expect(throws: OpsError.self) { _ = try await f.engine().apply(plan: f.plan, authorization: f.grant, store: f.store) }
        try await assertNoIntent(f)
    }
}
