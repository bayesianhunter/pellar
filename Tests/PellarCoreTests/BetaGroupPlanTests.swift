import PellarCore
import Foundation
import Testing

@Suite("Beta-group plans and artifact integrity")
struct BetaGroupPlanTests {
    static let baseline: [String: JSONValue] = ["name": "Beta", "isInternalGroup": false, "hasAccessToAllBuilds": .null,
        "publicLinkEnabled": false, "publicLinkLimitEnabled": false, "publicLinkLimit": .null]
    @Test("a numeric cap cannot silently preserve an unbounded existing link", arguments: [false, true])
    func capRequiresExplicitUnboundedPolicy(linkOpen: Bool) throws {
        var baseline = Self.baseline
        baseline["publicLinkEnabled"] = .bool(linkOpen)
        func plan(_ attributes: [String: JSONValue], baseline: [String: JSONValue]) throws -> BetaGroupPlan {
            try .create(.init(createdAt: "2026-10-27T00:00:00Z", appID: "app-1", bundleID: "com.example.app",
                action: .update, groupID: "group-1", baseline: baseline, attributes: attributes))
        }
        #expect(throws: OpsError.self) { _ = try plan(["publicLinkLimit": 100], baseline: baseline) }
        for enabled in [false, true] {
            let explicit = try plan(["publicLinkLimit": 100, "publicLinkLimitEnabled": .bool(enabled)], baseline: baseline)
            #expect(explicit.requestAttributes["publicLinkLimitEnabled"] == .bool(enabled))
        }
        baseline["publicLinkLimitEnabled"] = true
        baseline["publicLinkLimit"] = 50
        #expect(try plan(["publicLinkLimit": 100], baseline: baseline).requestAttributes == ["publicLinkLimit": 100])
    }
    @Test("display names are not resource IDs for creation or baseline updates", arguments: ["iOS/iPadOS Testers", "QA\\Internal", "Beta? #1"])
    func displayNamesAcceptASCPunctuation(name: String) throws {
        let created = try BetaGroupPlan.create(.init(createdAt: "2026-10-27T00:00:00Z", appID: "app-1", bundleID: "com.example.app",
            action: .create, attributes: ["name": .string(name), "isInternalGroup": false]))
        #expect(created.requestAttributes["name"] == .string(name))
        var baseline = Self.baseline; baseline["name"] = .string(name)
        let updated = try BetaGroupPlan.create(.init(createdAt: "2026-10-27T00:00:00Z", appID: "app-1", bundleID: "com.example.app",
            action: .update, groupID: "group-1", baseline: baseline, attributes: ["publicLinkLimitEnabled": true, "publicLinkLimit": 100]))
        #expect(updated.draft.baseline?["name"] == .string(name))
        for invalid in ["", " \n\t", String(repeating: "a", count: 256)] {
            #expect(throws: OpsError.self) { _ = try BetaGroupPlan.create(.init(createdAt: "2026-10-27T00:00:00Z", appID: "app-1",
                bundleID: "com.example.app", action: .create, attributes: ["name": .string(invalid), "isInternalGroup": false])) }
        }
    }
    @Test("unsupported PATCH fields, mixed audiences and invalid link limits are rejected",
           arguments: ["internal-patch", "automatic-patch", "unknown", "internal-public", "external-automatic", "zero", "too-many", "fractional", "unreviewed-limit", "limit-without-cap"])
    func invalidConfiguration(kind: String) throws {
        var action = BetaGroupPlan.Action.update
        var attrs: [String: JSONValue] = ["publicLinkEnabled": true, "publicLinkLimitEnabled": true, "publicLinkLimit": 100]
        switch kind {
        case "internal-patch": attrs = ["isInternalGroup": true]
        case "automatic-patch": attrs = ["hasAccessToAllBuilds": true]
        case "unknown": attrs["madeUpField"] = false
        case "internal-public": action = .create; attrs = ["name": "Alpha", "isInternalGroup": true, "hasAccessToAllBuilds": true, "publicLinkEnabled": false]
        case "external-automatic": action = .create; attrs = ["name": "Beta", "isInternalGroup": false, "hasAccessToAllBuilds": true]
        case "zero": attrs["publicLinkLimit"] = 0
        case "too-many": attrs["publicLinkLimit"] = 10001
        case "fractional": attrs["publicLinkLimit"] = .double(100.5)
        case "limit-without-cap": attrs = ["publicLinkLimitEnabled": true]
        default: action = .create; attrs = ["name": "Beta", "isInternalGroup": false, "publicLinkEnabled": true, "publicLinkLimitEnabled": true]
        }
        let draft = BetaGroupPlan.Draft(createdAt: "2026-10-25T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: action,
            groupID: action == .update ? "group-1" : nil, baseline: action == .update ? Self.baseline : nil, attributes: attrs)
        #expect(throws: OpsError.self) { _ = try BetaGroupPlan.create(draft) }
    }
    @Test("unknown null fields and changed plan hashes cannot be silently dropped")
    func fileIntegrity() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-beta-artifacts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let draft = BetaGroupPlan.Draft(createdAt: "2026-10-25T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: .create, attributes: ["name": "Beta", "isInternalGroup": false])
        let plan = try BetaGroupPlan.create(draft)
        var object = try #require(try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: plan)) as? [String: Any])
        object["ignoredIntent"] = NSNull()
        let unknown = dir.appendingPathComponent("unknown.json")
        try JSONSerialization.data(withJSONObject: object).write(to: unknown)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unknown.path)
        #expect(throws: OpsError.self) { _ = try BetaGroupFiles.plan(at: unknown) }
        let malformed = dir.appendingPathComponent("malformed.json")
        try Data("not-json".utf8).write(to: malformed)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: malformed.path)
        do { _ = try BetaGroupFiles.plan(at: malformed); Issue.record("Expected configuration error") }
        catch let error as OpsError { #expect(error.code == .configurationError) }
        object.removeValue(forKey: "ignoredIntent"); object["planHash"] = String(repeating: "0", count: 64)
        let changed = dir.appendingPathComponent("changed.json")
        try JSONSerialization.data(withJSONObject: object).write(to: changed)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: changed.path)
        #expect(throws: OpsError.self) { _ = try BetaGroupFiles.plan(at: changed) }
    }
    @Test("journal plan binding, concurrent stale heads and forged success are rejected")
    func journalIntegrity() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-beta-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try BetaGroupPlan.create(.init(createdAt: "2026-10-25T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: .create, attributes: ["name": "Beta", "isInternalGroup": false]))
        let store = BetaGroupJournalStore(url: dir.appendingPathComponent("run.jsonl")), now = Date()
        let start = try store.start(plan: plan, at: now)
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: start.head, at: now, kind: .completed, attemptID: UUID().uuidString.lowercased(), evidence: ["resource_id": "group-1"]) }
        let attempt = UUID().uuidString.lowercased()
        let intent = try store.append(plan: plan, expectedHead: start.head, at: now, kind: .intent, attemptID: attempt,
            evidence: ["authorization_id": "consent-1", "authorization_sha256": .string(String(repeating: "a", count: 64))])
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: start.head, at: now, kind: .unknown, attemptID: attempt) }
        let replacement = BetaGroupAuthorization(planHash: plan.planHash, runID: intent.runID, authorizationID: "different-grant",
            confirmationText: "same scope but not original consent", authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-1)),
            expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)))
        #expect(throws: OpsError.self) { try replacement.authorize(plan: plan, journal: intent, at: now) }
        _ = try store.append(plan: plan, expectedHead: intent.head, at: now, kind: .progress, attemptID: attempt, evidence: ["resource_id": "group-1"])
        let current = try store.load(plan: plan)
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: current.head, at: now, kind: .progress, attemptID: attempt, evidence: ["resource_id": "swapped-id"]) }
        let different = try BetaGroupPlan.create(.init(createdAt: "2026-10-25T00:00:00Z", appID: "other-app", bundleID: "com.example.app", action: .create, attributes: ["name": "Beta", "isInternalGroup": false]))
        #expect(throws: OpsError.self) { _ = try store.load(plan: different) }
    }
}

