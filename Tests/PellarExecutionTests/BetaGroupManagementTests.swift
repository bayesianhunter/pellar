import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

actor GroupWire: ASCTransporting {
    enum Mode: Sendable { case normal, lostCreate, lostPatch, delayedInternal, wrongScope, wrongID, rejected }
    let mode: Mode
    var calls: [ASCRequest] = []
    var config: [String: JSONValue] = BetaGroupManagementTests.baseline
    var exists: Bool
    var reads = 0
    init(_ mode: Mode = .normal, exists: Bool = false) { self.mode = mode; self.exists = exists }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        calls.append(request)
        if request.path == "/v1/apps/app-1" {
            return try response(.object(["data": .object(["type": "apps", "id": "app-1", "attributes": .object(["bundleId": "com.example.app"])])]))
        }
        if request.path == "/v1/apps/app-1/betaGroups" {
            await Task.yield()
            return try response(.object(["data": .array(exists ? [resource()] : [])]))
        }
        if request.method == "POST" || request.method == "PATCH" {
            if mode == .rejected { return .init(statusCode: 422, body: Data("{}".utf8)) }
            guard let body = request.body,
                  case .object(let root) = try JSONDecoder().decode(JSONValue.self, from: body),
                  case .object(let data)? = root["data"], case .object(let attributes)? = data["attributes"] else {
                throw OpsError(code: .internalError, message: "Bad test request")
            }
            if request.method == "POST" { config = attributes }
            else { config.merge(attributes) { _, new in new } }
            exists = true
            if mode == .lostCreate && request.method == "POST" || mode == .lostPatch && request.method == "PATCH" { throw URLError(.timedOut) }
            return try response(.object(["data": resource(id: mode == .wrongID ? "other-group" : "group-1")]), code: request.method == "POST" ? 201 : 200)
        }
        if request.path == "/v1/betaGroups/group-1" {
            reads += 1
            var current = config
            if mode == .delayedInternal && reads == 1 { current["hasAccessToAllBuilds"] = .null }
            return try response(.object(["data": resource(configuration: current)]))
        }
        throw OpsError(code: .internalError, message: "Unexpected fake request \(request.path)")
    }
    private func resource(id: String = "group-1", configuration: [String: JSONValue]? = nil) -> JSONValue {
        var observed = configuration ?? config
        if observed["isInternalGroup"] == .bool(false) { observed["hasAccessToAllBuilds"] = .null }
        return .object(["type": "betaGroups", "id": .string(id), "attributes": .object(observed),
            "relationships": .object(["app": .object(["data": .object(["type": "apps", "id": mode == .wrongScope ? "other-app" : "app-1"])])])])
    }
    private func response(_ body: JSONValue, code: Int = 200) throws -> ASCResponse { .init(statusCode: code, body: try CanonicalJSON.data(for: body)) }
    var writes: [ASCRequest] { calls.filter { $0.method != "GET" } }
    func changeName() { config["name"] = "Changed elsewhere" }
}

