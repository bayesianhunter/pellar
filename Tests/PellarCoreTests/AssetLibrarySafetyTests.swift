@testable import PellarCore
import Darwin
import Foundation
import Testing

private final class AssetSafetyFileSystem: ReleaseJournalFileSystem, @unchecked Sendable {
    enum Failure { case conflict, io }
    private let lock = NSLock()
    private var storage: Data?
    private var failure: Failure?
    private var writes = 0
    var bytes: Data? { lock.withLock { storage } }
    var writeCount: Int { lock.withLock { writes } }
    func replace(_ bytes: Data?) { lock.withLock { storage = bytes } }
    func failNext(_ failure: Failure) { lock.withLock { self.failure = failure } }
    func readIfPresent(at url: URL) throws -> Data? { bytes }
    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        try lock.withLock {
            if let next = failure {
                failure = nil
                switch next {
                case .conflict: throw ReleaseJournalError(issues: ["injected CAS conflict"], fault: .conflict)
                case .io: throw NSError(domain: "asset-safety-io", code: 17)
                }
            }
            guard storage == expected else { throw ReleaseJournalError(issues: ["CAS conflict"], fault: .conflict) }
            storage = replacement; writes += 1
        }
    }
}

/// Tiny synthetic specs exercise rules; real dimensions always come from ASC refData.
private enum AssetSafetyFixture {
    static let createdAt = "2026-10-07T00:00:00Z"
    static let now = ISO8601DateFormatter().date(from: createdAt)!
    static let runID = "11111111-2222-3333-4444-555555555555"
    static let otherRunID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    static let groupA = "synthetic-phone-a"
    static let groupB = "synthetic-phone-b"
    static let digest = String(repeating: "a", count: 64)
    static func date(_ offset: TimeInterval) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)) }
    static func strings(_ values: [String]) -> JSONValue { .array(values.map(JSONValue.string)) }
    static func reference(screenshotLimit: Int = 2, edit: (inout [String: JSONValue]) -> Void = { _ in }) -> AssetLibraryReference {
        let groups = [groupA, groupB]
        func policy(_ type: String, _ maximum: Int) -> JSONValue {
            .object(["placementType": .string(type), "groupLimits": .array([
                .object(["groupIds": strings(groups), "maxCount": .int(maximum)]),
            ])])
        }
        func placementType(_ type: String, _ category: String, _ spec: String) -> JSONValue {
            .object(["placementTypeId": .string(type), "acceptsAssetCategories": strings([category]),
                "specMappings": .array(groups.map { .object(["placementGroupId": .string($0), "specs": strings([spec])]) })])
        }
        let dimensions: JSONValue = .object(["minWidth": 2, "maxWidth": 2, "minHeight": 3, "maxHeight": 3])
        var attributes: [String: JSONValue] = [
            "features": .array([.object(["featureId": "APP_STORE_VERSIONS", "placementPolicies": .array([
                policy("APP_SCREENSHOT", screenshotLimit), policy("APP_PREVIEW", 1), policy("PRODUCT_PAGE_HEADER_ASSET", 1),
            ])])]),
            "placementProfileGroups": .array(groups.map { .object([
                "placementProfileGroupId": .string($0), "platform": "IOS", "displayClassId": "DEFAULT",
            ]) }),
            "displayClasses": .array([.object(["displayClassId": "DEFAULT", "deviceFamily": "IPHONE", "screenDimensions": strings(["2x3"])])]),
            "placementTypes": .array([
                placementType("APP_SCREENSHOT", "APP_SCREENSHOTS_AND_PREVIEWS", "synthetic-image"),
                placementType("APP_PREVIEW", "APP_SCREENSHOTS_AND_PREVIEWS", "synthetic-video"),
                placementType("PRODUCT_PAGE_HEADER_ASSET", "CREATIVE_ASSETS", "synthetic-image"),
            ]),
            "imageSpecs": .array([.object([
                "specId": "synthetic-image", "dimensions": dimensions, "aspectRatio": "2:3",
                "compatiblePlacementTypes": strings(["APP_SCREENSHOT", "PRODUCT_PAGE_HEADER_ASSET"]),
                "alphaAllowed": false, "fileExtensions": strings([".png"]), "mimeTypes": strings(["image/png"]),
                "maxFileSize": 100, "universalAsset": true,
            ])]),
            "videoSpecs": .array([.object([
                "specId": "synthetic-video", "dimensions": dimensions, "aspectRatio": "2:3",
                "compatiblePlacementTypes": strings(["APP_PREVIEW"]), "fileExtensions": strings([".mp4"]),
                "mimeTypes": strings(["video/mp4"]), "maxFileSize": 100, "universalAsset": false,
                "frameRates": .array([.object(["minFps": 24, "maxFps": 60])]),
                "duration": .object(["min": "PT10S", "max": "PT30S"]), "audioRequired": true,
            ])]),
        ]
        edit(&attributes)
        return .init(id: "synthetic-ref", attributes: attributes)
    }
    static func selection(feature: String = "APP_STORE_VERSIONS", type: String = "APP_SCREENSHOT",
        group: String = groupA, displayClass: String = "DEFAULT", platform: String = "IOS") -> AssetLibraryPlan.Selection {
        .init(feature: feature, placementType: type, placementGroup: group, displayClass: displayClass, platform: platform)
    }
    static func file(_ id: String = "file", selection: AssetLibraryPlan.Selection = selection(),
        metadata: AssetLibraryPlan.Metadata? = nil, category: String? = nil, size: Int = 10) -> AssetLibraryPlan.File {
        let video = selection.placementType == "APP_PREVIEW"
        let name = id.replacingOccurrences(of: ":", with: "-") + (video ? ".mp4" : ".png")
        return .init(id: id, path: "/private/tmp/asset-safety-media/\(name)", fileName: name,
            sha256: digest, fileSize: size, mediaType: video ? "VIDEO" : "IMAGE",
            category: category ?? (selection.placementType == "PRODUCT_PAGE_HEADER_ASSET" ? "CREATIVE_ASSETS" : "APP_SCREENSHOTS_AND_PREVIEWS"),
            specID: video ? "synthetic-video" : "synthetic-image",
            metadata: metadata ?? (video
                ? .init(width: 2, height: 3, mimeType: "video/mp4", durationSeconds: 15, framesPerSecond: 30, hasAudio: true)
                : .init(width: 2, height: 3, mimeType: "image/png", alpha: false)), selection: selection)
    }
    static func baseline(_ id: String = "old-placement", type: String = "APP_SCREENSHOT") -> AssetLibraryPlan.ExistingPlacement {
        .init(id: id, assetID: "old-asset-\(id)", mediaType: type == "APP_PREVIEW" ? "VIDEO" : "IMAGE", placementType: type)
    }
    static func target(_ id: String = "target", localization: String = "localization", group: String = groupA,
        baseline: [AssetLibraryPlan.ExistingPlacement] = [], files: [String] = ["file"],
        order: [AssetLibraryPlan.Member]? = nil) -> AssetLibraryPlan.Target {
        .init(id: id, localizationID: localization, locale: "en-US", placementType: "APP_SCREENSHOT",
            placementGroup: group, displayClass: "DEFAULT", platform: "IOS", baseline: baseline,
            order: order ?? (baseline.map { .init(placementID: $0.id) } + files.map { .init(fileID: $0) }))
    }
    static func plan(files: [AssetLibraryPlan.File] = [file()], targets: [AssetLibraryPlan.Target]? = nil,
        reference: AssetLibraryReference = reference()) throws -> AssetLibraryPlan {
        try .create(.init(createdAt: createdAt, appID: "app", libraryID: "library", reference: reference,
            files: files, targets: targets ?? [target(baseline: [baseline()])]))
    }
    static func store(_ fs: AssetSafetyFileSystem) -> AssetLibraryJournalStore {
        .init(url: URL(fileURLWithPath: "/private/tmp/asset-safety-journal.jsonl"), fileSystem: fs)
    }
    static func authorization(_ plan: AssetLibraryPlan, _ journal: AssetLibraryJournal,
        actions: [AssetLibraryAction]? = nil, start: TimeInterval = 0, end: TimeInterval = 3600) throws -> AssetLibraryAuthorization {
        let planned = Set(plan.effects.map(\.action))
        let actions = actions ?? AssetLibraryAction.allCases.filter { planned.contains($0) }
        return .init(planHash: plan.planHash, runID: journal.runID, entries: try actions.map {
            .init(authorizationID: "grant-\($0.rawValue)", action: $0,
                confirmationText: "批准此测试计划中的 \($0.rawValue)；不提交审核。", authorizedAt: date(start), expiresAt: date(end),
                scopeSHA256: try AssetLibraryAuthorization.scope(plan: plan, action: $0))
        })
    }
    static func intent(_ plan: AssetLibraryPlan, _ store: AssetLibraryJournalStore, _ journal: AssetLibraryJournal,
        authorization: AssetLibraryAuthorization? = nil) throws -> AssetLibraryJournal {
        let effect = try #require(journal.pending(plan: plan))
        let auth = try authorization ?? self.authorization(plan, journal)
        let entry = try #require(auth.entries.first { $0.action == effect.action })
        var evidence: [String: JSONValue] = ["authorization_id": .string(entry.authorizationID),
            "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))]
        if effect.action == .removePlacements { evidence.merge(try removalScope(plan, effect)) { _, rhs in rhs } }
        return try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .intent, effectID: effect.id,
            attemptID: UUID().uuidString.lowercased(), evidence: evidence)
    }
    static func removalScope(_ plan: AssetLibraryPlan, _ effect: AssetLibraryEffect) throws -> [String: JSONValue] {
        let target = try #require(plan.draft.targets.first { $0.id == effect.targetID })
        let placement = try #require(target.removals.first { $0.id == effect.placementID })
        return ["target_id": .string(target.id), "placement_id": .string(placement.id), "asset_id": .string(placement.assetID),
            "localization_id": .string(target.localizationID), "placement_group": .string(target.placementGroup)]
    }
    static func completion(_ plan: AssetLibraryPlan, _ effect: AssetLibraryEffect,
        _ journal: AssetLibraryJournal) throws -> [String: JSONValue] {
        var evidence: [String: JSONValue] = ["observation": "matched", "processing_observation": "ready"]
        switch effect.action {
        case .uploadMedia:
            let file = try #require(plan.draft.files.first { $0.id == effect.fileID })
            evidence.merge(["resource_id": .string("asset-\(file.id)"), "file_sha256": .string(file.sha256),
                "spec_id": .string(file.specID), "media_type": .string(file.mediaType), "library_id": .string(plan.draft.libraryID)]) { _, rhs in rhs }
        case .createPlacements:
            let file = try #require(plan.draft.files.first { $0.id == effect.fileID })
            let target = try #require(plan.draft.targets.first { $0.id == effect.targetID })
            let upload = try #require(plan.effects.first { $0.action == .uploadMedia && $0.fileID == file.id })
            let asset = try #require(journal.completed(upload.id)?.evidence["resource_id"])
            evidence.merge(["resource_id": .string("placement-\(target.id)-\(file.id)"), "asset_id": asset,
                "media_type": .string(file.mediaType), "target_id": .string(target.id), "localization_id": .string(target.localizationID), "locale": .string(target.locale),
                "placement_group": .string(target.placementGroup), "placement_type": .string(file.selection.placementType)]) { _, rhs in rhs }
        case .orderPlacements:
            let target = try #require(plan.draft.targets.first { $0.id == effect.targetID })
            let order = try target.order.map { member -> JSONValue in
                if let id = member.placementID { return .string(id) }
                let placement = try #require(plan.effects.first { $0.action == .createPlacements && $0.targetID == target.id && $0.fileID == member.fileID })
                return try #require(journal.completed(placement.id)?.evidence["resource_id"])
            }
            evidence.merge(["target_id": .string(target.id), "ordered_placement_ids": .array(order)]) { _, rhs in rhs }
        case .removePlacements:
            evidence.merge(try removalScope(plan, effect)) { _, rhs in rhs }
            evidence.merge(["resource_id": .string(effect.placementID ?? ""), "placement_absent": true,
                "asset_present": true, "witness_unchanged": true]) { _, rhs in rhs }
        case .deleteMedia:
            let asset = try #require(plan.draft.deletions?.first { $0.id == effect.assetID })
            evidence.merge(AssetLibraryPlan.deletionScope(asset)) { _, rhs in rhs }
            evidence.merge(["placement_count": 0, "library_member": true, "asset_absent": true]) { _, rhs in rhs }
        }
        return evidence
    }
    static func progress(_ plan: AssetLibraryPlan, _ store: AssetLibraryJournalStore, _ journal: AssetLibraryJournal) throws -> AssetLibraryJournal {
        let effect = try #require(journal.pending(plan: plan))
        let intent = try #require(journal.intent(effect.id))
        let completion = try self.completion(plan, effect, journal)
        var evidence: [String: JSONValue] = ["resource_id": completion["resource_id"] ?? "ordering-request"]
        if effect.action == .createPlacements { evidence["locale"] = completion["locale"] }
        if effect.action == .uploadMedia {
            let file = try #require(plan.draft.files.first { $0.id == effect.fileID })
            evidence["bytes_sent"] = .int(file.fileSize)
            evidence["file_sha256"] = .string(file.sha256)
        }
        return try store.append(plan: plan, expectedHead: journal.head, at: now, kind: .progress,
            effectID: effect.id, attemptID: intent.attemptID, evidence: evidence)
    }
    static func completeNext(_ plan: AssetLibraryPlan, _ store: AssetLibraryJournalStore,
        _ journal: AssetLibraryJournal) throws -> AssetLibraryJournal {
        var current = try intent(plan, store, journal)
        let effect = try #require(current.pending(plan: plan))
        if effect.action != .orderPlacements { current = try progress(plan, store, current) }
        let attempt = try #require(current.intent(effect.id)?.attemptID)
        return try store.append(plan: plan, expectedHead: current.head, at: now, kind: .completed,
            effectID: effect.id, attemptID: attempt, evidence: completion(plan, effect, current))
    }
    static func reach(_ action: AssetLibraryAction, plan: AssetLibraryPlan,
        store: AssetLibraryJournalStore, journal: AssetLibraryJournal) throws -> AssetLibraryJournal {
        var current = journal
        while current.pending(plan: plan)?.action != action { current = try completeNext(plan, store, current) }
        return current
    }
    static func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("asset-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }
    static func closure(_ intent: EffectJournalEvent) -> [String: JSONValue] {
        ["reason": "first_write_gate_rejected", "write_attempt_count": .int(0), "first_write_dispatched": false,
            "authorization_id": intent.evidence["authorization_id"]!,
            "authorization_sha256": intent.evidence["authorization_sha256"]!, "gate_error_code": "authorization_error"]
    }
    static func freshAuthorization(_ plan: AssetLibraryPlan, _ journal: AssetLibraryJournal) throws -> AssetLibraryAuthorization {
        let effect = try #require(journal.pending(plan: plan))
        return .init(planHash: plan.planHash, runID: journal.runID, entries: [.init(authorizationID: "new-explicit-consent",
            action: effect.action, confirmationText: "新的明确测试授权", authorizedAt: date(0), expiresAt: date(3600),
            scopeSHA256: try AssetLibraryAuthorization.scope(plan: plan, action: effect.action))])
    }
}

