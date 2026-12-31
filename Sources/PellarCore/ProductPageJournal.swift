import Foundation

public struct ProductPageJournal: SequencedEffectJournal {
    public static let startedSchema = "pellar/product-pages/1.0.0"
    public let events: [EffectJournalEvent]
    /// Progress recorded after intent but before the attempt's first write is
    /// dispatched; only these may precede a zero-effect closure.
    public static let preDispatchStages: Set<String> = ["known_submission", "existing_draft_adopted", "patch_dispatching", "icon_patch_dispatching", "distribution_dispatching"]
    public func pending(plan: ProductPagePlan) -> ProductPageEffect? { plan.effects.first { completed($0.id) == nil } }
    /// An open intent: its write may be in flight, dispatched with a lost
    /// response, or cut off by a crash. Cancel is terminal, so cancelling now
    /// would leave whatever ASC did unrecordable; reconcile first.
    public func hasUnresolvedWrite(plan: ProductPagePlan) -> Bool {
        guard let effect = pending(plan: plan) else { return false }
        return intent(effect.id) != nil
    }
    public func status(plan: ProductPagePlan) -> String {
        if cancelled { return "cancelled" }
        if finished { return "complete" }
        guard let effect = pending(plan: plan) else { return "ready_to_finish" }
        return pendingStatus(effect.id)
    }
    /// Exact ID produced by a completed earlier operation.
    public func produced(_ kind: ProductPagePlan.ResourceKind, by operationID: String, plan: ProductPagePlan) -> String? {
        guard let effect = plan.effects.first(where: { $0.operationID == operationID }),
              case .string(let id)? = completed(effect.id)?.evidence[kind.evidenceKey] else { return nil }
        return id
    }
}

/// What one local product-pages run recorded or sealed about a review
/// submission, so a draft is only adopted from the run that left it behind.
public struct ReviewDraftReference: Equatable, Sendable {
    public let runID: String
    public let operation: ProductPagePlan.Operation
    /// The exact page version or experiment a store-page submit targets.
    public let target: String?
    /// The referencing effect's state: `complete`, `unknown` (an attempt
    /// whose submit was never sent or was definitively refused),
    /// `submit_unknown` (whether a submit PATCH took effect is unproven),
    /// `open` (an intent with no recorded outcome: in flight or
    /// crash-left), `rate_limited` or `awaiting_authorization`.
    public let status: String
    public let terminal: Bool
    public init(runID: String, operation: ProductPagePlan.Operation, target: String?, status: String, terminal: Bool) {
        self.runID = runID; self.operation = operation; self.target = target; self.status = status; self.terminal = terminal
    }
}

extension ProductPageJournal {
    /// Adoptable actions start false, set true before sending submit, and reset false only on definitive refusal.
    /// An unknown event without an explicit false leaves the submit unproven and blocks adoption.
    public static let submitDispatched = "submit_dispatched"

    /// Every operation of this run that sealed or recorded `submissionID`.
    public func draftReferences(plan: ProductPagePlan, submissionID: String) -> [ReviewDraftReference] {
        let id = JSONValue.string(submissionID)
        let recorded = Set(events.filter { $0.evidence["submission_id"] == id }.compactMap(\.effectID))
        let terminal = cancelled || finished
        return plan.draft.operations.compactMap { op in
            guard let effect = plan.effects.first(where: { $0.operationID == op.id }) else { return nil }
            let sealed = op.submissionID == submissionID || op.retentionReview?.submissionID == submissionID
                || op.productReview?.snapshot.recoverySubmissionID == submissionID
            guard sealed || recorded.contains(effect.id) else { return nil }
            return .init(runID: runID, operation: op, target: storePageTarget(op, plan: plan), status: effectStatus(effect.id), terminal: terminal)
        }
    }
    private func effectStatus(_ effectID: String) -> String {
        if completed(effectID) != nil { return "complete" }
        guard let intent = intent(effectID) else { return pendingStatus(effectID) }
        guard let unknown = events.last(where: { $0.effectID == effectID && $0.attemptID == intent.attemptID && $0.kind == .unknown }) else { return "open" }
        return unknown.evidence[Self.submitDispatched] == .bool(false) ? "unknown" : "submit_unknown"
    }
    private func storePageTarget(_ op: ProductPagePlan.Operation, plan: ProductPagePlan) -> String? {
        switch op.action {
        case .submitPageVersion:
            return op.version?.id ?? op.version?.operation.flatMap { produced(.pageVersion, by: $0, plan: plan) }
        case .submitExperiment:
            return op.experiment?.id ?? op.experiment?.operation.flatMap { produced(.experiment, by: $0, plan: plan) }
        default: return nil
        }
    }
}

