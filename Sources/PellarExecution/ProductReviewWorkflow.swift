import Foundation
import PellarASC
import PellarCore

public enum ProductReviewWorkflow {
    public static let knownVersionStates: Set<String> = ["PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "APPROVED", "REPLACED_WITH_NEW_VERSION", "REJECTED", "DEVELOPER_REJECTED"]
    public static let submittedStates: Set<String> = ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"]
    static let safeAttributes: Set<String> = ["name", "description", "customAppName", "productId", "inAppPurchaseType", "reviewNote", "familySharable", "subscriptionPeriod", "groupLevel", "referenceName", "version", "assetDeliveryState", "sourceFileChecksum", "contentHosting"]

    public static func ownedParents(client: ASCClient, appID: String) async throws -> [ProductReviewKind: [ASCAssetLibraryResource]] {
        let app = try identifier(appID)
        let iaps = try await client.productReviewCollection(path: "/v1/apps/\(app)/inAppPurchasesV2")
        let groups = try await client.productReviewCollection(path: "/v1/apps/\(app)/subscriptionGroups")
        var subscriptions: [ASCAssetLibraryResource] = []
        for group in groups {
            let rows = try await client.productReviewCollection(path: "/v1/subscriptionGroups/\(try identifier(group.id))/subscriptions", include: "group")
            guard rows.allSatisfy({ $0.type == "subscriptions" && $0.relationshipID("group") == group.id }) else { throw blocked("Subscription group membership is incomplete or foreign.") }
            subscriptions += rows
        }
        guard iaps.allSatisfy({ $0.type == "inAppPurchases" }), groups.allSatisfy({ $0.type == "subscriptionGroups" }),
              Set(subscriptions.map(\.id)).count == subscriptions.count else { throw blocked("Product ownership collections are ambiguous.") }
        return [.inAppPurchase: iaps, .subscription: subscriptions, .subscriptionGroup: groups]
    }
    public static func discover(client: ASCClient, appID: String) async throws -> [JSONValue] {
        _ = try await client.getApp(id: appID)
        let parents = try await ownedParents(client: client, appID: appID)
        var rows: [JSONValue] = []
        for kind in ProductReviewKind.allCases {
            for parent in parents[kind] ?? [] {
                let versions = try await client.productReviewVersions(kind: kind, parentID: parent.id)
                for version in versions {
                    try checkVersion(version, kind: kind, parent: parent.id)
                    rows.append(.object(["kind": .string(kind.rawValue), "displayName": .string(parent.attribute("name") ?? parent.attribute("referenceName") ?? parent.attribute("productId") ?? parent.id),
                        "selection": .string(kind.rawValue + ":" + parent.id + ":" + version.id),
                        "parent": parent.publicJSON(extraKeys: safeAttributes), "version": version.publicJSON(extraKeys: ["version", "state"])]))
                }
                if versions.isEmpty {
                    rows.append(.object(["kind": .string(kind.rawValue), "parent": parent.publicJSON(extraKeys: safeAttributes),
                        "version": .null, "nextAction": .object(["kind": "prepare_exact_api", "operationID": .string(kind.versionType + "_createInstance"),
                        "input": versionDraftInput(kind: kind, parent: parent.id)])]))
                }
            }
        }
        return rows
    }
    public static func versionDraftInput(kind: ProductReviewKind, parent: String) -> JSONValue {
        .object(["body": .object(["data": .object(["type": .string(kind.versionType), "relationships": .object([
            kind.rawValue: .object(["data": .object(["type": .string(kind.parentType), "id": .string(parent)])])])])])])
    }
    public static func prepare(client: ASCClient, appID: String, platform: String, identity: APICredentialIdentity,
                               selections: [(ProductReviewKind, String, String)], at: Date, projectID: String? = nil, projectPolicySHA256: String? = nil,
                               recovery: (ProductPagePlan, ProductPageJournal)? = nil,
                               appVersion requestedAppVersion: ProductReviewAppVersion? = nil) async throws -> ProductPagePlan {
        let originalSnapshot = recovery?.0.draft.operations.first?.productReview?.snapshot
        let appVersion = requestedAppVersion ?? originalSnapshot?.appVersion
        guard !selections.isEmpty, selections.count + (appVersion == nil ? 0 : 1) <= 200,
              Set(selections.map { $0.0.rawValue + ":" + $0.2 }).count == selections.count else {
            throw blocked("Select distinct product versions and at most 200 items including any app version.")
        }
        if let (original, journal) = recovery {
            try original.validate()
            let unresolvedSubmit = original.effects.contains { effect in
                original.operation(effect.operationID)?.productReview?.phase == .submit
                    && journal.intent(effect.id) != nil && journal.completed(effect.id) == nil
            }
            guard !unresolvedSubmit else {
                throw OpsError(code: .interactionRequired, message: "Original product-review submit has an unresolved intent; observe that run before considering any new draft recovery.",
                    details: ["originalRunID": .string(journal.runID), "nextAction": ["kind": "run", "command": .array([
                        "pellar", "product-review", "run", "--stage", "reconcile", "--run-id", journal.runID].map(JSONValue.string))]])
            }
        }
        let parents = try await ownedParents(client: client, appID: appID)
        let targets = try selections.map { kind, parent, version -> ProductReviewTarget in
            guard let owned = parents[kind]?.first(where: { $0.id == parent }) else { throw blocked("Selected product does not belong to the exact app.") }
            let type = kind == .inAppPurchase ? owned.attribute("inAppPurchaseType") : kind == .subscription ? "AUTO_RENEWABLE" : "SUBSCRIPTION_GROUP"
            guard let type else { throw blocked("Product type is unverified.") }
            return .init(kind: kind, parentID: parent, versionID: version, productType: type, groupID: kind == .subscription ? owned.relationshipID("group") : nil)
        }
        var originalRun: String?, submission: String?, itemIDs: [String: String] = [:]
        if let (original, journal) = recovery {
            guard let sealed = original.draft.operations.first?.productReview?.snapshot,
                  sealed.appID == appID, sealed.platform == platform, sealed.identity == identity, sealed.targets == targets,
                  sealed.appVersion == appVersion, sealed.projectID == projectID, sealed.projectPolicySHA256 == projectPolicySHA256,
                  let known = submissionID(plan: original, journal: journal) else { throw blocked("Known-draft recovery needs the exact original targets, identity and recorded submission ID.") }
            originalRun = journal.runID; submission = known
            var recorded = completedItems(plan: original, journal: journal)
            if let pending = journal.pending(plan: original), let key = original.operation(pending.operationID)?.productReview?.targetKey {
                let evidence = journal.evidence(pending.id)
                if let item = evidence["item_id"] {
                    guard case .string(let id) = item, evidence["target_key"] == .string(key), evidence["submission_id"] == .string(known)
                    else { throw blocked("The recorded review item does not belong to this draft and target.") }
                    recorded[key] = id
                }
            }
            itemIDs = try await draftItems(client: client, submissionID: known, appID: appID, platform: platform, targets: targets, requiredIDs: nil, appVersion: appVersion)
            guard recorded.allSatisfy({ itemIDs[$0.key] == $0.value }) else { throw blocked("An original draft item was replaced. Reconcile the original run.") }
        }
        let facts = try await capture(client: client, appID: appID, platform: platform, targets: targets, appVersion: appVersion, added: Set(itemIDs.keys),
                                      sealed: originalSnapshot?.facts["appStoreVersion"])
        if let originalSnapshot, originalSnapshot.facts != facts { throw blocked("The original submission contents changed. Reconcile the original run.") }
        let app = try await client.getApp(id: appID)
        guard let bundle = app.attributes?.bundleId else { throw blocked("Exact app bundle identity is absent.") }
        let snapshot = ProductReviewSnapshot(appID: appID, bundleID: bundle, platform: platform, identity: identity, projectID: projectID, projectPolicySHA256: projectPolicySHA256, targets: targets,
            facts: facts, recoverySubmissionID: submission, recoveryItems: itemIDs, originalRunID: originalRun, appVersion: appVersion)
        try snapshot.validate()
        if submission == nil { try await noOpenSubmission(client: client, appID: appID, platform: platform) }
        return try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: at), appID: appID, operations: ProductReviewOperation.operations(snapshot)))
    }
    public static func validate(client: ASCClient, operation: ProductReviewOperation, plan: ProductPagePlan,
                                journal: ProductPageJournal, identity: APICredentialIdentity?, projectPolicySHA256: String?) async throws -> String? {
        let snapshot = operation.snapshot
        guard identity == snapshot.identity else { throw blocked("Selected signing identity differs from the sealed product-review identity.") }
        guard snapshot.projectPolicySHA256 == projectPolicySHA256 else { throw blocked("Project policy changed or was not supplied for the sealed review.") }
        let before = completedItems(plan: plan, journal: journal)
        // Adding an item submits nothing, so the whole storefront is read again only before creation and submission.
        let facts = try await capture(client: client, appID: snapshot.appID, platform: snapshot.platform, targets: snapshot.targets,
                                      appVersion: snapshot.appVersion, added: Set(before.keys),
                                      sealed: snapshot.facts["appStoreVersion"], readsListing: operation.phase != .addItem)
        guard facts == snapshot.facts else { throw blocked("Review contents, ownership, price, release policy or approval evidence changed. Prepare a new plan.") }
        if operation.phase == .createSubmission {
            try await noOpenSubmission(client: client, appID: snapshot.appID, platform: snapshot.platform)
            return nil
        }
        guard let id = submissionID(plan: plan, journal: journal) else { throw blocked("The original plan has no completed exact submission reference.") }
        let selectedTargets = snapshot.targets.filter { before[$0.key] != nil }
        _ = try await draftItems(client: client, submissionID: id, appID: snapshot.appID, platform: snapshot.platform,
                                targets: selectedTargets, requiredIDs: before, appVersion: snapshot.appVersion.flatMap { before[$0.key] != nil ? $0 : nil })
        if operation.phase == .submit, Set(before.keys) != Set(snapshot.itemKeys) { throw blocked("Every exact planned version must be recorded before submission.") }
        return id
    }
    public static func submissionID(plan: ProductPagePlan, journal: ProductPageJournal) -> String? {
        if let id = plan.draft.operations.first?.productReview?.snapshot.recoverySubmissionID { return id }
        guard let op = plan.draft.operations.first(where: { $0.productReview?.phase == .createSubmission }),
              let effect = plan.effects.first(where: { $0.operationID == op.id }),
              case .string(let id)? = journal.evidence(effect.id)["submission_id"] else { return nil }
        return id
    }
    public static func completedItems(plan: ProductPagePlan, journal: ProductPageJournal) -> [String: String] {
        var ids = plan.draft.operations.first?.productReview?.snapshot.recoveryItems ?? [:]
        for op in plan.draft.operations {
            guard let target = op.productReview?.targetKey, let effect = plan.effects.first(where: { $0.operationID == op.id }),
                  case .string(let id)? = journal.completed(effect.id)?.evidence["item_id"] else { continue }
            ids[target] = id
        }
        return ids
    }
    public static func observe(client: ASCClient, operation: ProductReviewOperation, plan: ProductPagePlan,
                               journal: ProductPageJournal, evidence: [String: JSONValue]) async throws -> [String: JSONValue]? {
        guard case .string(let id)? = evidence["resource_id"], case .string(let submission)? = evidence["submission_id"] else { return nil }
        let snapshot = operation.snapshot
        var result = evidence
        if operation.phase == .submit {
            let remote = try await client.getReviewSubmission(id: submission, includeApp: true)
            guard remote.id == submission, remote.relationshipID("app") == snapshot.appID,
                  remote.attribute("platform") == snapshot.platform, submittedStates.contains(remote.attribute("state") ?? "") else { return nil }
            _ = try await exactItems(client: client, submissionID: submission, targets: snapshot.targets, requiredIDs: completedItems(plan: plan, journal: journal), appVersion: snapshot.appVersion)
            if let appVersion = snapshot.appVersion {
                let version = try await client.productReviewAppVersion(id: appVersion.versionID)
                try verifyAppVersion(version, appID: snapshot.appID, platform: snapshot.platform, target: appVersion)
                guard case .object(let sealed)? = snapshot.facts["appStoreVersion"],
                      version.attributes?["versionString"] == sealed["versionString"],
                      version.attributes?["releaseType"] == sealed["releaseType"],
                      (version.attributes?["earliestReleaseDate"] ?? .null) == sealed["earliestReleaseDate"],
                      try await submittedRolloutMatches(client: client, version: version, complete: remote.attribute("state") == "COMPLETE",
                                                        sealed: sealed["phasedRelease"]),
                      try await jointListing(client: client, versionID: appVersion.versionID, sealed: .object(sealed))["listingSHA256"] == sealed["listingSHA256"] else {
                    throw blocked("The submitted app version, release policy or storefront differs from the approved joint review.")
                }
            }
            result["submission_state"] = remote.attributes?["state"]
        } else {
            var ids = completedItems(plan: plan, journal: journal)
            if let key = operation.targetKey { ids[key] = id }
            let expected = snapshot.targets.filter { ids[$0.key] != nil }
            _ = try await draftItems(client: client, submissionID: submission, appID: snapshot.appID, platform: snapshot.platform,
                                    targets: expected, requiredIDs: ids, appVersion: snapshot.appVersion.flatMap { ids[$0.key] != nil ? $0 : nil })
            result["submission_state"] = "READY_FOR_REVIEW"
        }
        result["observation"] = "matched"
        result["approval_verified"] = false; result["sale_verified"] = false
        return result
    }
    public static func draftItems(client: ASCClient, submissionID: String, appID: String, platform: String,
                                  targets: [ProductReviewTarget], requiredIDs: [String: String]?, appVersion: ProductReviewAppVersion? = nil) async throws -> [String: String] {
        let draft = try await client.getReviewSubmission(id: submissionID, includeApp: true)
        guard draft.type == "reviewSubmissions", draft.id == submissionID, link(draft, "app", type: "apps", id: appID),
              draft.attribute("platform") == platform, draft.attribute("state") == "READY_FOR_REVIEW",
              (draft.attributes?["submittedDate"] ?? .null) == .null else {
            throw blocked("The selected app and platform must own a never-submitted READY_FOR_REVIEW draft.")
        }
        return try await exactItems(client: client, submissionID: submissionID, targets: targets, requiredIDs: requiredIDs, appVersion: appVersion, draft: true)
    }
    public static func exactItems(client: ASCClient, submissionID: String, targets: [ProductReviewTarget], requiredIDs: [String: String]?,
                                  appVersion: ProductReviewAppVersion? = nil, draft: Bool = false) async throws -> [String: String] {
        let items = try await client.productReviewItems(submissionID: submissionID)
        guard items.count == targets.count + (appVersion == nil ? 0 : 1) else { throw blocked("Review draft contains missing or unrelated items; it was not changed.") }
        let allowedStates: Set<String> = draft ? ["READY_FOR_REVIEW"] : ["READY_FOR_REVIEW", "ACCEPTED", "APPROVED", "REJECTED"]
        var result: [String: String] = [:]
        for item in items {
            guard let state = item.attribute("state"), allowedStates.contains(state) else {
                throw blocked("A review item was removed, has no verifiable state or is ineligible for this review phase.")
            }
            let key: String, relationship: String
            if let appVersion, link(item, "appStoreVersion", type: "appStoreVersions", id: appVersion.versionID) {
                key = appVersion.key; relationship = "appStoreVersion"
            } else if let target = targets.first(where: { link(item, $0.kind.relationship, type: $0.kind.versionType, id: $0.versionID) }) {
                key = target.key; relationship = target.kind.relationship
            } else { throw blocked("Review item has no matching version in the exact plan.") }
            guard item.type == "reviewSubmissionItems", AssetLibraryPlan.validID(item.id), result[key] == nil,
                  requiredIDs == nil || requiredIDs?[key] == item.id else { throw blocked("Review item IDs or version targets differ from the exact plan.") }
            if let owner = item.relationshipID("reviewSubmission"), owner != submissionID { throw blocked("Foreign review item parent.") }
            for (name, relation) in item.relationships ?? [:] where name != "reviewSubmission" && name != relationship {
                guard case .object(let fields) = relation else { throw blocked("Review item relationship is not an object.") }
                if let data = fields["data"], data != .null, data != .array([]) {
                    throw blocked("Review item contains another target relationship.")
                }
            }
            result[key] = item.id
        }
        return result
    }
    /// An unobserved platform or state blocks too.
    public static func noOpenSubmission(client: ASCClient, appID: String, platform: String) async throws {
        let submissions = try await client.listReviewSubmissions(appID: appID)
        guard let blocking = submissions.first(where: { row in
            guard let known = row.attributes?.platform, let state = row.attributes?.state else { return true }
            return known == platform && state != "COMPLETE"
        }) else { return }
        let state = blocking.attributes?.state
        let resolution: JSONValue = state == "READY_FOR_REVIEW"
            ? "If an earlier product-review run created this draft, prepare again with --recover-run-id <that run> to adopt it; otherwise empty or submit it in App Store Connect first. Pellar never joins another draft."
            : "Wait until this submission is COMPLETE (or resolve it in App Store Connect), then prepare again. Pellar never joins or cancels it."
        throw OpsError(code: .interactionRequired,
            message: "Review submission \(blocking.id) (\(state ?? "unobserved state")) blocks creating a separate product submission on \(platform).",
            details: ["blockingSubmission": .object(["id": .string(blocking.id), "platform": blocking.attributes?.platform.map(JSONValue.string) ?? .null,
                "state": state.map(JSONValue.string) ?? .null]),
                "nextAction": .object(["kind": "resolve_blocking_review_submission", "submissionID": .string(blocking.id), "resolution": resolution])])
    }
    public static func status(client: ASCClient, plan: ProductPagePlan, journal: ProductPageJournal) async throws -> [String: JSONValue] {
        guard let snapshot = plan.draft.operations.first?.productReview?.snapshot else { throw blocked("Select a product review plan.") }
        var rows: [JSONValue] = []
        for target in snapshot.targets {
            let version = try await client.productReviewVersion(kind: target.kind, id: target.versionID)
            try checkVersion(version, kind: target.kind, parent: target.parentID)
            guard version.id == target.versionID else { throw blocked("Version status returned another ID.") }
            rows.append(.object(["target": .string(target.key), "version": version.publicJSON(extraKeys: ["state", "version"]),
                "approved": .bool(version.attribute("state") == "APPROVED")]))
        }
        var result: [String: JSONValue] = ["runID": .string(journal.runID), "localStatus": .string(journal.status(plan: plan)),
            "versions": .array(rows), "saleNotVerified": true]
        if let target = snapshot.appVersion {
            let version = try await client.productReviewAppVersion(id: target.versionID)
            try verifyAppVersion(version, appID: snapshot.appID, platform: snapshot.platform, target: target)
            result["appStoreVersion"] = version.publicJSON(extraKeys: ["appVersionState", "releaseType", "earliestReleaseDate"])
        }
        if let id = submissionID(plan: plan, journal: journal) {
            let submission = try await client.getReviewSubmission(id: id, includeApp: true)
            guard submission.relationshipID("app") == snapshot.appID, submission.attribute("platform") == snapshot.platform else { throw blocked("Recorded submission no longer proves its app/platform identity.") }
            result["submission"] = submission.publicJSON(extraKeys: ["state"])
            result["items"] = .array(try await client.productReviewItems(submissionID: id).map { $0.publicJSON(extraKeys: ["state", "error", "errors"]) })
        } else { result["submission"] = .null; result["attribution"] = "unknown_without_recorded_submission_id" }
        return result
    }
    static func capture(client: ASCClient, appID: String, platform: String, targets: [ProductReviewTarget],
                        appVersion: ProductReviewAppVersion?, added: Set<String>,
                        sealed: JSONValue?, readsListing: Bool = true) async throws -> [String: JSONValue] {
        let app = try await client.getApp(id: appID)
        guard app.id == appID, let bundle = app.attributes?.bundleId else { throw blocked("Exact app identity is absent.") }
        let owned = try await ownedParents(client: client, appID: appID)
        var result: [String: JSONValue]
        if let appVersion {
            result = ["appStoreVersion": try await appVersionFacts(client: client, appID: appID, platform: platform, target: appVersion,
                                                                added: added.contains(appVersion.key), sealed: sealed, readsListing: readsListing),
                      "approvedTypes": .object([:])]
        } else {
            result = try await independentReviewFacts(client: client, appID: appID, platform: platform, targets: targets, owned: owned)
        }
        var facts: [String: JSONValue] = [:]
        for target in targets {
            guard let parent = owned[target.kind]?.first(where: { $0.id == target.parentID }) else { throw blocked("Foreign product parent.") }
            if target.kind == .inAppPurchase {
                guard parent.attribute("inAppPurchaseType") == target.productType, parent.attributes?["contentHosting"] == .bool(false),
                      ["CONSUMABLE", "NON_CONSUMABLE", "NON_RENEWING_SUBSCRIPTION"].contains(target.productType) else { throw blocked("Unsupported or changed IAP type/content-hosting.") }
            }
            let version = try await client.productReviewVersion(kind: target.kind, id: target.versionID)
            try checkVersion(version, kind: target.kind, parent: target.parentID)
            guard version.id == target.versionID else { throw blocked("Exact version read returned another version.") }
            guard version.attribute("state") == (added.contains(target.key) ? "READY_FOR_REVIEW" : "PREPARE_FOR_SUBMISSION") else { throw blocked("Selected version is not editable for this exact phase.") }
            let localizations = try await client.productReviewLocalizations(kind: target.kind, versionID: target.versionID)
            guard !localizations.isEmpty, Set(localizations.compactMap { $0.attribute("locale") }).count == localizations.count,
                  localizations.allSatisfy({ !($0.attribute("name") ?? "").isEmpty && !($0.attribute("locale") ?? "").isEmpty
                      && (target.kind == .subscriptionGroup || !($0.attribute("description") ?? "").isEmpty) }) else {
                throw missing("product_version_localizations_missing", target: target, appID: appID)
            }
            var row: [String: JSONValue] = ["parent": stable(parent),
                "version": stable(version),
                "localizations": .array(localizations.map { $0.publicJSON(extraKeys: safeAttributes) }),
                "images": .array(try await client.productReviewImages(kind: target.kind, versionID: target.versionID).map { $0.publicJSON(extraKeys: safeAttributes) }),
                "pricing": .object(try await client.productReviewPriceFacts(kind: target.kind, parentID: target.parentID))]
            if target.kind != .subscriptionGroup {
                guard let screenshot = try await client.productReviewScreenshot(kind: target.kind, parentID: target.parentID) else {
                    throw missing("product_review_screenshot_missing", target: target, appID: appID)
                }
                guard screenshot.type == target.kind.screenshotType, AssetLibraryPlan.validID(screenshot.id) else { throw blocked("Review screenshot identity is unproven.") }
                guard screenshotReady(screenshot) else {
                    throw OpsError(code: .interactionRequired, message: "Existing review screenshot processing is incomplete; do not reserve a replacement implicitly.", details: [
                        "screenshot": screenshot.publicJSON(extraKeys: safeAttributes), "nextAction": ["kind": "run", "command": .array([
                            "pellar", "product-review", "screenshot-inspect", "--app", appID, "--kind", target.kind.rawValue, "--parent", target.parentID].map(JSONValue.string))]])
                }
                row["screenshot"] = screenshot.publicJSON(extraKeys: safeAttributes)
            }
            if target.kind == .subscription {
                guard parent.relationshipID("group") == target.groupID, let group = target.groupID else { throw blocked("Subscription group identity drifted.") }
                let versions = try await client.productReviewVersions(kind: .subscriptionGroup, parentID: group)
                for version in versions { try checkVersion(version, kind: .subscriptionGroup, parent: group) }
                let approved = versions.filter { $0.attribute("state") == "APPROVED" }
                if approved.isEmpty, !targets.contains(where: { $0.kind == .subscriptionGroup && $0.parentID == group }) { throw blocked("A new subscription group needs its exact group version in the same review target set.") }
                row["approvedGroupVersions"] = .array(approved.map { $0.publicJSON(extraKeys: ["version", "state"]) })
            }
            if target.kind == .subscriptionGroup {
                let versions = try await client.productReviewVersions(kind: .subscriptionGroup, parentID: target.parentID)
                for version in versions { try checkVersion(version, kind: .subscriptionGroup, parent: target.parentID) }
                if !versions.contains(where: { $0.attribute("state") == "APPROVED" }), !targets.contains(where: { $0.kind == .subscription && $0.groupID == target.parentID }) { throw blocked("A new subscription group cannot be submitted without its exact subscription.") }
            }
            facts[target.key] = .object(row)
        }
        result["app"] = .object(["id": .string(appID), "bundleID": .string(bundle)])
        result["targets"] = .object(facts)
        return result
    }
    static func independentReviewFacts(client: ASCClient, appID: String, platform: String, targets: [ProductReviewTarget],
                                       owned: [ProductReviewKind: [ASCAssetLibraryResource]]) async throws -> [String: JSONValue] {
        let appVersions = try await client.productReviewAppVersions(appID: appID, platform: platform)
        guard let approvedApp = appVersions.first(where: { version in
            let modern = version.attribute("appVersionState"), legacy = version.attribute("appStoreState")
            return version.type == "appStoreVersions" && AssetLibraryPlan.validID(version.id) && version.relationshipID("app") == appID && version.attribute("platform") == platform
                && (modern == "READY_FOR_DISTRIBUTION" || (modern == nil && legacy == "READY_FOR_SALE"))
                && (legacy == nil || ["READY_FOR_SALE", "READY_FOR_DISTRIBUTION"].contains(legacy!))
        }) else { throw blocked("No approved app version was found. Use product-review inspect --platform to select the app version and build for joint review.") }
        var approvals: [String: JSONValue] = [:]
        let requiredTypes = Set(targets.filter { $0.kind != .subscriptionGroup }.map(\.productType))
            .union(targets.contains(where: { $0.kind == .subscriptionGroup }) ? ["AUTO_RENEWABLE"] : [])
        for kind in [ProductReviewKind.inAppPurchase, .subscription] {
            for parent in owned[kind] ?? [] {
                let type = kind == .subscription ? "AUTO_RENEWABLE" : parent.attribute("inAppPurchaseType") ?? ""
                guard requiredTypes.contains(type), approvals[type] == nil else { continue }
                let versions = try await client.productReviewVersions(kind: kind, parentID: parent.id)
                for version in versions { try checkVersion(version, kind: kind, parent: parent.id) }
                if let prior = versions.first(where: { $0.attribute("state") == "APPROVED" }) {
                    approvals[type] = .object(["parentID": .string(parent.id), "version": prior.publicJSON(extraKeys: ["version", "state"])])
                }
            }
        }
        guard requiredTypes.allSatisfy({ approvals[$0] != nil }) else { throw blocked("This product type lacks prior approval. Use product-review inspect --platform to select --app-store-version-id and --build-id for joint review.") }
        return ["approvedApp": approvedApp.publicJSON(extraKeys: ["appVersionState"]), "approvedTypes": .object(approvals)]
    }
    static func checkVersion(_ version: ASCAssetLibraryResource, kind: ProductReviewKind, parent: String) throws {
        guard AssetLibraryPlan.validID(version.id), version.type == kind.versionType, link(version, kind.rawValue, type: kind.parentType, id: parent),
              knownVersionStates.contains(version.attribute("state") ?? "") else { throw blocked("Exact product version parent or state is unproven.") }
    }
    public static func screenshotReady(_ resource: ASCAssetLibraryResource) -> Bool {
        if case .object(let delivery)? = resource.attributes?["assetDeliveryState"] { return delivery["state"] == .string("COMPLETE") }
        return false
    }
    static func missing(_ reason: String, target: ProductReviewTarget, appID: String) -> OpsError {
        let action: JSONValue = reason.hasPrefix("product_review_screenshot")
            ? .object(["kind": "select_material", "command": .array(["pellar", "product-review", "screenshot-prepare", "--app", appID, "--kind", target.kind.rawValue, "--parent", target.parentID].map(JSONValue.string)), "requiredInput": "--file <review screenshot>"])
            : .object(["kind": "prepare_exact_api", "operationID": .string(target.kind == .inAppPurchase ? "inAppPurchaseLocalizationsV2_createInstance" : target.kind == .subscription ? "subscriptionLocalizationsV2_createInstance" : "subscriptionGroupLocalizationsV2_createInstance"), "versionID": .string(target.versionID), "requiredInput": "locale and reviewed display name/description", "input": .object(["body": .object(["data": .object(["relationships": .object(["version": .object(["data": .object(["type": .string(target.kind.versionType), "id": .string(target.versionID)])])])])])])])
        return .init(code: .interactionRequired, message: reason, details: ["nextAction": action])
    }
    static func link(_ resource: ASCAssetLibraryResource, _ name: String, type: String, id: String) -> Bool {
        guard case .object(let relation)? = resource.relationships?[name], case .object(let data)? = relation["data"] else { return false }
        return data["type"] == .string(type) && data["id"] == .string(id)
    }
    static func identifier(_ value: String) throws -> String {
        guard AssetLibraryPlan.validID(value) else { throw blocked("Invalid exact product review identifier.") }; return value
    }
    static func stable(_ resource: ASCAssetLibraryResource) -> JSONValue {
        guard case .object(var row) = resource.publicJSON(extraKeys: safeAttributes), case .object(var attrs)? = row["attributes"] else { return .null }
        for key in ["state", "createdDate", "lastModifiedDate"] { attrs.removeValue(forKey: key) }
        row["attributes"] = .object(attrs); return .object(row)
    }
    static func blocked(_ text: String) -> OpsError { ProductReviewSnapshot.blocked(text) }
}
