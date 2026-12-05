import Foundation
import PellarCore
import Testing

@Suite("Native action journal public identity and secret rejection")
struct ProductPageJournalShapeTests {
    @Test("canonical public signer evidence survives strict journal decode")
    func publicSigner() throws {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let identity = APICredentialIdentity.individual(keyID: "synthetic")
        let plan = try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: now), appID: "app-1", operations: [
            .init(id: "icon", action: .setTreatmentIcon, experiment: .init(id: "experiment-1"), treatment: .init(id: "treatment-1"),
                  icon: .init(name: "Blue", baselineName: "Old", identity: identity))]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try AssetLibraryFiles.prepareDirectory(root)
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal.json"))
        let started = try store.start(plan: plan, at: now)
        let effect = try #require(plan.effects.first)
        let intent = try store.append(plan: plan, expectedHead: started.head, at: now, kind: .intent,
            effectID: effect.id, attemptID: UUID().uuidString.lowercased(), evidence: [
                "authorization_id": "confirmed", "authorization_sha256": .string(String(repeating: "a", count: 64)),
                "signer_identity": identity.json, "icon_binary_check": ["status": "notValidated"]])
        let loaded = try store.load(plan: plan)
        #expect(loaded.head == intent.head && loaded.evidence(effect.id)["signer_identity"] == identity.json)
        #expect(loaded.status(plan: plan) == "unknown")
        #expect(loaded.hasUnresolvedWrite(plan: plan))
    }

    @Test("secret-bearing evidence stays forbidden without changing the original journal")
    func secretStillRejected() throws {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let plan = try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: now), appID: "app-1", operations: [
            .init(id: "test", action: .createExperiment, name: "Variant", platform: "IOS", trafficProportion: 50)]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try AssetLibraryFiles.prepareDirectory(root)
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal.json"))
        let started = try store.start(plan: plan, at: now)
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: started.head, at: now, kind: .intent,
                effectID: plan.effects[0].id, attemptID: UUID().uuidString.lowercased(), evidence: [
                    "authorization_id": "confirmed", "authorization_sha256": .string(String(repeating: "a", count: 64)),
                    "private_key": "synthetic-sensitive-material"])
        }
        #expect(try store.load(plan: plan).head == started.head)
    }

    @Test("a zero-effect closure may follow only pre-dispatch progress and must name a definitive rejection", arguments: [
        ("patch_dispatching", "first_write_rejected", 409, true), ("patch_dispatching", "pre_dispatch_failed", nil, true),
        ("patch_dispatching", "first_write_rejected", 500, false), ("patch_dispatching", "first_write_rejected", 408, false),
        ("icon_patched", "pre_dispatch_failed", nil, false), ("icon_patched", "first_write_rejected", 409, false)] as [(String, String, Int?, Bool)])
    func closureRules(_ stage: String, _ reason: String, _ status: Int?, _ accepted: Bool) throws {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let identity = APICredentialIdentity.individual(keyID: "synthetic")
        let plan = try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: now), appID: "app-1", operations: [
            .init(id: "icon", action: .setTreatmentIcon, experiment: .init(id: "experiment-1"), treatment: .init(id: "treatment-1"),
                  icon: .init(name: "Blue", baselineName: "Old", identity: identity))]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try AssetLibraryFiles.prepareDirectory(root)
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal.json"))
        let started = try store.start(plan: plan, at: now)
        let effect = try #require(plan.effects.first), attempt = UUID().uuidString.lowercased()
        let grant: [String: JSONValue] = ["authorization_id": "confirmed", "authorization_sha256": .string(String(repeating: "a", count: 64))]
        let intent = try store.append(plan: plan, expectedHead: started.head, at: now, kind: .intent, effectID: effect.id, attemptID: attempt, evidence: grant)
        let progress = try store.append(plan: plan, expectedHead: intent.head, at: now, kind: .progress, effectID: effect.id, attemptID: attempt,
            evidence: grant.merging(["resource_id": "treatment-1", "stage": .string(stage)]) { old, _ in old })
        var closure = grant.merging(["reason": .string(reason), "error_code": "remote_state_error",
            "write_attempt_count": .int(status == nil ? 0 : 1), "first_write_dispatched": .bool(status != nil)]) { old, _ in old }
        if let status { closure["http_status"] = .int(status) }
        let append = { try store.append(plan: plan, expectedHead: progress.head, at: now, kind: .abortedNoWrite, effectID: effect.id, attemptID: attempt, evidence: closure) }
        if accepted {
            let closed = try append()
            #expect(closed.status(plan: plan) == "awaiting_authorization" && !closed.hasUnresolvedWrite(plan: plan))
        } else {
            #expect(throws: OpsError.self) { _ = try append() }
            #expect(try store.load(plan: plan).head == progress.head)
        }
    }

    @Test("golden ledger bytes: start, pre-dispatch closure, progress, unknown then completed, finish; and start then cancel")
    func goldenLedgerBytes() throws {
        typealias G = EffectJournalGolden
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let plan = try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: now), appID: "app-1", operations: [
            .init(id: "test", action: .createExperiment, name: "Variant", platform: "IOS", trafficProportion: 50)]))
        let effect = try #require(plan.effects.first)
        let fs = MemoryJournalFileSystem(), url = URL(fileURLWithPath: "/synthetic/product-pages.jsonl")
        let store = ProductPageJournalStore(url: url, fileSystem: fs)
        var journal = try store.start(plan: plan, runID: G.runID, at: now)
        let first: [String: JSONValue] = ["authorization_id": "grant-1", "authorization_sha256": .string(G.digest)]
        let second: [String: JSONValue] = ["authorization_id": "grant-2", "authorization_sha256": .string(G.digest)]
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .intent, effectID: effect.id,
            attemptID: G.firstAttempt, evidence: first)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .abortedNoWrite, effectID: effect.id,
            attemptID: G.firstAttempt, evidence: first.merging(["reason": "pre_dispatch_failed", "error_code": "transport_error",
                "write_attempt_count": 0, "first_write_dispatched": false]) { old, _ in old })
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .intent, effectID: effect.id,
            attemptID: G.secondAttempt, evidence: second)
        let progress = second.merging(["resource_id": "experiment-1", "stage": "experiment_created"]) { old, _ in old }
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .progress, effectID: effect.id,
            attemptID: G.secondAttempt, evidence: progress)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .unknown, effectID: effect.id,
            attemptID: G.secondAttempt, evidence: progress.merging(["write_attempt_count": 1, "recovery": "observe_exact_recorded_ids"]) { old, _ in old })
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .completed, effectID: effect.id,
            attemptID: G.secondAttempt, evidence: progress.merging(["observation": "matched", "experiment_id": "experiment-1",
                "experiment_state": "PREPARE_FOR_SUBMISSION", "observed_at": .string(ISO8601DateFormatter().string(from: now))]) { old, _ in old })
        journal = try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .finished,
            evidence: ["observation": "matched", "review_approval": "not_verified", "store_visibility": "not_verified"])
        let finished = try #require(fs.bytes(at: url))
        #expect(try G.kinds(finished) == ["started", "intent", "aborted_no_write", "intent", "progress", "unknown", "completed", "finished"])
        G.expectPinned(finished, "5a07ed56c3c53f330bb3de731da4c768144c83818a377961636768ca91e58dd1")
        #expect(try store.load(plan: plan).head == journal.head)

        let cancelFS = MemoryJournalFileSystem(), cancelStore = ProductPageJournalStore(url: url, fileSystem: cancelFS)
        let started = try cancelStore.start(plan: plan, runID: G.runID, at: now)
        _ = try cancelStore.append(plan: plan, expectedHead: started.head, at: now, kind: .cancelled)
        let cancelled = try #require(cancelFS.bytes(at: url))
        #expect(try G.kinds(cancelled) == ["started", "cancelled"])
        G.expectPinned(cancelled, "2cb1a70a793c72b9ec9fe5732ec55c191f27c7fafcb3668e3aac6bdb1d167007")
    }
}