private struct AlwaysConflictingGroupFS: ReleaseJournalFileSystem {
    func readIfPresent(at url: URL) throws -> Data? { nil }
    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        throw ReleaseJournalError(issues: ["synthetic concurrent update"], fault: .conflict)
    }
}
extension BetaGroupPlanTests {
    @Test("malformed journal bytes are integrity errors and CAS races require reconciliation")
    func journalErrorClassification() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-beta-errors-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try BetaGroupPlan.create(.init(createdAt: "2026-10-25T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: .create, attributes: ["name": "Beta", "isInternalGroup": false]))
        let url = dir.appendingPathComponent("malformed.jsonl")
        try Data("not-json\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        do { _ = try BetaGroupJournalStore(url: url).load(plan: plan); Issue.record("Expected integrity error") }
        catch let error as OpsError { #expect(error.code == .integrityError) }
        let conflicting = BetaGroupJournalStore(url: dir.appendingPathComponent("conflict"), fileSystem: AlwaysConflictingGroupFS())
        do { _ = try conflicting.start(plan: plan, at: Date()); Issue.record("Expected concurrent update") }
        catch let error as OpsError { #expect(error.code == .interactionRequired) }
    }
}

extension BetaGroupPlanTests {
    @Test("open external creation cannot infer unbounded consent, even when a cap was supplied", arguments: [false, true])
    func missingPublicPolicy(withCap: Bool) throws {
        var attrs: [String: JSONValue] = ["name": "Beta", "isInternalGroup": false, "publicLinkEnabled": true]
        if withCap { attrs["publicLinkLimit"] = 100 }
        let draft = BetaGroupPlan.Draft(createdAt: "2026-10-26T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: .create, attributes: attrs)
        #expect(throws: OpsError.self) { _ = try BetaGroupPlan.create(draft) }
        for limited in [false, true] {
            attrs["publicLinkLimitEnabled"] = .bool(limited)
            if limited { attrs["publicLinkLimit"] = 100 }
            let explicit = try BetaGroupPlan.create(.init(createdAt: draft.createdAt, appID: draft.appID, bundleID: draft.bundleID, action: .create, attributes: attrs))
            #expect(explicit.requestAttributes["publicLinkLimitEnabled"] == .bool(limited))
        }
    }
}

extension BetaGroupPlanTests {
    @Test("opening an existing closed link requires an explicit enrollment policy", arguments: [false, true])
    func openingLinkPolicy(withCap: Bool) throws {
        var attributes: [String: JSONValue] = ["publicLinkEnabled": true]
        if withCap { attributes["publicLinkLimit"] = 100 }
        func draft(_ attributes: [String: JSONValue], baseline: [String: JSONValue] = Self.baseline) -> BetaGroupPlan.Draft {
            .init(createdAt: "2026-10-26T00:00:00Z", appID: "app-1", bundleID: "com.example.app", action: .update,
                groupID: "group-1", baseline: baseline, attributes: attributes)
        }
        #expect(throws: OpsError.self) { _ = try BetaGroupPlan.create(draft(attributes)) }
        for limited in [false, true] {
            var explicit = attributes
            explicit["publicLinkLimitEnabled"] = .bool(limited)
            if limited { explicit["publicLinkLimit"] = 100 }
            let plan = try BetaGroupPlan.create(draft(explicit))
            #expect(plan.requestAttributes["publicLinkLimitEnabled"] == .bool(limited))
        }
        var open = Self.baseline; open["publicLinkEnabled"] = true
        let rename = try BetaGroupPlan.create(draft(["name": "Renamed"], baseline: open))
        #expect(rename.requestAttributes == ["name": "Renamed"])
    }
}

extension BetaGroupPlanTests {
    @Test("golden ledger bytes: start, closed attempt, progress, unknown, completed; and start then cancel")
    func goldenLedgerBytes() throws {
        typealias G = EffectJournalGolden
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let plan = try BetaGroupPlan.create(.init(createdAt: "2026-10-25T00:00:00Z", appID: "app-1", bundleID: "com.example.app",
            action: .create, attributes: ["name": "Beta", "isInternalGroup": true, "hasAccessToAllBuilds": true]))
        let url = URL(fileURLWithPath: "/synthetic/beta-groups.jsonl")
        let fresh = MemoryJournalFileSystem()
        let created = try BetaGroupJournalStore(url: url, fileSystem: fresh).start(plan: plan, at: now)
        try G.expectStartedLine(fresh.bytes(at: url), runID: created.runID, planHash: plan.planHash, at: now, schema: "pellar/beta-groups/1.0.0")

        let started = try G.encode([EffectJournalEvent.make(sequence: 1, runID: G.runID, planHash: plan.planHash, at: now,
            kind: .started, evidence: ["schema_version": "pellar/beta-groups/1.0.0"])])
        let fs = MemoryJournalFileSystem(), store = BetaGroupJournalStore(url: url, fileSystem: fs)
        try fs.compareAndSwap(at: url, expected: nil, replacement: started)
        var journal = try store.load(plan: plan)
        let first: [String: JSONValue] = ["authorization_id": "consent-1", "authorization_sha256": .string(G.digest)]
        let second: [String: JSONValue] = ["authorization_id": "consent-2", "authorization_sha256": .string(G.digest)]
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .intent, attemptID: G.firstAttempt, evidence: first)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .abortedNoWrite, attemptID: G.firstAttempt,
            evidence: first.merging(["first_write_dispatched": false, "reason": "first_write_gate_rejected"]) { old, _ in old })
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .intent, attemptID: G.secondAttempt, evidence: second)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .progress, attemptID: G.secondAttempt,
            evidence: ["resource_id": "group-1", "stage": "created"])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .unknown, attemptID: G.secondAttempt,
            evidence: ["recovery": "observe_exact_group_id"])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .completed, attemptID: G.secondAttempt,
            evidence: ["resource_id": "group-1", "app_id": "app-1", "configuration_sha256": .string(try CanonicalJSON.sha256(of: plan.desired))])
        let completed = try #require(fs.bytes(at: url))
        #expect(try G.kinds(completed) == ["started", "intent", "aborted_no_write", "intent", "progress", "unknown", "completed"])
        G.expectPinned(completed, "562133685f007668a6c4bf7393a0f4f0b63513492993674ba62e9b95d2a4ea31")
        #expect(try store.load(plan: plan).head == journal.head && journal.status == "complete")

        let cancelFS = MemoryJournalFileSystem(), cancelStore = BetaGroupJournalStore(url: url, fileSystem: cancelFS)
        try cancelFS.compareAndSwap(at: url, expected: nil, replacement: started)
        _ = try cancelStore.append(plan: plan, expectedHead: try cancelStore.load(plan: plan).head, at: now, kind: .cancelled)
        let cancelled = try #require(cancelFS.bytes(at: url))
        #expect(try G.kinds(cancelled) == ["started", "cancelled"])
        G.expectPinned(cancelled, "8eaeaa7743be61e2a959573162615dc42eedd1029bd0843437432ed242268b4c")
    }
}
