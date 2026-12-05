import PellarASC
import PellarCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import PellarExecution

/// A target page `locale` inherited two placements (old-1, old-2) whose assets
/// are shared with the live page `live`. The plan removes only old-1.
private enum RemovalFixture {
    static let time = "2026-10-11T00:00:00Z"
    static let now = ISO8601DateFormatter().date(from: time)!
    static let group = "synthetic-group"
    static let baseline: [AssetLibraryPlan.ExistingPlacement] = [
        .init(id: "old-1", assetID: "asset-shared-1", mediaType: "IMAGE", placementType: "APP_SCREENSHOT"),
        .init(id: "old-2", assetID: "asset-shared-2", mediaType: "IMAGE", placementType: "APP_SCREENSHOT"),
    ]
    static let live: [AssetLibraryPlan.ExistingPlacement] = [
        .init(id: "live-1", assetID: "asset-shared-1", mediaType: "IMAGE", placementType: "APP_SCREENSHOT"),
        .init(id: "live-2", assetID: "asset-shared-2", mediaType: "IMAGE", placementType: "APP_SCREENSHOT"),
    ]
    static func reference() throws -> AssetLibraryReference {
        let text = #"""
        {"features":[{"featureId":"APP_STORE_VERSIONS","placementPolicies":[
          {"placementType":"APP_SCREENSHOT","groupLimits":[{"groupIds":["synthetic-group"],"maxCount":2}]}]}],
          "placementProfileGroups":[{"placementProfileGroupId":"synthetic-group","platform":"IOS","displayClassId":"IPHONE_X"}],
          "displayClasses":[{"displayClassId":"IPHONE_X","deviceFamily":"IPHONE"}],
          "placementTypes":[{"placementTypeId":"APP_SCREENSHOT","acceptsAssetCategories":["APP_SCREENSHOTS_AND_PREVIEWS"],"specMappings":[{"placementGroupId":"synthetic-group","specs":["tiny-image"]}]}],
          "imageSpecs":[{"specId":"tiny-image","dimensions":{"minWidth":2,"maxWidth":2,"minHeight":2,"maxHeight":2},"aspectRatio":"1:1","compatiblePlacementTypes":["APP_SCREENSHOT"],"alphaAllowed":false,"fileExtensions":["png"],"maxFileSize":100000,"mimeTypes":["image/png"]}],
          "videoSpecs":[]}
        """#
        return .init(id: "ref", attributes: try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)))
    }
    static func image(_ root: URL) throws -> URL {
        let url = root.appendingPathComponent("new.png")
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
            bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.4, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }
    static func context() async throws -> (root: URL, plan: AssetLibraryPlan, store: AssetLibraryJournalStore,
        server: RemovalServer, execution: AssetLibraryExecution, journal: AssetLibraryJournal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("asset-removal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let reference = try reference()
        let selection = AssetLibraryPlan.Selection(feature: "APP_STORE_VERSIONS", placementType: "APP_SCREENSHOT",
            placementGroup: group, displayClass: "IPHONE_X", platform: "IOS")
        let files = try await AssetLibraryPreparation.prepare(reference: reference, selection: selection, mediaType: "IMAGE",
            category: "APP_SCREENSHOTS_AND_PREVIEWS", specID: "tiny-image", paths: [try image(root).path])
        let target = AssetLibraryPlan.Target(id: "target", localizationID: "locale", locale: "zh-Hans", placementType: "APP_SCREENSHOT",
            placementGroup: group, displayClass: "IPHONE_X", platform: "IOS", baseline: baseline,
            order: files.map { .init(fileID: $0.id) } + [.init(placementID: "old-2")], remove: ["old-1"],
            witnesses: [.init(localizationID: "live", placementGroup: group, placements: live)])
        let plan = try AssetLibraryPlan.create(.init(createdAt: time, appID: "app", libraryID: "library", reference: reference,
            files: files, targets: [target]))
        let store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let server = RemovalServer(plan)
        let execution = AssetLibraryExecution(client: ASCClient(transport: server), binaryTransport: RemovalBinary(),
            now: { now }, sleep: {})
        return (root, plan, store, server, execution, try store.start(plan: plan, at: now))
    }
    static func grant(_ plan: AssetLibraryPlan, _ journal: AssetLibraryJournal, _ actions: [AssetLibraryAction]) throws -> AssetLibraryAuthorization {
        .init(planHash: plan.planHash, runID: journal.runID, entries: try actions.filter { action in
            plan.effects.contains { $0.action == action } }.map { action in
            .init(authorizationID: "grant-" + action.rawValue, action: action, confirmationText: "Explicit fixture consent for \(action.rawValue).",
                authorizedAt: time, expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)),
                scopeSHA256: try AssetLibraryAuthorization.scope(plan: plan, action: action))
        })
    }
}

private actor RemovalBinary: BuildUploadBinaryTransporting {
    func upload(operation: ASCUploadOperation, bytes: Data) async throws -> BuildUploadBinaryResponse { .init(statusCode: 200) }
}

private actor RemovalServer: ASCTransporting {
    private let plan: AssetLibraryPlan
    private var placements: [(localization: String, item: [String: JSONValue])] = []
    private var media: [String: [String: JSONValue]] = [:]
    private var requests: [ASCRequest] = []
    var versionState = "PREPARE_FOR_SUBMISSION"
    /// The witness `live` is zh-Hans on this app's released version `live-version`.
    var witnessLocale = "zh-Hans"
    var witnessVersion = "live-version"
    var witnessApp = "app"
    var witnessVersionState = "READY_FOR_DISTRIBUTION"
    /// Server-side misbehaviour after DELETE, for post-check failure tests.
    var afterDelete: String?
    init(_ plan: AssetLibraryPlan) {
        self.plan = plan
        for item in RemovalFixture.baseline { placements.append(("locale", Self.placement(item.id, item.assetID, "locale"))) }
        for item in RemovalFixture.live { placements.append(("live", Self.placement(item.id, item.assetID, "live"))) }
        for asset in ["asset-shared-1", "asset-shared-2"] { media[asset] = ["fileName": "old.png", "state": "APPROVED"] }
    }
    func history() -> [ASCRequest] { requests }
    func setAfterDelete(_ value: String) { afterDelete = value }
    func drift(_ kind: String) {
        switch kind {
        case "extraPlacement": placements.append(("locale", Self.placement("stranger", "asset-x", "locale")))
        case "targetGone": placements.removeAll { $0.item["id"] == "old-1" }
        case "witnessChanged": placements.removeAll { $0.item["id"] == "live-2" }
        case "assetSwapped":
            if let index = placements.firstIndex(where: { $0.item["id"] == "old-2" }) {
                placements[index].item = Self.placement("old-2", "asset-other", "locale")
            }
        case "witnessWrongLocale": witnessLocale = "en-US"
        case "witnessWrongApp": witnessApp = "other-app"
        case "witnessNotReleased": witnessVersionState = "PREPARE_FOR_SUBMISSION"
        case "witnessSameVersion": witnessVersion = "version"
        default: versionState = "WAITING_FOR_REVIEW"
        }
    }
    func ids(_ localization: String) -> [String] {
        placements.filter { $0.localization == localization }.compactMap { AssetLibraryReference.string($0.item["id"]) }
    }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        let parts = request.path.split(separator: "/").map(String.init)
        switch (request.method, request.path) {
        case ("GET", "/v1/apps/app/assetLibrary"): return try ok(["id": "library", "type": "appAssetLibraries"])
        case ("GET", "/v1/appAssetLibraryRefData/ref"):
            return try ok(["id": "ref", "type": "appAssetLibraryRefData", "attributes": .object(plan.draft.reference.attributes)])
        case ("GET", "/v1/appStoreVersionLocalizations/locale"):
            return try ok(["id": "locale", "type": "appStoreVersionLocalizations", "attributes": .object(["locale": "zh-Hans"]),
                "relationships": .object(["appStoreVersion": Self.link("version", "appStoreVersions")])])
        case ("GET", "/v1/appStoreVersionLocalizations/live"):
            return try ok(["id": "live", "type": "appStoreVersionLocalizations", "attributes": .object(["locale": .string(witnessLocale)]),
                "relationships": .object(["appStoreVersion": Self.link(witnessVersion, "appStoreVersions")])])
        case ("GET", "/v1/appStoreVersions/live-version"):
            return try ok(["id": "live-version", "type": "appStoreVersions",
                "attributes": .object(["appVersionState": .string(witnessVersionState), "appStoreState": "READY_FOR_SALE"]),
                "relationships": .object(["app": Self.link(witnessApp, "apps")])])
        case ("GET", "/v1/appStoreVersions/version"):
            return try ok(["id": "version", "type": "appStoreVersions", "attributes": .object(["appStoreState": .string(versionState)]),
                "relationships": .object(["app": Self.link("app", "apps")])])
        case ("GET", "/v1/appStoreVersionLocalizations/locale/placements"), ("GET", "/v1/appStoreVersionLocalizations/live/placements"):
            let localization = parts[2]
            let group = request.query["filter[placementGroup]"]
            let items = placements.filter { $0.localization == localization
                && (group == nil || Self.attribute($0.item, "placementGroup") == group) }.map { JSONValue.object($0.item) }
            return .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(["data": .array(items)])))
        case ("POST", "/v1/appAssetLibraryImages"):
            let file = plan.draft.files[0]
            let id = "asset-new-\(media.count)"
            media[id] = ["fileName": .string(file.fileName), "fileSize": .int(file.fileSize), "category": .string(file.category),
                "specId": .string(file.specID), "state": "COMPLETE",
                "uploadOperations": .array([.object(["method": "PUT", "url": "https://upload.example.invalid/material",
                    "offset": 0, "length": .int(file.fileSize), "requestHeaders": .array([])])])]
            return try ok(["id": .string(id), "type": "appAssetLibraryImages", "attributes": .object(media[id]!)])
        case ("POST", "/v1/appAssetLibraryPlacements"):
            let body = try JSONDecoder().decode([String: JSONValue].self, from: try #require(request.body))
            guard case .object(let data)? = body["data"], case .object(let relations)? = data["relationships"],
                  case .object(let image)? = relations["image"], case .object(let link)? = image["data"],
                  let asset = AssetLibraryReference.string(link["id"]) else { throw URLError(.badServerResponse) }
            let item = Self.placement("new-\(placements.count)", asset, "locale")
            placements.append(("locale", item))
            return try ok(item)
        case ("POST", "/v1/appAssetLibraryPlacementOrderingRequests"):
            let body = try JSONDecoder().decode([String: JSONValue].self, from: try #require(request.body))
            guard case .object(let data)? = body["data"], case .object(let relations)? = data["relationships"],
                  case .object(let ordered)? = relations["orderedPlacements"] else { throw URLError(.badServerResponse) }
            let order = AssetLibraryReference.objects(ordered["data"]).compactMap { AssetLibraryReference.string($0["id"]) }
            let others = placements.filter { $0.localization != "locale" }
            placements = order.compactMap { id in placements.first { $0.item["id"] == .string(id) } } + others
            return try ok(["id": "order-1", "type": "appAssetLibraryPlacementOrderingRequests"])
        default: break
        }
        if parts.count == 3, parts[1] == "appAssetLibraryImages" {
            if request.method == "DELETE" { Issue.record("A library asset must never be deleted.") }
            guard let attributes = media[parts[2]] else { return .init(statusCode: 404) }
            return try ok(["id": .string(parts[2]), "type": "appAssetLibraryImages", "attributes": .object(attributes)])
        }
        if parts.count == 3, parts[1] == "appAssetLibraryPlacements" {
            if request.method == "DELETE" {
                guard placements.contains(where: { $0.item["id"] == .string(parts[2]) }) else { return .init(statusCode: 404) }
                switch afterDelete {
                case "stillPresent": break
                case "assetGone":
                    placements.removeAll { $0.item["id"] == .string(parts[2]) }
                    media["asset-shared-1"] = nil
                case "witnessChanged":
                    placements.removeAll { $0.item["id"] == .string(parts[2]) || $0.item["id"] == "live-1" }
                default: placements.removeAll { $0.item["id"] == .string(parts[2]) }
                }
                return .init(statusCode: 204)
            }
            guard let found = placements.first(where: { $0.item["id"] == .string(parts[2]) }) else { return .init(statusCode: 404) }
            return try ok(found.item)
        }
        throw OpsError(code: .internalError, message: "Unexpected fixture request \(request.method) \(request.path)")
    }
    private func ok(_ data: [String: JSONValue]) throws -> ASCResponse {
        .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(["data": .object(data)])))
    }
    static func link(_ id: String, _ type: String) -> JSONValue { .object(["data": .object(["id": .string(id), "type": .string(type)])]) }
    static func attribute(_ item: [String: JSONValue], _ key: String) -> String? {
        guard case .object(let attributes)? = item["attributes"] else { return nil }
        return AssetLibraryReference.string(attributes[key])
    }
    /// ACTIVE is the state ASC returned for real version placements.
    static func placement(_ id: String, _ asset: String, _ localization: String) -> [String: JSONValue] {
        ["id": .string(id), "type": "appAssetLibraryPlacements", "attributes": .object(["mediaType": "IMAGE",
            "placementType": "APP_SCREENSHOT", "placementGroup": .string(RemovalFixture.group), "state": "ACTIVE"]),
         "relationships": .object(["image": link(asset, "appAssetLibraryImages"),
            "appStoreVersionLocalization": link(localization, "appStoreVersionLocalizations")])]
    }
}

@Suite("Asset Library explicit placement removal execution")
struct AssetLibraryRemovalExecutionTests {
    @Test("happy path removes only the listed placement before create and order; assets and witness stay")
    func happyPath() async throws {
        let c = try await RemovalFixture.context(); defer { try? FileManager.default.removeItem(at: c.root) }
        let journal = try await c.execution.execute(plan: c.plan, store: c.store,
            authorization: RemovalFixture.grant(c.plan, c.journal, AssetLibraryAction.allCases), observeOnly: false)
        #expect(journal.finished)
        let history = await c.server.history()
        let deletes = history.filter { $0.method == "DELETE" }
        #expect(deletes.map(\.path) == ["/v1/appAssetLibraryPlacements/old-1"])
        let deleteIndex = try #require(history.firstIndex { $0.method == "DELETE" })
        let createIndex = try #require(history.firstIndex { $0.method == "POST" && $0.path == "/v1/appAssetLibraryPlacements" })
        let orderIndex = try #require(history.firstIndex { $0.path == "/v1/appAssetLibraryPlacementOrderingRequests" })
        #expect(deleteIndex < createIndex && createIndex < orderIndex)
        let page = await c.server.ids("locale"), live = await c.server.ids("live")
        #expect(page.contains("old-2") && !page.contains("old-1"))
        #expect(live == ["live-1", "live-2"])
        let removal = try #require(c.plan.effects.first { $0.action == .removePlacements })
        let completed = try #require(journal.completed(removal.id))
        #expect(completed.evidence["placement_id"] == "old-1" && completed.evidence["asset_id"] == "asset-shared-1")
        #expect(completed.evidence["placement_absent"] == true && completed.evidence["asset_present"] == true
            && completed.evidence["witness_unchanged"] == true)
        let intent = try #require(journal.events.first { $0.kind == .intent && $0.effectID == removal.id })
        #expect(intent.evidence["placement_id"] == "old-1" && intent.evidence["localization_id"] == "locale")
    }

    @Test("removal needs its own grant; other grants stop before any DELETE")
    func separateGrant() async throws {
        let c = try await RemovalFixture.context(); defer { try? FileManager.default.removeItem(at: c.root) }
        let journal = try await c.execution.execute(plan: c.plan, store: c.store,
            authorization: RemovalFixture.grant(c.plan, c.journal, [.uploadMedia, .createPlacements, .orderPlacements]), observeOnly: false)
        #expect(journal.pending(plan: c.plan)?.action == .removePlacements && journal.status(plan: c.plan) == "awaiting_authorization")
        #expect(await c.server.history().allSatisfy { $0.method != "DELETE" })
    }

    @Test("drift before intent writes nothing", arguments: ["extraPlacement", "targetGone", "witnessChanged", "assetSwapped", "parentState",
        "witnessWrongLocale", "witnessWrongApp", "witnessNotReleased", "witnessSameVersion"])
    func driftRejected(kind: String) async throws {
        let c = try await RemovalFixture.context(); defer { try? FileManager.default.removeItem(at: c.root) }
        let uploaded = try await c.execution.execute(plan: c.plan, store: c.store,
            authorization: RemovalFixture.grant(c.plan, c.journal, [.uploadMedia]), observeOnly: false)
        let removal = try #require(uploaded.pending(plan: c.plan))
        #expect(removal.action == .removePlacements)
        await c.server.drift(kind)
        await #expect(throws: OpsError.self) {
            _ = try await c.execution.execute(plan: c.plan, store: c.store,
                authorization: RemovalFixture.grant(c.plan, uploaded, AssetLibraryAction.allCases), observeOnly: false)
        }
        let after = try c.store.load(plan: c.plan)
        #expect(after.head == uploaded.head && after.intent(removal.id) == nil)
        #expect(await c.server.history().allSatisfy { $0.method != "DELETE" })
    }

    @Test("a failed post-check is unknown and is never retried", arguments: ["stillPresent", "assetGone", "witnessChanged"])
    func postCheckUnknown(kind: String) async throws {
        let c = try await RemovalFixture.context(); defer { try? FileManager.default.removeItem(at: c.root) }
        await c.server.setAfterDelete(kind)
        let grant = try RemovalFixture.grant(c.plan, c.journal, AssetLibraryAction.allCases)
        _ = try? await c.execution.execute(plan: c.plan, store: c.store, authorization: grant, observeOnly: false)
        let journal = try c.store.load(plan: c.plan)
        let removal = try #require(c.plan.effects.first { $0.action == .removePlacements })
        #expect(journal.pending(plan: c.plan) == removal && journal.status(plan: c.plan) == "unknown")
        #expect(journal.events.contains { $0.kind == .unknown && $0.effectID == removal.id })
        #expect(journal.completed(removal.id) == nil)
        // Resume and reconcile only observe; the DELETE is never sent again.
        _ = try? await c.execution.execute(plan: c.plan, store: c.store, authorization: grant, observeOnly: false)
        _ = try? await c.execution.execute(plan: c.plan, store: c.store, authorization: nil, observeOnly: true)
        let deletes = await c.server.history().filter { $0.method == "DELETE" }
        #expect(deletes.map(\.path) == ["/v1/appAssetLibraryPlacements/old-1"])
        #expect(try c.store.load(plan: c.plan).completed(removal.id) == nil)
        #expect(await c.server.history().allSatisfy { !($0.method == "POST" && $0.path == "/v1/appAssetLibraryPlacements") })
    }
}

/// `appVersionState` is authoritative; `appStoreState` only fills in when it is
/// absent, and two present fields must agree.
@Suite("App Store version state resolution for Asset Library writes")
struct AssetLibraryVersionStateTests {
    static func version(_ current: String?, _ legacy: String?) throws -> ASCAssetLibraryResource {
        var attributes: [String: JSONValue] = [:]
        if let current { attributes["appVersionState"] = .string(current) }
        if let legacy { attributes["appStoreState"] = .string(legacy) }
        return try JSONDecoder().decode(ASCAssetLibraryResource.self, from: CanonicalJSON.data(for: JSONValue.object([
            "id": "v", "type": "appStoreVersions", "attributes": .object(attributes)])))
    }

    @Test("editable parent", arguments: [
        ("PREPARE_FOR_SUBMISSION", nil, true), (nil, "PREPARE_FOR_SUBMISSION", true),
        ("PREPARE_FOR_SUBMISSION", "PREPARE_FOR_SUBMISSION", true),
        ("WAITING_FOR_REVIEW", "PREPARE_FOR_SUBMISSION", false), ("PREPARE_FOR_SUBMISSION", "WAITING_FOR_REVIEW", false),
        ("WAITING_FOR_REVIEW", nil, false), (nil, nil, false),
    ] as [(String?, String?, Bool)])
    func editable(current: String?, legacy: String?, expected: Bool) throws {
        #expect(AssetLibraryExecution.editable(try Self.version(current, legacy)) == expected)
    }

    @Test("released witness version", arguments: [
        ("READY_FOR_DISTRIBUTION", nil, true), (nil, "READY_FOR_SALE", true), ("READY_FOR_DISTRIBUTION", "READY_FOR_SALE", true),
        ("READY_FOR_DISTRIBUTION", "PREPARE_FOR_SUBMISSION", false), ("PREPARE_FOR_SUBMISSION", "READY_FOR_SALE", false), (nil, nil, false),
    ] as [(String?, String?, Bool)])
    func released(current: String?, legacy: String?, expected: Bool) throws {
        #expect(AssetLibraryExecution.released(try Self.version(current, legacy)) == expected)
    }
}
