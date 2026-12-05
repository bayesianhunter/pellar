import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Testing

private actor MutationWire: ASCTransporting {
    var requests: [ASCRequest] = []
    let status: Int
    let fails: Bool
    init(status: Int = 200, fails: Bool = false) { self.status = status; self.fails = fails }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        if fails { throw URLError(.networkConnectionLost) }
        let body = (200...299).contains(status) ? #"{"data":{"id":"new-synthetic-id"}}"#
            : #"{"errors":[{"code":"ENTITY_ERROR.ATTRIBUTE.INVALID","detail":"runtime-only-synthetic-value","source":{"pointer":"/data/attributes/url"}}]}"#
        return .init(statusCode: status, headers: ["content-type": "application/json"], body: Data(body.utf8))
    }
}
private final class MutationRuntimeValues: APIRuntimeValueProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    let action: @Sendable () -> Void
    init(action: @escaping @Sendable () -> Void = {}) { self.action = action }
    var calls: Int { lock.withLock { count } }
    func value(for binding: APIRuntimeValueBinding) -> String {
        lock.withLock { count += 1 }; action(); return "runtime-only-synthetic-value"
    }
}
private final class MutationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    func now() -> Date { lock.withLock { value } }
    func advance() { lock.withLock { value = value.addingTimeInterval(3600) } }
}
@Suite("Single-dispatch official mutation execution", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct OfficialAPIMutationExecutionTests {
    private let account = APICredentialIdentity.team(issuerID: "synthetic-issuer", keyID: "SYNTHKEY01")
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private func fixture(_ directory: URL, identity: APICredentialIdentity? = nil) throws -> (APIMutationPlan, APIMutationJournalStore, APIMutationAuthorization, OfficialAPICatalog) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let op = try #require(catalog.operations.first { $0.method == "PATCH" && $0.path == "/v1/webhooks/{id}" })
        let input = APIOperationInput(operationID: op.operationID, path: ["id": "hook-1"], body: ["data": ["type": "webhooks", "id": "hook-1", "attributes": ["secret": .string(APIMutationPlan.runtimePlaceholder)]]])
        let plan = try APIMutationPlan.create(input: input, account: identity ?? account, runtimeBindings: [.init(bodyPointer: "/data/attributes/secret", service: "com.example.synthetic")], at: now, builder: builder)
        let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
        let journal = try store.start(plan: plan, at: now), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "consent-1", confirmationText: "Set the exact synthetic webhook secret from the named runtime locator", authorizedAt: formatter.string(from: now), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        return (plan, store, grant, catalog)
    }
    @Test("successful dispatch resolves runtime values after authorization and cannot be repeated")
    func success() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (plan, store, grant, catalog) = try fixture(directory), wire = MutationWire(), values = MutationRuntimeValues()
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, runtimeValues: values, now: { now })
        let result = try await engine.apply(plan: plan, authorization: grant, store: store)
        #expect(result.journal.status == "http_succeeded" && values.calls == 1)
        #expect(result.schemaValidation == "failed")
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        let requests = await wire.requests
        #expect(requests.count == 1 && values.calls == 1)
        let body = try #require(requests.first?.body)
        #expect(String(data: body, encoding: .utf8)?.contains("runtime-only-synthetic-value") == true)
        #expect(!(try String(contentsOf: store.url, encoding: .utf8)).contains("runtime-only-synthetic-value"))
    }
    @Test("individual identity dispatches only its exact authorized plan")
    func individualDispatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = APICredentialIdentity.individual(keyID: account.keyID)
        let (plan, store, grant, catalog) = try fixture(directory, identity: identity)
        let wire = MutationWire(), values = MutationRuntimeValues()
        let engine = OfficialAPIMutationExecution(transport: wire, identity: identity, catalog: catalog,
            runtimeValues: values, now: { now })
        let result = try await engine.apply(plan: plan, authorization: grant, store: store)
        #expect(plan.draft.account == identity && result.journal.status == "http_succeeded")
        #expect(try store.load(plan: plan).head == result.journal.head)
        #expect(await wire.requests.count == 1 && values.calls == 1)
    }
    @Test("definitive refusals preserve safe diagnostics and all failed attempts dispatch only once", arguments: [0, 400, 401, 408, 409, 429, 500])
    func unknownOutcomes(status: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (plan, store, grant, catalog) = try fixture(directory), wire = MutationWire(status: status, fails: status == 0)
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, runtimeValues: MutationRuntimeValues(), now: { now })
        let error = await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        let rejected = [400, 401, 409].contains(status)
        let journal = try store.load(plan: plan)
        #expect(journal.status == (rejected ? "http_rejected" : "unknown"))
        #expect(journal.events.last?.evidence["http_status"] == (rejected ? .int(status) : nil))
        #expect(!(try String(contentsOf: store.url, encoding: .utf8)).contains("/data/attributes/url"))
        if status > 0 {
            #expect(error?.details?["ascDiagnostics"] == .array([.object([
                "code": "ENTITY_ERROR.ATTRIBUTE.INVALID", "pointer": "/data/attributes/url",
            ])]))
            #expect(error?.details?["ascErrors"] == nil)
            #expect(error?.message.contains("runtime-only-synthetic-value") == false)
        }
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        #expect(await wire.requests.count == 1)
    }
    @Test("wrong identity, expired grants and expiration during runtime loading cause zero writes")
    func preflight() async throws {
        for scenario in ["identity", "kind", "expired", "runtime_expiration"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let (plan, store, grant, catalog) = try fixture(directory), wire = MutationWire()
            let clock = MutationClock(scenario == "expired" ? now.addingTimeInterval(3600) : now)
            let values = MutationRuntimeValues(action: { if scenario == "runtime_expiration" { clock.advance() } })
            let identity = scenario == "identity" ? APICredentialIdentity.team(issuerID: "wrong-issuer", keyID: account.keyID) : scenario == "kind" ? .individual(keyID: account.keyID) : account
            let engine = OfficialAPIMutationExecution(transport: wire, identity: identity, catalog: catalog, runtimeValues: values, now: clock.now)
            await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
            #expect(await wire.requests.isEmpty)
            #expect(try store.load(plan: plan).status == "awaiting_authorization")
            #expect(values.calls == (scenario == "runtime_expiration" ? 1 : 0))
        }
    }
    @Test("runtime provider extracts a named string and registers it for redaction without persisting it")
    func runtimeProvider() throws {
        let vault = SecretVault()
        let provider = RuntimeAPIValueProvider(vault: vault, loader: { _, _ in Data(#"{"password":"synthetic-value-only"}"#.utf8) })
        let result = try provider.value(for: .init(bodyPointer: "/data/attributes/secret", service: "com.example.synthetic", valuePointer: "/password"))
        #expect(result == "synthetic-value-only")
        #expect(!vault.redact("before synthetic-value-only after").contains("synthetic-value-only"))
    }
    @Test("portable fixture renews an expired synthetic grant on the same journal and dispatches once")
    func authorizationRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (plan, store, expiredGrant, catalog) = try fixture(directory)
        let wire = MutationWire(), values = MutationRuntimeValues()
        let later = now.addingTimeInterval(3600), formatter = ISO8601DateFormatter()
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account,
            catalog: catalog, runtimeValues: values, now: { later })
        let original = try store.load(plan: plan)
        await #expect(throws: OpsError.self) {
            _ = try await engine.apply(plan: plan, authorization: expiredGrant, store: store)
        }
        #expect(await wire.requests.isEmpty)
        #expect(values.calls == 0)
        #expect(try store.load(plan: plan).runID == original.runID)
        #expect(try store.load(plan: plan).status == "awaiting_authorization")
        // Test-only synthetic consent, never a grant for an Apple account.
        let renewed = APIMutationAuthorization(planHash: plan.planHash, runID: original.runID,
            authorizationID: "synthetic-renewed-consent", confirmationText: "Synthetic fixture only",
            authorizedAt: formatter.string(from: later),
            expiresAt: formatter.string(from: later.addingTimeInterval(600)))
        let result = try await engine.apply(plan: plan, authorization: renewed, store: store)
        #expect(result.journal.status == "http_succeeded")
        #expect(result.schemaValidation == "failed") // Mock response is not a business success.
        await #expect(throws: OpsError.self) {
            _ = try await engine.apply(plan: plan, authorization: renewed, store: store)
        }
        #expect(await wire.requests.count == 1)
        #expect(values.calls == 1)
    }
    @Test("direct and inline tester delivery cannot bypass native gates, while standalone creation remains available")
    func testerDeliveryGates() async throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        var cases: [(APIOperationInput, Bool)] = []
        for (path, type) in [("/v1/builds/{id}/relationships/individualTesters", "betaTesters"),
            ("/v1/betaTesters/{id}/relationships/builds", "builds"),
            ("/v1/betaGroups/{id}/relationships/betaTesters", "betaTesters"),
            ("/v1/betaTesters/{id}/relationships/betaGroups", "betaGroups")] {
            let op = try #require(catalog.operations.first { $0.method == "POST" && $0.path == path })
            cases.append((.init(operationID: op.operationID, path: ["id": "synthetic-owner"], body: ["data": [["type": .string(type), "id": "synthetic-recipient"]]]), false))
        }
        let tester = try #require(catalog.operations.first { $0.method == "POST" && $0.path == "/v1/betaTesters" })
        for relation in ["builds", "betaGroups", "empty", "absent"] {
            var data: [String: JSONValue] = ["type": "betaTesters", "attributes": ["email": "tester@example.invalid"]]
            if relation == "empty" { data["relationships"] = ["builds": ["data": []]] }
            else if relation != "absent" { data["relationships"] = .object([relation: ["data": [["type": .string(relation), "id": "synthetic-recipient"]]]]) }
            cases.append((.init(operationID: tester.operationID, body: .object(["data": .object(data)])), ["empty", "absent"].contains(relation)))
        }
        for (input, allowed) in cases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let plan = try APIMutationPlan.create(input: input, account: account, at: now, builder: builder)
            let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
            let journal = try store.start(plan: plan, at: now), formatter = ISO8601DateFormatter()
            let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "synthetic-consent", confirmationText: "Exact synthetic operation", authorizedAt: formatter.string(from: now), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
            let wire = MutationWire(), values = MutationRuntimeValues()
            let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, runtimeValues: values, now: { now })
            if allowed { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
            else {
                await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
                #expect(try store.load(plan: plan).status == "awaiting_authorization")
            }
            #expect(await wire.requests.count == (allowed ? 1 : 0))
            #expect(values.calls == 0)
        }
    }
}
