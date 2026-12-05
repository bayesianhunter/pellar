import PellarASC
import PellarCore
import Foundation

/// Independent material execution. No method submits review or publishes a
/// store version. A placement leaves a page only for an explicitly sealed
/// removal, and a library asset is deleted only for a sealed deletion whose
/// fresh read shows zero placements. An existing intent is always observe-only.
public struct AssetLibraryExecution: Sendable {
    private enum PreparedFirstWrite {
        case upload(AssetLibraryPlan.File, Data)
        case placement(mediaType: String, placementType: String, AssetLibraryPlan.Target, String)
        case ordering(AssetLibraryPlan.Target, [String])
        case removal(AssetLibraryPlan.Target, AssetLibraryPlan.ExistingPlacement)
        case deletion(AssetLibraryPlan.LibraryAsset)
    }
    private let client: ASCClient
    private let binaryTransport: any BuildUploadBinaryTransporting
    private let now: @Sendable () -> Date
    private let sleep: @Sendable () async -> Void
    public init(client: ASCClient, binaryTransport: any BuildUploadBinaryTransporting,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 3_000_000_000) }) {
        self.client = client; self.binaryTransport = binaryTransport; self.now = now; self.sleep = sleep
    }
    public func execute(plan: AssetLibraryPlan, store: AssetLibraryJournalStore,
        authorization: AssetLibraryAuthorization?, observeOnly: Bool) async throws -> AssetLibraryJournal {
        let journal = try store.load(plan: plan)
        guard !journal.cancelled, !journal.finished else { return journal }
        try await libraryIdentity(plan: plan)
        let run = Run(execution: self, plan: plan, store: store, authorization: authorization)
        return try await EffectRunner(lane: run).run(from: journal, observeOnly: observeOnly)
    }

    private final class UploadSnapshots {
        var bytes: [String: Data] = [:]
    }

    private struct Run: EffectLane {
        let execution: AssetLibraryExecution
        let plan: AssetLibraryPlan
        let store: AssetLibraryJournalStore
        let authorization: AssetLibraryAuthorization?
        /// Every pending upload's exact bytes, read and verified together at the run's first upload.
        let uploads = UploadSnapshots()

        let text = EffectRunText(preparationChanged: "Material run changed during preparation; reconcile before any write.",
            actionChanged: "Material run changed during the action; its newer journal was preserved.",
            completionChanged: "Material run changed before completion.",
            gateFailed: "First material write gate failed.", closureUnrecorded: "Could not close the material attempt.",
            reloadAction: "reload_material_run", actionFailed: "Material action failed after its intent was recorded.",
            outcomeUnrecorded: "Could not record material outcome.", preDispatchFailed: nil)
        func now() -> Date { execution.now() }
        func sleep() async { await execution.sleep() }
        func load() throws -> AssetLibraryJournal { try store.load(plan: plan) }
        func append(expectedHead: String, kind: EffectJournalEvent.Kind, effectID: String?, attemptID: String?,
            evidence: [String: JSONValue]) throws -> AssetLibraryJournal {
            try store.append(plan: plan, expectedHead: expectedHead, at: now(), kind: kind, effectID: effectID,
                attemptID: attemptID, evidence: evidence)
        }
        func pending(in journal: AssetLibraryJournal) -> AssetLibraryEffect? { journal.pending(plan: plan) }
        func isGranted(_ effect: AssetLibraryEffect) -> Bool {
            authorization?.entries.contains { $0.action == effect.action } ?? false
        }
        func authorize(_ effect: AssetLibraryEffect, journal: AssetLibraryJournal, requireIntent: Bool) throws -> [String: JSONValue] {
            guard let authorization else { throw OpsError(code: .authorizationError, message: "No material grant was supplied.") }
            let entry = try authorization.authorize(plan: plan, journal: journal, effect: effect, at: now(), requireIntent: requireIntent)
            return ["authorization_id": .string(entry.authorizationID), "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))]
        }

        func resolveOpenIntent(_ effect: AssetLibraryEffect, journal: AssetLibraryJournal) async throws
            -> (kind: EffectJournalEvent.Kind, evidence: [String: JSONValue])? {
            let evidence = journal.evidence(effect.id)
            if effect.action == .orderPlacements,
               let resolution = try await execution.independentOrderingResolution(plan: plan, effect: effect, evidence: evidence, journal: journal) {
                return (.orderingNotApplicable, resolution)
            }
            if let matched = try await execution.observe(plan: plan, effect: effect, evidence: evidence, journal: journal) {
                return (.completed, matched)
            }
            return nil
        }

        func prepare(_ effect: AssetLibraryEffect, journal: AssetLibraryJournal) async throws
            -> (prepared: PreparedFirstWrite, intentScope: [String: JSONValue], evidence: [String: JSONValue]) {
            try await execution.preflight(plan: plan)
            if effect.action == .uploadMedia {
                if uploads.bytes.isEmpty {
                    uploads.bytes = try await execution.preparePendingFiles(plan: plan, journal: journal)
                }
                let file = plan.draft.files.first { $0.id == effect.fileID }!
                _ = try AssetLibraryPreparation.sealedBytes(file: file)
            }
            let prepared: PreparedFirstWrite
            let evidence: [String: JSONValue]
            switch effect.action {
            case .uploadMedia:
                let file = plan.draft.files.first { $0.id == effect.fileID }!
                guard let bytes = uploads.bytes[file.id] else { throw execution.malformed("The exact local upload snapshot is unavailable.") }
                prepared = .upload(file, bytes)
                evidence = ["file_sha256": .string(file.sha256), "media_type": .string(file.mediaType),
                    "library_id": .string(plan.draft.libraryID)]
            case .createPlacements:
                let target = plan.draft.targets.first { $0.id == effect.targetID }!
                guard let source = plan.placementSource(effect) else { throw execution.malformed("Placement source is not sealed.") }
                let assetID = try execution.placedAssetID(plan: plan, journal: journal, effect: effect)
                prepared = .placement(mediaType: source.mediaType, placementType: source.placementType, target, assetID)
                evidence = ["asset_id": .string(assetID), "media_type": .string(source.mediaType),
                    "target_id": .string(target.id), "localization_id": .string(target.localizationID),
                    "locale": .string(target.locale), "placement_group": .string(target.placementGroup),
                    "placement_type": .string(source.placementType)]
                try await execution.targetReady(plan: plan, target: target, journal: journal)
            case .orderPlacements:
                let target = plan.draft.targets.first { $0.id == effect.targetID }!
                guard try !plan.draft.reference.hasIndependentCreativeSlots(target: target, files: plan.draft.files) else {
                    throw OpsError(code: .interactionRequired, message: "This legacy plan asks to order independent single-asset creative slots. No ordering request was dispatched. Prepare independent_slots targets for new placements; an existing unresolved intent is observe-only.")
                }
                let ids = try execution.orderedIDs(plan: plan, journal: journal, target: target)
                prepared = .ordering(target, ids)
                evidence = ["target_id": .string(target.id), "ordered_placement_ids": .array(ids.map(JSONValue.string))]
                try await execution.targetReady(plan: plan, target: target, journal: journal)
            case .removePlacements:
                let target = plan.draft.targets.first { $0.id == effect.targetID }!
                guard let placementID = effect.placementID, let sealed = target.removals.first(where: { $0.id == placementID }) else {
                    throw execution.malformed("Removal is not an explicitly sealed baseline placement.")
                }
                prepared = .removal(target, sealed)
                evidence = AssetLibraryExecution.removalScope(target: target, placement: sealed)
                try await execution.removalReady(plan: plan, target: target, placement: sealed, journal: journal)
            case .deleteMedia:
                guard let asset = plan.draft.deletions?.first(where: { $0.id == effect.assetID }) else {
                    throw execution.malformed("Deletion is not an explicitly sealed library asset.")
                }
                prepared = .deletion(asset)
                evidence = try await execution.deletionReady(plan: plan, asset: asset)
            }
            // Writes to existing sealed resources persist their whole scope before
            // the write, so a lost response or process cannot strand it.
            let sealsScope = [.orderPlacements, .removePlacements, .deleteMedia].contains(effect.action)
            return (prepared, sealsScope ? evidence : [:], evidence)
        }

        func dispatch(_ effect: AssetLibraryEffect, _ prepared: PreparedFirstWrite, attempt: EffectAttempt<Run>) async throws {
            let client = execution.client
            switch prepared {
            case .upload(let file, let bytes):
                try attempt.gate()
                let reservation = try await attempt.send {
                    try await client.reserveAssetLibraryMedia(libraryID: plan.draft.libraryID,
                        mediaType: file.mediaType, category: file.category, fileName: file.fileName,
                        fileSize: file.fileSize, referenceName: "Pellar \(plan.planHash) \(file.id)")
                }
                guard reservation.type == execution.resourceType(file.mediaType), AssetLibraryPlan.validID(reservation.id),
                      reservation.attribute("fileName") == file.fileName,
                      AssetLibraryReference.integer(reservation.attributes?["fileSize"]) == file.fileSize,
                      reservation.attribute("category") == file.category else { throw execution.malformed("Media reservation does not identify the planned file.") }
                attempt.evidence["resource_id"] = .string(reservation.id)
                attempt.evidence["stage"] = .string("reserved")
                try attempt.recordProgress()
                let operations = try AppleUploadOperations.validated(.init(fileName: file.fileName,
                    fileSize: Int64(file.fileSize), operations: reservation.uploadOperations()), expectedSize: Int64(file.fileSize))
                for operation in operations {
                    try attempt.gate()
                    try await attempt.send {
                        let offset = try AppleUploadOperations.requiredInt(operation.offset, label: "offset")
                        let length = try AppleUploadOperations.requiredInt(operation.length, label: "length")
                        let response = try await execution.binaryTransport.upload(operation: operation,
                            bytes: bytes.subdata(in: Int(offset)..<Int(offset + length)))
                        guard (200...299).contains(response.statusCode) else { throw execution.malformed("Signed binary upload did not succeed.") }
                    }
                }
                attempt.evidence["bytes_sent"] = .int(file.fileSize)
                attempt.evidence["stage"] = .string("binary_uploaded")
                try attempt.recordProgress()
                try attempt.gate()
                _ = try await attempt.send { try await client.commitAssetLibraryMedia(id: reservation.id, mediaType: file.mediaType) }
                attempt.evidence["stage"] = .string("commit_returned")
                try attempt.recordProgress()
            case .placement(let mediaType, let placementType, let target, let assetID):
                try attempt.gate()
                let placement = try await attempt.send {
                    try await client.createAssetLibraryPlacement(assetID: assetID, mediaType: mediaType,
                        localizationID: target.localizationID, feature: target.feature, placementType: placementType, group: target.placementGroup)
                }
                guard placement.type == "appAssetLibraryPlacements", AssetLibraryPlan.validID(placement.id) else { throw execution.malformed("Placement create response is malformed.") }
                attempt.evidence["resource_id"] = .string(placement.id)
                attempt.evidence["stage"] = .string("placement_created")
                try attempt.recordProgress()
            case .ordering(let target, let ids):
                try attempt.gate()
                let order = try await attempt.send {
                    try await client.orderAssetLibraryPlacements(localizationID: target.localizationID,
                        feature: target.feature, group: target.placementGroup, placementIDs: ids)
                }
                guard order.type == "appAssetLibraryPlacementOrderingRequests", AssetLibraryPlan.validID(order.id) else { throw execution.malformed("Ordering response is malformed.") }
                attempt.evidence["resource_id"] = .string(order.id)
                attempt.evidence["stage"] = .string("ordering_returned")
                try attempt.recordProgress()
            case .removal(_, let placement):
                try attempt.gate()
                try await attempt.send { try await client.deleteAssetLibraryPlacement(id: placement.id) }
                attempt.evidence["resource_id"] = .string(placement.id)
                attempt.evidence["stage"] = .string("delete_returned")
                try attempt.recordProgress()
            case .deletion(let asset):
                try attempt.gate()
                try await attempt.send { try await client.deleteAssetLibraryMedia(id: asset.id, mediaType: asset.mediaType) }
                attempt.evidence["resource_id"] = .string(asset.id)
                attempt.evidence["stage"] = .string("delete_returned")
                try attempt.recordProgress()
            }
        }

        func observe(_ effect: AssetLibraryEffect, evidence: [String: JSONValue], journal: AssetLibraryJournal) async throws -> [String: JSONValue]? {
            try await execution.observe(plan: plan, effect: effect, evidence: evidence, journal: journal)
        }

        func describeClosedAttempt(_ failure: OpsError) -> (message: String, details: [String: JSONValue]) {
            var details = ASCErrorDiagnostics.liveOutput(for: failure)
            var message = ASCErrorDiagnostics.message(for: failure)
            switch ASCWriteRejection(failure) {
            case .credentials?: message += " " + ASCWriteRejection.credentialRecovery
            case .conflict(let codes)?: message += " " + ASCWriteRejection.conflictRepair(codes: codes)
            default: details["retryAfterSeconds"] = failure.details?["retryAfterSeconds"]
            }
            return (message, details)
        }
        func annotateUnknown(_ evidence: inout [String: JSONValue], failure: OpsError, attempt: EffectAttempt<Run>) {
            evidence.merge(ASCErrorDiagnostics.evidence(for: failure)) { _, value in value }
        }
        func describeUnknown(_ failure: OpsError, prepared: PreparedFirstWrite, attempt: EffectAttempt<Run>) -> (message: String, details: [String: JSONValue]) {
            (ASCErrorDiagnostics.message(for: failure), ASCErrorDiagnostics.liveOutput(for: failure))
        }

        func verifyBeforeFinish() async throws {
            for target in plan.draft.targets where target.orderingPolicy == .independentSlots {
                _ = try await execution.verifiedIndependentPlacements(plan: plan, target: target, journal: try store.load(plan: plan))
            }
        }
        let finishedEvidence: [String: JSONValue] = ["processing_and_placement_observation": "matched", "store_visibility": "not_verified"]
    }

    private func verifiedIndependentPlacements(plan: AssetLibraryPlan, target: AssetLibraryPlan.Target,
        journal: AssetLibraryJournal) async throws -> [String] {
        guard try plan.draft.reference.hasIndependentCreativeSlots(target: target, files: plan.draft.files) else {
            throw malformed("Independent slot proof is missing.")
        }
        try await preflight(plan: plan)
        try await targetReady(plan: plan, target: target, journal: journal)
        let expected = try orderedIDs(plan: plan, journal: journal, target: target)
        let (placements, paging) = try await client.listAssetLibraryTargetPlacements(localizationID: target.localizationID,
            feature: target.feature, group: target.placementGroup, limit: 1000)
        let ids = placements.map(\.id)
        guard !paging.hasMore, ids.count == expected.count, Set(ids).count == ids.count, Set(ids) == Set(expected) else {
            throw malformed("Independent slot membership differs from the sealed plan.")
        }
        for placement in placements {
            guard try placementIdentity(placement, plan: plan, target: target, journal: journal), Self.placementReady(placement) else {
                throw malformed("Independent slot identity or processing state changed.")
            }
        }
        return ids
    }
    private func independentOrderingResolution(plan: AssetLibraryPlan, effect: AssetLibraryEffect,
        evidence: [String: JSONValue], journal: AssetLibraryJournal) async throws -> [String: JSONValue]? {
        guard let target = plan.draft.targets.first(where: { $0.id == effect.targetID }),
              try plan.draft.reference.hasIndependentCreativeSlots(target: target, files: plan.draft.files) else { return nil }
        let expected = try orderedIDs(plan: plan, journal: journal, target: target)
        guard evidence["target_id"] == .string(target.id), evidence["ordered_placement_ids"] == .array(expected.map(JSONValue.string)) else { return nil }
        let observed = try await verifiedIndependentPlacements(plan: plan, target: target, journal: journal)
        return ["reason": "independent_single_asset_slots", "observation": "membership_matched", "target_id": .string(target.id),
            "ordered_placement_ids": .array(expected.map(JSONValue.string)), "observed_placement_ids": .array(observed.map(JSONValue.string)),
            "reference_sha256": .string(try CanonicalJSON.sha256(of: plan.draft.reference)), "processing_observation": "ready",
            "ordering_request_success_verified": false, "recovery_write_attempt_count": 0,
            "observed_at": .string(ISO8601DateFormatter().string(from: now())), "store_visibility": "not_verified"]
    }
    private func preflight(plan: AssetLibraryPlan) async throws {
        try plan.validate()
        try await libraryIdentity(plan: plan)
        let refs = try await client.assetLibraryReferenceData(referenceID: plan.draft.reference.id)
        guard refs.count == 1, refs[0].type == "appAssetLibraryRefData", refs[0].snapshot == plan.draft.reference else {
            throw OpsError(code: .interactionRequired, message: "Dynamic media requirements changed; prepare a new plan before writing.")
        }
        // Before any write of this plan, every existing asset it still has to
        // place is this library's, unchanged and processed. The spec was
        // checked against the target's display class when the plan was sealed
        // and the reference is unchanged, so the spec still fits.
        for asset in plan.draft.assets ?? [] {
            try await libraryAssetReady(plan: plan, asset: asset)
        }
    }
    static let readyAssetStates: Set<String> = ["COMPLETE", "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW",
        "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "APPROVED"]
    /// The exact sealed asset: same resource, name, size, category and spec,
    /// listed in this plan's library, and in a processed state.
    @discardableResult
    private func libraryAsset(plan: AssetLibraryPlan, asset: AssetLibraryPlan.LibraryAsset) async throws -> ASCAssetLibraryResource {
        let media = try await client.getAssetLibraryMedia(id: asset.id, mediaType: asset.mediaType)
        guard media.id == asset.id, media.type == resourceType(asset.mediaType),
              media.attribute("fileName") == asset.fileName,
              AssetLibraryReference.integer(media.attributes?["fileSize"]) == asset.fileSize,
              media.attribute("category") == asset.category, media.attribute("specId") == asset.specID else {
            throw OpsError(code: .interactionRequired, message: "Library asset \(asset.id) no longer matches its sealed identity; nothing was written.")
        }
        var cursor: String?, member = false
        repeat {
            let page = try await client.listAssetLibraryMedia(libraryID: plan.draft.libraryID, mediaType: asset.mediaType,
                limit: 200, cursor: cursor)
            member = member || page.items.contains { $0.id == asset.id }
            cursor = page.pagination.hasMore ? page.pagination.nextCursor : nil
            if page.pagination.hasMore, cursor == nil { throw malformed("Library media listing could not be completed.") }
        } while cursor != nil && !member
        guard member else {
            throw OpsError(code: .interactionRequired, message: "Asset \(asset.id) is not in this app's library; nothing was written.")
        }
        return media
    }
    private func libraryAssetReady(plan: AssetLibraryPlan, asset: AssetLibraryPlan.LibraryAsset) async throws {
        let media = try await libraryAsset(plan: plan, asset: asset)
        guard Self.readyAssetStates.contains(media.attribute("state") ?? "") else {
            throw OpsError(code: .interactionRequired, message: "Library asset \(asset.id) is not processed (state \(media.attribute("state") ?? "absent")); nothing was written.")
        }
    }
    /// Before a deletion intent: the exact asset, in this library, with zero
    /// placements across every page the placements listing returns. The
    /// count and page total are sealed into the intent.
    private func deletionReady(plan: AssetLibraryPlan, asset: AssetLibraryPlan.LibraryAsset) async throws -> [String: JSONValue] {
        let media = try await libraryAsset(plan: plan, asset: asset)
        var cursor: String?, pages = 0, count = 0
        repeat {
            let page = try await client.listAssetLibraryPlacements(assetID: asset.id, mediaType: asset.mediaType, limit: 200, cursor: cursor)
            pages += 1; count += page.items.count
            cursor = page.pagination.hasMore ? page.pagination.nextCursor : nil
            if page.pagination.hasMore, cursor == nil { throw malformed("Asset placement listing could not be completed.") }
        } while cursor != nil
        guard count == 0 else {
            throw OpsError(code: .interactionRequired, message: "Asset \(asset.id) still has \(count) placement(s); nothing was deleted.")
        }
        var evidence = AssetLibraryPlan.deletionScope(asset)
        evidence["placement_count"] = .int(0)
        evidence["placement_pages"] = .int(pages)
        evidence["library_member"] = .bool(true)
        evidence["asset_state"] = media.attributes?["state"] ?? .null
        evidence["placements_observed_at"] = .string(ISO8601DateFormatter().string(from: now()))
        return evidence
    }
    private func libraryIdentity(plan: AssetLibraryPlan) async throws {
        let library = try await client.getAssetLibrary(appID: plan.draft.appID)
        guard library.type == "appAssetLibraries", library.id == plan.draft.libraryID else { throw malformed("Library does not belong to this exact app.") }
    }
    private func preparePendingFiles(plan: AssetLibraryPlan, journal: AssetLibraryJournal) async throws -> [String: Data] {
        var result: [String: Data] = [:], batchBytes = 0
        for file in plan.draft.files {
            guard let effect = plan.effects.first(where: { $0.action == .uploadMedia && $0.fileID == file.id }),
                  journal.completed(effect.id) == nil, journal.intent(effect.id) == nil else { continue }
            let inspected = try await AssetLibraryPreparation.prepare(reference: plan.draft.reference,
                selection: file.selection, mediaType: file.mediaType, category: file.category, specID: file.specID, paths: [file.path])[0]
            guard inspected.metadata == file.metadata, inspected.sha256 == file.sha256,
                  inspected.fileSize == file.fileSize, inspected.fileName == file.fileName else {
                throw OpsError(code: .integrityError, message: "Prepared media properties do not match the sealed plan.")
            }
            let bytes = try AssetLibraryPreparation.sealedBytes(file: file)
            batchBytes += bytes.count
            guard batchBytes <= AssetLibraryPreparation.maximumBatchBytes else {
                throw OpsError(code: .configurationError, message: "Material execution batch exceeds the local 512 MiB bound.")
            }
            result[file.id] = bytes
        }
        return result
    }
    private func targetReady(plan: AssetLibraryPlan, target: AssetLibraryPlan.Target,
        journal: AssetLibraryJournal) async throws {
        try await parentReady(plan: plan, target: target)
        let (all, paging) = try await client.listAssetLibraryTargetPlacements(localizationID: target.localizationID,
            feature: target.feature, limit: 1000)
        guard !paging.hasMore, Set(all.map(\.id)).count == all.count else { throw malformed("Complete unique parent placement inventory is required.") }
        let current = all.filter { $0.attribute("placementGroup") == target.placementGroup }
        let expected = expectedGroup(plan: plan, target: target, journal: journal)
        guard Set(current.map(\.id)) == expected else {
            throw OpsError(code: .interactionRequired, message: "Target baseline drifted; no unreviewed placement may be reordered.")
        }
        for placement in current {
            guard try placementIdentity(placement, plan: plan, target: target, journal: journal),
                  Self.placementReady(placement) else { throw malformed("Existing placement identity/state changed.") }
        }
        // groupIds enumerate groups to which each per-group limit applies.
        // They are not one shared cross-group quota.
        try validateLiveCounts(plan: plan, target: target, inventory: all, journal: journal)
    }
    /// The live group as this journal expects it: sealed baseline, minus
    /// completed explicit removals, plus completed new placements.
    private func expectedGroup(plan: AssetLibraryPlan, target: AssetLibraryPlan.Target, journal: AssetLibraryJournal) -> Set<String> {
        var expected = Set(target.baseline.map(\.id))
        for completed in journal.events where completed.kind == .completed {
            guard let effect = plan.effects.first(where: { $0.id == completed.effectID }), effect.targetID == target.id else { continue }
            if effect.action == .createPlacements, case .string(let id)? = completed.evidence["resource_id"] { expected.insert(id) }
            if effect.action == .removePlacements, let id = effect.placementID { expected.remove(id) }
        }
        return expected
    }
    static func removalScope(target: AssetLibraryPlan.Target, placement: AssetLibraryPlan.ExistingPlacement) -> [String: JSONValue] {
        ["target_id": .string(target.id), "placement_id": .string(placement.id), "asset_id": .string(placement.assetID),
         "localization_id": .string(target.localizationID), "placement_group": .string(target.placementGroup)]
    }
    /// Before a removal intent: the parent is still editable, the exact group
    /// equals the sealed baseline minus completed removals, the placement is
    /// still present with its sealed identity, and every witness group is
    /// unchanged. Any drift stops before intent, so nothing is written.
    private func removalReady(plan: AssetLibraryPlan, target: AssetLibraryPlan.Target,
        placement: AssetLibraryPlan.ExistingPlacement, journal: AssetLibraryJournal) async throws {
        try await parentReady(plan: plan, target: target)
        let (all, paging) = try await client.listAssetLibraryTargetPlacements(localizationID: target.localizationID,
            feature: target.feature, limit: 1000)
        guard !paging.hasMore, Set(all.map(\.id)).count == all.count else { throw malformed("Complete unique parent placement inventory is required.") }
        let current = all.filter { $0.attribute("placementGroup") == target.placementGroup }
        guard Set(current.map(\.id)) == expectedGroup(plan: plan, target: target, journal: journal),
              current.contains(where: { $0.id == placement.id }) else {
            throw OpsError(code: .interactionRequired, message: "Target group drifted from its sealed baseline; nothing was removed.")
        }
        for item in current {
            guard try placementIdentity(item, plan: plan, target: target, journal: journal) else {
                throw OpsError(code: .interactionRequired, message: "A sealed baseline placement changed identity; nothing was removed.")
            }
        }
        try await witnessesAreLivePreviousVersion(plan: plan, target: target)
        guard try await witnessesUnchanged(target) else {
            throw OpsError(code: .interactionRequired, message: "A witness localization's placements differ from the sealed plan; nothing was removed.")
        }
    }
    /// An unchanged list only protects customers if it is the page they see:
    /// each witness must be this app's same-locale localization on a released
    /// App Store version other than the one being edited.
    private func witnessesAreLivePreviousVersion(plan: AssetLibraryPlan, target: AssetLibraryPlan.Target) async throws {
        guard target.feature == "APP_STORE_VERSIONS" else {
            throw OpsError(code: .interactionRequired, message: "Removal witnesses are only defined for App Store version pages; nothing was removed.")
        }
        let targetVersion = try await client.assetLibraryLocalization(id: target.localizationID).relationshipID("appStoreVersion")
        for witness in target.witnesses ?? [] {
            let localization = try await client.assetLibraryLocalization(id: witness.localizationID)
            guard localization.type == "appStoreVersionLocalizations", localization.id == witness.localizationID,
                  localization.attribute("locale") == target.locale,
                  let versionID = localization.relationshipID("appStoreVersion"), AssetLibraryPlan.validID(versionID),
                  versionID != targetVersion else {
                throw OpsError(code: .interactionRequired, message: "A witness is not a same-locale localization of another App Store version; nothing was removed.")
            }
            let version = try await client.assetLibraryVersion(id: versionID)
            guard version.type == "appStoreVersions", version.id == versionID,
                  version.relationshipID("app") == plan.draft.appID, Self.released(version) else {
                throw OpsError(code: .interactionRequired, message: "A witness must belong to this app's released App Store version; nothing was removed.")
            }
        }
    }
    /// `appVersionState` is authoritative and legacy `appStoreState` is the
    /// fallback when it is absent. When both are present they must agree, so
    /// neither field can quietly override the other; with neither, it is false.
    static func versionState(_ version: ASCAssetLibraryResource, current: String, legacy: String) -> Bool {
        let now = version.attribute("appVersionState"), old = version.attribute("appStoreState")
        guard now != nil || old != nil else { return false }
        return (now == nil || now == current) && (old == nil || old == legacy)
    }
    static func editable(_ version: ASCAssetLibraryResource) -> Bool {
        versionState(version, current: "PREPARE_FOR_SUBMISSION", legacy: "PREPARE_FOR_SUBMISSION")
    }
    static func released(_ version: ASCAssetLibraryResource) -> Bool {
        versionState(version, current: "READY_FOR_DISTRIBUTION", legacy: "READY_FOR_SALE")
    }
    private func witnessesUnchanged(_ target: AssetLibraryPlan.Target) async throws -> Bool {
        for witness in target.witnesses ?? [] {
            let (items, paging) = try await client.listAssetLibraryTargetPlacements(localizationID: witness.localizationID,
                feature: witness.feature, group: witness.placementGroup, limit: 1000)
            guard !paging.hasMore else { return false }
            let observed = items.map { item -> AssetLibraryPlan.ExistingPlacement? in
                guard let media = item.attribute("mediaType"), let type = item.attribute("placementType"),
                      item.attribute("placementGroup") == witness.placementGroup,
                      let asset = item.relationshipID(media == "IMAGE" ? "image" : "video") else { return nil }
                return .init(id: item.id, assetID: asset, mediaType: media, placementType: type)
            }
            guard observed == witness.placements.map(Optional.some) else { return false }
        }
        return true
    }
    /// The parent must be this app's exact editable localization. Each feature
    /// has its own chain; all three end in a `PREPARE_FOR_SUBMISSION` parent
    /// that names `plan.draft.appID`.
    private func parentReady(plan: AssetLibraryPlan, target: AssetLibraryPlan.Target) async throws {
        let editable = "PREPARE_FOR_SUBMISSION"
        switch try AssetLibraryParent.require(target.feature) {
        case .appStoreVersionLocalization:
            let localization = try await client.assetLibraryLocalization(id: target.localizationID)
            guard let versionID = localization.relationshipID("appStoreVersion"), AssetLibraryPlan.validID(versionID) else {
                throw malformed("Localization has no exact version relationship.")
            }
            let version = try await client.assetLibraryVersion(id: versionID)
            guard localization.type == "appStoreVersionLocalizations", localization.id == target.localizationID,
                  localization.attribute("locale") == target.locale, version.type == "appStoreVersions",
                  version.id == versionID, version.relationshipID("app") == plan.draft.appID,
                  Self.editable(version) else {
                throw OpsError(code: .interactionRequired, message: "Placement parent must be this app's exact editable PREPARE_FOR_SUBMISSION version localization.")
            }
        case .customProductPageLocalization:
            let localization = try await client.customProductPageLocalization(id: target.localizationID)
            guard let versionID = localization.relationshipID("appCustomProductPageVersion"), AssetLibraryPlan.validID(versionID) else {
                throw malformed("Custom product page localization has no exact version relationship.")
            }
            let version = try await client.customProductPageVersion(id: versionID)
            guard let pageID = version.relationshipID("appCustomProductPage"), AssetLibraryPlan.validID(pageID) else {
                throw malformed("Custom product page version has no exact page relationship.")
            }
            let page = try await client.customProductPage(id: pageID)
            guard localization.type == "appCustomProductPageLocalizations", localization.id == target.localizationID,
                  localization.attribute("locale") == target.locale,
                  version.type == "appCustomProductPageVersions", version.id == versionID, version.attribute("state") == editable,
                  page.type == "appCustomProductPages", page.id == pageID, page.relationshipID("app") == plan.draft.appID else {
                throw OpsError(code: .interactionRequired, message: "Placement parent must be this app's exact editable PREPARE_FOR_SUBMISSION custom product page localization.")
            }
        case .retentionMessageVersion:
            let version = try await client.retentionResource("retentionMessageVersions", id: target.localizationID, include: "retentionMessage")
            guard version.type == "retentionMessageVersions", version.id == target.localizationID,
                  version.attribute("state") == editable, let messageID = version.relationshipID("retentionMessage") else {
                throw OpsError(code: .interactionRequired, message: "Retention image parent must be an editable version.")
            }
            let messages = try await client.retentionMessages(appID: plan.draft.appID)
            guard messages.contains(where: { $0.type == "retentionMessages" && $0.id == messageID }) else {
                throw OpsError(code: .interactionRequired, message: "Retention image parent belongs to another app.")
            }
        case .experimentTreatmentLocalization:
            let localization = try await client.experimentTreatmentLocalization(id: target.localizationID)
            guard let treatmentID = localization.relationshipID("appStoreVersionExperimentTreatment"), AssetLibraryPlan.validID(treatmentID) else {
                throw malformed("Treatment localization has no exact treatment relationship.")
            }
            let treatment = try await client.experimentTreatment(id: treatmentID)
            guard let experimentID = treatment.relationshipID("appStoreVersionExperimentV2"), AssetLibraryPlan.validID(experimentID) else {
                throw malformed("Treatment has no exact v2 experiment relationship.")
            }
            let experiment = try await client.experimentV2(id: experimentID)
            guard localization.type == "appStoreVersionExperimentTreatmentLocalizations", localization.id == target.localizationID,
                  localization.attribute("locale") == target.locale,
                  treatment.type == "appStoreVersionExperimentTreatments", treatment.id == treatmentID,
                  experiment.type == "appStoreVersionExperiments", experiment.id == experimentID,
                  experiment.attribute("state") == editable, experiment.relationshipID("app") == plan.draft.appID else {
                throw OpsError(code: .interactionRequired, message: "Placement parent must be this app's exact editable PREPARE_FOR_SUBMISSION experiment treatment localization.")
            }
        }
    }
    private func validateLiveCounts(plan: AssetLibraryPlan, target: AssetLibraryPlan.Target,
        inventory: [ASCAssetLibraryResource], journal: AssetLibraryJournal) throws {
        let features = AssetLibraryReference.objects(plan.draft.reference.attributes["features"])
        guard let feature = features.first(where: { AssetLibraryReference.string($0["featureId"]) == target.feature }) else { throw malformed("Feature limit policy is unavailable.") }
        for policy in AssetLibraryReference.objects(feature["placementPolicies"]) {
          let type = AssetLibraryReference.string(policy["placementType"])
          for limit in AssetLibraryReference.objects(policy["groupLimits"]) where AssetLibraryReference.strings(limit["groupIds"]).contains(target.placementGroup) {
            let observed = inventory.filter { $0.attribute("placementGroup") == target.placementGroup && $0.attribute("placementType") == type }.count
            let remaining = plan.effects.filter { effect in
                guard effect.action == .createPlacements, journal.completed(effect.id) == nil,
                      let planned = plan.draft.targets.first(where: { $0.id == effect.targetID }) else { return false }
                return planned.localizationID == target.localizationID && planned.feature == target.feature
                    && plan.placementSource(effect)?.placementType == type && planned.placementGroup == target.placementGroup
            }.count
            guard let maximum = AssetLibraryReference.integer(limit["maxCount"]), observed + remaining <= maximum else {
                throw OpsError(code: .interactionRequired, message: "Existing plus planned placements exceed this group's dynamic per-type limit.")
            }
          }
        }
    }
    private func observe(plan: AssetLibraryPlan, effect: AssetLibraryEffect,
        evidence: [String: JSONValue], journal: AssetLibraryJournal) async throws -> [String: JSONValue]? {
        var result = evidence
        switch effect.action {
        case .uploadMedia:
            guard case .string(let id)? = evidence["resource_id"], AssetLibraryPlan.validID(id) else { return nil }
            let file = plan.draft.files.first { $0.id == effect.fileID }!
            guard evidence["bytes_sent"] == .int(file.fileSize) else { return nil }
            let media = try await client.getAssetLibraryMedia(id: id, mediaType: file.mediaType)
            guard media.id == id, media.type == resourceType(file.mediaType),
                  media.attribute("fileName") == file.fileName, media.attribute("category") == file.category,
                  AssetLibraryReference.integer(media.attributes?["fileSize"]) == file.fileSize,
                  media.attribute("specId") == file.specID else { return nil }
            if ["FAILED", "REJECTED", "ARCHIVED"].contains(media.attribute("state") ?? "") { throw malformed("Material processing or review rejected the exact recorded asset.") }
            guard ["COMPLETE", "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "APPROVED"].contains(media.attribute("state") ?? "") else { return nil }
            result["spec_id"] = .string(file.specID)
            result["asset_state"] = media.attributes?["state"]
            result["remote_binary_equality"] = .string("not_available")
        case .createPlacements:
            guard case .string(let id)? = evidence["resource_id"], AssetLibraryPlan.validID(id),
                  let source = plan.placementSource(effect) else { return nil }
            let target = plan.draft.targets.first { $0.id == effect.targetID }!
            let placement = try await client.getAssetLibraryPlacement(id: id)
            let assetID = try placedAssetID(plan: plan, journal: journal, effect: effect)
            guard placement.id == id, placement.type == "appAssetLibraryPlacements",
                  placement.attribute("mediaType") == source.mediaType,
                  placement.attribute("placementType") == source.placementType,
                  placement.attribute("placementGroup") == target.placementGroup,
                  placement.relationshipID(source.mediaType == "IMAGE" ? "image" : "video") == assetID,
                  placement.relationshipID(parentKey(target)) == target.localizationID,
                  Self.placementReady(placement) else { return nil }
            result["placement_state"] = placement.attributes?["state"]
        case .removePlacements:
            let target = plan.draft.targets.first { $0.id == effect.targetID }!
            guard let placementID = effect.placementID, let sealed = target.removals.first(where: { $0.id == placementID }) else { return nil }
            for (key, value) in Self.removalScope(target: target, placement: sealed) where evidence[key] != value { return nil }
            // Absent by exact 404, gone from the complete group, the rest of
            // the group exactly as expected, the library asset still present,
            // and every witness unchanged. Anything else stays unknown.
            if try await client.assetLibraryPlacementIfPresent(id: sealed.id) != nil { return nil }
            let (items, paging) = try await client.listAssetLibraryTargetPlacements(localizationID: target.localizationID,
                feature: target.feature, group: target.placementGroup, limit: 1000)
            var remaining = expectedGroup(plan: plan, target: target, journal: journal)
            remaining.remove(sealed.id)
            guard !paging.hasMore, items.count == remaining.count, Set(items.map(\.id)) == remaining else { return nil }
            let asset = try await client.getAssetLibraryMedia(id: sealed.assetID, mediaType: sealed.mediaType)
            guard asset.id == sealed.assetID, asset.type == resourceType(sealed.mediaType) else { return nil }
            guard try await witnessesUnchanged(target) else { return nil }
            result["placement_absent"] = .bool(true)
            result["asset_present"] = .bool(true)
            result["asset_state"] = asset.attributes?["state"] ?? .null
            result["witness_unchanged"] = .bool(true)
        case .deleteMedia:
            guard let asset = plan.draft.deletions?.first(where: { $0.id == effect.assetID }) else { return nil }
            for (key, value) in AssetLibraryPlan.deletionScope(asset) where evidence[key] != value { return nil }
            // Done only by an exact 404 on the sealed asset. A present asset,
            // or any other status, leaves the deletion unknown.
            guard try await client.assetLibraryMediaIfPresent(id: asset.id, mediaType: asset.mediaType) == nil else { return nil }
            result["asset_absent"] = .bool(true)
        case .orderPlacements:
            let target = plan.draft.targets.first { $0.id == effect.targetID }!
            let expected = try orderedIDs(plan: plan, journal: journal, target: target)
            guard expected.count == target.order.count, Set(expected).count == expected.count,
                  expected.allSatisfy(AssetLibraryPlan.validID) else { return nil }
            let history = journal.events.filter { $0.effectID == effect.id && $0.attemptID == journal.intent(effect.id)?.attemptID }
            for event in history {
                if let recorded = event.evidence["target_id"], recorded != .string(target.id) { return nil }
                if let recorded = event.evidence["ordered_placement_ids"], recorded != .array(expected.map(JSONValue.string)) { return nil }
            }
            if evidence["target_id"] == nil, evidence["ordered_placement_ids"] == nil {
                // An intent may record only the grant. Such a bare
                // original intent has one deterministic scope from the sealed
                // plan and preceding completions, never from this later list.
                guard history.count == 1, history[0].kind == .intent else { return nil }
                result["target_id"] = .string(target.id)
                result["ordered_placement_ids"] = .array(expected.map(JSONValue.string))
            } else {
                guard evidence["target_id"] == .string(target.id),
                      evidence["ordered_placement_ids"] == .array(expected.map(JSONValue.string)) else { return nil }
            }
            let (placements, paging) = try await client.listAssetLibraryTargetPlacements(localizationID: target.localizationID,
                feature: target.feature, group: target.placementGroup, limit: 1000)
            let observedIDs = placements.map(\.id)
            guard !paging.hasMore, placements.count == expected.count,
                  Set(observedIDs).count == placements.count, observedIDs == expected else { return nil }
            for placement in placements {
                guard try placementIdentity(placement, plan: plan, target: target, journal: journal),
                      Self.placementReady(placement) else { return nil }
            }
        }
        result["observation"] = .string("matched")
        result["processing_observation"] = .string("ready")
        result["observed_at"] = .string(ISO8601DateFormatter().string(from: now()))
        result["store_visibility"] = .string("not_verified")
        return result
    }
    /// The asset a create effect places: the sealed existing asset, or the
    /// completed upload of its file.
    private func placedAssetID(plan: AssetLibraryPlan, journal: AssetLibraryJournal, effect: AssetLibraryEffect) throws -> String {
        if let assetID = effect.assetID { return assetID }
        return try uploadedID(plan: plan, journal: journal, fileID: effect.fileID ?? "")
    }
    private func uploadedID(plan: AssetLibraryPlan, journal: AssetLibraryJournal, fileID: String) throws -> String {
        guard let effect = plan.effects.first(where: { $0.action == .uploadMedia && $0.fileID == fileID }),
              case .string(let id)? = journal.completed(effect.id)?.evidence["resource_id"] else { throw malformed("Exact uploaded asset ID is not sealed.") }
        return id
    }
    private func placementIdentity(_ placement: ASCAssetLibraryResource, plan: AssetLibraryPlan,
        target: AssetLibraryPlan.Target, journal: AssetLibraryJournal) throws -> Bool {
        let media: String, asset: String, type: String
        if let baseline = target.baseline.first(where: { $0.id == placement.id }) {
            media = baseline.mediaType; asset = baseline.assetID; type = baseline.placementType
        } else {
            guard let completed = journal.events.last(where: { event in
                event.kind == .completed && event.evidence["resource_id"] == .string(placement.id)
                    && plan.effects.contains(where: { $0.id == event.effectID && $0.action == .createPlacements && $0.targetID == target.id })
            }) else { return false }
            guard let effect = plan.effects.first(where: { $0.id == completed.effectID && $0.action == .createPlacements && $0.targetID == target.id }),
                  let source = plan.placementSource(effect) else { return false }
            media = source.mediaType; asset = try placedAssetID(plan: plan, journal: journal, effect: effect); type = source.placementType
        }
        return placement.type == "appAssetLibraryPlacements"
            && placement.attribute("mediaType") == media && placement.attribute("placementType") == type
            && placement.attribute("placementGroup") == target.placementGroup
            && placement.relationshipID(media == "IMAGE" ? "image" : "video") == asset
            && placement.relationshipID(parentKey(target)) == target.localizationID
    }
    private func orderedIDs(plan: AssetLibraryPlan, journal: AssetLibraryJournal, target: AssetLibraryPlan.Target) throws -> [String] {
        try target.order.map { member in
            if let id = member.placementID { return id }
            guard let effect = plan.placementEffect(for: member, target: target),
                  case .string(let id)? = journal.completed(effect.id)?.evidence["resource_id"] else { throw malformed("Exact created placement ID is not sealed.") }
            return id
        }
    }
    private func parentKey(_ target: AssetLibraryPlan.Target) -> String {
        // validateDraft already rejected any other feature.
        AssetLibraryParent(feature: target.feature)?.relationshipKey ?? "unsupportedParent"
    }
    static func placementReady(_ placement: ASCAssetLibraryResource) -> Bool {
        // ACTIVE is outside Apple's published enum, but App Store Connect
        // returns it for version-localization placements.
        ["ACTIVE", "PARENT_PREPARE_FOR_SUBMISSION", "PARENT_READY_FOR_REVIEW", "PARENT_WAITING_FOR_REVIEW", "PARENT_IN_REVIEW", "PARENT_APPROVED"].contains(placement.attribute("state") ?? "")
    }
    private func resourceType(_ type: String) -> String { type == "IMAGE" ? "appAssetLibraryImages" : "appAssetLibraryVideos" }
    private func malformed(_ message: String) -> OpsError { .init(code: .integrityError, message: message) }
}
