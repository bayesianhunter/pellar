import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

actor DescriptionWire: ASCTransporting {
    enum Mode: Sendable { case normal, lostCreate, lostPatch, rejected, wrongScope, wrongID, wrongLocale, partial, duplicate, wrongBundle }
    let mode: Mode
    var calls: [ASCRequest] = []
    var exists: Bool
    var text: String? = "Old text"
    init(_ mode: Mode = .normal, exists: Bool = false) { self.mode = mode; self.exists = exists }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        calls.append(request)
        if request.path == "/v1/apps/app-1" {
            return try response(["data": .object(["type": "apps", "id": "app-1", "attributes": .object(["bundleId": .string(mode == .wrongBundle ? "com.wrong.app" : "com.example.app")])])])
        }
        if request.method == "GET", request.path == "/v1/betaAppLocalizations" {
            guard request.query["filter[app]"] == "app-1", request.query["include"] == "app",
                  Set(request.query.keys).isSubset(of: ["filter[app]", "include", "limit", "cursor"]),
                  let limit = Int(request.query["limit"] ?? ""), (1...200).contains(limit) else { throw URLError(.badURL) }
            await Task.yield()
            if mode == .partial { return try response(["data": .array((0..<1000).map { resource(id: "loc-\($0)", locale: "locale-\($0)") }), "links": .object(["next": "https://api.appstoreconnect.apple.com/v1/betaAppLocalizations?cursor=more"])]) }
            return try response(["data": .array(exists ? (mode == .duplicate ? [resource(), resource(id: "loc-2")] : [resource()]) : [])])
        }
        if request.method != "GET" {
            if mode == .rejected { return .init(statusCode: 422, body: Data("{}".utf8)) }
            let root = try JSONDecoder().decode(JSONValue.self, from: request.body!)
            guard case .object(let object) = root, case .object(let data)? = object["data"], case .object(let attrs)? = data["attributes"], case .string(let description)? = attrs["description"] else { throw URLError(.badServerResponse) }
            text = description; exists = true
            if mode == .lostCreate && request.method == "POST" || mode == .lostPatch && request.method == "PATCH" { throw URLError(.timedOut) }
            return try response(["data": resource(id: mode == .wrongID ? "other-loc" : "loc-1")], code: request.method == "POST" ? 201 : 200)
        }
        if request.path == "/v1/betaAppLocalizations/loc-1" || request.path == "/v1/betaAppLocalizations/other-loc" {
            return try response(["data": resource(locale: mode == .wrongLocale ? "ja" : "en-US")])
        }
        throw URLError(.badURL)
    }
    private func resource(id: String = "loc-1", locale: String = "en-US") -> JSONValue {
        .object(["type": "betaAppLocalizations", "id": .string(id), "attributes": .object(["locale": .string(locale), "description": text.map(JSONValue.string) ?? .null]),
            "relationships": .object(["app": .object(["data": .object(["type": "apps", "id": mode == .wrongScope ? "other-app" : "app-1"])])])])
    }
    private func response(_ body: [String: JSONValue], code: Int = 200) throws -> ASCResponse { .init(statusCode: code, body: try CanonicalJSON.data(for: body)) }
    var writes: [ASCRequest] { calls.filter { $0.method != "GET" } }
    func changeText(_ value: String?) { text = value }
}

