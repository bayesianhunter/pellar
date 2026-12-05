import PellarASC
import PellarCore
import Foundation
import Darwin

/// The destructive App Store screenshot replacement boundary.
///
/// A screenshot set cannot be updated in place: its old assets are deleted
/// before new reservations are created. This component therefore does all
/// local byte sealing and all target-shape discovery before its first remote
/// mutation. The upload consumes the sealed bytes directly, rather than
/// reopening the mutable path that supplied the plan digest.
struct AppStoreScreenshotSync: Sendable {
    private static let readBackAttempts = 10
    private static let readBackDelaySeconds = 3.0

    private let client: any AppStoreASCClienting
    private let binaryTransport: any BuildUploadBinaryTransporting
    private let sleepSeconds: @Sendable (Double) async -> Void
    private let now: @Sendable () -> Date

    init(
        client: any AppStoreASCClienting,
        binaryTransport: any BuildUploadBinaryTransporting,
        sleepSeconds: @escaping @Sendable (Double) async -> Void,
        now: @escaping @Sendable () -> Date
    ) {
        self.client = client
        self.binaryTransport = binaryTransport
        self.sleepSeconds = sleepSeconds
        self.now = now
    }

    func observe(
        plan: ReleasePlan, versionID: String, context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        let prepared: [PreparedIntent]
        do {
            prepared = try prepare(plan.appStore.screenshots)
        } catch {
            // The engine may only apply after a definitive `not_satisfied`.
            // A missing or changed local file is neither a remote absence nor
            // permission to delete an existing listing.
            return .init(
                state: .unknown, confidence: .unknown,
                message: "Screenshot source prerequisites are unavailable or no longer match the sealed plan.",
                recoverySuggestion: "Restore the exact sealed screenshot files, then observe again; no App Store change was attempted."
            )
        }
        let targets = try await resolveTargets(for: prepared, versionID: versionID)
        if !targets.allSatisfy(matches) {
            if targets.allSatisfy({ matches($0) || processing($0) }), targets.contains(where: processing) {
                return .init(state: .waiting, confidence: .eventuallyConsistent, message: "App Store Connect is processing the planned screenshots.",
                             retryAfterSeconds: 3)
            }
            let original = ["screenshot_targets": JSONValue.array(targets.map(snapshot)),
                            ReleaseEvidenceKey.appStoreVersionID: .string(versionID)]
            guard let attempt = context.attemptID else {
                return .init(state: .notSatisfied, confidence: .definitive, evidence: original)
            }
            if let delay = RetryDeadline(.epoch, in: context.attemptEvidence)?.remainingSeconds(at: now()) {
                return .init(state: .waiting, confidence: .eventuallyConsistent, retryAfterSeconds: delay)
            }
            guard let dispatch = context.attemptEvidence["_ops_dispatch_id"],
                  context.attemptEvidence["screenshot_dispatch"] == dispatch,
                  mayFinish(targets, versionID: versionID, context: context) else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "Compare the sealed locale, display type, ordered asset checksums and delivery states with the exact screenshot sets. A partially modified set cannot be replaced again.")
            }
            let proof = ["remaining_screenshot_targets": JSONValue.array(targets.filter { !matches($0) }.map(snapshot))]
            return .init(state: .notSatisfied, confidence: .definitive, evidence: proof,
                         recoveryProof: .init(attemptID: attempt, evidence: proof))
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: evidence(
            plan: plan, versionID: versionID
        ))
    }

    func apply(plan: ReleasePlan, versionID: String, context: ReleaseObservationContext) async -> ReleaseStepApplication {
        let prepared: [PreparedIntent]
        do {
            prepared = try prepare(plan.appStore.screenshots)
        } catch {
            if context.attemptEvidence["screenshot_touched_through"] != nil {
                return .init(state: .unknown, evidence: preservedCheckpoint(context),
                             recoverySuggestion: "Restore the sealed screenshot sources before re-observing the original attempt.")
            }
            return .init(
                state: .failed,
                message: "Screenshot source prerequisites could not be sealed before any App Store change was attempted."
            )
        }

        let targets: [ResolvedTarget]
        do {
            // Fetch every locale, device class, and existing asset before any
            // delete. A late missing locale or duplicate set must leave all
            // existing storefront images untouched.
            targets = try await resolveTargets(for: prepared, versionID: versionID)
        } catch {
            if context.attemptEvidence["screenshot_touched_through"] != nil {
                return .init(state: .unknown, evidence: preservedCheckpoint(context),
                             recoverySuggestion: "Re-observe the original screenshot targets after the read succeeds.")
            }
            return .init(
                state: .failed,
                message: "Screenshot target preflight could not resolve every planned locale and display type; no App Store change was attempted."
            )
        }

        if case .object(let baseline)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
           (baseline[ReleaseEvidenceKey.appStoreVersionID] != .string(versionID)
            || (context.attemptEvidence["screenshot_touched_through"] != nil
                ? !mayFinish(targets, versionID: versionID, context: context)
                : baseline["screenshot_targets"] != .array(targets.map(snapshot)))) {
            return .init(state: .unknown, recoverySuggestion: "Reconcile changed screenshot targets before dispatch.")
        }
        var checkpoint: [String: JSONValue] = context.attemptEvidence.filter { $0.key.hasPrefix("screenshot_") }
        var attemptedRemoteMutation = false
        var acceptedMutation = context.attemptEvidence["screenshot_touched_through"] != nil
        var mutationPhase = ""
        do {
            for (index, target) in targets.enumerated() where !matches(target) {
                let continuing = checkpoint["screenshot_retry_safe"] == true
                    && checkpoint["screenshot_touched_through"] == .int(index)
                if !continuing {
                    checkpoint["screenshot_progress_before"] = snapshot(target)
                    checkpoint["screenshot_removed"] = .array([])
                    checkpoint["screenshot_finished"] = .array([])
                    checkpoint["screenshot_created_set"] = .null
                    checkpoint["screenshot_pending"] = .null
                }
                checkpoint["screenshot_touched_through"] = .int(index)
                checkpoint["screenshot_dispatch"] = context.attemptEvidence["_ops_dispatch_id"]
                var removed = jsonArray(checkpoint["screenshot_removed"])
                var finished = jsonArray(checkpoint["screenshot_finished"])
                let setID: String
                if let existing = target.existingSet {
                    setID = existing.id
                    let finishedIDs = Set(finished.compactMap { value -> String? in
                        guard case .array(let fields) = value, case .string(let id)? = fields.first else { return nil }
                        return id
                    })
                    let pendingID: String?
                    if case .object(let pending)? = checkpoint["screenshot_pending"], case .string(let id)? = pending["id"] {
                        pendingID = id
                    } else { pendingID = nil }
                    for asset in existing.assets where !finishedIDs.contains(asset.id) && asset.id != pendingID {
                        attemptedRemoteMutation = true
                        mutationPhase = "delete"
                        checkpoint["screenshot_retry_safe"] = false
                        try await client.deleteAppScreenshot(id: asset.id)
                        acceptedMutation = true
                        removed.append(.string(asset.id))
                        checkpoint["screenshot_removed"] = .array(removed)
                    }
                } else {
                    attemptedRemoteMutation = true
                    mutationPhase = "create"
                    checkpoint["screenshot_retry_safe"] = false
                    setID = try await client.createAppScreenshotSet(
                        localizationID: target.localizationID,
                        screenshotDisplayType: target.intent.displayType
                    ).id
                    acceptedMutation = true
                    checkpoint["screenshot_created_set"] = .string(setID)
                }

                if case .object(let pending)? = checkpoint["screenshot_pending"],
                   case .string(let id)? = pending["id"], finished.count < target.intent.files.count {
                    let file = target.intent.files[finished.count]
                    let reservation = try await client.getAppScreenshot(id: id)
                    guard reservation.id == id, reservation.attributes?.fileName == file.fileName,
                          reservation.attributes?.fileSize == file.size else {
                        return .init(state: .unknown, evidence: checkpoint, recoverySuggestion: "Inspect the exact reserved screenshot before continuing.")
                    }
                    if pending["uploaded"] != true {
                        let operations = try AppleUploadOperations.validated(.init(fileName: reservation.attributes?.fileName,
                            fileSize: reservation.attributes?.fileSize, operations: reservation.attributes?.uploadOperations ?? []), expectedSize: file.size)
                        guard operations.allSatisfy({ $0.method == "PUT" }) else {
                            return .init(state: .unknown, evidence: checkpoint, recoverySuggestion: "Inspect the exact screenshot upload descriptors.")
                        }
                        mutationPhase = "upload"
                        attemptedRemoteMutation = true
                        checkpoint["screenshot_retry_safe"] = false
                        checkpoint["screenshot_upload_put_only"] = true
                        try await upload(operations: operations, bytes: file.bytes)
                        checkpoint["screenshot_pending"] = .object(["id": .string(id), "uploaded": true])
                    }
                    mutationPhase = "commit"
                    attemptedRemoteMutation = true
                    checkpoint["screenshot_retry_safe"] = false
                    _ = try await client.commitAppScreenshot(id: id, sourceFileChecksum: file.sourceFileChecksum)
                    finished.append(.array([.string(id), .string(file.fileName), .string("COMPLETE"), .string(file.sourceFileChecksum)]))
                    checkpoint["screenshot_finished"] = .array(finished)
                    checkpoint["screenshot_pending"] = .null
                }
                for file in target.intent.files.dropFirst(finished.count) {
                    attemptedRemoteMutation = true
                    mutationPhase = "reserve"
                    checkpoint["screenshot_retry_safe"] = false
                    let reservation = try await client.reserveAppScreenshot(
                        setID: setID, fileName: file.fileName, fileSize: file.size
                    )
                    acceptedMutation = true
                    checkpoint["screenshot_pending"] = .object(["id": .string(reservation.id), "uploaded": false])
                    mutationPhase = "upload"
                    let operations = try AppleUploadOperations.validated(
                        .init(
                            fileName: reservation.attributes?.fileName,
                            fileSize: reservation.attributes?.fileSize,
                            operations: reservation.attributes?.uploadOperations ?? []
                        ),
                        expectedSize: file.size
                    )
                    checkpoint["screenshot_upload_put_only"] = .bool(operations.allSatisfy { $0.method == "PUT" })
                    attemptedRemoteMutation = true
                    try await upload(operations: operations, bytes: file.bytes)
                    checkpoint["screenshot_pending"] = .object(["id": .string(reservation.id), "uploaded": true])
                    attemptedRemoteMutation = true
                    mutationPhase = "commit"
                    _ = try await client.commitAppScreenshot(
                        id: reservation.id, sourceFileChecksum: file.sourceFileChecksum
                    )
                    finished.append(.array([.string(reservation.id), .string(file.fileName), .string("COMPLETE"), .string(file.sourceFileChecksum)]))
                    checkpoint["screenshot_finished"] = .array(finished)
                    checkpoint["screenshot_pending"] = .null
                }
            }

            for attempt in 0..<Self.readBackAttempts {
                if try await matches(prepared: prepared, versionID: versionID) {
                    return .init(state: .accepted, evidence: evidence(plan: plan, versionID: versionID))
                }
                if attempt < Self.readBackAttempts - 1 {
                    await sleepSeconds(Self.readBackDelaySeconds)
                }
            }
            return .init(
                state: .unknown,
                evidence: checkpoint,
                message: "Screenshots were changed but did not read back as the planned COMPLETE set within \(Self.readBackAttempts) attempts.",
                recoverySuggestion: "Observe the exact App Store screenshot sets before resuming; do not repeat the replacement blindly."
            )
        } catch {
            if let delay = ReleaseRateLimit.delay(error) {
                if !acceptedMutation { return .init(state: .deferred, retryAfterSeconds: delay) }
                checkpoint.merge(RetryDeadline(seconds: delay, after: now()).evidence(.epoch)) { _, new in new }
                if ["delete", "create", "reserve", "commit"].contains(mutationPhase)
                    || (mutationPhase == "upload" && checkpoint["screenshot_upload_put_only"] == true) {
                    checkpoint["screenshot_retry_safe"] = true
                }
            }
            if attemptedRemoteMutation {
                return .init(
                    state: .unknown,
                    evidence: checkpoint,
                    message: "Screenshot sync encountered an error after a remote mutation was attempted; one or more screenshot sets may be partially changed.",
                    recoverySuggestion: "Observe the exact App Store screenshot sets before resuming; do not repeat the replacement blindly."
                )
            }
            return .init(
                state: .failed,
                message: "Screenshot sync failed before any remote mutation was attempted."
            )
        }
    }

    private struct PreparedFile: Sendable {
        let fileName: String
        let size: Int64
        let bytes: Data
        let sourceFileChecksum: String
    }

    private struct PreparedIntent: Sendable {
        let locale: String
        let displayType: String
        let files: [PreparedFile]
    }

    private struct RemoteSet: Sendable {
        let id: String
        let assets: [ASCAppStoreAssetResource]
    }

    private struct ResolvedTarget: Sendable {
        let intent: PreparedIntent
        let localizationID: String
        let existingSet: RemoteSet?
    }

    private func prepare(
        _ intents: [ReleasePlan.AppStoreIntent.ScreenshotSet]
    ) throws -> [PreparedIntent] {
        guard !intents.isEmpty else {
            throw ReleasePlanValidationError(issues: ["The plan carries no screenshots to sync"])
        }
        var targets = Set<String>()
        var preparedByteCount = 0
        return try intents.map { intent in
            guard !intent.locale.isEmpty, !intent.displayType.isEmpty,
                  targets.insert("\(intent.locale)/\(intent.displayType)").inserted,
                  (1...10).contains(intent.files.count)
            else {
                throw ReleasePlanValidationError(issues: [
                    "Screenshot targets must be non-empty, unique by locale/display type, and contain one to ten files"
                ])
            }
            var names = Set<String>()
            let files = try intent.files.map { file -> PreparedFile in
                guard !file.fileName.isEmpty, names.insert(file.fileName).inserted else {
                    throw ReleasePlanValidationError(issues: [
                        "Screenshot file names must be non-empty and unique within each set"
                    ])
                }
                let bytes = try AppStoreScreenshotInputs.snapshot(path: file.path, sha256: file.sha256)
                preparedByteCount += bytes.count
                guard preparedByteCount <= AppStoreScreenshotInputs.maximumPreparedBatchBytes else {
                    throw ReleasePlanValidationError(issues: ["Screenshot batch exceeds the 512 MiB snapshot limit"])
                }
                return .init(
                    fileName: file.fileName, size: Int64(bytes.count), bytes: bytes,
                    sourceFileChecksum: AppStoreScreenshotChecksum.of(data: bytes)
                )
            }
            return .init(locale: intent.locale, displayType: intent.displayType, files: files)
        }
    }

    /// Opens the plan path exactly once. The resulting bounded byte snapshot
    /// supplies both plan checksums and every PUT range, eliminating the
    /// hash-then-reopen race without retaining a pathname for the upload.
    private func resolveTargets(
        for intents: [PreparedIntent], versionID: String
    ) async throws -> [ResolvedTarget] {
        let rows = try await client.listAppStoreVersionLocalizations(versionID: versionID)
        var localizations: [String: String] = [:]
        for row in rows {
            guard let locale = row.attributes?.locale else { continue }
            guard localizations[locale] == nil else {
                throw ReleasePlanValidationError(issues: [
                    "Locale \(locale) resolved to more than one localization row; refusing to guess"
                ])
            }
            localizations[locale] = row.id
        }

        var setsByLocalization: [String: [ASCAppStoreAssetSetResource]] = [:]
        var resolved: [ResolvedTarget] = []
        resolved.reserveCapacity(intents.count)
        for intent in intents {
            guard let localizationID = localizations[intent.locale] else {
                throw ReleasePlanValidationError(issues: [
                    "Locale \(intent.locale) has no localization row to attach screenshots to"
                ])
            }
            let sets: [ASCAppStoreAssetSetResource]
            if let cached = setsByLocalization[localizationID] {
                sets = cached
            } else {
                let loaded = try await client.listAppScreenshotSets(localizationID: localizationID)
                setsByLocalization[localizationID] = loaded
                sets = loaded
            }
            let matching = sets.filter { $0.attributes?.screenshotDisplayType == intent.displayType }
            guard matching.count <= 1 else {
                throw ReleasePlanValidationError(issues: [
                    "\(intent.locale)/\(intent.displayType) resolved to \(matching.count) screenshot sets; refusing to guess"
                ])
            }
            let existing: RemoteSet?
            if let set = matching.first {
                existing = .init(
                    id: set.id, assets: try await client.listAppScreenshots(setID: set.id)
                )
            } else {
                existing = nil
            }
            resolved.append(.init(intent: intent, localizationID: localizationID, existingSet: existing))
        }
        return resolved
    }

    private func matches(prepared: [PreparedIntent], versionID: String) async throws -> Bool {
        let targets = try await resolveTargets(for: prepared, versionID: versionID)
        return targets.allSatisfy(matches)
    }

    private func matches(_ target: ResolvedTarget) -> Bool {
        guard let remote = target.existingSet, remote.assets.count == target.intent.files.count else { return false }
        return zip(remote.assets, target.intent.files).allSatisfy { asset, file in
            asset.attributes?.fileName == file.fileName && asset.attributes?.assetDeliveryState?.state == "COMPLETE"
                && asset.attributes?.sourceFileChecksum == file.sourceFileChecksum
        }
    }

    private func processing(_ target: ResolvedTarget) -> Bool {
        guard let remote = target.existingSet, remote.assets.count == target.intent.files.count else { return false }
        return zip(remote.assets, target.intent.files).allSatisfy { asset, file in
            guard asset.attributes?.fileName == file.fileName else { return false }
            let checksum = asset.attributes?.sourceFileChecksum
            switch asset.attributes?.assetDeliveryState?.state {
            case "COMPLETE": return checksum == file.sourceFileChecksum
            case "UPLOAD_COMPLETE", "PROCESSING": return checksum == nil || checksum == file.sourceFileChecksum
            default: return false
            }
        }
    }

    private func snapshot(_ target: ResolvedTarget) -> JSONValue {
        .object(["localization": .string(target.localizationID), "display": .string(target.intent.displayType),
                 "set": target.existingSet.map { .string($0.id) } ?? .null,
                 "assets": .array((target.existingSet?.assets ?? []).map { asset in
                    .array([.string(asset.id), asset.attributes?.fileName.map(JSONValue.string) ?? .null,
                            asset.attributes?.assetDeliveryState?.state.map(JSONValue.string) ?? .null,
                            asset.attributes?.sourceFileChecksum.map(JSONValue.string) ?? .null])
                 })])
    }

    private func mayFinish(_ targets: [ResolvedTarget], versionID: String, context: ReleaseObservationContext) -> Bool {
        guard case .int(let index)? = context.attemptEvidence["screenshot_touched_through"], targets.indices.contains(index),
              case .object(let before)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
              before[ReleaseEvidenceKey.appStoreVersionID] == .string(versionID),
              case .array(let snapshots)? = before["screenshot_targets"], snapshots.count == targets.count else { return false }
        return targets.enumerated().allSatisfy { offset, target in
            matches(target) || (offset > index && snapshots[offset] == snapshot(target))
                || (offset == index && partialTargetMatches(target, baseline: snapshots[offset], evidence: context.attemptEvidence))
        }
    }

    private func jsonArray(_ value: JSONValue?) -> [JSONValue] {
        guard case .array(let items)? = value else { return [] }
        return items
    }

    private func preservedCheckpoint(_ context: ReleaseObservationContext) -> [String: JSONValue] {
        var evidence = context.attemptEvidence.filter { $0.key.hasPrefix("screenshot_") }
        evidence["screenshot_dispatch"] = context.attemptEvidence["_ops_dispatch_id"]
        return evidence
    }

    private func partialTargetMatches(_ target: ResolvedTarget, baseline: JSONValue,
                                      evidence: [String: JSONValue]) -> Bool {
        guard evidence["screenshot_retry_safe"] == true,
              evidence["screenshot_progress_before"] == baseline,
              case .object(var expected) = baseline,
              case .array(let originals)? = expected["assets"],
              case .array(let removed)? = evidence["screenshot_removed"],
              case .array(let finished)? = evidence["screenshot_finished"],
              finished.count <= target.intent.files.count else { return false }
        let originalIDs = originals.compactMap { value -> JSONValue? in
            guard case .array(let fields) = value else { return nil }; return fields.first
        }
        guard originalIDs.count == originals.count, removed.enumerated().allSatisfy({ offset, item in !removed.prefix(offset).contains(item) }),
              removed.allSatisfy({ originalIDs.contains($0) }) else { return false }
        for (entry, file) in zip(finished, target.intent.files) {
            guard case .array(let fields) = entry, fields.count == 4,
                  fields[1] == .string(file.fileName), fields[2] == "COMPLETE",
                  fields[3] == .string(file.sourceFileChecksum) else { return false }
        }
        if let created = evidence["screenshot_created_set"], created != .null {
            guard expected["set"] == .null, case .string = created else { return false }
            expected["set"] = created
        }
        var expectedAssets = originals.filter { value in
            guard case .array(let fields) = value, let id = fields.first else { return false }
            return !removed.contains(id)
        } + finished
        if case .object(let pending)? = evidence["screenshot_pending"],
           case .string(let id)? = pending["id"], finished.count < target.intent.files.count {
            let file = target.intent.files[finished.count]
            guard let asset = target.existingSet?.assets.last, asset.id == id,
                  asset.attributes?.fileName == file.fileName,
                  ["", "AWAITING_UPLOAD", "UPLOAD_COMPLETE", "PROCESSING"].contains(asset.attributes?.assetDeliveryState?.state ?? ""),
                  asset.attributes?.sourceFileChecksum == nil || asset.attributes?.sourceFileChecksum == file.sourceFileChecksum,
                  case .object(let actual) = snapshot(target), case .array(let actualAssets)? = actual["assets"],
                  let pendingSnapshot = actualAssets.last else { return false }
            expectedAssets.append(pendingSnapshot)
        } else if evidence["screenshot_pending"] != .null { return false }
        expected["assets"] = .array(expectedAssets)
        return .object(expected) == snapshot(target)
    }

    private func upload(operations: [ASCUploadOperation], bytes: Data) async throws {
        for operation in operations {
            let offset = try AppleUploadOperations.requiredInt(operation.offset, label: "offset")
            let length = try AppleUploadOperations.requiredInt(operation.length, label: "length")
            let (end, overflow) = offset.addingReportingOverflow(length)
            guard !overflow, offset >= 0, end <= Int64(bytes.count),
                  offset <= Int64(Int.max), length <= Int64(Int.max)
            else {
                throw ReleasePlanValidationError(issues: ["Apple upload operation range exceeds the prepared screenshot"])
            }
            let lower = Int(offset)
            let upper = Int(end)
            _ = try await binaryTransport.upload(operation: operation, bytes: Data(bytes[lower..<upper]))
        }
    }

    private func evidence(plan: ReleasePlan, versionID: String) -> [String: JSONValue] {
        [
            ReleaseEvidenceKey.appStoreVersionID: .string(versionID),
            "planned_screenshot_hash": .string(
                (try? CanonicalJSON.sha256(of: plan.appStore.screenshots)) ?? ""
            ),
            "screenshot_observation": .string("matched"),
            "screenshot_delivery_state": .string("all_complete"),
        ]
    }
}
