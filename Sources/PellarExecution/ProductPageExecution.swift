import PellarASC
import PellarCore
import Foundation

/// Independent store-page execution. Preconditions are read before a durable
/// intent; any failure before the first dispatched write closes the attempt as
/// no-write. An existing intent is observe-only and never replays a POST/PATCH. Parent review screenshot uploads are isolated
/// from storefront screenshot placements, which belong to the asset lane.
public struct ProductPageExecution: Sendable {
    private let client: ASCClient
    private let productReviewPolicySHA256: String?
    private let productReviewIdentity: APICredentialIdentity?
    private let productReviewBinaryTransport: any BuildUploadBinaryTransporting
    private let now: @Sendable () -> Date
    private let sleep: @Sendable () async -> Void
    /// Review submission states that already hold or block a new submission.
    static let openSubmissionStates: Set<String> = ["READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "UNRESOLVED_ISSUES", "CANCELING", "COMPLETING"]
    static let submittedStates: Set<String> = ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"]
    static let editable = "PREPARE_FOR_SUBMISSION"
    /// The only experiment state from which a start is attempted. ACCEPTED is
    /// not assumed equivalent until it has been observed on real ASC.
    static let startable = "APPROVED"
    static let finishedExperimentStates: Set<String> = ["STOPPED", "COMPLETED", "REJECTED"]
    static func running(_ experiment: ASCAssetLibraryResource) -> Bool {
        present(experiment.attributes?["startDate"]) && !present(experiment.attributes?["endDate"])
            && !finishedExperimentStates.contains(experiment.attribute("state") ?? "")
    }

    public static func stopSelection(client: ASCClient, appID: String, experimentID: String,
        identity: APICredentialIdentity, projectID: String?, at now: Date) async throws -> PPOStopSelection {
        let experiment = try await client.experimentV2(id: experimentID)
        guard experiment.type == "appStoreVersionExperiments", experiment.id == experimentID,
              experiment.relationships?["app"]?["data"]?["type"] == "apps", experiment.relationshipID("app") == appID,
              experiment.attribute("state") == startable, running(experiment),
              let date = experiment.attribute("startDate"),
              let start = GrantWindow.timestamp(date), start <= now else {
            throw OpsError(code: .interactionRequired, message: "Only an approved running experiment on this app with a proven start date and no end date can be stopped.")
        }
        return .init(startDate: date, identity: identity, projectID: projectID)
    }

    /// Every local product-pages run that sealed or recorded a submission ID.
    /// Without it no review draft can be adopted.
    public typealias DraftLedger = @Sendable (String) throws -> [ReviewDraftReference]
    private let draftLedger: DraftLedger?

    public init(client: ASCClient, now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 3_000_000_000) },
        identity: APICredentialIdentity? = nil, projectPolicySHA256: String? = nil, binaryTransport: any BuildUploadBinaryTransporting = URLSessionBuildUploadBinaryTransport(),
        draftLedger: DraftLedger? = nil) {
        self.draftLedger = draftLedger
        self.productReviewPolicySHA256 = projectPolicySHA256
        self.productReviewIdentity = identity; self.productReviewBinaryTransport = binaryTransport
        self.client = client; self.now = now; self.sleep = sleep
    }

    /// Fully resolved inputs for the first write, sealed before intent.
    private struct Prepared {
        var parentID: String?
        var intentEvidence: [String: JSONValue] = [:]
        var submissionPlatform: String?
        /// An adopted never-submitted draft and, if already present, its exact target item.
        var adoptedSubmissionID: String?
        var adoptedItemID: String?
    }

    public func execute(plan: ProductPagePlan, store: ProductPageJournalStore,
        authorization: ProductPageAuthorization?, observeOnly: Bool) async throws -> ProductPageJournal {
        let journal = try store.load(plan: plan)
        for op in plan.draft.operations {
            let native = op.stop?.identity ?? op.icon?.identity ?? op.distribution?.before.identity
            if let expected = op.productReview?.snapshot.identity ?? op.reviewScreenshot?.identity ?? native, expected != productReviewIdentity {
                throw blocked("Native action signer identity does not match the sealed plan.")
            }
        }
        guard !journal.cancelled, !journal.finished else { return journal }
        let run = Run(execution: self, plan: plan, store: store, authorization: authorization)
        return try await EffectRunner(lane: run).run(from: journal, observeOnly: observeOnly)
    }

    /// Submits whose never-submitted draft a later plan may adopt.
    private static func adoptableSubmit(_ action: ProductPageAction) -> Bool {
        [.submitPageVersion, .submitExperiment, .submitLibraryAssets].contains(action)
    }

    private struct Run: EffectLane {
        let execution: ProductPageExecution
        let plan: ProductPagePlan
        let store: ProductPageJournalStore
        let authorization: ProductPageAuthorization?

        let text = EffectRunText(preparationChanged: "Store-page run changed during preparation; reconcile before any write.",
            actionChanged: "Store-page run changed during the action; its newer journal was preserved.",
            completionChanged: "Store-page run changed before completion.",
            gateFailed: "First store-page write gate failed.", closureUnrecorded: "Could not close the undispatched store-page attempt.",
            reloadAction: "reload_product_page_run", actionFailed: "Store-page action failed after its intent was recorded.",
            outcomeUnrecorded: "Could not record store-page outcome.", preDispatchFailed: "Store-page preparation failed before any write: ")
        func now() -> Date { execution.now() }
        func sleep() async { await execution.sleep() }
        func load() throws -> ProductPageJournal { try store.load(plan: plan) }
        func append(expectedHead: String, kind: EffectJournalEvent.Kind, effectID: String?, attemptID: String?,
            evidence: [String: JSONValue]) throws -> ProductPageJournal {
            try store.append(plan: plan, expectedHead: expectedHead, at: now(), kind: kind, effectID: effectID,
                attemptID: attemptID, evidence: evidence)
        }
        func pending(in journal: ProductPageJournal) -> ProductPageEffect? { journal.pending(plan: plan) }
        func isGranted(_ effect: ProductPageEffect) -> Bool {
            authorization?.entries.contains { $0.action == effect.action } ?? false
        }
        func authorize(_ effect: ProductPageEffect, journal: ProductPageJournal, requireIntent: Bool) throws -> [String: JSONValue] {
            guard let authorization else { throw OpsError(code: .authorizationError, message: "No store-page grant was supplied.") }
            let entry = try authorization.authorize(plan: plan, journal: journal, effect: effect, at: now(), requireIntent: requireIntent)
            return ["authorization_id": .string(entry.authorizationID), "authorization_sha256": .string(try CanonicalJSON.sha256(of: entry))]
        }

        func resolveOpenIntent(_ effect: ProductPageEffect, journal: ProductPageJournal) async throws
            -> (kind: EffectJournalEvent.Kind, evidence: [String: JSONValue])? {
            let op = plan.operation(effect.operationID)!
            return try await execution.observe(plan: plan, op: op, evidence: journal.evidence(effect.id), journal: journal).map { (.completed, $0) }
        }

        func prepare(_ effect: ProductPageEffect, journal: ProductPageJournal) async throws
            -> (prepared: Prepared, intentScope: [String: JSONValue], evidence: [String: JSONValue]) {
            try plan.validate()
            let op = plan.operation(effect.operationID)!
            let prepared = try await execution.prepare(plan: plan, op: op, journal: journal)
            try Task.checkCancellation()
            var evidence = prepared.intentEvidence
            if ProductPageExecution.adoptableSubmit(op.action) { evidence[ProductPageJournal.submitDispatched] = false }
            return (prepared, prepared.intentEvidence, evidence)
        }

        func dispatch(_ effect: ProductPageEffect, _ prepared: Prepared, attempt: EffectAttempt<Run>) async throws {
            let client = execution.client
            let op = plan.operation(effect.operationID)!
            func progress(_ id: String, stage: String) throws {
                attempt.evidence["resource_id"] = attempt.evidence["resource_id"] ?? .string(id)
                attempt.evidence["stage"] = .string(stage)
                try attempt.recordProgress()
            }
        switch op.action {
        case .submitProductVersions:
            let review = op.productReview!
            switch review.phase {
            case .createSubmission:
                try attempt.gate()
                let submission = try await attempt.send { try await client.createReviewSubmission(appID: plan.draft.appID, platform: review.snapshot.platform) }
                guard AssetLibraryPlan.validID(submission.id) else { throw execution.malformed("Product submission did not return a valid ID.") }
                attempt.evidence["submission_id"] = .string(submission.id)
                try progress(submission.id, stage: "submission_created")
            case .addItem:
                guard let key = review.targetKey, let submission = prepared.parentID else { throw execution.malformed("Missing review item binding.") }
                let itemID: String
                if let app = review.snapshot.appVersion, key == app.key {
                    try attempt.gate()
                    let item = try await attempt.send { try await client.createReviewSubmissionItem(submissionID: submission, appStoreVersionID: app.versionID) }
                    guard AssetLibraryPlan.validID(item.id) else { throw execution.malformed("The app review item has no valid ID.") }
                    itemID = item.id
                } else {
                    guard let target = review.snapshot.targets.first(where: { $0.key == key }) else { throw execution.malformed("Unknown product review item.") }
                    try attempt.gate()
                    let item = try await attempt.send { try await client.createProductReviewItem(submissionID: submission, target: target) }
                    try execution.expect(item, type: "reviewSubmissionItems")
                    itemID = item.id
                }
                attempt.evidence["item_id"] = .string(itemID); attempt.evidence["target_key"] = .string(key)
                try progress(itemID, stage: "item_created")
            case .submit:
                try attempt.gate(); try progress(prepared.parentID!, stage: "known_submission")
                let response = try await attempt.send { try await client.submitReviewSubmission(id: prepared.parentID!) }
                guard response.id == prepared.parentID! else { throw execution.malformed("Submitted response identifies another draft.") }
                try progress(prepared.parentID!, stage: "submitted_patched")
            }
        case .uploadProductReviewScreenshot:
            try await ProductReviewScreenshotWorkflow.upload(client: client, input: op.reviewScreenshot!, transport: execution.productReviewBinaryTransport,
                beforeWrite: { try attempt.gate() }, send: { write in try await attempt.send(write) }, progress: { fields in
                    attempt.evidence.merge(fields) { _, new in new }
                    try attempt.recordProgress()
                })
        case .createPage:
            try attempt.gate()
            let page = try await attempt.send { try await client.createCustomProductPage(appID: plan.draft.appID, name: op.name!, deepLink: op.deepLink,
                localizations: op.localizations!.map { ($0.locale, $0.promotionalText) }) }
            try execution.expect(page, type: "appCustomProductPages")
            try progress(page.id, stage: "page_created")
        case .createPageVersion:
            try attempt.gate()
            let version = try await attempt.send { try await client.createCustomProductPageVersion(pageID: prepared.parentID!, deepLink: op.deepLink) }
            try execution.expect(version, type: "appCustomProductPageVersions")
            try progress(version.id, stage: "version_created")
        case .createPageLocalization:
            try attempt.gate()
            let localization = try await attempt.send { try await client.createCustomProductPageLocalization(versionID: prepared.parentID!,
                locale: op.locale!, promotionalText: op.promotionalText) }
            try execution.expect(localization, type: "appCustomProductPageLocalizations")
            try progress(localization.id, stage: "localization_created")
        case .addPageKeywords, .removePageKeywords, .pageVisibility:
            let change = op.distribution!
            try attempt.gate()
            try progress(change.target, stage: "distribution_dispatching")
            try await attempt.send { try await client.changeDistribution(change, action: op.action) }
        case .updatePageLocalization:
            // A PATCH targets a known ID: seal it before dispatch so a
            // lost response can still be reconciled by exact ID.
            try attempt.gate(); try progress(op.localizationID!, stage: "patch_dispatching")
            let localization = try await attempt.send { try await client.updateCustomProductPageLocalization(id: op.localizationID!, promotionalText: op.promotionalText!) }
            try execution.expect(localization, type: "appCustomProductPageLocalizations", id: op.localizationID!)
            try progress(localization.id, stage: "promotional_text_patched")
        case .createExperiment:
            try attempt.gate()
            let experiment = try await attempt.send { try await client.createExperiment(appID: plan.draft.appID, name: op.name!,
                platform: op.platform!, trafficProportion: op.trafficProportion!) }
            try execution.expect(experiment, type: "appStoreVersionExperiments")
            try progress(experiment.id, stage: "experiment_created")
        case .createTreatment:
            try attempt.gate()
            let treatment: ASCAssetLibraryResource = try await attempt.send {
                if let icon = op.icon {
                    return try await client.createExperimentTreatmentWithIcon(experimentID: prepared.parentID!, name: op.name!, appIconName: icon.name)
                }
                return try await client.createExperimentTreatment(experimentID: prepared.parentID!, name: op.name!)
            }
            try execution.expect(treatment, type: "appStoreVersionExperimentTreatments")
            try progress(treatment.id, stage: "treatment_created")
        case .setTreatmentIcon:
            try attempt.gate(); try progress(prepared.parentID!, stage: "icon_patch_dispatching")
            let treatment = try await attempt.send { try await client.setExperimentTreatmentIcon(treatmentID: prepared.parentID!, appIconName: op.icon!.name) }
            try execution.expect(treatment, type: "appStoreVersionExperimentTreatments", id: prepared.parentID!)
            try progress(treatment.id, stage: "icon_patched")
        case .createTreatmentLocalization:
            try attempt.gate()
            let localization = try await attempt.send { try await client.createExperimentTreatmentLocalization(treatmentID: prepared.parentID!, locale: op.locale!) }
            try execution.expect(localization, type: "appStoreVersionExperimentTreatmentLocalizations")
            try progress(localization.id, stage: "treatment_localization_created")
        case .startExperiment, .stopExperiment:
            try attempt.gate(); try progress(prepared.parentID!, stage: "patch_dispatching")
            let experiment = try await attempt.send { try await client.setExperimentStarted(id: prepared.parentID!, started: op.action == .startExperiment) }
            try execution.expect(experiment, type: "appStoreVersionExperiments", id: prepared.parentID!)
            try progress(experiment.id, stage: op.action == .startExperiment ? "started_patched" : "stopped_patched")
        case .submitRetentionMessage:
            let sealed = op.retentionReview!
            let submissionID: String
            if let existingSubmission = sealed.submissionID, let existingItem = sealed.itemID {
                submissionID = existingSubmission
                attempt.evidence["submission_id"] = .string(existingSubmission); attempt.evidence["item_id"] = .string(existingItem)
                try attempt.gate(); try progress(existingSubmission, stage: "existing_draft_adopted")
                // The draft can change between prepare() and the submit PATCH.
                try await RetentionMessageWorkflow.validate(client: client, appID: plan.draft.appID, sealed: sealed)
                try await RetentionMessageWorkflow.validateDraft(client: client, appID: plan.draft.appID, platform: op.platform!,
                    submissionID: existingSubmission, itemID: existingItem, versionID: sealed.versionID)
                try attempt.gate()
            } else {
                try attempt.gate()
                let submission = try await attempt.send { try await client.createReviewSubmission(appID: plan.draft.appID, platform: op.platform!) }
                guard AssetLibraryPlan.validID(submission.id) else { throw execution.malformed("Retention submission response is malformed.") }
                submissionID = submission.id
                attempt.evidence["submission_id"] = .string(submissionID)
                try progress(submissionID, stage: "submission_created")
                let parent = try await client.getReviewSubmission(id: submissionID, includeApp: true)
                guard parent.type == "reviewSubmissions", parent.relationshipID("app") == plan.draft.appID,
                      parent.attribute("platform") == op.platform, parent.attribute("state") == "READY_FOR_REVIEW",
                      try await client.listReviewSubmissionStorePageItems(submissionID: submissionID, includeRetention: true).isEmpty else {
                    throw execution.blocked("New retention review draft has unplanned contents or identity; it was not changed further.")
                }
                try attempt.gate()
                let item = try await attempt.send { try await client.createStorePageReviewSubmissionItem(submissionID: submissionID,
                    relationship: "retentionMessageVersion", resourceID: sealed.versionID) }
                try execution.expect(item, type: "reviewSubmissionItems")
                attempt.evidence["item_id"] = .string(item.id)
                try progress(submissionID, stage: "item_created")
                try await RetentionMessageWorkflow.validate(client: client, appID: plan.draft.appID, sealed: sealed, editable: false)
                try await RetentionMessageWorkflow.validateDraft(client: client, appID: plan.draft.appID,
                    platform: op.platform!, submissionID: submissionID, itemID: item.id, versionID: sealed.versionID)
                try attempt.gate()
            }
            attempt.evidence[ProductPageJournal.submitDispatched] = true
            _ = try await attempt.send { try await client.submitReviewSubmission(id: submissionID) }
            try progress(submissionID, stage: "submitted_patched")
        case .submitLibraryAssets:
            let submissionID: String
            if let adopted = prepared.adoptedSubmissionID {
                submissionID = adopted
                attempt.evidence["submission_id"] = .string(adopted)
                try attempt.gate(); try progress(adopted, stage: "existing_draft_adopted")
            } else {
                try attempt.gate()
                let submission = try await attempt.send { try await client.createReviewSubmission(appID: plan.draft.appID, platform: op.platform!) }
                guard AssetLibraryPlan.validID(submission.id) else { throw execution.malformed("Asset review submission response is malformed.") }
                submissionID = submission.id
                attempt.evidence["submission_id"] = .string(submissionID)
                try progress(submissionID, stage: "submission_created")
            }
            var itemIDs: [String: JSONValue] = [:]
            for asset in op.reviewAssets! {
                try await StandaloneAssetReview.validateAsset(client: client, libraryID: op.libraryID!, asset: asset)
                try attempt.gate()
                let item = try await attempt.send { try await client.createStorePageReviewSubmissionItem(submissionID: submissionID,
                    relationship: StandaloneAssetReview.relationship(asset), resourceID: asset.id) }
                try execution.expect(item, type: "reviewSubmissionItems")
                itemIDs[StandaloneAssetReview.key(asset)] = .string(item.id)
                attempt.evidence["asset_item_ids"] = .object(itemIDs)
                try progress(submissionID, stage: "asset_item_created")
            }
            try await StandaloneAssetReview.validateParent(client: client, appID: plan.draft.appID, operation: op)
            for asset in op.reviewAssets! {
                try await StandaloneAssetReview.validateUnplacedAsset(client: client, asset: asset)
            }
            guard try await StandaloneAssetReview.onlyPlannedItems(client: client, submissionID: submissionID,
                assets: op.reviewAssets!, itemIDs: itemIDs) else {
                throw execution.blocked("The isolated asset submission does not contain exactly the planned assets; it was not submitted.")
            }
            try attempt.gate()
            attempt.evidence[ProductPageJournal.submitDispatched] = true
            _ = try await attempt.send { try await client.submitReviewSubmission(id: submissionID) }
            try progress(submissionID, stage: "submitted_patched")
        case .submitPageVersion, .submitExperiment:
            // Up to three writes; each is gated and its correlation
            // recorded before the next, so a lost response is never re-POSTed.
            let relationship = op.action == .submitPageVersion ? "appCustomProductPageVersion" : "appStoreVersionExperimentV2"
            let submissionID: String
            if let adopted = prepared.adoptedSubmissionID {
                submissionID = adopted
                attempt.evidence["submission_id"] = .string(adopted)
                if let item = prepared.adoptedItemID { attempt.evidence["item_id"] = .string(item) }
                try attempt.gate(); try progress(adopted, stage: "existing_draft_adopted")
            } else {
                try attempt.gate()
                let submission = try await attempt.send { try await client.createReviewSubmission(appID: plan.draft.appID, platform: prepared.submissionPlatform!) }
                guard AssetLibraryPlan.validID(submission.id) else { throw execution.malformed("Review submission create response is malformed.") }
                submissionID = submission.id
                attempt.evidence["submission_id"] = .string(submissionID)
                try progress(submissionID, stage: "submission_created")
            }
            let itemID: String
            if let adoptedItem = prepared.adoptedItemID {
                itemID = adoptedItem
                guard try await execution.onlyTargetItem(submissionID: submissionID, itemID: itemID,
                    relationship: relationship, target: prepared.parentID!) else {
                    throw execution.blocked("The adopted review draft no longer holds only this exact target; it was not submitted.")
                }
                try attempt.gate()
            } else {
                try attempt.gate()
                let item = try await attempt.send { try await client.createStorePageReviewSubmissionItem(submissionID: submissionID,
                    relationship: relationship, resourceID: prepared.parentID!) }
                try execution.expect(item, type: "reviewSubmissionItems")
                itemID = item.id
                attempt.evidence["item_id"] = .string(item.id)
                try progress(submissionID, stage: "item_created")
                // Something else may have attached an item to this
                // submission; submitting would send it under this grant.
                // (ASC has no atomic check-and-submit; the window is narrow.)
                guard try await execution.onlyTargetItem(submissionID: submissionID, itemID: itemID,
                    relationship: relationship, target: prepared.parentID!) else {
                    attempt.evidence["recovery"] = .string("submission_holds_unplanned_items_not_submitted")
                    throw execution.blocked("The review submission holds items other than the planned one; it was not submitted.")
                }
                try attempt.gate()
            }
            attempt.evidence[ProductPageJournal.submitDispatched] = true
            _ = try await attempt.send { try await client.submitReviewSubmission(id: submissionID) }
            try progress(submissionID, stage: "submitted_patched")
        }
        }

        func observe(_ effect: ProductPageEffect, evidence: [String: JSONValue], journal: ProductPageJournal) async throws -> [String: JSONValue]? {
            try await execution.observe(plan: plan, op: plan.operation(effect.operationID)!, evidence: evidence, journal: journal)
        }

        func describeClosedAttempt(_ failure: OpsError) -> (message: String, details: [String: JSONValue]) {
            (failure.message, failure.details ?? [:])
        }
        func annotateUnknown(_ evidence: inout [String: JSONValue], failure: OpsError, attempt: EffectAttempt<Run>) {
            guard let rejection = attempt.rejectedWrite else { return }
            // A definitively refused write is the last one sent; if it was the submit, it took no effect.
            if evidence[ProductPageJournal.submitDispatched] == .bool(true) { evidence[ProductPageJournal.submitDispatched] = false }
            evidence["rejected_write"] = .object(["write_index": .int(attempt.writes),
                "http_status": rejection.details?["httpStatus"] ?? .null, "error_code": .string(rejection.code.rawValue)])
        }
        func describeUnknown(_ failure: OpsError, prepared: Prepared, attempt: EffectAttempt<Run>) -> (message: String, details: [String: JSONValue]) {
            let op = plan.operation(attempt.effect.operationID)!
            let evidence = attempt.evidence
            var details: [String: JSONValue] = [:]
            // Only drafts this run's adoption rule can accept: assets need an empty draft,
            // and none whose submit PATCH may have landed.
            if ProductPageExecution.adoptableSubmit(op.action), evidence[ProductPageJournal.submitDispatched] == .bool(false),
               case .string(let draft)? = evidence["submission_id"],
               op.action != .submitLibraryAssets || evidence["asset_item_ids"].map({ $0 == .object([:]) }) ?? true,
               let origin = try? execution.adoptionOrigin(draft, op: op, target: prepared.parentID, excludingRunID: nil,
                   requiredOriginRunID: attempt.journal.runID) {
                details["draftRecovery"] = ProductPageExecution.draftRecovery(submissionID: draft, operationID: op.id, originRunID: origin)
            }
            return (failure.message, details)
        }

        func verifyBeforeFinish() async throws {}
        let finishedEvidence: [String: JSONValue] = ["observation": "matched", "review_approval": "not_verified",
            "store_visibility": "not_verified"]
    }

    // MARK: Preconditions (all before durable intent)

    private func prepare(plan: ProductPagePlan, op: ProductPagePlan.Operation, journal: ProductPageJournal) async throws -> Prepared {
        let app = plan.draft.appID
        var prepared = Prepared()
        switch op.action {
        case .submitProductVersions:
            prepared.parentID = try await ProductReviewWorkflow.validate(client: client, operation: op.productReview!, plan: plan,
                journal: journal, identity: productReviewIdentity, projectPolicySHA256: productReviewPolicySHA256)
            prepared.intentEvidence["signer_identity"] = op.productReview!.snapshot.identity.json
            if let id = prepared.parentID { prepared.intentEvidence["submission_id"] = .string(id) }
        case .uploadProductReviewScreenshot:
            try await ProductReviewScreenshotWorkflow.validate(client: client, input: op.reviewScreenshot!, identity: productReviewIdentity)
            prepared.intentEvidence["signer_identity"] = op.reviewScreenshot!.identity.json
        case .createPage:
            let pages = try await allPages(appID: app)
            guard !pages.contains(where: { $0.attribute("name") == op.name }) else {
                throw blocked("A custom product page with this exact name already exists; reconcile or rename before creating another.")
            }
        case .createPageVersion:
            let pageID = try resolve(op.page!, .page, plan: plan, journal: journal)
            try await pageOwned(pageID, app: app)
            let (versions, paging) = try await client.listCustomProductPageVersions(pageID: pageID)
            guard !paging.hasMore else { throw blocked("The page's versions could not be read completely.") }
            if let open = versions.first(where: { Self.unfinishedVersionStates.contains($0.attribute("state") ?? "") }) {
                throw OpsError(code: .interactionRequired,
                    message: "The page already has a version in \(open.attribute("state") ?? "") (\(open.id)); target or finish that exact version instead of creating another.",
                    details: ["versionID": .string(open.id), "state": open.attributes?["state"] ?? .null])
            }
            prepared.parentID = pageID
        case .createPageLocalization:
            let versionID = try resolve(op.version!, .pageVersion, plan: plan, journal: journal)
            try await editablePageVersion(versionID, app: app)
            let (localizations, paging) = try await client.listCustomProductPageLocalizations(versionID: versionID)
            guard !paging.hasMore, !localizations.contains(where: { $0.attribute("locale") == op.locale }) else {
                throw blocked("This page version already has the planned locale.")
            }
            prepared.parentID = versionID
        case .addPageKeywords, .removePageKeywords, .pageVisibility:
            let change = op.distribution!
            let scope: ASCClient.DistributionScope = change.visible.map { $0 ? .show : .hide } ?? .keywords
            guard try await distribution(change, app: app, scope: scope) == change.before else {
                throw blocked("Page, approved locales, promotional text, visibility, keywords or source changed. Prepare a fresh preview.")
            }
            try client.validateDistribution(change, action: op.action)
        case .updatePageLocalization:
            let localization = try await client.customProductPageLocalization(id: op.localizationID!)
            guard localization.type == "appCustomProductPageLocalizations", localization.id == op.localizationID,
                  let versionID = localization.relationshipID("appCustomProductPageVersion") else { throw malformed("Localization identity is malformed.") }
            let version = try await client.customProductPageVersion(id: versionID)
            guard let pageID = version.relationshipID("appCustomProductPage") else { throw malformed("Version has no page relationship.") }
            try await pageOwned(pageID, app: app)
            guard versionID == op.version?.id, pageID == op.page?.id, localization.attribute("locale") == op.locale else {
                throw blocked("The localization is no longer the sealed page/version/locale; prepare a new plan from the current page.")
            }
            let current = localization.attribute("promotionalText")
            guard current == op.baselinePromotionalText || current == op.promotionalText else {
                throw blocked("Promotional text drifted from its sealed baseline; prepare a new plan from the current value.")
            }
        case .submitPageVersion:
            let versionID = try resolve(op.version!, .pageVersion, plan: plan, journal: journal)
            prepared.parentID = versionID; prepared.submissionPlatform = "IOS"
            try await adoptOrRequireNoSubmission(op: op, app: app, relationship: "appCustomProductPageVersion", prepared: &prepared, runID: journal.runID)
            try await editablePageVersion(versionID, app: app, states: Self.submittableStates(adoptedItem: prepared.adoptedItemID))
        case .createExperiment:
            let (experiments, paging) = try await client.listExperiments(appID: app, limit: 200)
            guard !paging.hasMore, !experiments.contains(where: { $0.attribute("name") == op.name }) else {
                throw blocked("An experiment with this exact name already exists; reconcile or rename before creating another.")
            }
            // A deterministic 409 must stop here, not become an ambiguous write.
            guard !experiments.contains(where: { $0.attribute("state") == Self.editable }) else {
                throw blocked("Another experiment is still a draft; ASC refuses a new experiment until it is submitted or removed.")
            }
        case .createTreatment:
            let experimentID = try resolve(op.experiment!, .experiment, plan: plan, journal: journal)
            _ = try await experiment(experimentID, app: app, states: [Self.editable])
            let (treatments, paging) = try await client.listExperimentTreatments(experimentID: experimentID)
            guard !paging.hasMore, !treatments.contains(where: { $0.attribute("name") == op.name }) else {
                throw blocked("This experiment already has a treatment with the planned name.")
            }
            // Existing plus every still-uncreated planned treatment must fit,
            // so the cap can never be hit halfway through this plan.
            let key = ProductPagePlan.treatmentKey(op.experiment!)
            let remaining = plan.effects.filter { effect in
                guard effect.action == .createTreatment, journal.completed(effect.id) == nil,
                      let planned = plan.operation(effect.operationID)?.experiment else { return false }
                return ProductPagePlan.treatmentKey(planned) == key
            }.count
            guard treatments.count + remaining <= ProductPagePlan.maxTreatmentsPerExperiment else {
                throw blocked("Existing plus planned treatments exceed \(ProductPagePlan.maxTreatmentsPerExperiment) for this experiment.")
            }
            prepared.parentID = experimentID
            if let icon = op.icon {
                let resource = try await client.experimentV2(id: experimentID)
                try PPOIconWorkflow.requireDraft(resource, appID: app, experimentID: experimentID)
                prepared.intentEvidence["icon_binary_check"] = .object(try await PPOIconWorkflow.binaryCheck(client: client, appID: app, experimentID: experimentID, name: icon.name))
                prepared.intentEvidence["signer_identity"] = icon.identity.json
            }
        case .setTreatmentIcon:
            let experimentID = try resolve(op.experiment!, .experiment, plan: plan, journal: journal)
            let treatmentID = try resolve(op.treatment!, .treatment, plan: plan, journal: journal)
            let resource = try await client.experimentV2(id: experimentID)
            try PPOIconWorkflow.requireDraft(resource, appID: app, experimentID: experimentID)
            let treatment = try await client.experimentTreatment(id: treatmentID)
            guard treatment.type == "appStoreVersionExperimentTreatments", treatment.id == treatmentID,
                  treatment.relationshipID("appStoreVersionExperimentV2") == experimentID,
                  treatment.attribute("appIconName") == op.icon!.baselineName else { throw blocked("Treatment ownership or exact app icon baseline changed; prepare a new plan.") }
            prepared.parentID = treatmentID
            prepared.intentEvidence["icon_binary_check"] = .object(try await PPOIconWorkflow.binaryCheck(client: client, appID: app, experimentID: experimentID, name: op.icon!.name))
            prepared.intentEvidence["signer_identity"] = op.icon!.identity.json
        case .createTreatmentLocalization:
            let treatmentID = try resolve(op.treatment!, .treatment, plan: plan, journal: journal)
            let treatment = try await client.experimentTreatment(id: treatmentID)
            guard treatment.type == "appStoreVersionExperimentTreatments", treatment.id == treatmentID,
                  let experimentID = treatment.relationshipID("appStoreVersionExperimentV2") else { throw malformed("Treatment has no v2 experiment relationship.") }
            _ = try await experiment(experimentID, app: app, states: [Self.editable])
            let (localizations, paging) = try await client.listExperimentTreatmentLocalizations(treatmentID: treatmentID)
            guard !paging.hasMore, !localizations.contains(where: { $0.attribute("locale") == op.locale }) else {
                throw blocked("This treatment already has the planned locale.")
            }
            prepared.parentID = treatmentID
        case .submitExperiment:
            let experimentID = try resolve(op.experiment!, .experiment, plan: plan, journal: journal)
            let resource = try await experiment(experimentID, app: app, states: nil)
            guard let platform = resource.attribute("platform") else { throw malformed("Experiment has no platform.") }
            prepared.parentID = experimentID; prepared.submissionPlatform = platform
            try await adoptOrRequireNoSubmission(op: op, app: app, relationship: "appStoreVersionExperimentV2", prepared: &prepared, runID: journal.runID)
            guard Self.submittableStates(adoptedItem: prepared.adoptedItemID).contains(resource.attribute("state") ?? "") else {
                throw blocked("The experiment is not in an editable state.")
            }
        case .submitRetentionMessage:
            let sealed = op.retentionReview!
            try await RetentionMessageWorkflow.validate(client: client, appID: app, sealed: sealed)
            if let submissionID = sealed.submissionID, let itemID = sealed.itemID {
                try await RetentionMessageWorkflow.validateDraft(client: client, appID: app, platform: op.platform!,
                    submissionID: submissionID, itemID: itemID, versionID: sealed.versionID)
            } else {
                try await StandaloneAssetReview.validateNoOpenSubmission(client: client, appID: app, platform: op.platform!)
            }
            prepared.parentID = sealed.versionID; prepared.submissionPlatform = op.platform
        case .submitLibraryAssets:
            try await StandaloneAssetReview.validate(client: client, appID: app, operation: op)
            prepared.submissionPlatform = op.platform
            if let adopted = op.submissionID {
                // Only an empty draft: partially filled asset drafts are not repaired.
                _ = try adoptionOrigin(adopted, op: op, target: nil, excludingRunID: journal.runID)
                try await adoptableDraft(adopted, app: app, platform: op.platform!)
                guard try await client.listReviewSubmissionStorePageItems(submissionID: adopted, includeAssets: true).isEmpty else {
                    throw blocked("The adopted asset review draft already holds items; only an empty never-submitted draft is adopted.")
                }
                let others = try await client.listReviewSubmissions(appID: app).filter { $0.id != adopted }
                guard others.allSatisfy({ row in
                    guard let platform = row.attributes?.platform else { return false }
                    return platform != op.platform || row.attributes?.state == "COMPLETE"
                }) else { throw blocked("Another existing or unproven review submission prevents isolated asset review on this platform.") }
                prepared.adoptedSubmissionID = adopted
            } else {
                try await StandaloneAssetReview.validateNoOpenSubmission(client: client, appID: app, platform: op.platform!)
            }
            prepared.intentEvidence["review_version_id"] = .string(op.reviewVersionID!)
            prepared.intentEvidence["library_id"] = .string(op.libraryID!)
        case .startExperiment:
            let experimentID = try resolve(op.experiment!, .experiment, plan: plan, journal: journal)
            let resource = try await experiment(experimentID, app: app, states: nil)
            let state = resource.attribute("state") ?? ""
            // Apple runs a test only after its metadata is approved; anything
            // else (draft, in review, rejected, already started) is 0 writes.
            guard state == Self.startable, !Self.present(resource.attributes?["startDate"]),
                  !Self.present(resource.attributes?["endDate"]) else {
                throw blocked("Only an APPROVED, never-started experiment can be started (observed state \(state.isEmpty ? "none" : state)).")
            }
            prepared.parentID = experimentID
            prepared.intentEvidence["state_before"] = .string(state)
        case .stopExperiment:
            guard let experimentID = op.experiment?.id, let stop = op.stop,
                  try await Self.stopSelection(client: client, appID: app, experimentID: experimentID,
                      identity: stop.identity, projectID: stop.projectID, at: now()) == stop else {
                throw blocked("The experiment start date changed. Prepare and confirm a new stop.")
            }
            prepared.parentID = experimentID
            prepared.intentEvidence["state_before"] = .string(Self.startable)
            prepared.intentEvidence["start_date"] = .string(stop.startDate)
            prepared.intentEvidence["signer_identity"] = stop.identity.json
        }
        return prepared
    }

    // MARK: Observation of exact recorded IDs only

    private func observe(plan: ProductPagePlan, op: ProductPagePlan.Operation,
        evidence: [String: JSONValue], journal: ProductPageJournal) async throws -> [String: JSONValue]? {
        guard case .string(let id)? = evidence["resource_id"], AssetLibraryPlan.validID(id) else { return nil }
        var result = evidence
        let app = plan.draft.appID
        switch op.action {
        case .submitProductVersions:
            return try await ProductReviewWorkflow.observe(client: client, operation: op.productReview!, plan: plan, journal: journal, evidence: evidence)
        case .uploadProductReviewScreenshot:
            return try await ProductReviewScreenshotWorkflow.observe(client: client, input: op.reviewScreenshot!, evidence: evidence)
        case .createPage:
            let page = try await client.customProductPage(id: id)
            guard page.type == "appCustomProductPages", page.id == id, page.attribute("name") == op.name,
                  page.relationshipID("app") == app else { return nil }
            let (versions, paging) = try await client.listCustomProductPageVersions(pageID: id)
            guard !paging.hasMore, versions.count == 1, let version = versions.first,
                  op.deepLink == nil || version.attribute("deepLink") == op.deepLink else { return nil }
            let (localizations, more) = try await client.listCustomProductPageLocalizations(versionID: version.id)
            guard !more.hasMore, localizations.count == op.localizations!.count else { return nil }
            var ids: [String: JSONValue] = [:]
            for copy in op.localizations! {
                guard let match = localizations.first(where: { $0.attribute("locale") == copy.locale }),
                      copy.promotionalText == nil || match.attribute("promotionalText") == copy.promotionalText else { return nil }
                ids[copy.locale] = .string(match.id)
            }
            result["page_id"] = .string(id); result["version_id"] = .string(version.id)
            result["localization_ids"] = .object(ids)
            if let url = page.attribute("url") { result["page_url"] = .string(url) }
        case .createPageVersion:
            let version = try await client.customProductPageVersion(id: id)
            let pageID = try resolve(op.page!, .page, plan: plan, journal: journal)
            guard version.type == "appCustomProductPageVersions", version.id == id,
                  version.relationshipID("appCustomProductPage") == pageID,
                  op.deepLink == nil || version.attribute("deepLink") == op.deepLink else { return nil }
            result["version_id"] = .string(id)
        case .createPageLocalization:
            let localization = try await client.customProductPageLocalization(id: id)
            let versionID = try resolve(op.version!, .pageVersion, plan: plan, journal: journal)
            guard localization.type == "appCustomProductPageLocalizations", localization.id == id,
                  localization.attribute("locale") == op.locale, localization.relationshipID("appCustomProductPageVersion") == versionID,
                  op.promotionalText == nil || localization.attribute("promotionalText") == op.promotionalText else { return nil }
            result["localization_id"] = .string(id)
        case .addPageKeywords, .removePageKeywords, .pageVisibility:
            let change = op.distribution!
            var expected = try change.result(op.action)
            guard id == change.target else { return nil }
            if change.visible != nil {
                // Old visibility records have no publication snapshot. They can still be reconciled.
                let scope: ASCClient.DistributionScope = expected.publication == nil ? .hide : .show
                guard let observed = try change.observed(op.action, as: await distribution(change, app: app, scope: scope)) else { return nil }
                expected = observed
            } else {
                // The approved source and peer pages gate the write. They do not own its result.
                var observed = expected
                observed.page = try await client.approvedPage(app: app, page: expected.page.id, locale: expected.page.locale)
                observed.current = try await client.pageKeywordIDs(localization: observed.page.localization)
                guard observed == expected else { return nil }
            }
            result["distribution"] = try change.evidence(of: expected)
        case .updatePageLocalization:
            let localization = try await client.customProductPageLocalization(id: id)
            guard localization.id == op.localizationID, localization.attribute("promotionalText") == op.promotionalText else { return nil }
        case .createExperiment:
            let experiment = try await client.experimentV2(id: id)
            guard experiment.type == "appStoreVersionExperiments", experiment.id == id, experiment.attribute("name") == op.name,
                  experiment.attribute("platform") == op.platform, AssetLibraryReference.integer(experiment.attributes?["trafficProportion"]) == op.trafficProportion,
                  experiment.relationshipID("app") == app else { return nil }
            result["experiment_id"] = .string(id)
            result["experiment_state"] = experiment.attributes?["state"] ?? .null
        case .createTreatment:
            let treatment = try await client.experimentTreatment(id: id)
            let experimentID = try resolve(op.experiment!, .experiment, plan: plan, journal: journal)
            guard treatment.type == "appStoreVersionExperimentTreatments", treatment.id == id, treatment.attribute("name") == op.name,
                  treatment.relationshipID("appStoreVersionExperimentV2") == experimentID else { return nil }
            if let icon = op.icon {
                guard treatment.attribute("appIconName") == icon.name else { return nil }
                result["app_icon_name"] = .string(icon.name)
            }
            result["treatment_id"] = .string(id)
        case .setTreatmentIcon:
            let experimentID = try resolve(op.experiment!, .experiment, plan: plan, journal: journal)
            let treatmentID = try resolve(op.treatment!, .treatment, plan: plan, journal: journal)
            let treatment = try await client.experimentTreatment(id: id)
            _ = try await experiment(experimentID, app: app, states: nil)
            guard id == treatmentID, treatment.type == "appStoreVersionExperimentTreatments", treatment.id == id,
                  treatment.relationshipID("appStoreVersionExperimentV2") == experimentID,
                  treatment.attribute("appIconName") == op.icon!.name else { return nil }
            result["treatment_id"] = .string(id); result["app_icon_name"] = .string(op.icon!.name)
        case .createTreatmentLocalization:
            let localization = try await client.experimentTreatmentLocalization(id: id)
            let treatmentID = try resolve(op.treatment!, .treatment, plan: plan, journal: journal)
            guard localization.type == "appStoreVersionExperimentTreatmentLocalizations", localization.id == id,
                  localization.attribute("locale") == op.locale,
                  localization.relationshipID("appStoreVersionExperimentTreatment") == treatmentID else { return nil }
            result["treatment_localization_id"] = .string(id)
        case .startExperiment, .stopExperiment:
            let experiment = try await client.experimentV2(id: id)
            guard experiment.type == "appStoreVersionExperiments", experiment.id == id,
                  experiment.relationshipID("app") == app else { return nil }
            let state = experiment.attribute("state") ?? ""
            let startDate = Self.present(experiment.attributes?["startDate"])
            if op.action == .startExperiment {
                // Only an exact start date on a still-running test proves the
                // start; a bare state change could be review or rejection.
                guard startDate, Self.running(experiment) else { return nil }
                result["start_date"] = experiment.attributes?["startDate"]
            } else {
                let end = experiment.attributes?["endDate"]
                guard let stop = op.stop, id == op.experiment?.id,
                      experiment.relationships?["app"]?["data"]?["type"] == "apps",
                      experiment.attribute("startDate") == stop.startDate,
                      stop.ended(state: state, endDate: end, at: now()) else { return nil }
                result["end_date"] = end
            }
            result["experiment_state"] = .string(state)
        case .submitRetentionMessage:
            guard case .string(let submissionID)? = evidence["submission_id"], case .string(let itemID)? = evidence["item_id"] else { return nil }
            let submission = try await client.getReviewSubmission(id: submissionID, includeApp: true)
            guard submission.type == "reviewSubmissions", submission.id == submissionID,
                  submission.relationshipID("app") == app, submission.attribute("platform") == op.platform,
                  Self.submittedStates.contains(submission.attribute("state") ?? ""),
                  try await RetentionMessageWorkflow.onlyItem(client: client, submissionID: submissionID, itemID: itemID,
                    versionID: op.retentionReview!.versionID) else { return nil }
            try await RetentionMessageWorkflow.validate(client: client, appID: app, sealed: op.retentionReview!, editable: false)
            result["submission_state"] = submission.attributes?["state"] ?? .null
            result["retention_approval"] = .string("not_verified")
        case .submitLibraryAssets:
            guard case .string(let submissionID)? = evidence["submission_id"],
                  case .object(let itemIDs)? = evidence["asset_item_ids"] else { return nil }
            let submission = try await client.getReviewSubmission(id: submissionID, includeApp: true)
            guard submission.id == submissionID, submission.type == "reviewSubmissions",
                  submission.relationshipID("app") == app, submission.attribute("platform") == op.platform,
                  Self.submittedStates.contains(submission.attribute("state") ?? ""),
                  try await StandaloneAssetReview.onlyPlannedItems(client: client, submissionID: submissionID,
                    assets: op.reviewAssets!, itemIDs: itemIDs) else { return nil }
            result["submission_state"] = submission.attributes?["state"] ?? .null
            result["asset_approval"] = .string("not_verified")
        case .submitPageVersion, .submitExperiment:
            guard case .string(let submissionID)? = evidence["submission_id"], case .string(let itemID)? = evidence["item_id"] else { return nil }
            let submission = try await client.getReviewSubmission(id: submissionID)
            guard submission.id == submissionID, Self.submittedStates.contains(submission.attribute("state") ?? "") else { return nil }
            let relationship = op.action == .submitPageVersion ? "appCustomProductPageVersion" : "appStoreVersionExperimentV2"
            let target = op.action == .submitPageVersion
                ? try resolve(op.version!, .pageVersion, plan: plan, journal: journal)
                : try resolve(op.experiment!, .experiment, plan: plan, journal: journal)
            guard try await onlyTargetItem(submissionID: submissionID, itemID: itemID, relationship: relationship, target: target) else { return nil }
            result["submission_state"] = submission.attributes?["state"] ?? .null
        }
        result["observation"] = .string("matched")
        result["observed_at"] = .string(ISO8601DateFormatter().string(from: now()))
        return result
    }

    // MARK: Helpers

    private func resolve(_ ref: ProductPagePlan.Ref, _ kind: ProductPagePlan.ResourceKind,
        plan: ProductPagePlan, journal: ProductPageJournal) throws -> String {
        if let id = ref.id { return id }
        guard let operation = ref.operation, let id = journal.produced(kind, by: operation, plan: plan) else {
            throw OpsError(code: .interactionRequired, message: "The referenced earlier operation has no sealed completed \(kind.rawValue) ID.")
        }
        return id
    }
    private func distribution(_ change: CPPChange, app: String, scope: ASCClient.DistributionScope) async throws -> CPPDistribution {
        let before = change.before
        return try await client.distribution(app: app, page: before.page.id, locale: before.page.locale,
                                             identity: before.identity, scope: scope, sourceVersionID: before.sourceVersion)
    }

    private func allPages(appID: String) async throws -> [ASCAssetLibraryResource] {
        let (items, paging) = try await client.listCustomProductPages(appID: appID, limit: 200)
        guard !paging.hasMore else { throw blocked("Too many custom product pages to verify name uniqueness in one bounded read.") }
        return items
    }
    private func pageOwned(_ pageID: String, app: String) async throws {
        let page = try await client.customProductPage(id: pageID)
        guard page.type == "appCustomProductPages", page.id == pageID, page.relationshipID("app") == app else {
            throw blocked("The custom product page does not belong to this exact app.")
        }
    }
    private func editablePageVersion(_ versionID: String, app: String, states: Set<String> = [Self.editable]) async throws {
        let version = try await client.customProductPageVersion(id: versionID)
        guard version.type == "appCustomProductPageVersions", version.id == versionID,
              let pageID = version.relationshipID("appCustomProductPage") else { throw malformed("Page version identity is malformed.") }
        try await pageOwned(pageID, app: app)
        guard states.contains(version.attribute("state") ?? "") else {
            throw blocked("The custom product page version is not \(states.sorted().joined(separator: "/")).")
        }
    }
    private func experiment(_ id: String, app: String, states: Set<String>?) async throws -> ASCAssetLibraryResource {
        let experiment = try await client.experimentV2(id: id)
        guard experiment.type == "appStoreVersionExperiments", experiment.id == id, experiment.relationshipID("app") == app else {
            throw blocked("The experiment does not belong to this exact app.")
        }
        if let states, !states.contains(experiment.attribute("state") ?? "") {
            throw blocked("The experiment is not in an editable state.")
        }
        return experiment
    }
    /// The submission holds exactly the sealed item, pointing only at the
    /// planned page version or experiment.
    private func onlyTargetItem(submissionID: String, itemID: String, relationship: String, target: String) async throws -> Bool {
        let items = try await client.listReviewSubmissionStorePageItems(submissionID: submissionID)
        guard items.count == 1, let item = items.first, item.id == itemID, item.relationshipID(relationship) == target else { return false }
        let others = ["appStoreVersion", "appCustomProductPageVersion", "appStoreVersionExperimentV2"].filter { $0 != relationship }
        return others.allSatisfy { item.relationshipID($0) == nil }
    }
    /// Never join an existing open submission: it may already hold an App
    /// Store version, and a store-page grant must not submit that too. The one
    /// exception is a sealed never-submitted draft that a local run of this
    /// exact submit left behind, holding nothing but this target (or nothing).
    private func adoptOrRequireNoSubmission(op: ProductPagePlan.Operation, app: String, relationship: String,
        prepared: inout Prepared, runID: String) async throws {
        let platform = prepared.submissionPlatform!, target = prepared.parentID!
        if let adopted = op.submissionID {
            _ = try adoptionOrigin(adopted, op: op, target: target, excludingRunID: runID)
            try await adoptableDraft(adopted, app: app, platform: platform)
            let items = try await client.listReviewSubmissionStorePageItems(submissionID: adopted)
            if let item = items.first {
                guard items.count == 1, try await onlyTargetItem(submissionID: adopted, itemID: item.id, relationship: relationship, target: target) else {
                    throw blocked("The adopted review draft holds items other than this exact target; it is not adopted.")
                }
                prepared.adoptedItemID = item.id
            }
            prepared.adoptedSubmissionID = adopted
        }
        let submissions = try await client.listReviewSubmissions(appID: app)
        if let open = submissions.first(where: { $0.id != op.submissionID && $0.attributes?.platform == platform
            && Self.openSubmissionStates.contains($0.attributes?.state ?? "") }) {
            var details: [String: JSONValue] = ["submissionID": .string(open.id), "state": open.attributes?.state.map(JSONValue.string) ?? .null,
                "platform": .string(platform)]
            if open.attributes?.state == "READY_FOR_REVIEW", op.submissionID == nil {
                // A draft no local run left behind gets no hint; an unreadable ledger says so.
                do {
                    let origin = try adoptionOrigin(open.id, op: op, target: target, excludingRunID: runID)
                    details["draftRecovery"] = Self.draftRecovery(submissionID: open.id, operationID: op.id, originRunID: origin)
                } catch let error as OpsError where error.details?["ledgerUnreadable"] == .bool(true) {
                    var reason: [String: JSONValue] = ["reason": .string(error.message)]
                    if let directory = error.details?["unreadableRunDirectory"] { reason["unreadableRunDirectory"] = directory }
                    details["draftRecoveryUnavailable"] = .object(reason)
                } catch {}
            }
            throw OpsError(code: .interactionRequired,
                message: "An open review submission (\(open.id), \(open.attributes?.state ?? "unknown")) already exists for this app/platform; resolve it before submitting a store page.",
                details: details)
        }
    }
    /// The exact app/platform draft, still editable and never submitted.
    private func adoptableDraft(_ submissionID: String, app: String, platform: String) async throws {
        let draft = try await client.getReviewSubmission(id: submissionID, includeApp: true)
        guard draft.type == "reviewSubmissions", draft.id == submissionID, draft.relationshipID("app") == app,
              draft.attribute("platform") == platform, draft.attribute("state") == "READY_FOR_REVIEW",
              !Self.present(draft.attributes?["submittedDate"]) else {
            throw blocked("The adopted review submission is not this app/platform's never-submitted READY_FOR_REVIEW draft.")
        }
    }
    /// The local run that left `submissionID` behind for this exact submit.
    /// Only an attempt of the same action and target that recorded an unknown
    /// outcome with proof that its submit was never sent or was refused may
    /// be an origin. An open intent or unproven submit may still take effect.
    private func adoptionOrigin(_ submissionID: String, op: ProductPagePlan.Operation, target: String?,
                                excludingRunID: String?, requiredOriginRunID: String? = nil) throws -> String {
        guard let draftLedger else {
            throw blocked("Adopting a review draft needs the local product-pages run ledger; nothing was adopted.")
        }
        let references: [ReviewDraftReference]
        do { references = try draftLedger(submissionID).filter { $0.runID != excludingRunID && !$0.terminal } } catch {
            let underlying = (error as? OpsError) ?? OpsError(code: .configurationError, message: String(describing: error))
            throw OpsError(code: underlying.code,
                message: "The local product-pages run ledger could not be read, so review draft \(submissionID) is not adopted: \(underlying.message)",
                details: (underlying.details ?? [:]).merging(["submissionID": .string(submissionID), "ledgerUnreadable": .bool(true)]) { _, new in new })
        }
        func sameSubmit(_ reference: ReviewDraftReference) -> Bool {
            let other = reference.operation
            guard other.action == op.action, other.submissionID == nil || other.submissionID == submissionID else { return false }
            if op.action == .submitLibraryAssets {
                return other.platform == op.platform && other.libraryID == op.libraryID && other.reviewAssets == op.reviewAssets
            }
            return reference.target != nil && reference.target == target
        }
        let blocking = references.filter { !sameSubmit($0) || $0.status != "unknown" }
        guard blocking.isEmpty,
              let origin = references.map(\.runID).sorted().first(where: { requiredOriginRunID == nil || $0 == requiredOriginRunID }) else {
            throw OpsError(code: .interactionRequired,
                message: blocking.isEmpty
                    ? "No local run of this exact submit recorded review draft \(submissionID); only a draft Pellar left behind for this target is adopted."
                    : blocking.contains(where: { sameSubmit($0) && $0.status == "submit_unknown" })
                        ? "A local run cannot prove that the submit for review draft \(submissionID) was unsent or definitively refused. Reconcile that run before considering recovery."
                        : "Another unfinished local run still references review draft \(submissionID); it is not adopted.",
                details: ["submissionID": .string(submissionID), "referencingRunIDs": .array(Set(blocking.map(\.runID)).sorted().map(JSONValue.string))])
        }
        return origin
    }
    /// How to continue with a never-submitted draft a store-page submit left
    /// behind: a new plan seals it as `submissionID` under a new grant.
    static func draftRecovery(submissionID: String, operationID: String, originRunID: String) -> JSONValue {
        .object(["kind": "adopt_review_draft", "operationID": .string(operationID), "field": "submissionID",
            "submissionID": .string(submissionID), "originRunID": .string(originRunID),
            "condition": "Reconcile first; adopt only while the draft is READY_FOR_REVIEW, never submitted, and holds nothing or only this exact target."])
    }
    /// A target already attached to an adopted draft may have moved to READY_FOR_REVIEW.
    static func submittableStates(adoptedItem: String?) -> Set<String> {
        adoptedItem == nil ? [editable] : [editable, "READY_FOR_REVIEW"]
    }
    static let unfinishedVersionStates: Set<String> = ["PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW"]
    private func expect(_ resource: ASCAssetLibraryResource, type: String, id: String? = nil) throws {
        guard resource.type == type, AssetLibraryPlan.validID(resource.id), id == nil || resource.id == id else {
            throw malformed("\(type) response does not identify the planned resource.")
        }
    }
    static func present(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        if case .null = value { return false }
        return true
    }
    private func blocked(_ message: String) -> OpsError { .init(code: .interactionRequired, message: message) }
    private func malformed(_ message: String) -> OpsError { .init(code: .integrityError, message: message) }
}