@Suite("Beta app description exact mutation and recovery")
struct BetaDescriptionTests {
    static let now = BetaGroupManagementTests.now
    static let attrs: [String: JSONValue] = ["locale": "en-US", "description": "New full description\nSecond line."]
    static func plan(update: Bool = false, attributes: [String: JSONValue] = attrs) throws -> BetaDescriptionPlan {
        try .create(.init(createdAt: ISO8601DateFormatter().string(from: now), appID: "app-1", bundleID: "com.example.app", action: update ? .update : .create,
            localizationID: update ? "loc-1" : nil, baseline: update ? ["locale": "en-US", "description": "Old text"] : nil, attributes: attributes))
    }
    private func root() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-description-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); return u
    }
    private func grant(_ p: BetaDescriptionPlan, _ j: BetaJournal, expired: Bool = false) -> BetaDescriptionAuthorization {
        .init(planHash: p.planHash, runID: j.runID, authorizationID: "description-consent", confirmationText: "Use this exact synthetic description only",
            authorizedAt: ISO8601DateFormatter().string(from: Self.now.addingTimeInterval(-10)), expiresAt: ISO8601DateFormatter().string(from: Self.now.addingTimeInterval(expired ? -1 : 1000)))
    }
    @Test("prepare resolves create or the exact update baseline using only GET", arguments: [false, true])
    func preparation(existing: Bool) async throws {
        let wire = DescriptionWire(exists: existing)
        let draft = try await BetaDescriptionExecution(client: ASCClient(transport: wire), now: { Self.now }).prepare(appID: "app-1", bundleID: "com.example.app", attributes: Self.attrs)
        #expect(draft.action == (existing ? .update : .create))
        #expect(draft.localizationID == (existing ? "loc-1" : nil))
        #expect(await wire.writes.isEmpty)
        let calls = await wire.calls
        #expect(calls.count == 2 && calls[1].path == "/v1/betaAppLocalizations")
        #expect(calls[1].query == ["filter[app]": "app-1", "include": "app", "limit": "200"])
    }
    @Test("create sends locale/app and update PATCH sends description only", arguments: [false, true])
    func exactWrites(update: Bool) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.plan(update: update), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal"))
        let start = try store.start(plan: plan, at: Self.now), wire = DescriptionWire(exists: update)
        let engine = BetaDescriptionExecution(client: ASCClient(transport: wire), now: { Self.now })
        let result = try await engine.execute(plan: plan, store: store, authorization: grant(plan, start), observeOnly: false)
        #expect(result.status == "complete" && result.resourceID == "loc-1")
        _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, start), observeOnly: false)
        let writes = await wire.writes
        #expect(writes.count == 1 && writes[0].method == (update ? "PATCH" : "POST"))
        var data: [String: JSONValue] = ["type": "betaAppLocalizations", "attributes": .object(update ? ["description": Self.attrs["description"]!] : Self.attrs)]
        if update { data["id"] = "loc-1" }
        else { data["relationships"] = .object(["app": .object(["data": .object(["type": "apps", "id": "app-1"])])]) }
        #expect(writes[0].path == (update ? "/v1/betaAppLocalizations/loc-1" : "/v1/betaAppLocalizations"))
        #expect(writes[0].body == (try CanonicalJSON.data(for: JSONValue.object(["data": .object(data)]))))
    }
    @Test("lost create and HTTP rejection never resend or adopt by locale", arguments: [DescriptionWire.Mode.lostCreate, .rejected])
    func lostCreation(mode: DescriptionWire.Mode) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.plan(), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal")), wire = DescriptionWire(mode)
        let start = try store.start(plan: plan, at: Self.now), engine = BetaDescriptionExecution(client: ASCClient(transport: wire), now: { Self.now })
        do { _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, start), observeOnly: false); Issue.record("Expected write failure") } catch {}
        _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, start), observeOnly: false)
        let pending = try store.load(plan: plan)
        #expect(pending.status == "unknown" && pending.resourceID == nil)
        #expect(await wire.writes.count == 1)
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: pending.head, at: Self.now, kind: .cancelled) }
    }
    @Test("lost update observes original ID and completes without another PATCH")
    func lostUpdate() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.plan(update: true), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal")), wire = DescriptionWire(.lostPatch, exists: true)
        let start = try store.start(plan: plan, at: Self.now), engine = BetaDescriptionExecution(client: ASCClient(transport: wire), now: { Self.now })
        do { _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, start), observeOnly: false); Issue.record("Expected lost response") } catch {}
        let done = try await engine.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(done.status == "complete" && done.resourceID == "loc-1")
        #expect(await wire.writes.count == 1)
    }
    @Test("stale, expired, duplicate locale, wrong app and partial list dispatch no write", arguments: ["stale", "expired", "duplicate", "scope", "bundle", "partial", "exists"])
    func refusedPreflight(reason: String) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let update = ["stale", "duplicate", "scope"].contains(reason), plan = try Self.plan(update: update)
        let mode: DescriptionWire.Mode = switch reason { case "duplicate": .duplicate; case "scope": .wrongScope; case "bundle": .wrongBundle; case "partial": .partial; default: .normal }
        let wire = DescriptionWire(mode, exists: update || reason == "exists"), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal"))
        let start = try store.start(plan: plan, at: Self.now)
        if reason == "stale" { await wire.changeText("Changed elsewhere") }
        do { _ = try await BetaDescriptionExecution(client: ASCClient(transport: wire), now: { Self.now }).execute(plan: plan, store: store, authorization: grant(plan, start, expired: reason == "expired"), observeOnly: false); Issue.record("Expected preflight refusal") } catch {}
        #expect(await wire.writes.isEmpty)
        #expect(try store.load(plan: plan).status == "awaiting_authorization")
    }
    @Test("wrong response ID and locale never report completion", arguments: [DescriptionWire.Mode.wrongID, .wrongLocale])
    func wrongReadback(mode: DescriptionWire.Mode) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.plan(update: mode == .wrongID), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal")), wire = DescriptionWire(mode, exists: mode == .wrongID)
        let start = try store.start(plan: plan, at: Self.now)
        do { _ = try await BetaDescriptionExecution(client: ASCClient(transport: wire), now: { Self.now }).execute(plan: plan, store: store, authorization: grant(plan, start), observeOnly: false) } catch {}
        #expect(try store.load(plan: plan).status == "unknown")
        #expect(await wire.writes.count == 1)
    }
    @Test("concurrent resume dispatches a mutation at most once")
    func concurrency() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.plan(), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal")), wire = DescriptionWire()
        let start = try store.start(plan: plan, at: Self.now), authorization = grant(plan, start)
        let engine = BetaDescriptionExecution(client: ASCClient(transport: wire), now: { Self.now })
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 { group.addTask { _ = try? await engine.execute(plan: plan, store: store, authorization: authorization, observeOnly: false) } }
        }
        #expect(await wire.writes.count == 1)
    }
}

