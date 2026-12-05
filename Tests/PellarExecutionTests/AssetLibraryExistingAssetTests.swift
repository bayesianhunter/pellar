import PellarASC
import PellarCore
import Foundation
import Testing

@testable import PellarExecution

/// Uploaded but never-placed assets must stay placeable or deletable through the material channel.
private enum ExistingAssetFixture {
    static let time = "2026-10-22T00:00:00Z"
    static let now = ISO8601DateFormatter().date(from: time)!
    static let group = "synthetic-duo"
    static let leftover = ["asset-0000a001", "asset-0000a002", "asset-0000a003"]
    static func reference() throws -> AssetLibraryReference {
        let text = #"""
        {"features":[{"featureId":"APP_STORE_VERSIONS","placementPolicies":[
          {"placementType":"APP_SCREENSHOT","groupLimits":[{"groupIds":["synthetic-duo","synthetic-ipad"],"maxCount":10}]}]}],
          "placementProfileGroups":[{"placementProfileGroupId":"synthetic-duo","platform":"IOS","displayClassId":"IPHONE_DUO"},
            {"placementProfileGroupId":"synthetic-ipad","platform":"IOS","displayClassId":"IPAD_13"}],
          "displayClasses":[{"displayClassId":"IPHONE_DUO","deviceFamily":"IPHONE"},{"displayClassId":"IPAD_13","deviceFamily":"IPAD"}],
          "placementTypes":[{"placementTypeId":"APP_SCREENSHOT","acceptsAssetCategories":["APP_SCREENSHOTS_AND_PREVIEWS"],
            "specMappings":[{"placementGroupId":"synthetic-duo","specs":["duo-image"]},{"placementGroupId":"synthetic-ipad","specs":["ipad-image"]}]}],
          "imageSpecs":[
            {"specId":"duo-image","dimensions":{"minWidth":2,"maxWidth":2,"minHeight":2,"maxHeight":2},"compatiblePlacementTypes":["APP_SCREENSHOT"],"alphaAllowed":false,"fileExtensions":["png"],"maxFileSize":100000,"mimeTypes":["image/png"]},
            {"specId":"ipad-image","dimensions":{"minWidth":4,"maxWidth":4,"minHeight":4,"maxHeight":4},"compatiblePlacementTypes":["APP_SCREENSHOT"],"alphaAllowed":false,"fileExtensions":["png"],"maxFileSize":100000,"mimeTypes":["image/png"]}],
          "videoSpecs":[]}
        """#
        return .init(id: "ref", attributes: try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)))
    }
    static func asset(_ id: String, spec: String = "duo-image") -> AssetLibraryPlan.LibraryAsset {
        .init(id: id, mediaType: "IMAGE", fileName: "\(id).png", fileSize: 1_234, category: "APP_SCREENSHOTS_AND_PREVIEWS", specID: spec)
    }
    static func target(_ assets: [String]) -> AssetLibraryPlan.Target {
        .init(id: "target", localizationID: "locale", locale: "en-US", placementType: "APP_SCREENSHOT",
            placementGroup: group, displayClass: "IPHONE_DUO", platform: "IOS",
            baseline: [.init(id: "old-1", assetID: "asset-old", mediaType: "IMAGE", placementType: "APP_SCREENSHOT")],
            order: [.init(placementID: "old-1")] + assets.map { .init(assetID: $0) })
    }
    static func context(_ draft: AssetLibraryPlan.Draft) throws -> (root: URL, plan: AssetLibraryPlan,
        store: AssetLibraryJournalStore, server: ExistingAssetServer, execution: AssetLibraryExecution, journal: AssetLibraryJournal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("asset-existing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let plan = try AssetLibraryPlan.create(draft)
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let server = ExistingAssetServer(plan)
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: NoBinary(),
            now: { now }, sleep: {})
        return (root, plan, store, server, execution, try store.start(plan: plan, at: now))
    }
    static func draft(placing: [String] = [], deleting: [String] = []) throws -> AssetLibraryPlan.Draft {
        .init(createdAt: time, appID: "app", libraryID: "library", reference: try reference(), files: [],
            targets: placing.isEmpty ? [] : [target(placing)], assets: placing.map { asset($0) },
            deletions: deleting.map { asset($0) })
    }
    static func grant(_ plan: AssetLibraryPlan, _ journal: AssetLibraryJournal, _ actions: [AssetLibraryAction]) throws -> AssetLibraryAuthorization {
        .init(planHash: plan.planHash, runID: journal.runID, entries: try actions.map { action in
            .init(authorizationID: "grant-" + action.rawValue, action: action, confirmationText: "Explicit fixture consent for \(action.rawValue).",
                authorizedAt: time, expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)),
                scopeSHA256: try AssetLibraryAuthorization.scope(plan: plan, action: action))
        })
    }
}

private actor NoBinary: BuildUploadBinaryTransporting {
    func upload(operation: ASCUploadOperation, bytes: Data) async throws -> BuildUploadBinaryResponse {
        Issue.record("An existing asset must not be uploaded again.")
        return .init(statusCode: 200)
    }
}

/// Apple behaviour relied on: DELETE is 204 with no body, a deleted asset reads 404, listings show only what exists.
private actor ExistingAssetServer: ASCTransporting {
    private let plan: AssetLibraryPlan
    private var media: [String: [String: JSONValue]] = [:]
    private var placements: [[String: JSONValue]] = []
    private var requests: [ASCRequest] = []
    private var deleteKeepsAsset = false
    init(_ plan: AssetLibraryPlan) {
        self.plan = plan
        placements.append(Self.placement("old-1", "asset-old", "locale"))
        media["asset-old"] = Self.attributes(ExistingAssetFixture.asset("asset-old"), state: "APPROVED")
        for asset in (plan.draft.assets ?? []) + (plan.draft.deletions ?? []) { media[asset.id] = Self.attributes(asset, state: "COMPLETE") }
    }
    func history() -> [ASCRequest] { requests }
    func setState(_ id: String, _ state: String) { media[id]?["state"] = .string(state) }
    func placeElsewhere(_ asset: String) { placements.append(Self.placement("cpp-\(asset)", asset, "other-page")) }
    func clearElsewhere() { placements.removeAll { Self.parent($0) == "other-page" } }
    func keepAssetAfterDelete() { deleteKeepsAsset = true }
    func page(_ localization: String) -> [(id: String, asset: String)] {
        placements.filter { Self.parent($0) == localization }.map { (AssetLibraryReference.string($0["id"])!, Self.asset($0)!) }
    }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        let parts = request.path.split(separator: "/").map(String.init)
        switch (request.method, request.path) {
        case ("GET", "/v1/apps/app/assetLibrary"): return try ok(["id": "library", "type": "appAssetLibraries"])
        case ("GET", "/v1/appAssetLibraryRefData/ref"):
            return try ok(["id": "ref", "type": "appAssetLibraryRefData", "attributes": .object(plan.draft.reference.attributes)])
        case ("GET", "/v1/appAssetLibraries/library/images"):
            return try list(media.keys.sorted().map { ["id": .string($0), "type": "appAssetLibraryImages", "attributes": .object(media[$0]!)] })
        case ("GET", "/v1/appStoreVersionLocalizations/locale"):
            return try ok(["id": "locale", "type": "appStoreVersionLocalizations", "attributes": .object(["locale": "en-US"]),
                "relationships": .object(["appStoreVersion": Self.link("version", "appStoreVersions")])])
        case ("GET", "/v1/appStoreVersions/version"):
            return try ok(["id": "version", "type": "appStoreVersions", "attributes": .object(["appVersionState": "PREPARE_FOR_SUBMISSION"]),
                "relationships": .object(["app": Self.link("app", "apps")])])
        case ("GET", "/v1/appStoreVersionLocalizations/locale/placements"):
            return try list(placements.filter { Self.parent($0) == "locale" })
        case ("POST", "/v1/appAssetLibraryPlacements"):
            let body = try JSONDecoder().decode([String: JSONValue].self, from: try #require(request.body))
            guard case .object(let data)? = body["data"], case .object(let relations)? = data["relationships"],
                  case .object(let image)? = relations["image"], case .object(let link)? = image["data"],
                  let asset = AssetLibraryReference.string(link["id"]), media[asset] != nil else { return .init(statusCode: 409) }
            let item = Self.placement("new-\(placements.count)", asset, "locale")
            placements.append(item)
            return try ok(item)
        case ("POST", "/v1/appAssetLibraryPlacementOrderingRequests"):
            let body = try JSONDecoder().decode([String: JSONValue].self, from: try #require(request.body))
            guard case .object(let data)? = body["data"], case .object(let relations)? = data["relationships"],
                  case .object(let ordered)? = relations["orderedPlacements"] else { return .init(statusCode: 409) }
            let order = AssetLibraryReference.objects(ordered["data"]).compactMap { AssetLibraryReference.string($0["id"]) }
            let others = placements.filter { Self.parent($0) != "locale" }
            placements = order.compactMap { id in placements.first { $0["id"] == .string(id) } } + others
            return try ok(["id": "order-1", "type": "appAssetLibraryPlacementOrderingRequests"])
        default: break
        }
        if parts.count == 4, parts[1] == "appAssetLibraryImages", parts[3] == "placements", request.method == "GET" {
            guard media[parts[2]] != nil else { return .init(statusCode: 404) }
            return try list(placements.filter { Self.asset($0) == parts[2] })
        }
        if parts.count == 3, parts[1] == "appAssetLibraryImages" {
            guard let attributes = media[parts[2]] else { return .init(statusCode: 404) }
            if request.method == "DELETE" {
                // Apple's own guard: an asset still placed cannot be deleted.
                guard !placements.contains(where: { Self.asset($0) == parts[2] }) else { return .init(statusCode: 409) }
                if !deleteKeepsAsset { media[parts[2]] = nil }
                return .init(statusCode: 204)
            }
            return try ok(["id": .string(parts[2]), "type": "appAssetLibraryImages", "attributes": .object(attributes)])
        }
        if parts.count == 3, parts[1] == "appAssetLibraryPlacements", request.method == "GET" {
            guard let found = placements.first(where: { $0["id"] == .string(parts[2]) }) else { return .init(statusCode: 404) }
            return try ok(found)
        }
        throw OpsError(code: .internalError, message: "Unexpected fixture request \(request.method) \(request.path)")
    }
    private func ok(_ data: [String: JSONValue]) throws -> ASCResponse {
        .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(["data": .object(data)])))
    }
    private func list(_ items: [[String: JSONValue]]) throws -> ASCResponse {
        .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(["data": .array(items.map(JSONValue.object))])))
    }
    static func attributes(_ asset: AssetLibraryPlan.LibraryAsset, state: String) -> [String: JSONValue] {
        ["fileName": .string(asset.fileName), "fileSize": .int(asset.fileSize), "category": .string(asset.category),
         "specId": .string(asset.specID), "state": .string(state)]
    }
    static func link(_ id: String, _ type: String) -> JSONValue { .object(["data": .object(["id": .string(id), "type": .string(type)])]) }
    static func relation(_ item: [String: JSONValue], _ key: String) -> String? {
        guard case .object(let relations)? = item["relationships"], case .object(let link)? = relations[key],
              case .object(let data)? = link["data"] else { return nil }
        return AssetLibraryReference.string(data["id"])
    }
    static func asset(_ item: [String: JSONValue]) -> String? { relation(item, "image") }
    static func parent(_ item: [String: JSONValue]) -> String? { relation(item, "appStoreVersionLocalization") }
    static func placement(_ id: String, _ asset: String, _ localization: String) -> [String: JSONValue] {
        ["id": .string(id), "type": "appAssetLibraryPlacements", "attributes": .object(["mediaType": "IMAGE",
            "placementType": "APP_SCREENSHOT", "placementGroup": .string(ExistingAssetFixture.group), "state": "ACTIVE"]),
         "relationships": .object(["image": link(asset, "appAssetLibraryImages"),
            "appStoreVersionLocalization": link(localization, "appStoreVersionLocalizations")])]
    }
}

@Suite("Asset Library existing assets: place without upload, delete only when unplaced")
struct AssetLibraryExistingAssetTests {
    @Test("the three 10-18 leftovers are placed by ID and ordered after the kept baseline, with no upload")
    func leftoversArePlaced() async throws {
        let c = try ExistingAssetFixture.context(try ExistingAssetFixture.draft(placing: ExistingAssetFixture.leftover))
        defer { try? FileManager.default.removeItem(at: c.root) }
        #expect(!c.plan.effects.contains { $0.action == .uploadMedia })
        let journal = try await c.execution.execute(plan: c.plan, store: c.store,
            authorization: ExistingAssetFixture.grant(c.plan, c.journal, [.createPlacements, .orderPlacements]), observeOnly: false)
        #expect(journal.finished)
        #expect(await c.server.page("locale").map(\.asset) == ["asset-old"] + ExistingAssetFixture.leftover)
        let history = await c.server.history()
        #expect(!history.contains { $0.method == "POST" && $0.path.hasPrefix("/v1/appAssetLibraryImages") })
        #expect(!history.contains { $0.method == "DELETE" })
    }

    @Test("a sealed asset that is not processed stops the plan before any write")
    func unprocessedAssetWritesNothing() async throws {
        let c = try ExistingAssetFixture.context(try ExistingAssetFixture.draft(placing: ExistingAssetFixture.leftover))
        defer { try? FileManager.default.removeItem(at: c.root) }
        await c.server.setState("asset-0000a003", "UPLOAD_COMPLETE")
        await #expect(throws: OpsError.self) {
            _ = try await c.execution.execute(plan: c.plan, store: c.store,
                authorization: ExistingAssetFixture.grant(c.plan, c.journal, [.createPlacements, .orderPlacements]), observeOnly: false)
        }
        #expect(try c.store.load(plan: c.plan).head == c.journal.head)
        #expect(await c.server.history().allSatisfy { $0.method == "GET" })
    }

    @Test("an asset whose spec belongs to another display class cannot be sealed onto the Duo group")
    func wrongDisplayClassIsRejected() throws {
        var draft = try ExistingAssetFixture.draft(placing: ["asset-0000a001"])
        draft = .init(createdAt: draft.createdAt, appID: draft.appID, libraryID: draft.libraryID, reference: draft.reference,
            files: [], targets: draft.targets, assets: [ExistingAssetFixture.asset("asset-0000a001", spec: "ipad-image")])
        #expect(throws: OpsError.self) { _ = try AssetLibraryPlan.create(draft) }
    }

    @Test("deletion has its own grant, refuses a placed asset, seals zero placements and completes on 404")
    func deletionIsConstrained() async throws {
        let c = try ExistingAssetFixture.context(try ExistingAssetFixture.draft(deleting: ["asset-0000a002"]))
        defer { try? FileManager.default.removeItem(at: c.root) }
        let deletion = try #require(c.plan.effects.first)
        #expect(c.plan.effects.count == 1 && deletion.action == .deleteMedia)
        // Without its own grant the deletion waits.
        let idle = try await c.execution.execute(plan: c.plan, store: c.store, authorization: nil, observeOnly: false)
        #expect(idle.status(plan: c.plan) == "awaiting_authorization")
        // Placed anywhere the API enumerates: nothing is written.
        await c.server.placeElsewhere("asset-0000a002")
        let grant = try ExistingAssetFixture.grant(c.plan, c.journal, [.deleteMedia])
        await #expect(throws: OpsError.self) {
            _ = try await c.execution.execute(plan: c.plan, store: c.store, authorization: grant, observeOnly: false)
        }
        #expect(try c.store.load(plan: c.plan).intent(deletion.id) == nil)
        #expect(await c.server.history().allSatisfy { $0.method != "DELETE" })
        await c.server.clearElsewhere()
        let journal = try await c.execution.execute(plan: c.plan, store: c.store, authorization: grant, observeOnly: false)
        #expect(journal.finished)
        let intent = try #require(journal.intent(deletion.id))
        #expect(intent.evidence["placement_count"] == .int(0) && intent.evidence["asset_id"] == "asset-0000a002"
            && intent.evidence["file_name"] == "asset-0000a002.png" && intent.evidence["library_member"] == true)
        #expect(journal.completed(deletion.id)?.evidence["asset_absent"] == true)
        #expect(await c.server.history().filter { $0.method == "DELETE" }.map(\.path) == ["/v1/appAssetLibraryImages/asset-0000a002"])
    }

    @Test("an asset still readable after DELETE is unknown and the DELETE is never sent again")
    func ambiguousDeletionIsNotReplayed() async throws {
        let c = try ExistingAssetFixture.context(try ExistingAssetFixture.draft(deleting: ["asset-0000a001"]))
        defer { try? FileManager.default.removeItem(at: c.root) }
        await c.server.keepAssetAfterDelete()
        let grant = try ExistingAssetFixture.grant(c.plan, c.journal, [.deleteMedia])
        _ = try? await c.execution.execute(plan: c.plan, store: c.store, authorization: grant, observeOnly: false)
        #expect(try c.store.load(plan: c.plan).status(plan: c.plan) == "unknown")
        _ = try? await c.execution.execute(plan: c.plan, store: c.store, authorization: grant, observeOnly: false)
        _ = try? await c.execution.execute(plan: c.plan, store: c.store, authorization: nil, observeOnly: true)
        #expect(await c.server.history().filter { $0.method == "DELETE" }.count == 1)
        #expect(try c.store.load(plan: c.plan).completed(c.plan.effects[0].id) == nil)
    }
}
