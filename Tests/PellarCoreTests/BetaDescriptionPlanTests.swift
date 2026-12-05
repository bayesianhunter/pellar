import PellarCore
import Foundation
import Testing

@Suite("Beta description artifacts and authorization")
struct BetaDescriptionPlanTests {
    static func plan() throws -> BetaDescriptionPlan {
        try .create(.init(createdAt: "2026-10-26T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: .create,
            attributes: ["locale": "en-US", "description": "Full synthetic description"]))
    }
    @Test("only explicit nonempty description and exact unchanged update locale are accepted", arguments: ["empty", "unknown", "no-locale", "null", "changed-locale", "no-op"])
    func invalidPlans(kind: String) throws {
        var attrs: [String: JSONValue] = ["locale": "en-US", "description": "New text"]
        let update = ["changed-locale", "no-op"].contains(kind)
        switch kind {
        case "empty": attrs["description"] = "  \n"
        case "unknown": attrs["privacyPolicyUrl"] = "https://example.com"
        case "no-locale": attrs.removeValue(forKey: "locale")
        case "null": attrs["description"] = .null
        case "changed-locale": attrs["locale"] = "ja"
        default: attrs["description"] = "Old text"
        }
        #expect(throws: OpsError.self) { _ = try BetaDescriptionPlan.create(.init(createdAt: "2026-10-26T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: update ? .update : .create,
            localizationID: update ? "loc-1" : nil, baseline: update ? ["locale": "en-US", "description": "Old text"] : nil, attributes: attrs)) }
    }
    @Test("grant and journal cannot cross runs or accept forged completion")
    func bindings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-description-core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Self.plan(), date = Date(), store = BetaDescriptionJournalStore(url: dir.appendingPathComponent("journal"))
        let start = try store.start(plan: plan, at: date), other = try BetaDescriptionJournalStore(url: dir.appendingPathComponent("other")).start(plan: plan, at: date)
        let grant = BetaDescriptionAuthorization(planHash: plan.planHash, runID: start.runID, authorizationID: "consent-1", confirmationText: "Exact description",
            authorizedAt: ISO8601DateFormatter().string(from: date.addingTimeInterval(-10)), expiresAt: ISO8601DateFormatter().string(from: date.addingTimeInterval(1000)))
        try grant.authorize(plan: plan, journal: start, at: date)
        #expect(throws: OpsError.self) { try grant.authorize(plan: plan, journal: other, at: date) }
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: start.head, at: date, kind: .completed, evidence: ["resource_id": "loc-1"]) }
        let attempt = UUID().uuidString.lowercased()
        let intent = try store.append(plan: plan, expectedHead: start.head, at: date, kind: .intent, attemptID: attempt,
            evidence: ["authorization_id": "consent-1", "authorization_sha256": .string(try CanonicalJSON.sha256(of: grant))])
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: start.head, at: date, kind: .unknown, attemptID: attempt) }
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: intent.head, at: date, kind: .completed, attemptID: attempt,
            evidence: ["resource_id": "loc-1", "app_id": "app-1", "configuration_sha256": .string(try CanonicalJSON.sha256(of: plan.desired))]) }
        let url = dir.appendingPathComponent("plan.json")
        var object = try #require(try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: plan)) as? [String: Any])
        object["unknown"] = NSNull()
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(throws: OpsError.self) { _ = try BetaDescriptionFiles.plan(at: url) }
    }
}

extension BetaDescriptionPlanTests {
    @Test("a plan cannot exceed the size its private artifact reader can load")
    func escapedArtifactBound() throws {
        #expect(throws: OpsError.self) { _ = try BetaDescriptionPlan.create(.init(createdAt: "2026-10-26T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: .create,
            attributes: ["locale": "en-US", "description": .string("Visible text" + String(repeating: "\u{0001}", count: 60000))])) }
    }
}

extension BetaDescriptionPlanTests {
    @Test("golden ledger bytes: start, closed attempt, progress, unknown, completed; and start then cancel")
    func goldenLedgerBytes() throws {
        typealias G = EffectJournalGolden
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let plan = try BetaDescriptionPlan.create(.init(createdAt: "2026-10-26T00:00:00Z", appID: "app-1", bundleID: "com.example.app",
            action: .update, localizationID: "loc-1", baseline: ["locale": "en-US", "description": "Old text"],
            attributes: ["locale": "en-US", "description": "New text"]))
        let url = URL(fileURLWithPath: "/synthetic/beta-descriptions.jsonl")
        let fresh = MemoryJournalFileSystem()
        let created = try BetaDescriptionJournalStore(url: url, fileSystem: fresh).start(plan: plan, at: now)
        try G.expectStartedLine(fresh.bytes(at: url), runID: created.runID, planHash: plan.planHash, at: now, schema: "pellar/beta-descriptions/1.0.0")

        let started = try G.encode([EffectJournalEvent.make(sequence: 1, runID: G.runID, planHash: plan.planHash, at: now,
            kind: .started, evidence: ["schema_version": "pellar/beta-descriptions/1.0.0"])])
        let fs = MemoryJournalFileSystem(), store = BetaDescriptionJournalStore(url: url, fileSystem: fs)
        try fs.compareAndSwap(at: url, expected: nil, replacement: started)
        var journal = try store.load(plan: plan)
        let first: [String: JSONValue] = ["authorization_id": "consent-1", "authorization_sha256": .string(G.digest), "resource_id": "loc-1"]
        let second: [String: JSONValue] = ["authorization_id": "consent-2", "authorization_sha256": .string(G.digest), "resource_id": "loc-1"]
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .intent, attemptID: G.firstAttempt, evidence: first)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .abortedNoWrite, attemptID: G.firstAttempt,
            evidence: ["authorization_id": "consent-1", "authorization_sha256": .string(G.digest), "first_write_dispatched": false])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .intent, attemptID: G.secondAttempt, evidence: second)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .progress, attemptID: G.secondAttempt,
            evidence: ["resource_id": "loc-1", "stage": "patched"])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .unknown, attemptID: G.secondAttempt,
            evidence: ["recovery": "observe_exact_localization_id"])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .completed, attemptID: G.secondAttempt,
            evidence: ["resource_id": "loc-1", "app_id": "app-1", "configuration_sha256": .string(try CanonicalJSON.sha256(of: plan.desired))])
        let completed = try #require(fs.bytes(at: url))
        #expect(try G.kinds(completed) == ["started", "intent", "aborted_no_write", "intent", "progress", "unknown", "completed"])
        G.expectPinned(completed, "7081cbb717a0a5eb631de611596b033ee7c4ba34e01c8d459288fb00da38e416")
        #expect(try store.load(plan: plan).head == journal.head && journal.status == "complete")

        let cancelFS = MemoryJournalFileSystem(), cancelStore = BetaDescriptionJournalStore(url: url, fileSystem: cancelFS)
        try cancelFS.compareAndSwap(at: url, expected: nil, replacement: started)
        _ = try cancelStore.append(plan: plan, expectedHead: try cancelStore.load(plan: plan).head, at: now, kind: .cancelled)
        let cancelled = try #require(cancelFS.bytes(at: url))
        #expect(try G.kinds(cancelled) == ["started", "cancelled"])
        G.expectPinned(cancelled, "1dbf5fe46ee1043e99ab629c9b1fac5ac63eb2c3fea933a5730e464d2a30e93a")
    }
}