private final class DescriptionGateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func now() -> Date { lock.withLock { calls += 1; return BetaDescriptionTests.now.addingTimeInterval(calls >= 4 ? 7200 : 0) } }
}
extension BetaDescriptionTests {
    @Test("final gate expiry proves zero dispatch; aborted grant cannot be reused")
    func finalGateExpiry() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.plan(), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal")), wire = DescriptionWire()
        let start = try store.start(plan: plan, at: Self.now), authorization = grant(plan, start), clock = DescriptionGateClock()
        do { _ = try await BetaDescriptionExecution(client: ASCClient(transport: wire), now: clock.now).execute(plan: plan, store: store, authorization: authorization, observeOnly: false); Issue.record("Expected final gate expiry") } catch {}
        let stopped = try store.load(plan: plan)
        #expect(stopped.status == "awaiting_authorization" && stopped.events.last?.kind == .abortedNoWrite)
        #expect(await wire.writes.isEmpty)
        #expect(throws: OpsError.self) { try authorization.authorize(plan: plan, journal: stopped, at: Self.now) }
    }
    @Test("update can fill missing old text without overwriting any other attribute")
    func missingOldDescription() async throws {
        let wire = DescriptionWire(exists: true); await wire.changeText(nil)
        let engine = BetaDescriptionExecution(client: ASCClient(transport: wire), now: { Self.now })
        let draft = try await engine.prepare(appID: "app-1", bundleID: "com.example.app", attributes: Self.attrs)
        #expect(draft.action == .update && draft.baseline?["description"] == .null)
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try BetaDescriptionPlan.create(draft), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal"))
        let start = try store.start(plan: plan, at: Self.now)
        let done = try await engine.execute(plan: plan, store: store, authorization: grant(plan, start), observeOnly: false)
        #expect(done.status == "complete")
        #expect(await wire.writes.count == 1)
    }
}