@Suite("Asset Library sealed intent, grants and recoverability safety")
struct AssetLibrarySafetyTests {
    @Test("no-write closure preserves history, clears only its attempt and requires a fresh exact grant",
          arguments: [AssetLibraryAction.uploadMedia, .createPlacements, .orderPlacements])
    func noWriteClosure(action: AssetLibraryAction) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let reached = try AssetSafetyFixture.reach(action, plan: plan, store: store,
            journal: store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now))
        let oldGrant = try AssetSafetyFixture.authorization(plan, reached)
        let effect = try #require(reached.pending(plan: plan))
        let active = try AssetSafetyFixture.intent(plan, store, reached, authorization: oldGrant)
        let original = try #require(active.intent(effect.id)), prefix = try #require(fs.bytes)
        let closed = try store.append(plan: plan, expectedHead: active.head, at: AssetSafetyFixture.now,
            kind: .abortedNoWrite, effectID: effect.id, attemptID: original.attemptID, evidence: AssetSafetyFixture.closure(original))
        #expect(try #require(fs.bytes).starts(with: prefix))
        #expect(closed.events.prefix(active.events.count) == active.events[...])
        #expect(closed.events[0].evidence["schema_version"] == "pellar/1.0.0")
        #expect(closed.pending(plan: plan) == effect && closed.status(plan: plan) == "awaiting_authorization")
        #expect(closed.intent(effect.id) == nil && closed.evidence(effect.id).isEmpty)
        #expect(throws: OpsError.self) {
            _ = try oldGrant.authorize(plan: plan, journal: closed, effect: effect, at: AssetSafetyFixture.now, requireIntent: false)
        }
        let fresh = try AssetSafetyFixture.freshAuthorization(plan, closed)
        _ = try fresh.authorize(plan: plan, journal: closed, effect: effect, at: AssetSafetyFixture.now, requireIntent: false)
        var next = try AssetSafetyFixture.intent(plan, store, closed, authorization: fresh)
        let newIntent = try #require(next.intent(effect.id))
        #expect(newIntent.attemptID != original.attemptID)
        #expect(next.evidence(effect.id) == newIntent.evidence)
        #expect(next.evidence(effect.id)["reason"] == nil && next.evidence(effect.id)["gate_error_code"] == nil)
        #expect(throws: OpsError.self) {
            _ = try oldGrant.authorize(plan: plan, journal: next, effect: effect, at: AssetSafetyFixture.now, requireIntent: true)
        }
        _ = try fresh.authorize(plan: plan, journal: next, effect: effect, at: AssetSafetyFixture.now, requireIntent: true)
        if action != .orderPlacements { next = try AssetSafetyFixture.progress(plan, store, next) }
        let completed = try store.append(plan: plan, expectedHead: next.head, at: AssetSafetyFixture.now, kind: .completed,
            effectID: effect.id, attemptID: newIntent.attemptID, evidence: AssetSafetyFixture.completion(plan, effect, next))
        #expect(completed.completed(effect.id)?.attemptID == newIntent.attemptID)
        #expect(try store.load(plan: plan).head == completed.head)
        // The prior reader's exact enum cannot silently accept the additive event.
        enum LegacyKind: String, Decodable { case started, intent, progress, completed, unknown, cancelled, finished }
        struct LegacyEvent: Decodable { let kind: LegacyKind }
        let closureBytes = try CanonicalJSON.data(for: closed.events.last!)
        #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode(LegacyEvent.self, from: closureBytes) }
    }

    @Test("no-write closure rejects later evidence, forged zero dispatch, changed grants and malformed transitions",
          arguments: ["noIntent", "wrongEffect", "wrongAttempt", "progress", "unknownZero", "completed", "cancelled", "finished",
            "nonzero", "dispatched", "changedID", "changedSHA", "invalidCode", "missingCode", "wrongReason", "extraResource", "repeat"])
    func invalidNoWriteClosure(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(targets: []), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let started = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let active = try AssetSafetyFixture.intent(plan, store, started)
        let effect = plan.effects[0], original = try #require(active.intent(effect.id))
        var current = active, closure = AssetSafetyFixture.closure(original)
        var effectID = effect.id, attempt = original.attemptID
        switch caseName {
        case "noIntent": fs.replace(try CanonicalJSON.data(for: started.events[0]) + Data([0x0a])); current = started
        case "wrongEffect": effectID = "wrong-effect"
        case "wrongAttempt": attempt = UUID().uuidString.lowercased()
        case "progress": current = try AssetSafetyFixture.progress(plan, store, current)
        case "unknownZero": current = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now,
            kind: .unknown, effectID: effect.id, attemptID: attempt, evidence: ["write_attempt_count": .int(0)])
        case "completed", "finished":
            current = try AssetSafetyFixture.progress(plan, store, current)
            current = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .completed,
                effectID: effect.id, attemptID: attempt, evidence: AssetSafetyFixture.completion(plan, effect, current))
            if caseName == "finished" { current = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .finished) }
        case "cancelled":
            // An open intent cannot be cancelled at all, so a closure never follows one.
            #expect(throws: OpsError.self) {
                _ = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .cancelled)
            }
            return
        case "nonzero": closure["write_attempt_count"] = .int(1)
        case "dispatched": closure["first_write_dispatched"] = true
        case "changedID": closure["authorization_id"] = "new-grant"
        case "changedSHA": closure["authorization_sha256"] = .string(String(repeating: "b", count: 64))
        case "invalidCode": closure["gate_error_code"] = "unknown_code"
        case "missingCode": closure.removeValue(forKey: "gate_error_code")
        case "wrongReason": closure["reason"] = "unknown_count_zero"
        case "extraResource": closure["resource_id"] = "guessed-resource"
        case "repeat": current = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now,
            kind: .abortedNoWrite, effectID: effectID, attemptID: attempt, evidence: closure)
        default: break
        }
        let bytes = fs.bytes, writes = fs.writeCount
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .abortedNoWrite,
                effectID: effectID, attemptID: attempt, evidence: closure)
        }
        #expect(fs.bytes == bytes && fs.writeCount == writes)
    }

    @Test("closed attempt IDs and closed grant IDs cannot be reused", arguments: ["sameAttempt", "sameGrant", "laterEffect"])
    func closedAttemptReuse(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let active = try AssetSafetyFixture.intent(plan, store, store.start(plan: plan, at: AssetSafetyFixture.now))
        let originalEffect = plan.effects[0], original = try #require(active.intent(originalEffect.id))
        var current = try store.append(plan: plan, expectedHead: active.head, at: AssetSafetyFixture.now, kind: .abortedNoWrite,
            effectID: originalEffect.id, attemptID: original.attemptID, evidence: AssetSafetyFixture.closure(original))
        if caseName == "laterEffect" {
            current = try AssetSafetyFixture.intent(plan, store, current, authorization: AssetSafetyFixture.freshAuthorization(plan, current))
            current = try AssetSafetyFixture.progress(plan, store, current)
            current = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .completed,
                effectID: originalEffect.id, attemptID: current.intent(originalEffect.id)?.attemptID,
                evidence: AssetSafetyFixture.completion(plan, originalEffect, current))
        }
        let effect = try #require(current.pending(plan: plan)), bytes = fs.bytes
        let grant = caseName == "sameGrant" ? original.evidence["authorization_id"]! : .string("distinct-grant")
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .intent,
                effectID: effect.id, attemptID: caseName == "sameGrant" ? UUID().uuidString.lowercased() : original.attemptID,
                evidence: ["authorization_id": grant, "authorization_sha256": .string(AssetSafetyFixture.digest)])
        }
        #expect(fs.bytes == bytes)
    }

    @Test("current Pellar cross-effect attempt reuse stays isolated and closure affects only its own effect", arguments: [false, true])
    func crossEffectAttemptReuseIsolation(closeSecond: Bool) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var current = try store.start(plan: plan, at: AssetSafetyFixture.now)
        let sharedAttempt = UUID().uuidString.lowercased()
        for effect in plan.effects {
            current = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .intent,
                effectID: effect.id, attemptID: sharedAttempt,
                evidence: ["authorization_id": "synthetic-cross-effect-grant", "authorization_sha256": .string(AssetSafetyFixture.digest)])
            if closeSecond && effect.action == .createPlacements {
                current = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .abortedNoWrite,
                    effectID: effect.id, attemptID: sharedAttempt, evidence: AssetSafetyFixture.closure(current.intent(effect.id)!))
                #expect(current.intent(effect.id) == nil && current.evidence(effect.id).isEmpty)
                break
            }
            if effect.action != .orderPlacements { current = try AssetSafetyFixture.progress(plan, store, current) }
            current = try store.append(plan: plan, expectedHead: current.head, at: AssetSafetyFixture.now, kind: .completed,
                effectID: effect.id, attemptID: sharedAttempt, evidence: AssetSafetyFixture.completion(plan, effect, current))
        }
        let loaded = try store.load(plan: plan)
        #expect(loaded.events == current.events)
        if !closeSecond { #expect(loaded.pending(plan: plan) == nil) }
        #expect(loaded.intent(plan.effects[0].id)?.attemptID == sharedAttempt)
        #expect(loaded.evidence(plan.effects[0].id)["resource_id"] == .string("asset-file"))
        #expect(loaded.events[0].evidence["schema_version"] == "pellar/1.0.0")
    }

    @Test("upload-only intent still rejects missing, ambiguous or unsupported dynamic features", arguments: [
        "missingFeature", "missingPolicy", "missingGroupPolicy", "ambiguousFeature", "wrongDisplay", "wrongPlatform", "wrongCategory", "wrongSpec",
    ])
    func dynamicSelections(caseName: String) throws {
        var selection = AssetSafetyFixture.selection()
        var category: String?
        let reference = AssetSafetyFixture.reference { attributes in
            switch caseName {
            case "missingFeature": attributes["features"] = .array([])
            case "ambiguousFeature":
                let feature = AssetLibraryReference.objects(attributes["features"])[0]
                attributes["features"] = .array([.object(feature), .object(feature)])
            case "missingPolicy", "missingGroupPolicy":
                var feature = AssetLibraryReference.objects(attributes["features"])[0]
                if caseName == "missingPolicy" { feature["placementPolicies"] = .array([]) }
                else { feature["placementPolicies"] = .array([.object(["placementType": "APP_SCREENSHOT", "groupLimits": .array([.object(["groupIds": .array(["another-group"]), "maxCount": 2])])])]) }
                attributes["features"] = .array([.object(feature)])
            case "wrongDisplay": selection = AssetSafetyFixture.selection(displayClass: "IPHONE_DUO")
            case "wrongPlatform": selection = AssetSafetyFixture.selection(platform: "MAC_OS")
            case "wrongCategory": category = "CREATIVE_ASSETS"
            case "wrongSpec": attributes["imageSpecs"] = .array([])
            default: break
            }
        }
        #expect(throws: OpsError.self) {
            _ = try AssetSafetyFixture.plan(files: [AssetSafetyFixture.file(selection: selection, category: category)], targets: [], reference: reference)
        }
    }

    @Test("synthetic image/video media constraints fail closed", arguments: ["dimensions", "alpha", "unknownAlpha", "mime", "bytes", "duration", "fps", "audio"])
    func mediaConstraints(caseName: String) throws {
        let video = ["duration", "fps", "audio"].contains(caseName)
        let selection = AssetSafetyFixture.selection(type: video ? "APP_PREVIEW" : "APP_SCREENSHOT")
        let metadata: AssetLibraryPlan.Metadata
        if video {
            metadata = .init(width: 2, height: 3, mimeType: "video/mp4", durationSeconds: caseName == "duration" ? 31 : 15,
                framesPerSecond: caseName == "fps" ? 61 : 30, hasAudio: caseName != "audio")
        } else {
            metadata = .init(width: caseName == "dimensions" ? 4 : 2, height: 3,
                mimeType: caseName == "mime" ? "image/jpeg" : "image/png", alpha: caseName == "unknownAlpha" ? nil : caseName == "alpha")
        }
        #expect(throws: OpsError.self) {
            _ = try AssetSafetyFixture.plan(files: [AssetSafetyFixture.file(selection: selection, metadata: metadata, size: caseName == "bytes" ? 101 : 10)], targets: [])
        }
    }

    @Test("limits apply separately to every group and placement type, including mixed baseline")
    func independentLimits() throws {
        let a = AssetSafetyFixture.file("a"), b = AssetSafetyFixture.file("b", selection: AssetSafetyFixture.selection(group: AssetSafetyFixture.groupB))
        let groups = try AssetSafetyFixture.plan(files: [a, b], targets: [
            AssetSafetyFixture.target("a", localization: "loc", files: [a.id]),
            AssetSafetyFixture.target("b", localization: "loc", group: AssetSafetyFixture.groupB, files: [b.id]),
        ], reference: AssetSafetyFixture.reference(screenshotLimit: 1))
        try groups.validate()
        let preview = AssetSafetyFixture.file("preview", selection: AssetSafetyFixture.selection(type: "APP_PREVIEW"))
        let mixed = try AssetSafetyFixture.plan(files: [a, preview], targets: [
            AssetSafetyFixture.target(baseline: [AssetSafetyFixture.baseline()], files: [a.id, preview.id]),
        ])
        #expect(mixed.draft.targets[0].order.count == 3)
        try mixed.validate()
    }

    @Test("a preview cap cannot be hidden among screenshot baseline members")
    func mixedBaselineCap() throws {
        let preview = AssetSafetyFixture.file("preview", selection: AssetSafetyFixture.selection(type: "APP_PREVIEW"))
        #expect(throws: OpsError.self) {
            _ = try AssetSafetyFixture.plan(files: [preview], targets: [AssetSafetyFixture.target(
                baseline: [AssetSafetyFixture.baseline(), AssetSafetyFixture.baseline("old-preview", type: "APP_PREVIEW")], files: [preview.id])])
        }
    }

    @Test("ordering cannot remove baseline members or silently omit prepared files")
    func preserveBaselineAndFiles() throws {
        #expect(throws: OpsError.self) {
            _ = try AssetSafetyFixture.plan(targets: [AssetSafetyFixture.target(baseline: [AssetSafetyFixture.baseline()], order: [.init(fileID: "file")])])
        }
        #expect(throws: OpsError.self) { _ = try AssetSafetyFixture.plan(files: [AssetSafetyFixture.file(), AssetSafetyFixture.file("unused")]) }
        let uploadOnly = try AssetSafetyFixture.plan(targets: [])
        #expect(uploadOnly.effects.map(\.action) == [.uploadMedia])
    }

    @Test("colon-bearing local IDs cannot collide across distinct target/file tuples")
    func effectTupleIdentity() throws {
        let plan = try AssetSafetyFixture.plan(files: [AssetSafetyFixture.file("z"), AssetSafetyFixture.file("y:z")], targets: [
            AssetSafetyFixture.target("x:y", localization: "loc-1", files: ["z"]),
            AssetSafetyFixture.target("x", localization: "loc-2", files: ["y:z"]),
        ])
        try plan.validate()
        let placements = plan.effects.filter { $0.action == .createPlacements }
        #expect(placements.count == 2 && placements[0].id != placements[1].id)
        #expect(Set(plan.effects.map(\.id)).count == plan.effects.count)
    }

    @Test("independent material plans do not change the newly pinned Pellar release-plan canonical hash")
    func pellarReleaseCanonical() throws {
        let url = try #require(Bundle.module.url(forResource: "pellar-release-plan-draft", withExtension: "json", subdirectory: "Fixtures"))
        let draft = try ReleasePlanFile.decodeDraft(Data(contentsOf: url))
        let plan = try ReleasePlanFactory.create(from: draft)
        #expect(plan.planHash == "eebb0a5146dbe6acf443c59eed984060da085e54bc3ba370dbfef9405468c5ef")
        try ReleasePlanFactory.validate(plan)
    }

    @Test("reference, file and exact target intent remain covered by the plan hash")
    func exactPlanHash() throws {
        let original = try AssetSafetyFixture.plan()
        let changed = try AssetSafetyFixture.plan(reference: AssetSafetyFixture.reference { $0["futureField"] = .object(["revision": 2]) })
        #expect(original.planHash != changed.planHash)
        var object = try JSONDecoder().decode([String: JSONValue].self, from: CanonicalJSON.data(for: original))
        object["planHash"] = .string(String(repeating: "b", count: 64))
        let forged = try JSONDecoder().decode(AssetLibraryPlan.self, from: CanonicalJSON.data(for: object))
        #expect(throws: OpsError.self) { try forged.validate() }
        #expect(try AssetLibraryAuthorization.scope(plan: original, action: .uploadMedia)
            != AssetLibraryAuthorization.scope(plan: changed, action: .uploadMedia))
    }

    @Test("grants bind the exact plan, run, action scope and pending effect", arguments: ["plan", "run", "scope", "missingAction", "changedEffect"])
    func authorizationBindings(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let valid = try AssetSafetyFixture.authorization(plan, journal)
        var object = try JSONDecoder().decode([String: JSONValue].self, from: CanonicalJSON.data(for: valid))
        switch caseName {
        case "plan": object["planHash"] = .string(String(repeating: "b", count: 64))
        case "run": object["runID"] = .string(AssetSafetyFixture.otherRunID)
        case "scope":
            var entries = AssetLibraryReference.objects(object["entries"])
            entries[0]["scopeSHA256"] = .string(String(repeating: "b", count: 64)); object["entries"] = .array(entries.map(JSONValue.object))
        case "missingAction": object["entries"] = .array(AssetLibraryReference.objects(object["entries"]).filter { $0["action"] != .string(AssetLibraryAction.uploadMedia.rawValue) }.map(JSONValue.object))
        default: break
        }
        let auth = try JSONDecoder().decode(AssetLibraryAuthorization.self, from: CanonicalJSON.data(for: object))
        let effect = try #require(journal.pending(plan: plan))
        let supplied = caseName == "changedEffect"
            ? AssetLibraryEffect(id: effect.id, action: .orderPlacements, fileID: effect.fileID, targetID: "different-target") : effect
        #expect(throws: OpsError.self) {
            _ = try auth.authorize(plan: plan, journal: journal, effect: supplied, at: AssetSafetyFixture.now, requireIntent: false)
        }
        _ = try valid.authorize(plan: plan, journal: journal, effect: effect, at: AssetSafetyFixture.now, requireIntent: false)
    }

    @Test("authorization rejects future, expired and unbounded grants", arguments: ["future", "expired", "tooLong"])
    func authorizationTimes(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(), store = AssetSafetyFixture.store(AssetSafetyFileSystem())
        let journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let auth = try AssetSafetyFixture.authorization(plan, journal,
            start: caseName == "future" ? 1 : 0, end: caseName == "tooLong" ? 7 * 86400 + 1 : 3600)
        let at = AssetSafetyFixture.now.addingTimeInterval(caseName == "expired" ? 3600 : 0)
        #expect(throws: OpsError.self) { _ = try auth.authorize(plan: plan, journal: journal,
            effect: #require(journal.pending(plan: plan)), at: at, requireIntent: false) }
    }

    @Test("grant schema, unique actions and identities, and real confirmation are mandatory", arguments: ["schema", "duplicateAction", "duplicateID", "blankConfirmation"])
    func authorizationStructure(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(), store = AssetSafetyFixture.store(AssetSafetyFileSystem())
        let journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        var object = try JSONDecoder().decode([String: JSONValue].self,
            from: CanonicalJSON.data(for: AssetSafetyFixture.authorization(plan, journal)))
        var entries = AssetLibraryReference.objects(object["entries"])
        switch caseName {
        case "schema": object["schemaVersion"] = "2.0.0"
        case "duplicateAction": entries.append(entries[0])
        case "duplicateID": entries[1]["authorizationID"] = entries[0]["authorizationID"]
        case "blankConfirmation": entries[0]["confirmationText"] = "   "
        default: break
        }
        object["entries"] = .array(entries.map(JSONValue.object))
        let invalid = try JSONDecoder().decode(AssetLibraryAuthorization.self, from: CanonicalJSON.data(for: object))
        #expect(throws: OpsError.self) { try invalid.validate(plan: plan, journal: journal) }
    }

    @Test("a recorded intent binds the whole original grant, including expiry and confirmation", arguments: ["expiry", "confirmation", "id"])
    func originalIntentGrant(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let initial = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let auth = try AssetSafetyFixture.authorization(plan, initial)
        let journal = try AssetSafetyFixture.intent(plan, store, initial, authorization: auth)
        let effect = try #require(journal.pending(plan: plan))
        _ = try auth.authorize(plan: plan, journal: journal, effect: effect, at: AssetSafetyFixture.now, requireIntent: true)
        var object = try JSONDecoder().decode([String: JSONValue].self, from: CanonicalJSON.data(for: auth))
        var entries = AssetLibraryReference.objects(object["entries"])
        switch caseName {
        case "expiry": entries[0]["expiresAt"] = .string(AssetSafetyFixture.date(7200))
        case "confirmation": entries[0]["confirmationText"] = "另一项确认"
        case "id": entries[0]["authorizationID"] = "replacement-grant"
        default: break
        }
        object["entries"] = .array(entries.map(JSONValue.object))
        let changed = try JSONDecoder().decode(AssetLibraryAuthorization.self, from: CanonicalJSON.data(for: object))
        try changed.validate(plan: plan, journal: journal)
        #expect(throws: OpsError.self) { _ = try changed.authorize(plan: plan, journal: journal, effect: effect, at: AssetSafetyFixture.now, requireIntent: true) }
        #expect(throws: OpsError.self) { _ = try auth.authorize(plan: plan, journal: journal, effect: effect, at: AssetSafetyFixture.now, requireIntent: false) }
    }

    @Test("cancelled or resolved effects cannot use an earlier valid grant", arguments: [false, true])
    func terminalAuthorization(cancel: Bool) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let initial = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let auth = try AssetSafetyFixture.authorization(plan, initial), effect = try #require(initial.pending(plan: plan))
        let journal = cancel
            ? try store.append(plan: plan, expectedHead: initial.head, at: AssetSafetyFixture.now, kind: .cancelled)
            : try AssetSafetyFixture.completeNext(plan, store, initial)
        #expect(throws: OpsError.self) { _ = try auth.authorize(plan: plan, journal: journal, effect: effect, at: AssetSafetyFixture.now, requireIntent: false) }
    }

    @Test("journal completion is possible only through a bound durable intent and exact observation")
    func completeLifecycle() throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        #expect(journal.status(plan: plan) == "awaiting_authorization")
        for _ in plan.effects { journal = try AssetSafetyFixture.completeNext(plan, store, journal) }
        #expect(journal.status(plan: plan) == "ready_to_finish")
        journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .finished)
        #expect(journal.status(plan: plan) == "complete")
        #expect(try store.load(plan: plan).head == journal.head)
    }

    @Test("journal rejects out-of-order and terminal transitions", arguments: ["completed", "progress", "finished", "started", "wrongEffect", "afterCancel"])
    func invalidTransitions(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        if caseName == "afterCancel" { journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .cancelled) }
        let before = fs.bytes
        #expect(throws: OpsError.self) {
            if caseName == "wrongEffect" {
                let effect = try #require(plan.effects.last)
                _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .intent,
                    effectID: effect.id, attemptID: AssetSafetyFixture.otherRunID,
                    evidence: ["authorization_id": "grant", "authorization_sha256": .string(AssetSafetyFixture.digest)])
            } else {
                let kind: EffectJournalEvent.Kind = caseName == "completed" ? .completed : caseName == "progress" ? .progress : caseName == "started" ? .started : .finished
                _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: kind)
            }
        }
        #expect(fs.bytes == before)
    }

    @Test("unknown is observed without replay and reservation IDs cannot drift")
    func unresolvedEffectAndProgress() throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let initial = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        var journal = try AssetSafetyFixture.intent(plan, store, initial)
        journal = try AssetSafetyFixture.progress(plan, store, journal)
        let effect = try #require(journal.pending(plan: plan)), attempt = try #require(journal.intent(effect.id)?.attemptID)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .unknown, effectID: effect.id, attemptID: attempt)
        #expect(journal.status(plan: plan) == "unknown")
        #expect(throws: OpsError.self) { _ = try AssetSafetyFixture.intent(plan, store, journal) }
        let before = fs.bytes
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now,
            kind: .progress, effectID: effect.id, attemptID: attempt, evidence: ["resource_id": "another-asset", "bytes_sent": 10]) }
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now,
            kind: .progress, effectID: effect.id, attemptID: AssetSafetyFixture.otherRunID, evidence: ["resource_id": "asset-file"]) }
        #expect(fs.bytes == before)
    }

    @Test("upload completion binds exact bytes, original reservation, spec, library and media", arguments: ["resource_id", "file_sha256", "spec_id", "library_id", "media_type", "processing_observation"])
    func uploadCompletionBindings(key: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        journal = try AssetSafetyFixture.intent(plan, store, journal); journal = try AssetSafetyFixture.progress(plan, store, journal)
        let effect = try #require(journal.pending(plan: plan)), attempt = try #require(journal.intent(effect.id)?.attemptID)
        var evidence = try AssetSafetyFixture.completion(plan, effect, journal)
        evidence[key] = "wrong-binding"
        let before = fs.bytes
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now,
            kind: .completed, effectID: effect.id, attemptID: attempt, evidence: evidence) }
        #expect(fs.bytes == before)
    }

    @Test("completion cannot precede reservation or attest partially sent upload bytes")
    func incompleteUpload() throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        journal = try AssetSafetyFixture.intent(plan, store, journal)
        let effect = try #require(journal.pending(plan: plan)), attempt = try #require(journal.intent(effect.id)?.attemptID)
        let evidence = try AssetSafetyFixture.completion(plan, effect, journal)
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now,
            kind: .completed, effectID: effect.id, attemptID: attempt, evidence: evidence) }
        journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .progress,
            effectID: effect.id, attemptID: attempt, evidence: ["resource_id": "asset-file", "bytes_sent": 9, "file_sha256": evidence["file_sha256"]!])
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now,
            kind: .completed, effectID: effect.id, attemptID: attempt, evidence: evidence) }
    }

    @Test("placement completion binds the uploaded asset and exact target, group and type", arguments: ["resource_id", "asset_id", "target_id", "localization_id", "locale", "placement_group", "placement_type", "media_type"])
    func placementCompletionBindings(key: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        journal = try AssetSafetyFixture.reach(.createPlacements, plan: plan, store: store, journal: journal)
        journal = try AssetSafetyFixture.intent(plan, store, journal); journal = try AssetSafetyFixture.progress(plan, store, journal)
        let effect = try #require(journal.pending(plan: plan)), attempt = try #require(journal.intent(effect.id)?.attemptID)
        var evidence = try AssetSafetyFixture.completion(plan, effect, journal); evidence[key] = "wrong-binding"
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now,
            kind: .completed, effectID: effect.id, attemptID: attempt, evidence: evidence) }
    }

    @Test("ordering intent durably binds the complete sealed scope", arguments: [
        "target", "missingTarget", "missingOrder", "reordered", "duplicate", "foreign", "nonString",
    ])
    func orderingIntentScope(reason: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        journal = try AssetSafetyFixture.reach(.orderPlacements, plan: plan, store: store, journal: journal)
        let effect = try #require(journal.pending(plan: plan))
        let entry = try #require(AssetSafetyFixture.authorization(plan, journal).entries.first { $0.action == .orderPlacements })
        let complete = try AssetSafetyFixture.completion(plan, effect, journal)
        var evidence: [String: JSONValue] = ["authorization_id": .string(entry.authorizationID),
            "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry)),
            "target_id": complete["target_id"]!, "ordered_placement_ids": complete["ordered_placement_ids"]!]
        let ids = AssetLibraryReference.strings(evidence["ordered_placement_ids"])
        switch reason {
        case "target": evidence["target_id"] = "foreign-target"
        case "missingTarget": evidence.removeValue(forKey: "target_id")
        case "missingOrder": evidence.removeValue(forKey: "ordered_placement_ids")
        case "reordered": evidence["ordered_placement_ids"] = .array(ids.reversed().map(JSONValue.string))
        case "duplicate": evidence["ordered_placement_ids"] = .array([.string(ids[0]), .string(ids[0])])
        case "foreign": evidence["ordered_placement_ids"] = .array(["foreign-placement", .string(ids[1])])
        default: evidence["ordered_placement_ids"] = .array([.string(ids[0]), .int(7)])
        }
        let before = fs.bytes
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .intent,
                effectID: effect.id, attemptID: UUID().uuidString.lowercased(), evidence: evidence)
        }
        #expect(fs.bytes == before)
    }

    @Test("ordering unknown closes the original attempt without a returned request ID", arguments: [true, false])
    func orderingWithoutResponseID(durableScope: Bool) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        journal = try AssetSafetyFixture.reach(.orderPlacements, plan: plan, store: store, journal: journal)
        let effect = try #require(journal.pending(plan: plan)), completion = try AssetSafetyFixture.completion(plan, effect, journal)
        if durableScope {
            let entry = try #require(AssetSafetyFixture.authorization(plan, journal).entries.first { $0.action == .orderPlacements })
            journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .intent,
                effectID: effect.id, attemptID: UUID().uuidString.lowercased(), evidence: [
                    "authorization_id": .string(entry.authorizationID), "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry)),
                    "target_id": completion["target_id"]!, "ordered_placement_ids": completion["ordered_placement_ids"]!,
                ])
        } else { journal = try AssetSafetyFixture.intent(plan, store, journal) }
        let attempt = try #require(journal.intent(effect.id)?.attemptID)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .unknown,
            effectID: effect.id, attemptID: attempt, evidence: ["target_id": completion["target_id"]!,
                "ordered_placement_ids": completion["ordered_placement_ids"]!, "write_attempt_count": 1])
        #expect(journal.evidence(effect.id)["resource_id"] == nil)
        let unknown = journal
        journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .completed,
            effectID: effect.id, attemptID: attempt, evidence: completion)
        #expect(journal.completed(effect.id)?.attemptID == attempt)
        #expect(journal.completed(effect.id)?.evidence["resource_id"] == nil)
        #expect(journal.events.prefix(unknown.events.count) == unknown.events[...])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .finished)
        #expect(journal.finished && journal.status(plan: plan) == "complete")
    }

    @Test("ordering completion cannot overwrite scope already recorded by the original attempt", arguments: ["target_id", "ordered_placement_ids"])
    func orderingRecordedScope(key: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        journal = try AssetSafetyFixture.reach(.orderPlacements, plan: plan, store: store, journal: journal)
        journal = try AssetSafetyFixture.intent(plan, store, journal)
        let effect = try #require(journal.pending(plan: plan)), attempt = try #require(journal.intent(effect.id)?.attemptID)
        let completion = try AssetSafetyFixture.completion(plan, effect, journal)
        var recorded = completion; recorded[key] = .null
        journal = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .unknown,
            effectID: effect.id, attemptID: attempt, evidence: recorded)
        let before = fs.bytes
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .completed,
                effectID: effect.id, attemptID: attempt, evidence: completion)
        }
        #expect(fs.bytes == before && journal.status(plan: plan) == "unknown")
    }

    @Test("ordering rejects arbitrary, omitted, duplicate or reordered IDs", arguments: ["arbitrary", "omitted", "duplicate", "reordered"])
    func exactOrdering(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        var journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        journal = try AssetSafetyFixture.reach(.orderPlacements, plan: plan, store: store, journal: journal)
        journal = try AssetSafetyFixture.intent(plan, store, journal)
        let effect = try #require(journal.pending(plan: plan)), attempt = try #require(journal.intent(effect.id)?.attemptID)
        var evidence = try AssetSafetyFixture.completion(plan, effect, journal)
        let exact = AssetLibraryReference.strings(evidence["ordered_placement_ids"])
        switch caseName {
        case "arbitrary": evidence["ordered_placement_ids"] = .array(["foreign-1", "foreign-2"])
        case "omitted": evidence["ordered_placement_ids"] = .array([.string(exact[1])])
        case "duplicate": evidence["ordered_placement_ids"] = .array([.string(exact[0]), .string(exact[0])])
        case "reordered": evidence["ordered_placement_ids"] = .array(exact.reversed().map(JSONValue.string))
        default: break
        }
        let before = fs.bytes
        #expect(throws: OpsError.self) { _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now,
            kind: .completed, effectID: effect.id, attemptID: attempt, evidence: evidence) }
        #expect(fs.bytes == before)
    }

    @Test("journal loading rejects unknown shape, tampering and broken chain identities", arguments: ["unknownKey", "hash", "truncated", "sequence", "previous", "run", "plan"])
    func journalIntegrity(caseName: String) throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let first = try #require(fs.bytes)
        if caseName == "unknownKey" || caseName == "hash" {
            var object = try #require(JSONSerialization.jsonObject(with: first.dropLast()) as? [String: Any])
            object[caseName == "unknownKey" ? "unreviewedIntent" : "eventHash"] = "changed"
            var bytes = try JSONSerialization.data(withJSONObject: object); bytes.append(0x0a); fs.replace(bytes)
        } else if caseName == "truncated" { fs.replace(first.dropLast()) }
        else {
            let event = try EffectJournalEvent.make(sequence: caseName == "sequence" ? 9 : 2,
                runID: caseName == "run" ? AssetSafetyFixture.otherRunID : journal.runID,
                planHash: caseName == "plan" ? String(repeating: "b", count: 64) : plan.planHash,
                at: AssetSafetyFixture.now, kind: .cancelled, previousHash: caseName == "previous" ? nil : journal.head)
            var bytes = first; bytes.append(try CanonicalJSON.data(for: event)); bytes.append(0x0a); fs.replace(bytes)
        }
        #expect(throws: OpsError.self) { _ = try store.load(plan: plan) }
    }

    @Test("stale head and locked CAS races are interaction errors, without overwriting history")
    func journalConflicts() throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let first = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let second = try AssetSafetyFixture.intent(plan, store, first)
        let before = fs.bytes, count = fs.writeCount
        do {
            _ = try store.append(plan: plan, expectedHead: first.head, at: AssetSafetyFixture.now, kind: .cancelled)
            Issue.record("stale journal head was accepted")
        } catch let error as OpsError { #expect(error.code == .interactionRequired) }
        #expect(fs.bytes == before && fs.writeCount == count)
        fs.failNext(.conflict)
        let effect = plan.effects[0], attempt = try #require(second.intent(effect.id)?.attemptID)
        do {
            _ = try store.append(plan: plan, expectedHead: second.head, at: AssetSafetyFixture.now, kind: .unknown,
                effectID: effect.id, attemptID: attempt, evidence: ["write_attempt_count": .int(0)])
            Issue.record("CAS race was accepted")
        } catch let error as OpsError { #expect(error.code == .interactionRequired) }
        #expect(fs.bytes == before && fs.writeCount == count)
    }

    @Test("an actual storage error is preserved instead of reclassified as concurrency")
    func journalIOError() throws {
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let before = fs.bytes; fs.failNext(.io)
        do {
            _ = try store.append(plan: plan, expectedHead: journal.head, at: AssetSafetyFixture.now, kind: .cancelled)
            Issue.record("IO failure was ignored")
        } catch {
            let underlying = error as NSError
            #expect(underlying.domain == "asset-safety-io" && underlying.code == 17)
        }
        #expect(fs.bytes == before)
        let directory = try AssetSafetyFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("journal.jsonl"), local = AssetLibraryJournalStore(url: url)
        let real = try local.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let original = try Data(contentsOf: url), lock = url.appendingPathExtension("lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        do {
            _ = try local.append(plan: plan, expectedHead: real.head, at: AssetSafetyFixture.now, kind: .cancelled)
            Issue.record("non-file lock was accepted")
        } catch let error as ReleaseJournalError { #expect(error.fault == .integrity) }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("protected journal reads and lock publication refuse symlinks and public files")
    func protectedJournalFiles() throws {
        let directory = try AssetSafetyFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try AssetSafetyFixture.plan(), url = directory.appendingPathComponent("journal.jsonl")
        let store = AssetLibraryJournalStore(url: url)
        _ = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let link = directory.appendingPathComponent("journal-link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(throws: (any Error).self) { _ = try AssetLibraryJournalStore(url: link).load(plan: plan) }
        #expect(chmod(url.path, 0o644) == 0)
        #expect(throws: (any Error).self) { _ = try store.load(plan: plan) }
        #expect(chmod(url.path, 0o600) == 0)
        let untouched = directory.appendingPathComponent("untouched.json")
        try SecureLocalFile.writePrivate(Data("untouched".utf8), to: untouched.path)
        let fresh = directory.appendingPathComponent("fresh-journal.jsonl")
        try FileManager.default.createSymbolicLink(at: fresh.appendingPathExtension("lock"), withDestinationURL: untouched)
        #expect(throws: ReleaseJournalError.self) {
            _ = try AssetLibraryJournalStore(url: fresh).start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        }
        #expect(try Data(contentsOf: untouched) == Data("untouched".utf8))
        #expect(!FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test("private immutable artifacts reject overwrite and file or parent symlinks")
    func immutablePrivateArtifacts() throws {
        let directory = try AssetSafetyFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try AssetSafetyFixture.plan(), url = directory.appendingPathComponent("plan.json")
        try AssetLibraryFiles.write(plan, to: url)
        let original = try Data(contentsOf: url)
        #expect(try AssetLibraryFiles.readPlan(url) == plan)
        #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(throws: OpsError.self) { try AssetLibraryFiles.write(plan, to: url) }
        #expect(try Data(contentsOf: url) == original)
        let symlink = directory.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
        #expect(throws: (any Error).self) { _ = try AssetLibraryFiles.readPlan(symlink) }
        #expect(throws: (any Error).self) { try AssetLibraryFiles.write(plan, to: symlink) }
        let parentLink = directory.appendingPathComponent("parent-link")
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: directory)
        #expect(throws: OpsError.self) { try AssetLibraryFiles.write(plan, to: parentLink.appendingPathComponent("new.json")) }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("new.json").path))
    }

    @Test("artifact input rejects public modes and oversized files before decoding")
    func boundedPrivateArtifacts() throws {
        let directory = try AssetSafetyFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("reference.json")
        try AssetLibraryFiles.write(AssetSafetyFixture.reference(), to: url)
        #expect(chmod(url.path, 0o644) == 0)
        #expect(throws: (any Error).self) { _ = try AssetLibraryFiles.readReference(url) }
        #expect(chmod(url.path, 0o600) == 0)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(16 * 1024 * 1024 + 1)); try file.close()
        #expect(throws: (any Error).self) { _ = try AssetLibraryFiles.readReference(url) }
    }

    @Test("unknown plan or authorization intent fields cannot be silently decoded", arguments: ["plan", "selection", "authorization"])
    func strictArtifactShapes(caseName: String) throws {
        let directory = try AssetSafetyFixture.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try AssetSafetyFixture.plan(), fs = AssetSafetyFileSystem(), store = AssetSafetyFixture.store(fs)
        let journal = try store.start(plan: plan, runID: AssetSafetyFixture.runID, at: AssetSafetyFixture.now)
        let bytes = caseName == "authorization" ? try CanonicalJSON.data(for: AssetSafetyFixture.authorization(plan, journal)) : try CanonicalJSON.data(for: plan)
        var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        if caseName == "selection" {
            var draft = try #require(object["draft"] as? [String: Any]), files = try #require(draft["files"] as? [[String: Any]])
            var selection = try #require(files[0]["selection"] as? [String: Any]); selection["unreviewedAudience"] = "all"
            files[0]["selection"] = selection; draft["files"] = files; object["draft"] = draft
        } else { object["unreviewedEffect"] = true }
        let url = directory.appendingPathComponent("artifact.json")
        try SecureLocalFile.writePrivate(JSONSerialization.data(withJSONObject: object), to: url.path)
        #expect(throws: OpsError.self) {
            if caseName == "authorization" { _ = try AssetLibraryFiles.readAuthorization(url) }
            else { _ = try AssetLibraryFiles.readPlan(url) }
        }
    }
}

/// Real refData subset: Apple's rounded `aspectRatio` labels never equal the pixel ratio, so pixel bounds decide.
@Suite("Asset Library refData exact-size specs (real snapshot)")
struct AssetLibraryRealSpecTests {
    static func reference() throws -> AssetLibraryReference {
        let url = try #require(Bundle.module.url(forResource: "asset-library-refdata", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(AssetLibraryReference.self, from: Data(contentsOf: url))
    }
    static func spec(_ reference: AssetLibraryReference, width: Int, height: Int) throws -> String {
        let matched = AssetLibraryReference.objects(reference.attributes["imageSpecs"]).filter {
            guard case .object(let d)? = $0["dimensions"] else { return false }
            return AssetLibraryReference.integer(d["minWidth"]) == width && AssetLibraryReference.integer(d["minHeight"]) == height
        }
        let first = try #require(matched.first)
        return try #require(AssetLibraryReference.string(first["specId"]))
    }
    static func file(spec: String, width: Int, height: Int, selection: AssetLibraryPlan.Selection) -> AssetLibraryPlan.File {
        .init(id: "shot", path: "/private/tmp/asset-real-spec/shot.png", fileName: "shot.png",
            sha256: String(repeating: "b", count: 64), fileSize: 1_000_000, mediaType: "IMAGE",
            category: "APP_SCREENSHOTS_AND_PREVIEWS", specID: spec,
            metadata: .init(width: width, height: height, mimeType: "image/png", alpha: false), selection: selection)
    }
    static func selection(_ displayClass: String, feature: String = "APP_STORE_VERSIONS") -> AssetLibraryPlan.Selection {
        let (group, platform) = switch displayClass {
        case "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY": ("IPHONE_DYNAMIC_ISLAND_LARGE_PROFILE", "IPHONE_APP_STORE")
        case "IPHONE_DYNAMIC_ISLAND_MEDIUM_DISPLAY": ("IPHONE_DYNAMIC_ISLAND_MEDIUM_PROFILE", "IPHONE_APP_STORE")
        default: ("WATCH_ULTRA_PROFILE", "WATCH_APP_STORE")
        }
        return .init(feature: feature, placementType: "APP_SCREENSHOT", placementGroup: group, displayClass: displayClass, platform: platform)
    }

    @Test("legal exact sizes pass even though the rounded ratio label differs", arguments: [
        ("IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", 1320, 2868), ("IPHONE_DYNAMIC_ISLAND_MEDIUM_DISPLAY", 1206, 2622),
        ("WATCH_ULTRA", 422, 514), ("WATCH_ULTRA", 410, 502),
    ])
    func legalSizes(displayClass: String, width: Int, height: Int) throws {
        let reference = try Self.reference()
        let spec = try Self.spec(reference, width: width, height: height)
        try reference.validate(file: Self.file(spec: spec, width: width, height: height, selection: Self.selection(displayClass)),
            selection: Self.selection(displayClass))
    }

    @Test("store-page features accept the same exact iPhone sizes", arguments: ["CUSTOM_PRODUCT_PAGES", "PRODUCT_PAGE_OPTIMIZATIONS"])
    func storePageFeatures(feature: String) throws {
        let reference = try Self.reference()
        let selection = Self.selection("IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", feature: feature)
        let spec = try Self.spec(reference, width: 1320, height: 2868)
        try reference.validate(file: Self.file(spec: spec, width: 1320, height: 2868, selection: selection), selection: selection)
    }

    @Test("wrong sizes are still rejected by exact pixel bounds", arguments: [
        // (display class, spec size, actual size)
        ("IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", 1320, 2868, 1206, 2622),
        ("IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", 1320, 2868, 1320, 2867),
        ("IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", 1320, 2868, 2868, 1320),
        ("IPHONE_DYNAMIC_ISLAND_MEDIUM_DISPLAY", 1206, 2622, 1179, 2556),
        ("WATCH_ULTRA", 422, 514, 410, 502),
        ("WATCH_ULTRA", 410, 502, 422, 514),
        ("WATCH_ULTRA", 422, 514, 384, 512),
    ])
    func wrongSizes(displayClass: String, specWidth: Int, specHeight: Int, width: Int, height: Int) throws {
        let reference = try Self.reference()
        let spec = try Self.spec(reference, width: specWidth, height: specHeight)
        let selection = Self.selection(displayClass)
        #expect(throws: OpsError.self) {
            try reference.validate(file: Self.file(spec: spec, width: width, height: height, selection: selection), selection: selection)
        }
    }

    @Test("a ranged spec is judged by its pixel bounds, not its ratio label")
    func rangedSpecRatio() throws {
        let reference = AssetLibraryReference(id: "ranged", attributes: [
            "features": .array([.object(["featureId": "APP_STORE_VERSIONS", "placementPolicies": .array([.object([
                "placementType": "APP_SCREENSHOT", "groupLimits": .array([.object(["groupIds": .array(["g"]), "maxCount": 10])]),
            ])])])]),
            "placementProfileGroups": .array([.object(["placementProfileGroupId": "g", "platform": "IOS", "displayClassId": "D"])]),
            "displayClasses": .array([.object(["displayClassId": "D"])]),
            "placementTypes": .array([.object(["placementTypeId": "APP_SCREENSHOT",
                "acceptsAssetCategories": .array(["APP_SCREENSHOTS_AND_PREVIEWS"]),
                "specMappings": .array([.object(["placementGroupId": "g", "specs": .array(["r"])])])])]),
            "imageSpecs": .array([.object(["specId": "r", "aspectRatio": "16:9",
                "dimensions": .object(["minWidth": 1920, "maxWidth": 3840, "minHeight": 1080, "maxHeight": 2160]),
                "compatiblePlacementTypes": .array(["APP_SCREENSHOT"]), "alphaAllowed": false,
                "fileExtensions": .array([".png"]), "mimeTypes": .array(["image/png"]), "maxFileSize": 10_000_000])]),
        ])
        let selection = AssetLibraryPlan.Selection(feature: "APP_STORE_VERSIONS", placementType: "APP_SCREENSHOT",
            placementGroup: "g", displayClass: "D", platform: "IOS")
        for (width, height) in [(2560, 1440), (2880, 1800)] {
            try reference.validate(file: Self.file(spec: "r", width: width, height: height, selection: selection), selection: selection)
        }
        for (width, height) in [(1919, 1080), (3840, 2161)] {
            #expect(throws: OpsError.self) {
                try reference.validate(file: Self.file(spec: "r", width: width, height: height, selection: selection), selection: selection)
            }
        }
    }
}