@Suite("SampleJournal beta-group boundaries")
struct BetaGroupManagementTests {
    static let now = Date(timeIntervalSince1970: 1_793_000_000)
    static let baseline: [String: JSONValue] = ["name": "Beta", "isInternalGroup": false, "hasAccessToAllBuilds": .null,
        "publicLinkEnabled": false, "publicLinkLimitEnabled": false, "publicLinkLimit": .null]
    static func create(internalGroup: Bool = false, automatic: Bool = true) throws -> BetaGroupPlan {
        var attrs: [String: JSONValue] = ["name": internalGroup ? "Alpha" : "Beta", "isInternalGroup": .bool(internalGroup)]
        if internalGroup { attrs["hasAccessToAllBuilds"] = .bool(automatic) }
        return try .create(.init(createdAt: ISO8601DateFormatter().string(from: now), appID: "app-1", bundleID: "com.example.app", action: .create, attributes: attrs))
    }
    static func update() throws -> BetaGroupPlan {
        try .create(.init(createdAt: ISO8601DateFormatter().string(from: now), appID: "app-1", bundleID: "com.example.app", action: .update,
            groupID: "group-1", baseline: baseline, attributes: ["publicLinkEnabled": true, "publicLinkLimitEnabled": true, "publicLinkLimit": 100]))
    }
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-beta-group-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); return url
    }
    private func grant(_ plan: BetaGroupPlan, _ journal: BetaJournal, expired: Bool = false) -> BetaGroupAuthorization {
        .init(planHash: plan.planHash, runID: journal.runID, authorizationID: "direct-consent-1", confirmationText: "Configure this exact synthetic group only",
            authorizedAt: ISO8601DateFormatter().string(from: Self.now.addingTimeInterval(-10)),
            expiresAt: ISO8601DateFormatter().string(from: Self.now.addingTimeInterval(expired ? -1 : 3600)))
    }
    @Test("create internal manual, automatic and external closed groups with exact POST and one dispatch", arguments: [(false, false), (true, false), (true, true)])
    func creation(internalGroup: Bool, automatic: Bool) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.create(internalGroup: internalGroup, automatic: automatic), store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal"))
        let journal = try store.start(plan: plan, at: Self.now), wire = GroupWire()
        let engine = BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now })
        let done = try await engine.execute(plan: plan, store: store, authorization: grant(plan, journal), observeOnly: false)
        #expect(done.status == "complete" && done.resourceID == "group-1")
        _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, journal), observeOnly: false)
        let writes = await wire.writes
        #expect(writes.count == 1 && writes[0].method == "POST" && writes[0].path == "/v1/betaGroups")
        #expect(writes[0].body == (try CanonicalJSON.data(for: JSONValue.object(["data": .object(["type": "betaGroups", "attributes": .object(plan.requestAttributes),
            "relationships": .object(["app": .object(["data": .object(["type": "apps", "id": "app-1"])])])])]))))
    }
    @Test("creating a public group with a 50-tester limit sends one POST and reads back the returned ID")
    func publicLinkCreation() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let attributes: [String: JSONValue] = ["name": "Beta", "isInternalGroup": false, "hasAccessToAllBuilds": false,
            "publicLinkEnabled": true, "publicLinkLimitEnabled": true, "publicLinkLimit": 50]
        let plan = try BetaGroupPlan.create(.init(createdAt: ISO8601DateFormatter().string(from: Self.now),
            appID: "app-1", bundleID: "com.example.app", action: .create, attributes: attributes))
        let store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal")), wire = GroupWire()
        let journal = try store.start(plan: plan, at: Self.now)
        let engine = BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now })
        let result = try await engine.execute(plan: plan, store: store, authorization: grant(plan, journal), observeOnly: false)
        let writes = await wire.writes
        #expect(writes.count == 1 && writes[0].method == "POST" && writes[0].path == "/v1/betaGroups")
        #expect(await wire.config == attributes)
        #expect(await wire.reads == 1)
        #expect(result.status == "complete" && result.resourceID == "group-1")
    }
    @Test("opening a public link to 100 testers PATCHes only exact allowed fields")
    func publicLinkPatch() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.update(), store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal"))
        let journal = try store.start(plan: plan, at: Self.now), wire = GroupWire(exists: true)
        let result = try await BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now }).execute(plan: plan, store: store, authorization: grant(plan, journal), observeOnly: false)
        #expect(result.status == "complete")
        let writes = await wire.writes
        #expect(writes.count == 1 && writes[0].method == "PATCH" && writes[0].path == "/v1/betaGroups/group-1")
        #expect(writes[0].body == (try CanonicalJSON.data(for: JSONValue.object(["data": .object(["type": "betaGroups", "id": "group-1", "attributes": .object(plan.draft.attributes)])]))))
    }
    @Test("a lost create response never adopts an exact-name group or retries POST", arguments: [GroupWire.Mode.lostCreate, .rejected])
    func unresolvedCreate(mode: GroupWire.Mode) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.create(), store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal"))
        let journal = try store.start(plan: plan, at: Self.now), wire = GroupWire(mode)
        let engine = BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now })
        do { _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, journal), observeOnly: false); Issue.record("Expected unresolved write") } catch {}
        #expect(try store.load(plan: plan).status == "unknown")
        #expect(try store.load(plan: plan).resourceID == nil)
        _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, journal), observeOnly: false)
        _ = try await engine.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(await wire.writes.count == 1)
        let unresolved = try store.load(plan: plan)
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: unresolved.head, at: Self.now, kind: .cancelled) }
    }
    @Test("a lost PATCH response is reconciled by its original group ID without re-sending")
    func unresolvedPatch() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.update(), store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal"))
        let journal = try store.start(plan: plan, at: Self.now), wire = GroupWire(.lostPatch, exists: true)
        let engine = BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now })
        do { _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, journal), observeOnly: false); Issue.record("Expected lost response") } catch {}
        #expect(try store.load(plan: plan).status == "unknown")
        let result = try await engine.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(result.status == "complete" && result.resourceID == "group-1")
        #expect(await wire.writes.count == 1)
    }
    @Test("new internal group null access is unknown until exact-ID readback settles")
    func delayedInternalAccess() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.create(internalGroup: true), store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal"))
        let journal = try store.start(plan: plan, at: Self.now), wire = GroupWire(.delayedInternal)
        let engine = BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now })
        let first = try await engine.execute(plan: plan, store: store, authorization: grant(plan, journal), observeOnly: false)
        #expect(first.status == "unknown" && first.resourceID == "group-1")
        let second = try await engine.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        let writes = await wire.writes
        #expect(second.status == "complete" && writes.count == 1)
    }
    @Test("expired grants, stale baselines and duplicate names dispatch no mutation", arguments: ["expired", "stale", "duplicate"])
    func preflightRefusal(reason: String) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try reason == "stale" ? Self.update() : Self.create()
        let store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal")), wire = GroupWire(exists: reason != "expired")
        let journal = try store.start(plan: plan, at: Self.now)
        if reason == "stale" { await wire.changeName() }
        do { _ = try await BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now }).execute(plan: plan, store: store,
            authorization: grant(plan, journal, expired: reason == "expired"), observeOnly: false); Issue.record("Expected preflight refusal") } catch {}
        #expect(await wire.writes.isEmpty)
        #expect(try store.load(plan: plan).status == "awaiting_authorization")
    }
    @Test("wrong response IDs/app scope never become completed", arguments: [GroupWire.Mode.wrongID, .wrongScope])
    func responseIdentity(mode: GroupWire.Mode) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.update(), store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal")), wire = GroupWire(mode, exists: true)
        let journal = try store.start(plan: plan, at: Self.now)
        do { _ = try await BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now }).execute(plan: plan, store: store,
            authorization: grant(plan, journal), observeOnly: false); Issue.record("Expected response refusal") } catch {}
        #expect(try store.load(plan: plan).status != "complete")
    }
    @Test("run/hash binding and changed grants are refused; journal CAS prevents duplicate dispatch")
    func bindingAndConcurrency() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.create(), store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal")), wire = GroupWire()
        let journal = try store.start(plan: plan, at: Self.now), authorization = grant(plan, journal)
        let wrong = BetaGroupAuthorization(planHash: plan.planHash, runID: UUID().uuidString.lowercased(), authorizationID: "wrong-run", confirmationText: "exact", authorizedAt: authorization.authorizedAt, expiresAt: authorization.expiresAt)
        #expect(throws: OpsError.self) { try wrong.authorize(plan: plan, journal: journal, at: Self.now) }
        let engine = BetaGroupExecution(client: ASCClient(transport: wire), now: { Self.now })
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 { group.addTask { _ = try? await engine.execute(plan: plan, store: store, authorization: authorization, observeOnly: false) } }
        }
        #expect(await wire.writes.count == 1)
        let finished = try store.load(plan: plan)
        #expect(finished.status == "complete" || finished.status == "unknown")
    }
}

