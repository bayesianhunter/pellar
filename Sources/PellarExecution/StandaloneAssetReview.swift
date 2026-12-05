import Foundation
import PellarASC
import PellarCore

public enum StandaloneAssetReview {
    public static func relationship(_ asset: AssetLibraryPlan.LibraryAsset) -> String {
        asset.mediaType == "IMAGE" ? "appAssetLibraryImage" : "appAssetLibraryVideo"
    }
    public static func resourceType(_ asset: AssetLibraryPlan.LibraryAsset) -> String {
        asset.mediaType == "IMAGE" ? "appAssetLibraryImages" : "appAssetLibraryVideos"
    }
    public static func key(_ asset: AssetLibraryPlan.LibraryAsset) -> String { asset.mediaType + ":" + asset.id }

    public static func prepare(client: ASCClient, appID: String, platform: String, versionID: String,
        images: [String], videos: [String], at date: Date) async throws -> ProductPagePlan {
        let library = try await client.getAssetLibrary(appID: appID)
        guard library.type == "appAssetLibraries", AssetLibraryPlan.validID(library.id) else { throw blocked("App asset library identity is unproven.") }
        var assets: [AssetLibraryPlan.LibraryAsset] = []
        for (type, ids) in [("IMAGE", images), ("VIDEO", videos)] {
            for id in ids {
                let media = try await client.getAssetLibraryMedia(id: id, mediaType: type)
                guard let name = media.attribute("fileName"),
                      let size = AssetLibraryReference.integer(media.attributes?["fileSize"]),
                      let category = media.attribute("category"), let spec = media.attribute("specId") else {
                    throw blocked("Review asset metadata is incomplete.")
                }
                assets.append(.init(id: id, mediaType: type, fileName: name, fileSize: size, category: category, specID: spec))
            }
        }
        let op = ProductPagePlan.Operation(id: "review-assets", action: .submitLibraryAssets,
            platform: platform, libraryID: library.id, reviewVersionID: versionID, reviewAssets: assets)
        let plan = try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: date), appID: appID, operations: [op]))
        try await validate(client: client, appID: appID, operation: op)
        try await validateNoOpenSubmission(client: client, appID: appID, platform: platform)
        return plan
    }

    public static func validateNoOpenSubmission(client: ASCClient, appID: String, platform: String) async throws {
        let submissions = try await client.listReviewSubmissions(appID: appID)
        guard submissions.allSatisfy({ submission in
            guard let observedPlatform = submission.attributes?.platform else { return false }
            return observedPlatform != platform || submission.attributes?.state == "COMPLETE"
        }) else { throw blocked("An existing or unproven review submission prevents isolated asset review on this platform.") }
    }

    public static func validate(client: ASCClient, appID: String, operation op: ProductPagePlan.Operation) async throws {
        guard op.action == .submitLibraryAssets, op.reviewAssets?.isEmpty == false else { throw blocked("A standalone asset review operation is required.") }
        try await validateParent(client: client, appID: appID, operation: op)
        for asset in op.reviewAssets! { try await validateAsset(client: client, libraryID: op.libraryID!, asset: asset) }
    }

    public static func validateParent(client: ASCClient, appID: String, operation op: ProductPagePlan.Operation) async throws {
        guard let versionID = op.reviewVersionID, let libraryID = op.libraryID, let platform = op.platform else {
            throw blocked("The review operation has no exact library/version/platform binding.")
        }
        let library = try await client.getAssetLibrary(appID: appID)
        guard library.type == "appAssetLibraries", library.id == libraryID else { throw blocked("The sealed library no longer belongs to this app.") }
        let version = try await client.getAppStoreVersion(id: versionID, includeApp: true)
        let state = version.attributes?.appVersionState ?? version.attributes?.appStoreState
        let legacy = version.attributes?.appStoreState.map { $0 == "READY_FOR_SALE" ? "READY_FOR_DISTRIBUTION" : $0 }
        if let modern = version.attributes?.appVersionState, let legacy, modern != legacy {
            throw blocked("Conflicting current and legacy version states cannot prove a live review version.")
        }
        guard version.id == versionID,
              version.relationships?.app?.data?.id == appID, version.relationships?.app?.data?.type == "apps",
              version.attributes?.platform == platform,
              ["READY_FOR_DISTRIBUTION", "READY_FOR_SALE"].contains(state ?? "") else {
            throw blocked("Standalone asset review requires the sealed app/platform version to remain live; first-version assets must be reviewed with that version.")
        }
    }

    public static func validateAsset(client: ASCClient, libraryID: String, asset: AssetLibraryPlan.LibraryAsset) async throws {
        let media = try await client.getAssetLibraryMedia(id: asset.id, mediaType: asset.mediaType)
        guard media.id == asset.id, media.type == resourceType(asset),
              media.attribute("fileName") == asset.fileName,
              AssetLibraryReference.integer(media.attributes?["fileSize"]) == asset.fileSize,
              media.attribute("category") == asset.category, media.attribute("specId") == asset.specID,
              media.attribute("state") == "PREPARE_FOR_SUBMISSION" else {
            throw blocked("The exact asset metadata or processed, unsubmitted state changed; prepare a new review plan.")
        }
        var cursor: String?, seen = Set<String>(), owned = false
        repeat {
            let page = try await client.listAssetLibraryMedia(libraryID: libraryID, mediaType: asset.mediaType, limit: 200, cursor: cursor)
            owned = page.items.contains { $0.id == asset.id && $0.type == resourceType(asset) }
            if owned { break }
            cursor = page.pagination.nextCursor
            if page.pagination.hasMore && (cursor == nil || !seen.insert(cursor!).inserted) {
                throw blocked("Library ownership listing is incomplete or repeated.")
            }
            if !page.pagination.hasMore { cursor = nil }
        } while cursor != nil
        guard owned else { throw blocked("The review asset is not in the sealed app library.") }
        try await validateUnplacedAsset(client: client, asset: asset)
    }

    public static func validateUnplacedAsset(client: ASCClient, asset: AssetLibraryPlan.LibraryAsset) async throws {
        let placements = try await client.listAssetLibraryPlacements(assetID: asset.id, mediaType: asset.mediaType, limit: 200)
        guard placements.items.isEmpty, !placements.pagination.hasMore else {
            throw blocked("Standalone review is limited to unplaced assets; assigned material must follow its parent review.")
        }
    }

    public static func onlyPlannedItems(client: ASCClient, submissionID: String,
        assets: [AssetLibraryPlan.LibraryAsset], itemIDs: [String: JSONValue]) async throws -> Bool {
        guard !assets.isEmpty, itemIDs.count == assets.count else { return false }
        let items = try await client.listReviewSubmissionStorePageItems(submissionID: submissionID, includeAssets: true)
        guard items.count == assets.count, Set(items.map(\.id)).count == items.count else { return false }
        for asset in assets {
            guard case .string(let id)? = itemIDs[key(asset)],
                  let item = items.first(where: { $0.id == id && $0.type == "reviewSubmissionItems" }),
                  case .object(let relationshipData)? = item.relationships?[relationship(asset)],
                  case .object(let target)? = relationshipData["data"],
                  target["id"] == .string(asset.id), target["type"] == .string(resourceType(asset)) else { return false }
            if let parent = item.relationshipID("reviewSubmission"), parent != submissionID { return false }
            for (name, value) in item.relationships ?? [:] {
                guard name != relationship(asset), name != "reviewSubmission" else { continue }
                if case .object(let fields) = value, let data = fields["data"], data != .null, data != .array([]) { return false }
            }
        }
        return true
    }

    public static func status(client: ASCClient, plan: ProductPagePlan, journal: ProductPageJournal) async throws -> [String: JSONValue] {
        try plan.validate()
        guard journal.events.first?.planHash == plan.planHash,
              let op = plan.draft.operations.first, op.action == .submitLibraryAssets, let effect = plan.effects.first else {
            throw blocked("Status requires the original standalone asset review plan and journal.")
        }
        let evidence = journal.completed(effect.id)?.evidence ?? journal.evidence(effect.id)
        guard case .string(let id)? = evidence["submission_id"],
              case .object(let items)? = evidence["asset_item_ids"] else {
            throw blocked("Exact submission/item identities are not recorded; reconcile the original run without replaying writes.")
        }
        let submission = try await client.getReviewSubmission(id: id, includeApp: true)
        guard submission.type == "reviewSubmissions", submission.id == id,
              submission.relationshipID("app") == plan.draft.appID, submission.attribute("platform") == op.platform,
              try await onlyPlannedItems(client: client, submissionID: id, assets: op.reviewAssets!, itemIDs: items) else {
            throw blocked("Recorded asset submission ownership or exact item set is no longer proven.")
        }
        var rows: [JSONValue] = [], states: [String] = []
        for asset in op.reviewAssets! {
            let media = try await client.getAssetLibraryMedia(id: asset.id, mediaType: asset.mediaType)
            guard media.id == asset.id, media.type == resourceType(asset) else { throw blocked("Asset status returned a different resource.") }
            states.append(media.attribute("state") ?? "unknown"); rows.append(media.publicJSON)
        }
        let approved = submission.attribute("state") == "COMPLETE" && states.allSatisfy { $0 == "APPROVED" }
        return ["submission": submission.publicJSON(extraKeys: ["platform", "submittedDate"]), "assets": .array(rows),
            "allAssetsApproved": .bool(approved), "storefrontVisibility": "not_verified",
            "nextAction": .string(approved ? "review_separate_placement_scope" : "inspect_asset_states_and_follow_up")]
    }

    private static func blocked(_ message: String) -> OpsError { .init(code: .interactionRequired, message: message) }
}