/// Removal takes only listed baseline IDs, needs an unchanged witness, and counts limits after removal.
@Suite("Asset Library explicit placement removal plan rules")
struct AssetLibraryRemovalPlanTests {
    fileprivate typealias F = AssetSafetyFixture
    static let witness = AssetLibraryPlan.Witness(localizationID: "live-localization", placementGroup: F.groupA,
        placements: [.init(id: "live-1", assetID: "old-asset-old-1", mediaType: "IMAGE", placementType: "APP_SCREENSHOT"),
            .init(id: "live-2", assetID: "old-asset-old-2", mediaType: "IMAGE", placementType: "APP_SCREENSHOT")])
    static func target(remove: [String]? = ["old-1"], witnesses: [AssetLibraryPlan.Witness]? = [witness],
        order: [AssetLibraryPlan.Member]? = nil) -> AssetLibraryPlan.Target {
        let baseline = [F.baseline("old-1"), F.baseline("old-2")]
        let removed = Set(remove ?? [])
        return .init(id: "target", localizationID: "localization", locale: "en-US", placementType: "APP_SCREENSHOT",
            placementGroup: F.groupA, displayClass: "DEFAULT", platform: "IOS", baseline: baseline,
            order: order ?? (baseline.filter { !removed.contains($0.id) }.map { .init(placementID: $0.id) } + [.init(fileID: "file")]),
            remove: remove, witnesses: witnesses)
    }

