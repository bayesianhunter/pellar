import Foundation
import CryptoKit

public enum AssetLibraryAction: String, Codable, CaseIterable, Sendable {
    case uploadMedia = "upload_asset_library_media"
    case createPlacements = "create_asset_library_placements"
    case orderPlacements = "order_asset_library_placements"
    /// Takes one explicitly listed baseline placement off its page. The
    /// library asset itself is never deleted.
    case removePlacements = "remove_asset_library_placements"
    /// Deletes one unplaced library asset named in `draft.deletions`. It has
    /// its own grant, and runs only after a fresh read proves zero placements.
    case deleteMedia = "delete_asset_library_media"
}
public struct AssetLibraryEffect: Codable, Equatable, Sendable {
    public let id: String
    public let action: AssetLibraryAction
    public let fileID: String?
    public let targetID: String?
    /// Only removal effects carry it; nil is omitted so every existing scope
    /// hash is unchanged.
    public let placementID: String?
    /// An existing library asset: placed (create) or deleted. Omitted when nil.
    public let assetID: String?
    public init(id: String, action: AssetLibraryAction, fileID: String?, targetID: String?, placementID: String? = nil,
        assetID: String? = nil) {
        self.id = id; self.action = action; self.fileID = fileID; self.targetID = targetID; self.placementID = placementID
        self.assetID = assetID
    }
}
extension AssetLibraryPlan {
    public var effects: [AssetLibraryEffect] {
        var result = draft.files.map { AssetLibraryEffect(id: Self.effectID("upload", target: "", file: $0.id), action: .uploadMedia, fileID: $0.id, targetID: nil) }
        // Per target: remove, then create, then order, so a group never
        // transiently exceeds its limit and old media leave only after every
        // new asset is processed.
        for target in draft.targets {
            for placementID in target.remove ?? [] {
                result.append(.init(id: Self.effectID("remove", target: target.id, file: placementID), action: .removePlacements,
                    fileID: nil, targetID: target.id, placementID: placementID))
            }
        }
        for target in draft.targets {
            for member in target.order {
                if let fileID = member.fileID {
                    result.append(.init(id: Self.effectID("place", target: target.id, file: fileID), action: .createPlacements, fileID: fileID, targetID: target.id))
                } else if let assetID = member.assetID {
                    result.append(.init(id: Self.effectID("place-asset", target: target.id, file: assetID), action: .createPlacements,
                        fileID: nil, targetID: target.id, assetID: assetID))
                }
            }
        }
        result += draft.targets.filter { $0.orderingPolicy == nil }.map { .init(id: Self.effectID("order", target: $0.id, file: ""), action: .orderPlacements, fileID: nil, targetID: $0.id) }
        // Deletion is last: nothing this plan places can depend on it.
        result += (draft.deletions ?? []).map { .init(id: Self.effectID("delete", target: "", file: $0.id), action: .deleteMedia,
            fileID: nil, targetID: nil, assetID: $0.id) }
        return result
    }
    /// The create effect that places one ordering member, if it is new.
    public func placementEffect(for member: Member, target: Target) -> AssetLibraryEffect? {
        guard member.placementID == nil else { return nil }
        return effects.first { $0.action == .createPlacements && $0.targetID == target.id
            && $0.fileID == member.fileID && $0.assetID == member.assetID }
    }
    /// What a create effect places: media type and placement type. The asset
    /// ID of an uploaded file comes from its completed upload.
    public func placementSource(_ effect: AssetLibraryEffect) -> (mediaType: String, placementType: String)? {
        guard effect.action == .createPlacements, let target = draft.targets.first(where: { $0.id == effect.targetID }) else { return nil }
        if let assetID = effect.assetID, let asset = draft.assets?.first(where: { $0.id == assetID }) {
            return (asset.mediaType, target.placementType)
        }
        guard let file = draft.files.first(where: { $0.id == effect.fileID }) else { return nil }
        return (file.mediaType, file.selection.placementType)
    }
    /// The exact identity a deletion intent and completion must carry.
    public static func deletionScope(_ asset: LibraryAsset) -> [String: JSONValue] {
        ["asset_id": .string(asset.id), "media_type": .string(asset.mediaType), "file_name": .string(asset.fileName),
         "file_size": .int(asset.fileSize), "category": .string(asset.category), "spec_id": .string(asset.specID)]
    }
    private static func effectID(_ action: String, target: String, file: String) -> String {
        let tuple = "\(target.utf8.count):\(target)\(file.utf8.count):\(file)"
        return action + ":" + SHA256.hash(data: Data(tuple.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct AssetLibraryJournal: SequencedEffectJournal {
    public let events: [EffectJournalEvent]
    public var orderingResolutions: [EffectJournalEvent] { events.filter { $0.kind == .orderingNotApplicable } }
    public func pending(plan: AssetLibraryPlan) -> AssetLibraryEffect? {
        plan.effects.first { effect in completed(effect.id) == nil && !orderingResolutions.contains { $0.effectID == effect.id } }
    }
    /// An open intent: its write may be in flight, dispatched with a lost
    /// response, or cut off by a crash. Cancel is terminal, so cancelling now
    /// would leave whatever ASC did unrecordable; reconcile first.
    public func hasUnresolvedWrite(plan: AssetLibraryPlan) -> Bool {
        guard let effect = pending(plan: plan) else { return false }
        return intent(effect.id) != nil
    }
    public func status(plan: AssetLibraryPlan) -> String {
        if cancelled { return "cancelled" }
        if finished { return orderingResolutions.isEmpty ? "complete" : "complete_with_non_applicable_ordering" }
        guard let effect = pending(plan: plan) else { return "ready_to_finish" }
        return pendingStatus(effect.id)
    }
}

public struct AssetLibraryJournalStore: Sendable {
    public let url: URL
    private let file: EffectLedgerFile
    public init(url: URL, fileSystem: any ReleaseJournalFileSystem = LocalReleaseJournalFileSystem(
        maximumReadBytes: 16 * 1_024 * 1_024, requiresPrivateOwnership: true)) {
        self.url = url
        file = .init(url: url, fileSystem: fileSystem, format: .init(schemaVersion: PellarSchemaVersion.v1,
            maximumBytes: 16 * 1_024 * 1_024, startedEvidenceIsExact: false, scansSecrets: true, requiresCanonicalLines: false),
            errors: .itemized("Asset Library journal"))
    }
    public func start(plan: AssetLibraryPlan, runID: String = UUID().uuidString.lowercased(), at: Date) throws -> AssetLibraryJournal {
        try plan.validate()
        return try file.start(planHash: plan.planHash, runID: runID, at: at) { try decode($0, plan: plan) }
    }
    public func load(plan: AssetLibraryPlan) throws -> AssetLibraryJournal {
        try file.load { try decode($0, plan: plan) }
    }
    @discardableResult
    public func append(plan: AssetLibraryPlan, expectedHead: String, at: Date,
        kind: EffectJournalEvent.Kind, effectID: String? = nil, attemptID: String? = nil,
        evidence: [String: JSONValue] = [:]) throws -> AssetLibraryJournal {
        try file.append(expectedHead: expectedHead, planHash: plan.planHash, at: at, kind: kind, effectID: effectID,
            attemptID: attemptID, evidence: evidence) { try decode($0, plan: plan) }
    }
    private func decode(_ bytes: Data, plan: AssetLibraryPlan) throws -> AssetLibraryJournal {
        try plan.validate()
        var active: EffectJournalEvent?
        var complete = Set<String>()
        var closedAttempts = Set<String>()
        let events = try file.decode(bytes, planHash: plan.planHash) { event, prior in
            let index = prior.count
            switch event.kind {
            case .httpRejected: throw invalidTransition()
            case .started:
                guard index == 0, event.effectID == nil, event.attemptID == nil else { throw invalidTransition() }
            case .intent:
                guard active == nil, let effect = plan.effects.first(where: { !complete.contains($0.id) }),
                      event.effectID == effect.id, let attempt = event.attemptID,
                      UUID(uuidString: attempt)?.uuidString.lowercased() == attempt,
                      !closedAttempts.contains(attempt),
                      case .string(let grant)? = event.evidence["authorization_id"], !grant.isEmpty,
                      case .string(let digest)? = event.evidence["authorization_sha256"], AssetLibraryPlan.validSHA(digest) else { throw invalidTransition() }
                guard !prior.contains(where: { $0.kind == .abortedNoWrite && $0.effectID == effect.id
                    && $0.evidence["authorization_id"] == .string(grant) }) else { throw invalidTransition() }
                if effect.action == .removePlacements { try validateRemovalScope(event.evidence, effect: effect, plan: plan) }
                if effect.action == .deleteMedia { try validateDeletionScope(event.evidence, effect: effect, plan: plan) }
                if effect.action == .orderPlacements,
                   event.evidence["target_id"] != nil || event.evidence["ordered_placement_ids"] != nil {
                    try validateOrderingScope(event.evidence, effect: effect, plan: plan, previous: Array(prior))
                }
                active = event
            case .abortedNoWrite:
                // Only directly after the intent: this lane records no progress before its first write.
                guard let intent = active, prior.last == intent,
                      event.effectID == intent.effectID, event.attemptID == intent.attemptID,
                      event.evidence["authorization_id"] == intent.evidence["authorization_id"],
                      event.evidence["authorization_sha256"] == intent.evidence["authorization_sha256"],
                      ZeroWriteClosure.valid(event.evidence, preDispatchFailure: false) else { throw invalidTransition() }
                closedAttempts.insert(intent.attemptID!)
                active = nil
            case .progress, .unknown, .completed:
                guard let intent = active, event.effectID == intent.effectID, event.attemptID == intent.attemptID else { throw invalidTransition() }
                if event.kind == .progress {
                    guard case .string(let id)? = event.evidence["resource_id"], AssetLibraryPlan.validID(id) else { throw invalidTransition() }
                    let recorded = prior.last(where: { $0.kind == .progress && $0.effectID == event.effectID
                        && $0.attemptID == event.attemptID && $0.evidence["resource_id"] != nil })
                    if let recorded, recorded.evidence["resource_id"] != event.evidence["resource_id"] { throw invalidTransition() }
                }
                if event.kind == .completed {
                    guard let effect = plan.effects.first(where: { $0.id == event.effectID }) else { throw invalidTransition() }
                    try validateCompletion(event, effect: effect, plan: plan, previous: Array(prior))
                    complete.insert(effect.id); active = nil
                }
            case .orderingNotApplicable:
                guard let intent = active, event.effectID == intent.effectID, event.attemptID == intent.attemptID,
                      let effect = plan.effects.first(where: { $0.id == event.effectID }), effect.action == .orderPlacements,
                      let target = plan.draft.targets.first(where: { $0.id == effect.targetID }),
                      try plan.draft.reference.hasIndependentCreativeSlots(target: target, files: plan.draft.files),
                      event.evidence["reason"] == "independent_single_asset_slots",
                      event.evidence["observation"] == "membership_matched",
                      event.evidence["ordering_request_success_verified"] == false,
                      event.evidence["recovery_write_attempt_count"] == 0,
                      event.evidence["reference_sha256"] == .string(try CanonicalJSON.sha256(of: plan.draft.reference)),
                      event.evidence["processing_observation"] == "ready",
                      case .string(let observedAt)? = event.evidence["observed_at"], ISO8601DateFormatter().date(from: observedAt) != nil,
                      case .array(let wanted)? = event.evidence["ordered_placement_ids"],
                      case .array(let observed)? = event.evidence["observed_placement_ids"], observed.count == wanted.count,
                      Set(observed.compactMap(AssetLibraryReference.string)).count == wanted.count,
                      observed.allSatisfy({ wanted.contains($0) }) else { throw invalidTransition() }
                try validateOrderingScope(event.evidence, effect: effect, plan: plan, previous: Array(prior))
                for recorded in prior where recorded.effectID == event.effectID && recorded.attemptID == event.attemptID {
                    for key in ["target_id", "ordered_placement_ids"] {
                        if let value = recorded.evidence[key], value != event.evidence[key] { throw invalidTransition() }
                    }
                }
                complete.insert(effect.id); active = nil
            case .cancelled:
                // Never over an open intent: the write must stay reconcilable.
                guard active == nil, event.effectID == nil, event.attemptID == nil else { throw invalidTransition() }
                return true
            case .finished:
                guard complete == Set(plan.effects.map(\.id)), active == nil,
                      event.effectID == nil, event.attemptID == nil else { throw invalidTransition() }
                return true
            }
            return false
        }
        return .init(events: events)
    }
    private func validateCompletion(_ event: EffectJournalEvent, effect: AssetLibraryEffect, plan: AssetLibraryPlan,
        previous: [EffectJournalEvent]) throws {
        guard event.evidence["observation"] == .string("matched") else { throw invalidTransition() }
        let progress = previous.last { $0.kind == .progress && $0.effectID == event.effectID && $0.attemptID == event.attemptID }
        if ![.orderPlacements, .removePlacements, .deleteMedia].contains(effect.action) {
            guard let progress, event.evidence["resource_id"] == progress.evidence["resource_id"] else { throw invalidTransition() }
        }
        switch effect.action {
        case .uploadMedia:
            let file = plan.draft.files.first { $0.id == effect.fileID }!
            guard event.evidence["file_sha256"] == .string(file.sha256),
                  event.evidence["spec_id"] == .string(file.specID),
                  case .string(let id)? = event.evidence["resource_id"], AssetLibraryPlan.validID(id),
                  event.evidence["media_type"] == .string(file.mediaType),
                  event.evidence["library_id"] == .string(plan.draft.libraryID),
                  progress?.evidence["file_sha256"] == .string(file.sha256),
                  progress?.evidence["bytes_sent"] == .int(file.fileSize),
                  event.evidence["processing_observation"] == .string("ready") else { throw invalidTransition() }
        case .createPlacements:
            let assetID: JSONValue?
            if let existing = effect.assetID {
                assetID = .string(existing)
            } else {
                guard let uploadEffect = plan.effects.first(where: { $0.action == .uploadMedia && $0.fileID == effect.fileID }),
                      let upload = previous.last(where: { $0.effectID == uploadEffect.id && $0.kind == .completed }) else { throw invalidTransition() }
                assetID = upload.evidence["resource_id"]
            }
            guard let source = plan.placementSource(effect),
                  let target = plan.draft.targets.first(where: { $0.id == effect.targetID }),
                  assetID != nil, event.evidence["asset_id"] == assetID,
                  event.evidence["media_type"] == .string(source.mediaType),
                  event.evidence["localization_id"] == .string(target.localizationID),
                  event.evidence["locale"] == .string(target.locale),
                  event.evidence["placement_group"] == .string(target.placementGroup),
                  event.evidence["placement_type"] == .string(source.placementType) else { throw invalidTransition() }
            guard case .string(let id)? = event.evidence["resource_id"], AssetLibraryPlan.validID(id),
                  event.evidence["target_id"] == effect.targetID.map(JSONValue.string),
                  event.evidence["processing_observation"] == .string("ready") else { throw invalidTransition() }
        case .removePlacements:
            try validateRemovalScope(event.evidence, effect: effect, plan: plan)
            guard event.evidence["placement_absent"] == .bool(true), event.evidence["asset_present"] == .bool(true),
                  event.evidence["witness_unchanged"] == .bool(true) else { throw invalidTransition() }
            for prior in previous where prior.effectID == event.effectID && prior.attemptID == event.attemptID {
                for key in ["target_id", "placement_id", "asset_id", "localization_id"] {
                    if let recorded = prior.evidence[key], recorded != event.evidence[key] { throw invalidTransition() }
                }
            }
        case .deleteMedia:
            try validateDeletionScope(event.evidence, effect: effect, plan: plan)
            guard event.evidence["asset_absent"] == .bool(true) else { throw invalidTransition() }
            for prior in previous where prior.effectID == event.effectID && prior.attemptID == event.attemptID {
                for key in ["asset_id", "media_type", "placement_count"] {
                    if let recorded = prior.evidence[key], recorded != event.evidence[key] { throw invalidTransition() }
                }
            }
        case .orderPlacements:
            try validateOrderingScope(event.evidence, effect: effect, plan: plan, previous: previous)
            // Completing a hash-chained unknown cannot replace an earlier
            // scope with a different one, even if that replacement fits plan.
            for prior in previous where prior.effectID == event.effectID && prior.attemptID == event.attemptID {
                for key in ["target_id", "ordered_placement_ids"] {
                    if let recorded = prior.evidence[key], recorded != event.evidence[key] { throw invalidTransition() }
                }
            }
        }
    }
    /// A removal intent seals its exact placement, asset and parent before
    /// DELETE; nothing later can widen or redirect it.
    private func validateRemovalScope(_ evidence: [String: JSONValue], effect: AssetLibraryEffect, plan: AssetLibraryPlan) throws {
        guard let target = plan.draft.targets.first(where: { $0.id == effect.targetID }),
              let placementID = effect.placementID,
              let sealed = target.removals.first(where: { $0.id == placementID }),
              evidence["target_id"] == .string(target.id), evidence["placement_id"] == .string(placementID),
              evidence["asset_id"] == .string(sealed.assetID), evidence["localization_id"] == .string(target.localizationID),
              evidence["placement_group"] == .string(target.placementGroup) else { throw invalidTransition() }
    }
    /// A deletion intent seals the exact asset identity and the fresh proof
    /// that nothing places it, before DELETE.
    private func validateDeletionScope(_ evidence: [String: JSONValue], effect: AssetLibraryEffect, plan: AssetLibraryPlan) throws {
        guard let asset = plan.draft.deletions?.first(where: { $0.id == effect.assetID }),
              AssetLibraryPlan.deletionScope(asset).allSatisfy({ evidence[$0.key] == $0.value }),
              evidence["placement_count"] == .int(0), evidence["library_member"] == .bool(true) else { throw invalidTransition() }
    }
    private func validateOrderingScope(_ evidence: [String: JSONValue], effect: AssetLibraryEffect,
        plan: AssetLibraryPlan, previous: [EffectJournalEvent]) throws {
        guard evidence["target_id"] == effect.targetID.map(JSONValue.string),
              case .array(let ids)? = evidence["ordered_placement_ids"],
              let target = plan.draft.targets.first(where: { $0.id == effect.targetID }),
              ids.count == target.order.count, AssetLibraryReference.strings(.array(ids)).count == ids.count,
              Set(AssetLibraryReference.strings(.array(ids))).count == ids.count else { throw invalidTransition() }
        let expected = try target.order.map { member -> String in
            if let id = member.placementID { return id }
            guard let placementEffect = plan.placementEffect(for: member, target: target), let completed = previous.last(where: { $0.effectID == placementEffect.id && $0.kind == .completed }),
                  case .string(let id)? = completed.evidence["resource_id"] else { throw invalidTransition() }
            return id
        }
        guard ids == expected.map(JSONValue.string), expected.allSatisfy(AssetLibraryPlan.validID) else { throw invalidTransition() }
    }
    private func invalidTransition() -> OpsError { .init(code: .integrityError, message: "Asset Library journal effect transition or success evidence is invalid.") }
}