public struct ProductPageJournalStore: Sendable {
    public let url: URL
    private let file: EffectLedgerFile
    public init(url: URL, fileSystem: any ReleaseJournalFileSystem = LocalReleaseJournalFileSystem(
        maximumReadBytes: 16 * 1_024 * 1_024, requiresPrivateOwnership: true)) {
        self.url = url
        file = .init(url: url, fileSystem: fileSystem, format: .init(schemaVersion: ProductPageJournal.startedSchema,
            maximumBytes: 16 * 1_024 * 1_024, startedEvidenceIsExact: false, scansSecrets: true, requiresCanonicalLines: false),
            errors: .itemized("Product page journal"))
    }
    public func start(plan: ProductPagePlan, runID: String = UUID().uuidString.lowercased(), at: Date) throws -> ProductPageJournal {
        try plan.validate()
        return try file.start(planHash: plan.planHash, runID: runID, at: at) { try decode($0, plan: plan) }
    }
    public func load(plan: ProductPagePlan) throws -> ProductPageJournal {
        try file.load { try decode($0, plan: plan) }
    }
    @discardableResult
    public func append(plan: ProductPagePlan, expectedHead: String, at: Date,
        kind: EffectJournalEvent.Kind, effectID: String? = nil, attemptID: String? = nil,
        evidence: [String: JSONValue] = [:]) throws -> ProductPageJournal {
        try file.append(expectedHead: expectedHead, planHash: plan.planHash, at: at, kind: kind, effectID: effectID,
            attemptID: attemptID, evidence: evidence) { try decode($0, plan: plan) }
    }
    private func decode(_ bytes: Data, plan: ProductPagePlan) throws -> ProductPageJournal {
        try plan.validate()
        var active: EffectJournalEvent?
        var activeIndex: Int?
        var complete = Set<String>(), closedAttempts = Set<String>()
        let events = try file.decode(bytes, planHash: plan.planHash) { event, prior in
            let index = prior.count
            switch event.kind {
            case .started:
                guard index == 0, event.effectID == nil, event.attemptID == nil else { throw invalidTransition() }
            case .intent:
                guard active == nil, let effect = plan.effects.first(where: { !complete.contains($0.id) }),
                      event.effectID == effect.id, let attempt = event.attemptID,
                      UUID(uuidString: attempt)?.uuidString.lowercased() == attempt, !closedAttempts.contains(attempt),
                      case .string(let grant)? = event.evidence["authorization_id"], !grant.isEmpty,
                      case .string(let digest)? = event.evidence["authorization_sha256"], AssetLibraryPlan.validSHA(digest),
                      !prior.contains(where: { $0.kind == .abortedNoWrite && $0.effectID == effect.id
                          && $0.evidence["authorization_id"] == .string(grant) }) else { throw invalidTransition() }
                active = event; activeIndex = index
            case .orderingNotApplicable, .httpRejected: throw invalidTransition()
            case .abortedNoWrite:
                guard let intent = active, let intentIndex = activeIndex,
                      prior[(intentIndex + 1)...].allSatisfy({ $0.kind == .progress && $0.attemptID == intent.attemptID
                          && ProductPageJournal.preDispatchStages.contains(Self.stage($0)) }),
                      event.effectID == intent.effectID, event.attemptID == intent.attemptID,
                      event.evidence["authorization_id"] == intent.evidence["authorization_id"],
                      event.evidence["authorization_sha256"] == intent.evidence["authorization_sha256"],
                      ZeroWriteClosure.valid(event.evidence, preDispatchFailure: true) else { throw invalidTransition() }
                closedAttempts.insert(intent.attemptID!); active = nil; activeIndex = nil
            case .progress, .unknown, .completed:
                guard let intent = active, event.effectID == intent.effectID, event.attemptID == intent.attemptID else { throw invalidTransition() }
                if let effect = plan.effects.first(where: { $0.id == event.effectID }),
                   let op = plan.operation(effect.operationID), op.action == .submitLibraryAssets {
                    if let submission = event.evidence["submission_id"] {
                        guard case .string(let id) = submission, AssetLibraryPlan.validID(id),
                              submission == event.evidence["resource_id"] else { throw invalidTransition() }
                        for previousEvent in prior where previousEvent.attemptID == event.attemptID {
                            if let recorded = previousEvent.evidence["submission_id"], recorded != submission { throw invalidTransition() }
                        }
                    }
                    if let raw = event.evidence["asset_item_ids"] {
                        guard case .object(let ids) = raw,
                              Set(ids.keys).isSubset(of: Set((op.reviewAssets ?? []).map { $0.mediaType + ":" + $0.id })),
                              Set(ids.values.compactMap { if case .string(let id) = $0 { return id }; return nil }).count == ids.count,
                              ids.values.allSatisfy({ if case .string(let id) = $0 { return AssetLibraryPlan.validID(id) }; return false }) else {
                            throw invalidTransition()
                        }
                        for previousEvent in prior where previousEvent.attemptID == event.attemptID {
                            if case .object(let priorIDs)? = previousEvent.evidence["asset_item_ids"],
                               !priorIDs.allSatisfy({ ids[$0.key] == $0.value }) { throw invalidTransition() }
                        }
                    }
                    if event.kind == .completed {
                        guard event.evidence["submission_id"] != nil,
                              case .object(let ids)? = event.evidence["asset_item_ids"], ids.count == op.reviewAssets?.count,
                              case .string(let state)? = event.evidence["submission_state"],
                              ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"].contains(state) else {
                            throw invalidTransition()
                        }
                    }
                }
                if event.kind == .progress {
                    guard case .string(let id)? = event.evidence["resource_id"], AssetLibraryPlan.validID(id) else { throw invalidTransition() }
                    // A recorded correlation can never be swapped for another.
                    let recorded = prior.last(where: { $0.kind == .progress && $0.effectID == event.effectID
                        && $0.attemptID == event.attemptID && $0.evidence["resource_id"] != nil })
                    if let recorded, recorded.evidence["resource_id"] != event.evidence["resource_id"] { throw invalidTransition() }
                }
                if let effect = plan.effects.first(where: { $0.id == event.effectID }),
                   plan.operation(effect.operationID)?.action == .submitRetentionMessage {
                    for key in ["submission_id", "item_id"] {
                        if let value = event.evidence[key] {
                            guard case .string(let id) = value, AssetLibraryPlan.validID(id) else { throw invalidTransition() }
                            for previous in prior where previous.attemptID == event.attemptID {
                                if let recorded = previous.evidence[key], recorded != value { throw invalidTransition() }
                            }
                        }
                    }
                    if event.kind == .completed {
                        guard event.evidence["submission_id"] == event.evidence["resource_id"], event.evidence["item_id"] != nil,
                              case .string(let state)? = event.evidence["submission_state"],
                              ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"].contains(state) else { throw invalidTransition() }
                    }
                }
                if let effect = plan.effects.first(where: { $0.id == event.effectID }), let review = plan.operation(effect.operationID)?.productReview {
                    for key in ["submission_id", "item_id", "target_key"] {
                        if let value = event.evidence[key] {
                            guard case .string(let id) = value, !id.isEmpty else { throw invalidTransition() }
                            for earlier in prior where earlier.attemptID == event.attemptID {
                                if let old = earlier.evidence[key], old != value { throw invalidTransition() }
                            }
                        }
                    }
                    if event.kind == .completed {
                        guard case .string(let submission)? = event.evidence["submission_id"], AssetLibraryPlan.validID(submission),
                              event.evidence["approval_verified"] == .bool(false), event.evidence["sale_verified"] == .bool(false) else { throw invalidTransition() }
                        if review.phase == .addItem {
                            guard event.evidence["target_key"] == review.targetKey.map(JSONValue.string),
                                  event.evidence["item_id"] == event.evidence["resource_id"] else { throw invalidTransition() }
                        } else if event.evidence["submission_id"] != event.evidence["resource_id"] { throw invalidTransition() }
                        if review.phase == .submit {
                            guard case .string(let state)? = event.evidence["submission_state"], ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"].contains(state) else { throw invalidTransition() }
                        }
                    }
                }
                if let effect = plan.effects.first(where: { $0.id == event.effectID }), let screenshot = plan.operation(effect.operationID)?.reviewScreenshot, event.kind == .completed {
                    guard event.evidence["sha256"] == .string(screenshot.sha256), event.evidence["processing_state"] == .string("COMPLETE") else { throw invalidTransition() }
                }
                if event.kind == .completed {
                    guard let effect = plan.effects.first(where: { $0.id == event.effectID }),
                          let op = plan.operation(effect.operationID),
                          event.evidence["observation"] == .string("matched"),
                          case .string(let id)? = event.evidence["resource_id"], AssetLibraryPlan.validID(id),
                          let progress = prior.last(where: { $0.kind == .progress && $0.effectID == event.effectID
                              && $0.attemptID == event.attemptID && $0.evidence["resource_id"] != nil }),
                          progress.evidence["resource_id"] == event.evidence["resource_id"] else { throw invalidTransition() }
                    if let change = op.distribution {
                        guard id == change.target, let record = try event.evidence["distribution"].map(CanonicalJSON.data(for:)),
                              try change.completions(op.action).contains(where: { try CanonicalJSON.data(for: $0) == record })
                        else { throw invalidTransition() }
                    }
                    if let stop = op.stop {
                        // Journal timestamps drop subseconds while ASC may return a fractional end date.
                        guard id == op.experiment?.id, event.evidence["start_date"] == .string(stop.startDate),
                              event.evidence["signer_identity"] == stop.identity.json,
                              case .string(let state)? = event.evidence["experiment_state"],
                              let at = GrantWindow.timestamp(event.occurredAt),
                              stop.ended(state: state, endDate: event.evidence["end_date"], at: at.addingTimeInterval(1))
                        else { throw invalidTransition() }
                    }
                    if let icon = op.icon {
                        guard event.evidence["app_icon_name"] == .string(icon.name),
                              event.evidence["signer_identity"] == icon.identity.json,
                              case .object(let binaryCheck)? = event.evidence["icon_binary_check"],
                              binaryCheck["status"] == "notValidated"
                                || binaryCheck["status"] == "observed_in_published_build" else { throw invalidTransition() }
                    }
                    if let kind = op.action.produces {
                        guard case .string(let produced)? = event.evidence[kind.evidenceKey], AssetLibraryPlan.validID(produced) else { throw invalidTransition() }
                    }
                    if op.action == .createPage {
                        guard case .string(let version)? = event.evidence["version_id"], AssetLibraryPlan.validID(version) else { throw invalidTransition() }
                    }
                    complete.insert(effect.id); active = nil; activeIndex = nil
                }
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
    private func invalidTransition() -> OpsError { .init(code: .integrityError, message: "Product page journal effect transition or success evidence is invalid.") }
    private static func stage(_ event: EffectJournalEvent) -> String {
        if case .string(let stage)? = event.evidence["stage"] { return stage }
        return ""
    }
}

public enum ProductPageFiles {
    public static func readPlan(_ url: URL) throws -> ProductPagePlan {
        let bytes = try read(url)
        let object = try AssetLibraryFiles.object(bytes)
        try keys(object, ["draft", "planHash"])
        guard let draft = object["draft"] as? [String: Any] else { throw shape("draft must be an object.") }
        try draftShape(draft)
        let plan = try decode(ProductPagePlan.self, bytes)
        try plan.validate(); return plan
    }
    public static func readDraft(_ url: URL) throws -> ProductPagePlan.Draft {
        let bytes = try read(url)
        try draftShape(AssetLibraryFiles.object(bytes))
        let draft = try decode(ProductPagePlan.Draft.self, bytes)
        try ProductPagePlan.validateDraft(draft); return draft
    }
    public static func readAuthorization(_ url: URL) throws -> ProductPageAuthorization {
        let bytes = try read(url)
        let object = try AssetLibraryFiles.object(bytes)
        try keys(object, ["schemaVersion", "planHash", "runID", "entries"])
        for entry in (object["entries"] as? [[String: Any]]) ?? [] {
            try keys(entry, ["authorizationID", "action", "confirmationText", "authorizedAt", "expiresAt", "scopeSHA256"])
        }
        return try decode(ProductPageAuthorization.self, bytes)
    }
    public static func write<T: Encodable>(_ value: T, to url: URL) throws { try AssetLibraryFiles.write(value, to: url) }

    static func draftShape(_ value: [String: Any]) throws {
        try keys(value, ["schemaVersion", "createdAt", "appID", "operations"])
        guard let operations = value["operations"] as? [[String: Any]] else { throw shape("operations must be an array of objects.") }
        let allowed: Set<String> = ["id", "action", "name", "deepLink", "localizations", "page", "version", "localizationID",
            "experiment", "treatment", "locale", "promotionalText", "baselinePromotionalText", "platform", "trafficProportion",
            "libraryID", "reviewVersionID", "reviewAssets", "retentionReview", "productReview", "reviewScreenshot", "icon", "submissionID", "distribution", "stop"]
        for op in operations {
            try keys(op, allowed)
            if let distribution = op["distribution"] { try exactTypedShape(distribution, CPPChange.self) }
            if let icon = op["icon"] { try exactTypedShape(icon, PPOIconSelection.self) }
            if let stop = op["stop"] { try exactTypedShape(stop, PPOStopSelection.self) }
            if let review = op["productReview"] { try exactTypedShape(review, ProductReviewOperation.self) }
            if let screenshot = op["reviewScreenshot"] { try exactTypedShape(screenshot, ProductReviewScreenshot.self) }
            if let retention = op["retentionReview"] as? [String: Any] {
                try keys(retention, ["messageID", "versionID", "facts", "submissionID", "itemID"])
            }
            for asset in (op["reviewAssets"] as? [[String: Any]]) ?? [] {
                try keys(asset, ["id", "mediaType", "fileName", "fileSize", "category", "specID"])
            }
            for key in ["page", "version", "experiment", "treatment"] {
                if let ref = op[key] as? [String: Any] { try keys(ref, ["id", "operation"]) }
            }
            for copy in (op["localizations"] as? [[String: Any]]) ?? [] { try keys(copy, ["locale", "promotionalText"]) }
        }
    }
    private static func exactTypedShape<T: Codable>(_ value: Any, _ type: T.Type) throws {
        let data = try JSONSerialization.data(withJSONObject: value)
        let typed = try JSONDecoder().decode(type, from: data)
        guard try CanonicalJSON.value(from: data) == CanonicalJSON.value(from: CanonicalJSON.data(for: typed)) else {
            throw shape("Product review contains unsupported fields or noncanonical optional values.")
        }
    }
    private static func keys(_ value: [String: Any], _ allowed: Set<String>) throws {
        let unknown = Set(value.keys).subtracting(allowed)
        guard unknown.isEmpty else { throw shape("Unknown product page intent keys: \(unknown.sorted().joined(separator: ", ")).") }
    }
    private static func shape(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
    private static func read(_ url: URL) throws -> Data {
        do {
            guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: url.path,
                maximumBytes: 16 * 1_024 * 1_024, requiresPrivateOwnership: true, subject: "Product page artifact") else {
                throw OpsError(code: .configurationError, message: "Product page artifact is missing.")
            }
            try SecretScanner.rejectSecrets(in: bytes); return bytes
        } catch let error as OpsError { throw error }
        catch { throw OpsError(code: .configurationError, message: "Product page artifact must be bounded, private, regular and valid secret-free JSON.") }
    }
    private static func decode<T: Decodable>(_ type: T.Type, _ bytes: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: bytes) }
        catch { throw OpsError(code: .configurationError, message: "Product page artifact has missing or invalid typed fields.") }
    }
}