    @Test("omitted removal fields keep every existing canonical hash")
    func hashStability() throws {
        let legacy = F.target(baseline: [F.baseline()])
        let text = String(decoding: try CanonicalJSON.data(for: legacy), as: UTF8.self)
        #expect(!text.contains("\"remove\"") && !text.contains("\"witnesses\""))
        let plan = try F.plan()
        let effects = String(decoding: try CanonicalJSON.data(for: plan.effects), as: UTF8.self)
        #expect(!effects.contains("placementID"))
        #expect(!plan.effects.contains { $0.action == .removePlacements })
    }

    @Test("removal runs before create and order, and the grant scope names each exact placement")
    func effectOrderAndScope() throws {
        let plan = try F.plan(targets: [Self.target()])
        #expect(plan.effects.map(\.action) == [.uploadMedia, .removePlacements, .createPlacements, .orderPlacements])
        let removal = try #require(plan.effects.first { $0.action == .removePlacements })
        #expect(removal.placementID == "old-1" && removal.targetID == "target" && removal.fileID == nil)
        let other = try F.plan(targets: [Self.target(remove: ["old-2"])])
        #expect(try AssetLibraryAuthorization.scope(plan: plan, action: .removePlacements)
            != AssetLibraryAuthorization.scope(plan: other, action: .removePlacements))
    }

    @Test("only explicitly listed baseline IDs can leave the page", arguments: [
        "unlistedOmission", "notInBaseline", "duplicate", "noWitness", "sameLocalization", "witnessWithoutRemoval", "removedStillOrdered",
    ])
    func unlistedNeverRemoved(caseName: String) throws {
        let target: AssetLibraryPlan.Target
        switch caseName {
        case "unlistedOmission": // old-2 silently dropped from order without being listed
            target = Self.target(order: [.init(fileID: "file")])
        case "notInBaseline": target = Self.target(remove: ["foreign"])
        case "duplicate": target = Self.target(remove: ["old-1", "old-1"])
        case "noWitness": target = Self.target(witnesses: nil)
        case "sameLocalization":
            target = Self.target(witnesses: [.init(localizationID: "localization", placementGroup: F.groupA, placements: Self.witness.placements)])
        case "witnessWithoutRemoval": target = Self.target(remove: nil)
        default: // a removed ID cannot also stay in the order
            target = Self.target(order: [.init(placementID: "old-1"), .init(placementID: "old-2"), .init(fileID: "file")])
        }
        #expect(throws: OpsError.self) { _ = try F.plan(targets: [target], reference: F.reference(screenshotLimit: 3)) }
    }

    /// A witness proves the live page keeps an asset only if it is the same feature and group and holds it.
    @Test("a witness must be same-feature, same-group and hold every removed asset", arguments: [
        "assetNotInWitness", "otherGroup", "otherFeature",
    ])
    func witnessMustCoverRemovedAssets(caseName: String) throws {
        let live = Self.witness.placements
        let witness: AssetLibraryPlan.Witness
        switch caseName {
        case "assetNotInWitness":
            witness = .init(localizationID: "live-localization", placementGroup: F.groupA, placements: [live[1]])
        case "otherGroup":
            witness = .init(localizationID: "live-localization", placementGroup: "OTHER_GROUP", placements: live)
        default:
            witness = .init(localizationID: "live-localization", feature: "CUSTOM_PRODUCT_PAGES", placementGroup: F.groupA, placements: live)
        }
        do {
            _ = try F.plan(targets: [Self.target(witnesses: [witness])], reference: F.reference(screenshotLimit: 3))
            Issue.record("A witness that does not cover the removal must be rejected")
        } catch let error as OpsError {
            #expect(error.message.contains("only supported on App Store version pages"))
        }
    }

    @Test("sealed empty removal lists are rejected instead of silently meaning none")
    func emptyListsRejected() throws {
        let plan = try F.plan(targets: [Self.target()])
        var object = try CanonicalJSON.object(from: plan.draft)
        guard case .array(var targets)? = object["targets"], case .object(var first) = targets[0] else { Issue.record("shape"); return }
        first["remove"] = .array([]); first["witnesses"] = .array([])
        first["order"] = .array([.object(["placementID": "old-1"]), .object(["placementID": "old-2"]), .object(["fileID": "file"])])
        targets[0] = .object(first); object["targets"] = .array(targets)
        let draft = try JSONDecoder().decode(AssetLibraryPlan.Draft.self, from: CanonicalJSON.data(for: JSONValue.object(object)))
        #expect(throws: OpsError.self) { try AssetLibraryPlan.validateDraft(draft) }
    }

    @Test("per-group limits count the page after removal")
    func limitAfterRemoval() throws {
        // Limit 2: two baseline + one new exceeds it; removing one fits.
        #expect(throws: OpsError.self) {
            _ = try F.plan(targets: [Self.target(remove: nil, witnesses: nil)])
        }
        _ = try F.plan(targets: [Self.target()])
    }

    @Test("removal intent must seal its exact scope and completion needs every post-check")
    func journalRemovalEvidence() throws {
        let plan = try F.plan(targets: [Self.target()])
        let fs = AssetSafetyFileSystem(), store = F.store(fs)
        var journal = try F.reach(.removePlacements, plan: plan, store: store, journal: store.start(plan: plan, runID: F.runID, at: F.now))
        let effect = try #require(journal.pending(plan: plan))
        let grant = try F.authorization(plan, journal)
        let entry = try #require(grant.entries.first { $0.action == .removePlacements })
        let bare: [String: JSONValue] = ["authorization_id": .string(entry.authorizationID),
            "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))]
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .intent, effectID: effect.id,
                attemptID: UUID().uuidString.lowercased(), evidence: bare)
        }
        var redirected = bare.merging(try F.removalScope(plan, effect)) { _, rhs in rhs }
        redirected["asset_id"] = "another-asset"
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .intent, effectID: effect.id,
                attemptID: UUID().uuidString.lowercased(), evidence: redirected)
        }
        journal = try F.intent(plan, store, journal)
        let attempt = try #require(journal.intent(effect.id)?.attemptID)
        for missing in ["placement_absent", "asset_present", "witness_unchanged"] {
            var evidence = try F.completion(plan, effect, journal); evidence[missing] = .bool(false)
            #expect(throws: OpsError.self) {
                _ = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .completed,
                    effectID: effect.id, attemptID: attempt, evidence: evidence)
            }
        }
        journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .completed,
            effectID: effect.id, attemptID: attempt, evidence: F.completion(plan, effect, journal))
        #expect(journal.pending(plan: plan)?.action == .createPlacements)
    }
}

