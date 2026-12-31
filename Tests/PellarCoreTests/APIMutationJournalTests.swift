import PellarCore
import Darwin
import Foundation
import Testing

@Suite("Exact API mutation journal single-dispatch boundary", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct APIMutationJournalTests {
    private static let now = Date(timeIntervalSince1970: 1_793_000_000)
    private static let digest = String(repeating: "a", count: 64)
    private struct Fixture: Sendable {
        let builder: OpenAPIRequestBuilder
        let plan: APIMutationPlan
        let storage = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/synthetic/api-mutation-journal.jsonl")
        var store: APIMutationJournalStore { .init(url: url, builder: builder, fileSystem: storage) }
        init(name: String = "Synthetic journal fixture") throws {
            builder = try OfficialAPICatalog.bundled().requestBuilder()
            let body: JSONValue = ["data": ["type": "betaAppLocalizations", "attributes": ["locale": "en-US", "description": .string(name)], "relationships": ["app": ["data": ["type": "apps", "id": "synthetic-app"]]]]]
            plan = try .create(input: .init(operationID: "betaAppLocalizations_createInstance", body: body),
                account: .team(issuerID: "synthetic-issuer", keyID: "synthetic-key"), at: APIMutationJournalTests.now, builder: builder)
        }
    }
    private func grant(_ plan: APIMutationPlan, runID: String, planHash: String? = nil,
                       start: TimeInterval = -10, end: TimeInterval = 600) -> APIMutationAuthorization {
        let formatter = ISO8601DateFormatter()
        return .init(planHash: planHash ?? plan.planHash, runID: runID, authorizationID: "synthetic-exact-consent",
            confirmationText: "Run this exact synthetic operation only.",
            authorizedAt: formatter.string(from: Self.now.addingTimeInterval(start)),
            expiresAt: formatter.string(from: Self.now.addingTimeInterval(end)))
    }
    private func encode(_ events: [EffectJournalEvent]) throws -> Data {
        var bytes = Data()
        for event in events { bytes.append(try CanonicalJSON.data(for: event)); bytes.append(10) }
        return bytes
    }
    private func replace(_ events: [EffectJournalEvent], in fixture: Fixture) throws {
        let data = try encode(events)
        fixture.storage.mutate(at: fixture.url) { _ in data }
    }

    @Test("registration readback requires the original resource ID from a typed creation receipt")
    func creationReceipt() throws {
        let f = try Fixture()
        let input = APIOperationInput(operationID: "devices_createInstance", body: ["data": [
            "type": "devices", "attributes": ["name": "Test", "platform": "IOS", "udid": "synthetic-device"]]])
        let plan = try APIMutationPlan.create(input: input, account: f.plan.draft.account, at: Self.now, builder: f.builder)
        let start = try f.store.start(plan: plan, at: Self.now)
        let intent = try f.store.claim(plan: plan, authorization: grant(plan, runID: start.runID), at: Self.now)
        for (status, id) in [(200, "issued"), (201, "../other"), (201, "eyJabc.def.ghi")] {
            #expect(throws: OpsError.self) {
                try f.store.succeed(plan: plan, expectedHead: intent.head, at: Self.now, httpStatus: status,
                    responseSHA256: Self.digest, responseBytes: 128, createdResourceID: id)
            }
            #expect(try f.store.load(plan: plan).head == intent.head)
        }
        let receipt = try f.store.succeed(plan: plan, expectedHead: intent.head, at: Self.now, httpStatus: 201,
            responseSHA256: Self.digest, responseBytes: 128, createdResourceID: "issued")
        for id in ["other", "issued"] {
            let observed = try f.store.recordObservation(plan: plan, journal: receipt,
                facts: ["state": "matched", "resourceID": .string(id)], at: Self.now)
            #expect(observed.businessReadbackVerified == (id == "issued"))
        }
    }

    @Test("start is non-overwriting, claim is permanent and 2xx means HTTP success only")
    func lifecycle() throws {
        let f = try Fixture(), start = try f.store.start(plan: f.plan, at: Self.now)
        #expect(start.status == "awaiting_authorization" && start.intent == nil && start.events.count == 1)
        #expect(start.events[0].evidence == ["schema_version": "pellar/api-mutations/1.0.0"])
        let original = try #require(f.storage.bytes(at: f.url))
        #expect(try f.store.start(plan: f.plan, at: Self.now.addingTimeInterval(1)).head == start.head)
        #expect(f.storage.bytes(at: f.url) == original)
        let other = try Fixture(name: "Different exact input")
        #expect(throws: OpsError.self) { _ = try f.store.start(plan: other.plan, at: Self.now) }
        #expect(f.storage.bytes(at: f.url) == original)
        let authorization = grant(f.plan, runID: start.runID)
        let claimed = try f.store.claim(plan: f.plan, authorization: authorization, at: Self.now)
        let intent = try #require(claimed.intent)
        #expect(claimed.status == "unknown" && intent.effectID == f.plan.draft.input.operationID)
        #expect(UUID(uuidString: intent.attemptID ?? "")?.uuidString.lowercased() == intent.attemptID)
        #expect(intent.evidence == ["authorization_sha256": .string(try CanonicalJSON.sha256(of: authorization))])
        #expect(throws: OpsError.self) { _ = try f.store.claim(plan: f.plan, authorization: authorization, at: Self.now) }
        let done = try f.store.succeed(plan: f.plan, expectedHead: claimed.head, at: Self.now,
            httpStatus: 204, responseSHA256: Self.digest, responseBytes: 0)
        #expect(done.status == "http_succeeded" && done.events.last?.kind == .completed)
        let persisted = try #require(f.storage.bytes(at: f.url))
        #expect(!String(decoding: persisted, as: UTF8.self).contains("confirmationText"))
        #expect(!String(decoding: persisted, as: UTF8.self).contains("Synthetic journal fixture"))
        #expect(throws: OpsError.self) { _ = try f.store.claim(plan: f.plan, authorization: authorization, at: Self.now) }
        #expect(throws: OpsError.self) { _ = try f.store.markUnknown(plan: f.plan, expectedHead: done.head, at: Self.now) }
        #expect(throws: OpsError.self) { _ = try f.store.cancel(plan: f.plan, expectedHead: done.head, at: Self.now) }
        #expect(throws: OpsError.self) { _ = try f.store.succeed(plan: f.plan, expectedHead: done.head, at: Self.now, httpStatus: 200, responseSHA256: Self.digest, responseBytes: 1) }
        #expect(f.storage.bytes(at: f.url) == persisted)
    }

    @Test("wrong plan/run, expired and future grants record zero intent")
    func authorizationFailures() throws {
        let f = try Fixture(), start = try f.store.start(plan: f.plan, at: Self.now)
        let original = f.storage.bytes(at: f.url)
        let grants = [grant(f.plan, runID: start.runID, planHash: Self.digest),
                      grant(f.plan, runID: UUID().uuidString.lowercased()),
                      grant(f.plan, runID: start.runID, end: -1),
                      grant(f.plan, runID: start.runID, start: 1)]
        for authorization in grants {
            #expect(throws: OpsError.self) { _ = try f.store.claim(plan: f.plan, authorization: authorization, at: Self.now) }
            #expect(try f.store.load(plan: f.plan).intent == nil)
            #expect(f.storage.bytes(at: f.url) == original)
        }
    }

    @Test("invalid plan hashes are checked before starting or appending any history")
    func invalidPlan() throws {
        let f = try Fixture()
        var object = try #require(try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: f.plan)) as? [String: Any])
        object["planHash"] = Self.digest
        let invalid = try JSONDecoder().decode(APIMutationPlan.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(throws: OpsError.self) { _ = try f.store.start(plan: invalid, at: Self.now) }
        #expect(f.storage.bytes(at: f.url) == nil)
        let start = try f.store.start(plan: f.plan, at: Self.now)
        let original = f.storage.bytes(at: f.url)
        #expect(throws: OpsError.self) { _ = try f.store.claim(plan: invalid, authorization: grant(invalid, runID: start.runID), at: Self.now) }
        #expect(f.storage.bytes(at: f.url) == original)
    }

    @Test("a cancelled run never claims and an intent cannot be cancelled to hide uncertainty")
    func cancellation() throws {
        let f = try Fixture(), start = try f.store.start(plan: f.plan, at: Self.now)
        let cancelled = try f.store.cancel(plan: f.plan, expectedHead: start.head, at: Self.now)
        #expect(cancelled.status == "cancelled" && cancelled.intent == nil)
        #expect(throws: OpsError.self) { _ = try f.store.claim(plan: f.plan, authorization: grant(f.plan, runID: start.runID), at: Self.now) }
        #expect(throws: OpsError.self) { _ = try f.store.cancel(plan: f.plan, expectedHead: cancelled.head, at: Self.now) }
        let pending = try Fixture(), initial = try pending.store.start(plan: pending.plan, at: Self.now)
        let claimed = try pending.store.claim(plan: pending.plan, authorization: grant(pending.plan, runID: initial.runID), at: Self.now)
        #expect(throws: OpsError.self) { _ = try pending.store.cancel(plan: pending.plan, expectedHead: claimed.head, at: Self.now) }
        let unknown = try pending.store.markUnknown(plan: pending.plan, expectedHead: claimed.head, at: Self.now)
        #expect(unknown.status == "unknown" && unknown.events.last?.kind == .unknown)
        let bytes = pending.storage.bytes(at: pending.url)
        #expect(throws: OpsError.self) { _ = try pending.store.claim(plan: pending.plan, authorization: grant(pending.plan, runID: initial.runID), at: Self.now) }
        #expect(throws: OpsError.self) { _ = try pending.store.markUnknown(plan: pending.plan, expectedHead: unknown.head, at: Self.now) }
        #expect(throws: OpsError.self) { _ = try pending.store.succeed(plan: pending.plan, expectedHead: unknown.head, at: Self.now, httpStatus: 200, responseSHA256: Self.digest, responseBytes: 0) }
        #expect(throws: OpsError.self) { _ = try pending.store.cancel(plan: pending.plan, expectedHead: unknown.head, at: Self.now) }
        #expect(pending.storage.bytes(at: pending.url) == bytes)
    }

    @Test("concurrent CAS admits one claim and crash/reload never reclaims its intent")
    func concurrency() async throws {
        let f = try Fixture(), start = try f.store.start(plan: f.plan, at: Self.now)
        let authorization = grant(f.plan, runID: start.runID)
        let wins = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<8 { group.addTask { (try? f.store.claim(plan: f.plan, authorization: authorization, at: Self.now)) != nil } }
            var count = 0
            for await won in group { if won { count += 1 } }
            return count
        }
        #expect(wins == 1)
        let reloaded = try f.store.load(plan: f.plan)
        #expect(reloaded.events.count == 2 && reloaded.status == "unknown")
        #expect(throws: OpsError.self) { _ = try f.store.claim(plan: f.plan, authorization: authorization, at: Self.now) }
        #expect(throws: OpsError.self) { _ = try f.store.succeed(plan: f.plan, expectedHead: start.head, at: Self.now, httpStatus: 200, responseSHA256: Self.digest, responseBytes: 0) }
    }

    @Test("a durable claim followed by an IO error cannot be claimed again")
    func lostPublicationResult() throws {
        let f = try Fixture(), fileSystem = APIMutationFailAfterPublishFileSystem()
        let store = APIMutationJournalStore(url: f.url, builder: f.builder, fileSystem: fileSystem)
        let start = try store.start(plan: f.plan, at: Self.now), authorization = grant(f.plan, runID: start.runID)
        fileSystem.failAfterNextPublication()
        #expect(throws: OpsError.self) { _ = try store.claim(plan: f.plan, authorization: authorization, at: Self.now) }
        let reloaded = try store.load(plan: f.plan)
        #expect(reloaded.intent != nil && reloaded.status == "unknown" && reloaded.events.count == 2)
        #expect(throws: OpsError.self) { _ = try store.claim(plan: f.plan, authorization: authorization, at: Self.now) }
    }

    @Test("only 2xx, lowercase ASCII SHA256 and nonnegative response byte counts persist")
    func completionEvidence() throws {
        let f = try Fixture(), start = try f.store.start(plan: f.plan, at: Self.now)
        let claimed = try f.store.claim(plan: f.plan, authorization: grant(f.plan, runID: start.runID), at: Self.now)
        let original = f.storage.bytes(at: f.url)
        for (status, hash, count) in [(199, Self.digest, 0), (300, Self.digest, 0), (500, Self.digest, 0),
                                      (200, String(repeating: "A", count: 64), 0), (200, "invalid", 0), (200, Self.digest, -1)] {
            #expect(throws: OpsError.self) { _ = try f.store.succeed(plan: f.plan, expectedHead: claimed.head, at: Self.now, httpStatus: status, responseSHA256: hash, responseBytes: count) }
            #expect(f.storage.bytes(at: f.url) == original)
        }
        #expect(try f.store.succeed(plan: f.plan, expectedHead: claimed.head, at: Self.now, httpStatus: 299, responseSHA256: Self.digest, responseBytes: 1).status == "http_succeeded")
    }

    @Test("rehashed forged completions, cancellation, run/attempt changes and arbitrary evidence fail closed")
    func forgedEvents() throws {
        let f = try Fixture(), start = try f.store.start(plan: f.plan, at: Self.now)
        let first = start.events[0], run = start.runID, operation = f.plan.draft.input.operationID
        let attempt = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        func event(_ sequence: Int, _ kind: EffectJournalEvent.Kind, effect: String? = nil, attemptID: String? = nil,
                   evidence: [String: JSONValue] = [:], previous: String?, runID: String? = nil) throws -> EffectJournalEvent {
            try .make(sequence: sequence, runID: runID ?? run, planHash: f.plan.planHash, at: Self.now,
                kind: kind, effectID: effect, attemptID: attemptID, evidence: evidence, previousHash: previous)
        }
        let intent = try event(2, .intent, effect: operation, attemptID: attempt, evidence: ["authorization_sha256": .string(Self.digest)], previous: first.eventHash)
        let http: [String: JSONValue] = ["http_status": 200, "response_sha256": .string(Self.digest), "response_bytes": 0]
        let cases: [[EffectJournalEvent]] = [
            [first, try event(2, .completed, effect: operation, attemptID: attempt, evidence: http, previous: first.eventHash)],
            [first, intent, try event(3, .cancelled, previous: intent.eventHash)],
            [first, try event(2, .intent, effect: "other_operation", attemptID: attempt, evidence: ["authorization_sha256": .string(Self.digest)], previous: first.eventHash)],
            [first, try event(2, .intent, effect: operation, attemptID: attempt.uppercased(), evidence: ["authorization_sha256": .string(Self.digest)], previous: first.eventHash)],
            [first, try event(2, .intent, effect: operation, attemptID: attempt, evidence: ["authorization_sha256": .string(Self.digest)], previous: Self.digest)],
            [first, try event(2, .intent, effect: operation, attemptID: attempt, evidence: ["authorization_sha256": .string(Self.digest)], previous: first.eventHash, runID: UUID().uuidString.lowercased())],
            [first, intent, try event(3, .unknown, effect: operation, attemptID: attempt, evidence: ["raw_error": "untrusted detail"], previous: intent.eventHash)],
            [first, intent, try event(3, .completed, effect: operation, attemptID: attempt, evidence: http.merging(["response_body": "untrusted body"]) { _, new in new }, previous: intent.eventHash)],
            [first, intent, try event(3, .completed, effect: operation, attemptID: UUID().uuidString.lowercased(), evidence: http, previous: intent.eventHash)],
            [first, intent, try event(3, .intent, effect: operation, attemptID: attempt, evidence: ["authorization_sha256": .string(Self.digest)], previous: intent.eventHash)],
            [first, intent, try event(3, .abortedNoWrite, effect: operation, attemptID: attempt, evidence: ["first_write_dispatched": false], previous: intent.eventHash)],
        ]
        for events in cases {
            try replace(events, in: f)
            #expect(throws: OpsError.self) { _ = try f.store.load(plan: f.plan) }
        }
    }

    @Test("unknown/duplicate keys, byte tampering, truncation, blank lines and oversize input are rejected")
    func corruptBytes() throws {
        let f = try Fixture(), start = try f.store.start(plan: f.plan, at: Self.now)
        let original = try encode(start.events), line = Data(original.dropLast())
        var object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        var changedHash = object
        changedHash["eventHash"] = Self.digest
        var badHash = try JSONSerialization.data(withJSONObject: changedHash, options: [.sortedKeys, .withoutEscapingSlashes]); badHash.append(10)
        object["credential_path"] = "/synthetic/private"
        var unknown = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]); unknown.append(10)
        let duplicate = Data("{\"sequence\":1,".utf8) + line.dropFirst() + Data([10])
        let changed = Data(String(decoding: original, as: UTF8.self).replacingOccurrences(of: "api-mutations", with: "wrong-schema").utf8)
        for data in [badHash, unknown, duplicate, changed, Data(original.dropLast()), original + Data([10]), Data(repeating: 65, count: 1_024 * 1_024 + 1)] {
            f.storage.mutate(at: f.url) { _ in data }
            #expect(throws: OpsError.self) { _ = try f.store.load(plan: f.plan) }
        }
    }

    @Test("default filesystem creates 0600, refuses overwrite, public files and symlink journals/locks")
    func privateFiles() throws {
        let f = try Fixture(), directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-api-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("journal.jsonl"), store = APIMutationJournalStore(url: url, builder: f.builder)
        let start = try store.start(plan: f.plan, at: Self.now), original = try Data(contentsOf: url)
        #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try store.start(plan: f.plan, at: Self.now).head == start.head)
        #expect(try Data(contentsOf: url) == original)
        #expect(chmod(url.path, 0o644) == 0)
        #expect(throws: OpsError.self) { _ = try store.load(plan: f.plan) }
        #expect(chmod(url.path, 0o600) == 0)
        let link = directory.appendingPathComponent("linked.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(throws: OpsError.self) { _ = try APIMutationJournalStore(url: link, builder: f.builder).load(plan: f.plan) }
        let fresh = directory.appendingPathComponent("fresh.jsonl")
        try FileManager.default.createSymbolicLink(at: fresh.appendingPathExtension("lock"), withDestinationURL: url)
        #expect(throws: OpsError.self) { _ = try APIMutationJournalStore(url: fresh, builder: f.builder).start(plan: f.plan, at: Self.now) }
        #expect(!FileManager.default.fileExists(atPath: fresh.path))
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("golden ledger bytes: completed, unknown, rejected and cancelled single-dispatch runs")
    func goldenLedgerBytes() throws {
        typealias G = EffectJournalGolden
        let fresh = try Fixture(), created = try fresh.store.start(plan: fresh.plan, at: Self.now)
        try G.expectStartedLine(fresh.storage.bytes(at: fresh.url), runID: created.runID, planHash: fresh.plan.planHash,
            at: Self.now, schema: "pellar/api-mutations/1.0.0")
        let authorization = grant(fresh.plan, runID: created.runID)
        let claimed = try fresh.store.claim(plan: fresh.plan, authorization: authorization, at: Self.now)
        let intent = try #require(claimed.intent)
        #expect(fresh.storage.bytes(at: fresh.url) == (try encode(claimed.events)))
        #expect(intent == (try EffectJournalEvent.make(sequence: 2, runID: created.runID, planHash: fresh.plan.planHash, at: Self.now,
            kind: .intent, effectID: fresh.plan.draft.input.operationID, attemptID: intent.attemptID,
            evidence: ["authorization_sha256": .string(try CanonicalJSON.sha256(of: authorization))], previousHash: created.head)))

        func seeded(claim: Bool) throws -> (Fixture, APIMutationJournal) {
            let f = try Fixture()
            let started = try EffectJournalEvent.make(sequence: 1, runID: G.runID, planHash: f.plan.planHash, at: Self.now,
                kind: .started, evidence: ["schema_version": "pellar/api-mutations/1.0.0"])
            var events = [started]
            if claim {
                events.append(try EffectJournalEvent.make(sequence: 2, runID: G.runID, planHash: f.plan.planHash, at: Self.now,
                    kind: .intent, effectID: f.plan.draft.input.operationID, attemptID: G.firstAttempt,
                    evidence: ["authorization_sha256": .string(G.digest)], previousHash: started.eventHash))
            }
            try f.storage.compareAndSwap(at: f.url, expected: nil, replacement: try encode(events))
            return (f, try f.store.load(plan: f.plan))
        }
        var (f, journal) = try seeded(claim: true)
        _ = try f.store.succeed(plan: f.plan, expectedHead: journal.head, at: Self.now, httpStatus: 201, responseSHA256: Self.digest, responseBytes: 512)
        let succeeded = try #require(f.storage.bytes(at: f.url))
        #expect(try G.kinds(succeeded) == ["started", "intent", "completed"])
        G.expectPinned(succeeded, "e1265a64311361c04ccdabbdef4b3c07cd4ab1a8ea5e509d4517bf7472ad9130")
        (f, journal) = try seeded(claim: true)
        _ = try f.store.markUnknown(plan: f.plan, expectedHead: journal.head, at: Self.now)
        let unknown = try #require(f.storage.bytes(at: f.url))
        #expect(try G.kinds(unknown) == ["started", "intent", "unknown"])
        G.expectPinned(unknown, "5bcf282fb318d4ec3fa6dadcbbb6bc95c81209994ce27494913785b6ff802807")
        (f, journal) = try seeded(claim: true)
        _ = try f.store.reject(plan: f.plan, expectedHead: journal.head, at: Self.now, httpStatus: 409)
        let rejected = try #require(f.storage.bytes(at: f.url))
        #expect(try G.kinds(rejected) == ["started", "intent", "http_rejected"])
        G.expectPinned(rejected, "e967a404eec994a58de79f514e516f8fbfe48b3f96f002f8146d8deece76f9cd")
        (f, journal) = try seeded(claim: false)
        _ = try f.store.cancel(plan: f.plan, expectedHead: journal.head, at: Self.now)
        let cancelled = try #require(f.storage.bytes(at: f.url))
        #expect(try G.kinds(cancelled) == ["started", "cancelled"])
        G.expectPinned(cancelled, "b4192e1890ac581fc281d529458b52da1263af5e8cc2bd454a5d443003811c5a")
    }
}

private final class APIMutationFailAfterPublishFileSystem: ReleaseJournalFileSystem, @unchecked Sendable {
    private let storage = MemoryJournalFileSystem()
    private let lock = NSLock()
    private var failNext = false
    func failAfterNextPublication() { lock.withLock { failNext = true } }
    func readIfPresent(at url: URL) throws -> Data? { try storage.readIfPresent(at: url) }
    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        try storage.compareAndSwap(at: url, expected: expected, replacement: replacement)
        let fail = lock.withLock { let value = failNext; failNext = false; return value }
        if fail { throw NSError(domain: "synthetic-published-before-io-error", code: 1) }
    }
}