private final class GroupGateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func now() -> Date { lock.withLock { calls += 1; return BetaGroupManagementTests.now.addingTimeInterval(calls >= 4 ? 7200 : 0) } }
}
extension BetaGroupManagementTests {
    @Test("expiry at the final gate records zero dispatch and requires a new direct grant ID")
    func finalGateExpiry() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.create(), store = BetaGroupJournalStore(url: dir.appendingPathComponent("journal")), wire = GroupWire()
        let start = try store.start(plan: plan, at: Self.now), consent = grant(plan, start), clock = GroupGateClock()
        do { _ = try await BetaGroupExecution(client: ASCClient(transport: wire), now: clock.now).execute(plan: plan, store: store, authorization: consent, observeOnly: false); Issue.record("Expected final gate expiry") } catch {}
        let stopped = try store.load(plan: plan)
        #expect(stopped.status == "awaiting_authorization" && stopped.events.last?.kind == .abortedNoWrite)
        #expect(await wire.writes.isEmpty)
        #expect(throws: OpsError.self) { try consent.authorize(plan: plan, journal: stopped, at: Self.now) }
        let fresh = BetaGroupAuthorization(planHash: plan.planHash, runID: start.runID, authorizationID: "fresh-direct-consent",
            confirmationText: "New exact confirmation", authorizedAt: consent.authorizedAt, expiresAt: consent.expiresAt)
        try fresh.authorize(plan: plan, journal: stopped, at: Self.now)
    }
}