extension AssetLibrarySafetyTests {
    @Test("golden ledger bytes: start, closed attempt, unknown then completed, every effect, finish; and start then cancel")
    func goldenLedgerBytes() throws {
        typealias F = AssetSafetyFixture
        typealias G = EffectJournalGolden
        let plan = try F.plan(), fs = AssetSafetyFileSystem(), store = F.store(fs)
        var journal = try store.start(plan: plan, runID: G.runID, at: F.now)
        let grant = try F.authorization(plan, journal)
        func grantEvidence(_ authorization: AssetLibraryAuthorization, _ action: AssetLibraryAction) throws -> [String: JSONValue] {
            guard let entry = authorization.entries.first(where: { $0.action == action }) else { throw CancellationError() }
            return ["authorization_id": .string(entry.authorizationID), "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))]
        }
        let upload = try #require(journal.pending(plan: plan))
        journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .intent, effectID: upload.id,
            attemptID: G.firstAttempt, evidence: grantEvidence(grant, .uploadMedia))
        journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .abortedNoWrite, effectID: upload.id,
            attemptID: G.firstAttempt, evidence: F.closure(try #require(journal.intent(upload.id))))
        journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .intent, effectID: upload.id,
            attemptID: G.secondAttempt, evidence: grantEvidence(try F.freshAuthorization(plan, journal), .uploadMedia))
        journal = try F.progress(plan, store, journal)
        journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .unknown, effectID: upload.id,
            attemptID: G.secondAttempt, evidence: ["recovery": "observe_exact_recorded_ids"])
        journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .completed, effectID: upload.id,
            attemptID: G.secondAttempt, evidence: F.completion(plan, upload, journal))
        for (effect, attempt) in zip(plan.effects.dropFirst(), [G.thirdAttempt, G.fourthAttempt]) {
            journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .intent, effectID: effect.id,
                attemptID: attempt, evidence: grantEvidence(grant, effect.action))
            if effect.action != .orderPlacements { journal = try F.progress(plan, store, journal) }
            journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .completed, effectID: effect.id,
                attemptID: attempt, evidence: F.completion(plan, effect, journal))
        }
        journal = try store.append(plan: plan, expectedHead: journal.head, at: F.now, kind: .finished,
            evidence: ["processing_and_placement_observation": "matched", "store_visibility": "not_verified"])
        let finished = try #require(fs.bytes)
        #expect(try G.kinds(finished) == ["started", "intent", "aborted_no_write", "intent", "progress", "unknown", "completed",
            "intent", "progress", "completed", "intent", "completed", "finished"])
        G.expectPinned(finished, "e35ce315d950e55e1d567ba901c9ebb2976c71655128692cc938bbebd8edc2bf")
        #expect(try store.load(plan: plan).head == journal.head)

        let cancelFS = AssetSafetyFileSystem(), cancelStore = F.store(cancelFS)
        let started = try cancelStore.start(plan: plan, runID: G.runID, at: F.now)
        _ = try cancelStore.append(plan: plan, expectedHead: started.head, at: F.now, kind: .cancelled)
        let cancelled = try #require(cancelFS.bytes)
        #expect(try G.kinds(cancelled) == ["started", "cancelled"])
        G.expectPinned(cancelled, "26eb3bf78be612e49f2c3dc3416520e3833ddbed2c509d532ec1cdd6c4549f50")
    }
}
