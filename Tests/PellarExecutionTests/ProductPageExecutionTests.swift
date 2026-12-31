import PellarASC
import Foundation
import Testing

@testable import PellarCore
@testable import PellarExecution

/// In-memory App Store Connect for store-page resources. Shapes follow the
/// pinned schemas and their declared response fields.
actor StorePageServer: ASCTransporting {
    struct Resource { var type: String; var attributes: [String: JSONValue]; var relationships: [String: (String, String)] }
    private var resources: [String: Resource] = [:]
    private var order: [String] = []
    private(set) var requests: [ASCRequest] = []
    private var lost: Set<String> = []
    private var counter = 0
    private var appSubscriptionGroups: [String: [String]] = [:]
    private var subscriptionPricePoints: [String: [String]] = [:]
    private var reviewItems: [String: [String]] = [:]
    private let validateRetentionProtocol: Bool
    func seedAppSubscriptionGroups(app: String, ids: [String]) { appSubscriptionGroups[app] = ids }
    func seedSubscriptionPricePoints(subscription: String, ids: [String]) { subscriptionPricePoints[subscription] = ids }
    func seedReviewItems(submission: String, ids: [String]) { reviewItems[submission] = ids }
    private var retentionPrices: [String: [String]] = [:]
    func seedRetentionPrices(offer: String, ids: [String]) { retentionPrices[offer] = ids }
    var stopTransitions = true
    /// `closedSubmissions` finished submissions come first, so an open one is
    /// only found by walking past ASC's 200-item first page.
    init(openSubmission: Bool = false, closedSubmissions: Int = 0, validateRetentionProtocol: Bool = false) {
        self.validateRetentionProtocol = validateRetentionProtocol
        for index in 0..<closedSubmissions {
            order.append("closed-\(index)")
            resources["closed-\(index)"] = Resource(type: "reviewSubmissions", attributes: ["platform": "IOS", "state": "COMPLETE"], relationships: ["app": ("app", "apps")])
        }
        if openSubmission {
            order.append("open-sub")
            resources["open-sub"] = (Resource(type: "reviewSubmissions", attributes: ["platform": "IOS", "state": "READY_FOR_REVIEW"], relationships: ["app": ("app", "apps")]))
        }
    }
    func setState(_ id: String, _ state: String) { resources[id]?.attributes["state"] = .string(state) }
    private var writeHook: (@Sendable () throws -> Void)?
    /// Runs while a write request is held, before ASC applies it.
    func onWrite(_ hook: @escaping @Sendable () throws -> Void) { writeHook = hook }
    /// Another actor attaches an App Store version item to the same new
    /// submission right after ours is created.
    var injectForeignItem = false
    func setInjectForeignItem(_ value: Bool) { injectForeignItem = value }
    private var placeReviewedAsset: String?
    func placeAfterReviewItem(_ assetID: String) { placeReviewedAsset = assetID }
    func loseNextResponse(_ key: String) { lost.insert(key) }
    private var rejections: [String: (status: Int, skip: Int, headers: [String: String])] = [:]
    /// Answers a matching request with an HTTP error and applies nothing,
    /// after letting `skip` earlier matches through.
    func reject(_ key: String, status: Int, skip: Int = 0, headers: [String: String] = [:]) {
        rejections[key] = (status, skip, headers)
    }
    private var stagedItems: [String: (skip: Int, submission: String, ids: [String])] = [:]
    private var stagedResources: [String: (skip: Int, id: String, resource: Resource)] = [:]
    /// Replaces a submission's item list just before a matching request is
    /// served, after letting `skip` earlier matches through.
    func stageReviewItems(on key: String, skip: Int, submission: String, ids: [String]) { stagedItems[key] = (skip, submission, ids) }
    func stageResource(on key: String, skip: Int, id: String, resource: Resource) { stagedResources[key] = (skip, id, resource) }
    func setStopTransitions(_ value: Bool) { stopTransitions = value }
    func history() -> [ASCRequest] { requests }
    func writes() -> [String] { requests.filter { $0.method != "GET" }.map { "\($0.method) \($0.path)" } }
    func seed(_ id: String, _ resource: Resource) { put(id, resource) }
    func attribute(_ id: String, _ key: String) -> JSONValue? { resources[id]?.attributes[key] }

    private func put(_ id: String, _ resource: Resource) { if resources[id] == nil { order.append(id) }; resources[id] = resource }
    private func newID(_ prefix: String) -> String { counter += 1; return "\(prefix)-\(counter)" }
    private func children(_ type: String, parentKey: String, parent: String) -> [String] {
        order.filter { resources[$0]?.type == type && resources[$0]?.relationships[parentKey]?.0 == parent }
    }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        if validateRetentionProtocol { try RetentionProtocolChecks.validate(request) }
        requests.append(request)
        if request.method != "GET" { try writeHook?() }
        let parts = request.path.split(separator: "/").map(String.init)
        let key = "\(request.method) \(request.path)"
        if let staged = stagedItems[key] {
            if staged.skip > 0 { stagedItems[key] = (staged.skip - 1, staged.submission, staged.ids) }
            else { reviewItems[staged.submission] = staged.ids; stagedItems.removeValue(forKey: key) }
        }
        if var staged = stagedResources[key] {
            if staged.skip > 0 { staged.skip -= 1; stagedResources[key] = staged }
            else { put(staged.id, staged.resource); stagedResources.removeValue(forKey: key) }
        }
        if let rejection = rejections[key] {
            if rejection.skip > 0 { rejections[key] = (rejection.status, rejection.skip - 1, rejection.headers) }
            else {
                rejections.removeValue(forKey: key)
                return .init(statusCode: rejection.status, headers: rejection.headers, body: Data(#"{"errors":[{"status":"\#(rejection.status)","code":"STATE_ERROR"}]}"#.utf8))
            }
        }
        func finish(_ response: ASCResponse) throws -> ASCResponse {
            if lost.remove(key) != nil { throw URLError(.networkConnectionLost) }
            return response
        }
        switch (request.method, parts.count) {
        case ("GET", 4) where parts[1] == "apps" && parts[3] == "assetLibrary":
            return try single("library")
        case ("GET", 4) where parts[1] == "appAssetLibraries":
            return try list(children(parts[3] == "images" ? "appAssetLibraryImages" : "appAssetLibraryVideos",
                parentKey: "assetLibrary", parent: parts[2]), request: request)
        case ("GET", 4) where ["appAssetLibraryImages", "appAssetLibraryVideos"].contains(parts[1]) && parts[3] == "placements":
            return try list(children("appAssetLibraryPlacements", parentKey: parts[1] == "appAssetLibraryImages" ? "image" : "video", parent: parts[2]), request: request)
        case ("GET", 2) where parts[1] == "territories":
            return try list(order.filter { resources[$0]?.type == "territories" }, request: request)
        case ("PATCH", 5) where parts[1] == "subscriptions" && parts[3] == "relationships" && parts[4] == "retentionMessage":
            let data = Self.object(try body(request)["data"])
            if case .string(let id)? = data["id"], case .string(let type)? = data["type"] { resources[parts[2]]?.relationships["retentionMessage"] = (id, type) }
            else { resources[parts[2]]?.relationships.removeValue(forKey: "retentionMessage") }
            return try finish(.init(statusCode: 204, body: Data()))
        case ("GET", 5) where parts[1] == "retentionMessageVersions" && parts[3] == "relationships" && parts[4] == "placement":
            let data: JSONValue
            if let value = resources[parts[2]]?.relationships["placement"] { data = .object(["id": .string(value.0), "type": .string(value.1)]) }
            else { data = .null }
            return .init(statusCode: 200, body: try JSONEncoder().encode(["data": data]))
        case ("GET", 4) where parts[1] == "retentionMessageVersions" && parts[3] == "placement":
            if let id = resources[parts[2]]?.relationships["placement"]?.0 { return try single(id) }
            return .init(statusCode: 200, body: try JSONEncoder().encode(["data": JSONValue.null]))
        case ("GET", 4) where parts[1] == "apps" && parts[3] == "subscriptionGroups":
            return try list(appSubscriptionGroups[parts[2]] ?? [], request: request)
        case ("GET", 4) where parts[1] == "subscriptions" && parts[3] == "pricePoints":
            return try list(subscriptionPricePoints[parts[2]] ?? [], request: request)
        case ("GET", 4) where parts[1] == "reviewSubmissions" && parts[3] == "items":
            return try list(reviewItems[parts[2]] ?? children("reviewSubmissionItems", parentKey: "reviewSubmission", parent: parts[2]), request: request)
        case ("GET", 4) where parts[1] == "retentionOffers" && parts[3] == "prices":
            return try list(retentionPrices[parts[2]] ?? [], request: request)
        case ("GET", 4) where parts[1] == "retentionMessages" && parts[3] == "versions":
            return try list(children("retentionMessageVersions", parentKey: "retentionMessage", parent: parts[2]), request: request)
        case ("GET", 4) where parts[1] == "retentionMessages" && parts[3] == "subscriptions":
            return try list(children("subscriptions", parentKey: "retentionMessage", parent: parts[2]), request: request)
        case ("GET", 4) where parts[1] == "retentionMessageVersions" && parts[3] == "localizations":
            return try list(children("retentionMessageLocalizations", parentKey: "retentionMessageVersion", parent: parts[2]), request: request)
        case ("GET", 4) where parts[1] == "subscriptions" && parts[3] == "retentionMessageOffers":
            return try list(children("retentionOffers", parentKey: "subscription", parent: parts[2]), request: request)
        case ("GET", 4) where parts[1] == "apps" && parts[3] == "retentionMessages":
            return try list(children("retentionMessages", parentKey: "app", parent: parts[2]), request: request)
        case ("GET", 4) where parts[3] == "reviewSubmissions": // /v1/apps/app/reviewSubmissions
            return try list(children("reviewSubmissions", parentKey: "app", parent: parts[2]), request: request)
        case ("GET", 4) where parts[1] == "apps" && parts[3] == "appCustomProductPages":
            return try list(children("appCustomProductPages", parentKey: "app", parent: parts[2]))
        case ("GET", 4) where parts[1] == "apps" && parts[3] == "appStoreVersionExperimentsV2":
            return try list(children("appStoreVersionExperiments", parentKey: "app", parent: parts[2]))
        case ("GET", 4):
            let childType: [String: (String, String)] = [
                "appCustomProductPageVersions": ("appCustomProductPageVersions", "appCustomProductPage"),
                "appCustomProductPageLocalizations": ("appCustomProductPageLocalizations", "appCustomProductPageVersion"),
                "appStoreVersionExperimentTreatments": ("appStoreVersionExperimentTreatments", "appStoreVersionExperimentV2"),
                "appStoreVersionExperimentTreatmentLocalizations": ("appStoreVersionExperimentTreatmentLocalizations", "appStoreVersionExperimentTreatment"),
                "items": ("reviewSubmissionItems", "reviewSubmission")]
            guard let (type, parentKey) = childType[parts[3]] else { break }
            return try list(children(type, parentKey: parentKey, parent: parts[2]))
        case ("GET", 3): return try single(parts[2])
        case ("POST", 2): return try finish(try create(parts[1], request))
        case ("PATCH", 3): return try finish(try patch(parts[2], request))
        default: break
        }
        throw OpsError(code: .internalError, message: "Unexpected fixture request \(request.method) \(request.path)")
    }
    private func body(_ request: ASCRequest) throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: try #require(request.body))
    }
    private static func object(_ value: JSONValue?) -> [String: JSONValue] { if case .object(let o)? = value { return o }; return [:] }
    private static func relations(_ data: [String: JSONValue]) -> [String: (String, String)] {
        var result: [String: (String, String)] = [:]
        for (key, value) in object(data["relationships"]) {
            let linkage = object(object(value)["data"])
            if case .string(let id)? = linkage["id"], case .string(let type)? = linkage["type"] { result[key] = (id, type) }
        }
        return result
    }
    private func create(_ collection: String, _ request: ASCRequest) throws -> ASCResponse {
        let root = try body(request), data = Self.object(root["data"])
        var attributes = Self.object(data["attributes"]), relationships = Self.relations(data)
        switch collection {
        case "appCustomProductPages":
            let pageID = newID("page"), versionID = newID("cpp-version")
            attributes["url"] = .string("https://apps.apple.com/app/id\(relationships["app"]!.0)?ppid=\(pageID)")
            attributes["visible"] = .bool(false)
            put(pageID, .init(type: collection, attributes: attributes, relationships: relationships))
            guard case .array(let included)? = root["included"] else { break }
            for item in included.map({ Self.object($0) }) {
                if item["type"] == .string("appCustomProductPageVersions") {
                    var versionAttributes = Self.object(item["attributes"]); versionAttributes["state"] = "PREPARE_FOR_SUBMISSION"
                    put(versionID, .init(type: "appCustomProductPageVersions", attributes: versionAttributes,
                        relationships: ["appCustomProductPage": (pageID, "appCustomProductPages")]))
                } else {
                    put(newID("cpp-loc"), .init(type: "appCustomProductPageLocalizations", attributes: Self.object(item["attributes"]),
                        relationships: ["appCustomProductPageVersion": (versionID, "appCustomProductPageVersions")]))
                }
            }
            return try single(pageID, status: 201)
        case "appCustomProductPageVersions", "retentionMessageVersions": attributes["state"] = "PREPARE_FOR_SUBMISSION"
        case "appStoreVersionExperiments":
            attributes["state"] = "PREPARE_FOR_SUBMISSION"; attributes["startDate"] = .null
        case "reviewSubmissions": attributes["state"] = "READY_FOR_REVIEW"
        case "reviewSubmissionItems": attributes["state"] = "READY_FOR_REVIEW"
        default: break
        }
        let path = request.path.hasPrefix("/v2") ? collection : collection
        let id = newID(path)
        put(id, .init(type: collection, attributes: attributes, relationships: relationships))
        if collection == "reviewSubmissionItems", injectForeignItem, let submission = relationships["reviewSubmission"] {
            put(newID("foreign-item"), .init(type: collection, attributes: ["state": "READY_FOR_REVIEW"],
                relationships: ["reviewSubmission": submission, "appStoreVersion": ("asv-other", "appStoreVersions")]))
        }
        if collection == "reviewSubmissionItems" {
            for (relationship, placementKey) in [("appAssetLibraryImage", "image"), ("appAssetLibraryVideo", "video")] {
                if let asset = relationships[relationship] {
                    resources[asset.0]?.attributes["state"] = "READY_FOR_REVIEW"
                    if placeReviewedAsset == asset.0 {
                        put("raced-placement", .init(type: "appAssetLibraryPlacements", attributes: [:],
                            relationships: [placementKey: asset]))
                    }
                }
            }
        }
        return try single(id, status: 201)
    }
    private func patch(_ id: String, _ request: ASCRequest) throws -> ASCResponse {
        var resource = try #require(resources[id])
        let attributes = Self.object(Self.object(try body(request)["data"])["attributes"])
        for (key, value) in attributes {
            switch (resource.type, key) {
            case ("appStoreVersionExperiments", "started"):
                // Only an approved, never-started test starts; ASC refuses the
                // rest, so a gate regression shows up as a failed PATCH.
                if value == .bool(true) {
                    guard resource.attributes["state"] == "APPROVED", resource.attributes["startDate"] == nil || resource.attributes["startDate"] == .null else {
                        return .init(statusCode: 409, body: Data(#"{"errors":[{"status":"409","code":"STATE_ERROR"}]}"#.utf8))
                    }
                    resource.attributes["startDate"] = "2026-10-10T00:00:00Z"
                }
                else if stopTransitions { resource.attributes["state"] = "STOPPED"; resource.attributes["endDate"] = "2026-10-10T00:00:00Z" }
            case ("reviewSubmissions", "submitted"): resource.attributes["state"] = "WAITING_FOR_REVIEW"
            default: resource.attributes[key] = value
            }
        }
        resources[id] = resource
        return try single(id)
    }
    private func json(_ id: String) -> JSONValue {
        let resource = resources[id]!
        return .object(["id": .string(id), "type": .string(resource.type), "attributes": .object(resource.attributes),
            "relationships": .object(resource.relationships.filter { resource.type != "reviewSubmissionItems" || $0.key != "reviewSubmission" }.mapValues { .object(["data": .object(["id": .string($0.0), "type": .string($0.1)])]) })])
    }
    private func single(_ id: String, status: Int = 200) throws -> ASCResponse {
        guard resources[id] != nil else { return .init(statusCode: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND"}]}"#.utf8)) }
        return .init(statusCode: status, body: try CanonicalJSON.data(for: JSONValue.object(["data": json(id)])))
    }
    private func list(_ ids: [String], request: ASCRequest? = nil) throws -> ASCResponse {
        guard let request else {
            return .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(["data": .array(ids.map(json))])))
        }
        let start = Int(request.query["cursor"] ?? "0") ?? 0, size = Int(request.query["limit"] ?? "200") ?? 200
        let page = Array(ids.dropFirst(start).prefix(size))
        var document: [String: JSONValue] = ["data": .array(page.map(json))]
        if start + size < ids.count {
            document["links"] = .object(["next": .string("https://api.appstoreconnect.apple.com\(request.path)?cursor=\(start + size)&limit=\(size)")])
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(document)))
    }
}

private enum StorePageFixture {
    static let now = ISO8601DateFormatter().date(from: "2026-10-10T00:00:00Z")!
    static func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("product-page-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
    static func plan(_ operations: [ProductPagePlan.Operation]) throws -> ProductPagePlan {
        try .create(.init(createdAt: "2026-10-10T00:00:00Z", appID: "app", operations: operations))
    }
    static let stop = ProductPagePlan.Operation(id: "stop", action: .stopExperiment, experiment: .init(id: "exp-live"),
        stop: .init(startDate: "2026-10-01T00:00:00Z", identity: .individual(keyID: "SYNTHKEY01")))
    static let pagePlan: [ProductPagePlan.Operation] = [
        .init(id: "page", action: .createPage, name: "Hydration", deepLink: "sample://hydration",
            localizations: [.init(locale: "en-US", promotionalText: "Drink on time."), .init(locale: "zh-Hans", promotionalText: "按时喝水。")]),
        .init(id: "submit", action: .submitPageVersion, version: .init(operation: "page")),
    ]
    static let experimentPlan: [ProductPagePlan.Operation] = [
        .init(id: "exp", action: .createExperiment, name: "Screenshots A/B", platform: "IOS", trafficProportion: 30),
        .init(id: "b", action: .createTreatment, name: "Treatment B", experiment: .init(operation: "exp")),
        .init(id: "b-en", action: .createTreatmentLocalization, treatment: .init(operation: "b"), locale: "en-US"),
        .init(id: "start", action: .startExperiment, experiment: .init(operation: "exp")),
    ]
    static func grant(_ plan: ProductPagePlan, journal: ProductPageJournal, _ actions: [ProductPageAction],
        id: String? = nil) throws -> ProductPageAuthorization {
        let formatter = ISO8601DateFormatter()
        return .init(planHash: plan.planHash, runID: journal.runID, entries: try actions.map {
            .init(authorizationID: id ?? "grant-\($0.rawValue)", action: $0, confirmationText: "Fixture consent for \($0.rawValue) only.",
                authorizedAt: formatter.string(from: now.addingTimeInterval(-60)), expiresAt: formatter.string(from: now.addingTimeInterval(3600)),
                scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: $0))
        })
    }
    static func context(_ operations: [ProductPagePlan.Operation], server: StorePageServer = StorePageServer(),
        ledger: ProductPageExecution.DraftLedger? = nil, registerOrigin: Bool = false) throws
        -> (ProductPagePlan, ProductPageJournalStore, ProductPageJournal, StorePageServer, ProductPageExecution, URL) {
        let root = try root(), plan = try plan(operations)
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        let journal = try store.start(plan: plan, at: now)
        return (plan, store, journal, server, ProductPageExecution(client: ASCClient(transport: server), now: { now }, sleep: {},
            identity: plan.draft.operations.first?.stop?.identity, draftLedger: registerOrigin ? Self.ledger([(plan, store)]) : ledger), root)
    }
    /// The local runs a real ledger would read, plus synthetic references.
    static func ledger(_ runs: [(ProductPagePlan, ProductPageJournalStore)], extra: [ReviewDraftReference] = []) -> ProductPageExecution.DraftLedger {
        { id in try runs.flatMap { try $0.1.load(plan: $0.0).draftReferences(plan: $0.0, submissionID: id) } + extra }
    }
}

@Suite("independent store-page execution")
struct ProductPageExecutionTests {
    private var reviewAssets: [AssetLibraryPlan.LibraryAsset] {
        ["IMAGE", "VIDEO"].map { .init(id: $0.lowercased(), mediaType: $0, fileName: $0 + ".media",
            fileSize: 100, category: "CREATIVE_ASSETS", specID: "spec") }
    }
    private func seedReview(_ server: StorePageServer) async {
        await server.seed("library", .init(type: "appAssetLibraries", attributes: [:], relationships: ["app": ("app", "apps")]))
        await server.seed("live", .init(type: "appStoreVersions", attributes: ["platform": "IOS", "appVersionState": "READY_FOR_DISTRIBUTION", "versionString": "1.0"], relationships: ["app": ("app", "apps")]))
        for asset in reviewAssets { await seedReviewAsset(server, asset: asset) }
    }
    private func seedReviewAsset(_ server: StorePageServer, asset: AssetLibraryPlan.LibraryAsset,
        state: String = "PREPARE_FOR_SUBMISSION", library: String = "library", name: String? = nil) async {
        await server.seed(asset.id, .init(type: StandaloneAssetReview.resourceType(asset),
            attributes: ["state": .string(state), "fileName": .string(name ?? asset.fileName), "fileSize": .int(asset.fileSize),
                "category": .string(asset.category), "specId": .string(asset.specID)], relationships: ["assetLibrary": (library, "appAssetLibraries")]))
    }
    private var reviewOperation: ProductPagePlan.Operation {
        .init(id: "review-assets", action: .submitLibraryAssets, platform: "IOS", libraryID: "library",
            reviewVersionID: "live", reviewAssets: reviewAssets)
    }

    @Test("unplaced image and video share one isolated review with no version submission or publication")
    func standaloneAssets() async throws {
        let server = StorePageServer()
        await seedReview(server)
        let client = ASCClient(transport: server)
        let plan = try await StandaloneAssetReview.prepare(client: client, appID: "app", platform: "IOS",
            versionID: "live", images: ["image"], videos: ["video"], at: StorePageFixture.now)
        #expect(await server.writes().isEmpty)
        let root = try StorePageFixture.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal"))
        let initial = try store.start(plan: plan, at: StorePageFixture.now)
        let execution = ProductPageExecution(client: client, now: { StorePageFixture.now }, sleep: {})
        let result = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: initial, [.submitLibraryAssets]), observeOnly: false)
        #expect(result.finished)
        let writes = await server.writes()
        #expect(writes.count == 4)
        #expect(writes.prefix(3) == ["POST /v1/reviewSubmissions", "POST /v1/reviewSubmissionItems", "POST /v1/reviewSubmissionItems"])
        let requests = await server.history().filter { $0.path == "/v1/reviewSubmissionItems" }
        let bodies = try requests.map { try CanonicalJSON.value(from: #require($0.body)) }
        let text = String(decoding: try CanonicalJSON.data(for: bodies), as: UTF8.self)
        #expect(text.contains("appAssetLibraryImage") && text.contains("appAssetLibraryVideo"))
        #expect(!text.contains("appStoreVersion"))
        #expect(result.completed(plan.effects[0].id)?.evidence["asset_approval"] == "not_verified")
        #expect(try await StandaloneAssetReview.status(client: client, plan: plan, journal: result)["allAssetsApproved"] == false)
        await server.setState("reviewSubmissions-1", "COMPLETE")
        for asset in reviewAssets { await server.setState(asset.id, "APPROVED") }
        let approved = try await StandaloneAssetReview.status(client: client, plan: plan, journal: result)
        #expect(approved["allAssetsApproved"] == true && approved["storefrontVisibility"] == "not_verified")
        await server.setState("video", "REJECTED")
        #expect(try await StandaloneAssetReview.status(client: client, plan: plan, journal: result)["allAssetsApproved"] == false)
    }

    @Test("review refuses unowned, assigned, unprocessed, changed or first-version assets before any write",
        arguments: ["foreign", "placed", "processing", "drift", "firstVersion", "wrongApp", "openSubmission"])
    func standalonePreflight(reason: String) async throws {
        let server = StorePageServer(openSubmission: reason == "openSubmission")
        await seedReview(server)
        switch reason {
        case "foreign": await seedReviewAsset(server, asset: reviewAssets[0], library: "other")
        case "placed": await server.seed("placement", .init(type: "appAssetLibraryPlacements", attributes: [:], relationships: ["image": ("image", "appAssetLibraryImages")]))
        case "processing": await seedReviewAsset(server, asset: reviewAssets[0], state: "UPLOAD_COMPLETE")
        case "drift": await seedReviewAsset(server, asset: reviewAssets[0], name: "changed.media")
        case "firstVersion": await server.setState("live", "PREPARE_FOR_SUBMISSION")
            await server.seed("live", .init(type: "appStoreVersions", attributes: ["platform": "IOS", "appVersionState": "PREPARE_FOR_SUBMISSION"], relationships: ["app": ("app", "apps")]))
        case "wrongApp": await server.seed("live", .init(type: "appStoreVersions", attributes: ["platform": "IOS", "appVersionState": "READY_FOR_DISTRIBUTION"], relationships: ["app": ("other", "apps")]))
        default: break
        }
        let (plan, store, journal, _, execution, root) = try StorePageFixture.context([reviewOperation], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) {
            try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: journal, [.submitLibraryAssets]), observeOnly: false)
        }
        #expect(await server.writes().isEmpty)
        #expect(try store.load(plan: plan).intent(plan.effects[0].id) == nil)
    }

    @Test("a foreign item added to the isolated asset submission prevents its final submission")
    func standaloneForeignItem() async throws {
        let server = StorePageServer()
        await seedReview(server)
        await server.setInjectForeignItem(true)
        let (plan, store, journal, _, execution, root) = try StorePageFixture.context([reviewOperation], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) {
            try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: journal, [.submitLibraryAssets]), observeOnly: false)
        }
        #expect(!(await server.writes()).contains { $0.hasPrefix("PATCH /v1/reviewSubmissions/") })
        #expect(try store.load(plan: plan).status(plan: plan) == "unknown")
    }

    @Test("an asset placed after its item was created blocks final submission and never replays",
        arguments: ["image", "video"])
    func standalonePlacementDuringReview(assetID: String) async throws {
        let server = StorePageServer()
        await seedReview(server)
        await server.placeAfterReviewItem(assetID)
        let (plan, store, journal, _, execution, root) = try StorePageFixture.context([reviewOperation], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) {
            try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: journal, [.submitLibraryAssets]), observeOnly: false)
        }
        let writes = await server.writes()
        #expect(writes.count == 3)
        #expect(!writes.contains { $0.hasPrefix("PATCH /v1/reviewSubmissions/") })
        #expect(try store.load(plan: plan).status(plan: plan) == "unknown")
        _ = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(await server.writes() == writes)
    }

    @Test("lost asset-review responses reconcile without replaying creation or submission",
        arguments: ["POST /v1/reviewSubmissions", "POST /v1/reviewSubmissionItems", "PATCH /v1/reviewSubmissions/reviewSubmissions-1"])
    func standaloneLostResponse(path: String) async throws {
        let server = StorePageServer()
        await seedReview(server)
        await server.loseNextResponse(path)
        let (plan, store, journal, _, execution, root) = try StorePageFixture.context([reviewOperation], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = try StorePageFixture.grant(plan, journal: journal, [.submitLibraryAssets])
        do { _ = try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) } catch {}
        let writes = await server.writes()
        _ = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        _ = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(await server.writes() == writes)
        let current = try store.load(plan: plan)
        #expect(path.hasPrefix("PATCH") ? current.finished : current.status(plan: plan) == "unknown")
    }
    @Test("creating a page never submits it; submission needs its own grant and creates one fresh submission")
    func pageThenSeparateSubmission() async throws {
        let (plan, store, initial, server, execution, root) = try StorePageFixture.context(StorePageFixture.pagePlan)
        defer { try? FileManager.default.removeItem(at: root) }
        var journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: initial, [.createPage]), observeOnly: false)
        #expect(journal.status(plan: plan) == "awaiting_authorization" && journal.pending(plan: plan)?.action == .submitPageVersion)
        #expect(await server.writes() == ["POST /v1/appCustomProductPages"])
        let created = try #require(journal.completed(plan.effects[0].id))
        #expect(created.evidence["page_id"] == .string("page-1") && created.evidence["version_id"] == .string("cpp-version-2"))
        guard case .object(let ids)? = created.evidence["localization_ids"] else { Issue.record("no localization ids"); return }
        #expect(Set(ids.keys) == ["en-US", "zh-Hans"])
        #expect(created.evidence["page_url"] != nil)

        journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: journal, [.submitPageVersion]), observeOnly: false)
        #expect(journal.finished)
        #expect(await server.writes() == ["POST /v1/appCustomProductPages", "POST /v1/reviewSubmissions",
            "POST /v1/reviewSubmissionItems", "PATCH /v1/reviewSubmissions/reviewSubmissions-5"])
        #expect(journal.completed(plan.effects[1].id)?.evidence["submission_state"] == .string("WAITING_FOR_REVIEW"))
        #expect(journal.events.last?.evidence["review_approval"] == .string("not_verified"))
    }

    @Test("an existing open review submission blocks a store-page submit before intent or any write")
    func openSubmissionBlocks() async throws {
        let operations: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"))]
        let server = StorePageServer(openSubmission: true)
        await server.seed("p-existing", .init(type: "appCustomProductPages", attributes: ["name": "Old"], relationships: ["app": ("app", "apps")]))
        await server.seed("v-existing", .init(type: "appCustomProductPageVersions", attributes: ["state": "PREPARE_FOR_SUBMISSION"],
            relationships: ["appCustomProductPage": ("p-existing", "appCustomProductPages")]))
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try Data(contentsOf: store.url)
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
            Issue.record("An open submission must block")
        } catch let error as OpsError { #expect(error.code == .interactionRequired) }
        #expect(try Data(contentsOf: store.url) == before)
        #expect(await server.writes().isEmpty)
    }

    @Test("a lost create response stays unknown and is never re-POSTed or guessed from a list")
    func lostCreateResponse() async throws {
        let (plan, store, initial, server, execution, root) = try StorePageFixture.context(StorePageFixture.pagePlan)
        defer { try? FileManager.default.removeItem(at: root) }
        await server.loseNextResponse("POST /v1/appCustomProductPages")
        let grant = try StorePageFixture.grant(plan, journal: initial, [.createPage, .submitPageVersion])
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
        var journal = try store.load(plan: plan)
        #expect(journal.status(plan: plan) == "unknown")
        journal = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        #expect(journal.status(plan: plan) == "unknown")
        journal = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(journal.status(plan: plan) == "unknown")
        #expect(await server.writes() == ["POST /v1/appCustomProductPages"])
    }

    @Test("experiment, treatment, localization and start each run only under their own grant, with references resolved from sealed evidence")
    func experimentFlow() async throws {
        let (plan, store, initial, server, execution, root) = try StorePageFixture.context(StorePageFixture.experimentPlan)
        defer { try? FileManager.default.removeItem(at: root) }
        var journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: initial, [.createExperiment, .createTreatment, .createTreatmentLocalization]),
            observeOnly: false)
        #expect(journal.pending(plan: plan)?.action == .startExperiment)
        #expect(await server.writes() == ["POST /v2/appStoreVersionExperiments", "POST /v1/appStoreVersionExperimentTreatments",
            "POST /v1/appStoreVersionExperimentTreatmentLocalizations"])
        let treatmentPost = try #require(await server.history().first { $0.method == "POST" && $0.path == "/v1/appStoreVersionExperimentTreatments" })
        #expect(String(decoding: try #require(treatmentPost.body), as: UTF8.self).contains("\"appStoreVersionExperimentV2\""))
        let experimentID = try #require(journal.produced(.experiment, by: "exp", plan: plan))
        // Review happens outside this plan; start is only possible once approved.
        await server.setState(experimentID, "APPROVED")
        journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: journal, [.startExperiment]), observeOnly: false)
        #expect(journal.finished)
        #expect(await server.writes().last == "PATCH /v2/appStoreVersionExperiments/\(experimentID)")
        let started = try #require(journal.completed(plan.effects[3].id))
        #expect(started.evidence["state_before"] == .string("APPROVED"))
        #expect(started.evidence["start_date"] == .string("2026-10-10T00:00:00Z"))
    }

    fileprivate static func seedExperiment(_ server: StorePageServer, state: String, startDate: String? = nil, endDate: String? = nil) async {
        var attributes: [String: JSONValue] = ["name": "Live", "platform": "IOS", "state": .string(state), "trafficProportion": 30]
        if let startDate { attributes["startDate"] = .string(startDate) }
        if let endDate { attributes["endDate"] = .string(endDate) }
        await server.seed("exp-live", .init(type: "appStoreVersionExperiments", attributes: attributes, relationships: ["app": ("app", "apps")]))
    }

    /// Apple runs a test only after approval. Anything else stops before the
    /// intent: no journal event, no PATCH.
    @Test("start is refused before intent unless the experiment is APPROVED and never started", arguments: [
        "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "REJECTED", "STOPPED", "started",
    ])
    func startGate(state: String) async throws {
        let server = StorePageServer()
        if state == "started" { await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-01T00:00:00Z") }
        else { await Self.seedExperiment(server, state: state) }
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(
            [.init(id: "start", action: .startExperiment, experiment: .init(id: "exp-live"))], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.startExperiment]), observeOnly: false)
            Issue.record("A start from \(state) must be refused")
        } catch let error as OpsError { #expect(error.code == .interactionRequired) }
        #expect(try store.load(plan: plan).events.count == 1)
        #expect(await server.writes().isEmpty)
    }

    @Test("a start PATCH without an observed start date stays unknown and is never re-sent")
    func startNeedsStartDate() async throws {
        let server = StorePageServer()
        await Self.seedExperiment(server, state: "APPROVED")
        await server.loseNextResponse("PATCH /v2/appStoreVersionExperiments/exp-live")
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(
            [.init(id: "start", action: .startExperiment, experiment: .init(id: "exp-live"))], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        // ASC accepted the PATCH (start date set) but the response was lost;
        // then the state drifts with the start date cleared: not proof.
        let grant = try StorePageFixture.grant(plan, journal: initial, [.startExperiment])
        _ = try? await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        await server.seed("exp-live", .init(type: "appStoreVersionExperiments", attributes: ["name": "Live", "platform": "IOS",
            "state": "WAITING_FOR_REVIEW", "trafficProportion": 30], relationships: ["app": ("app", "apps")]))
        let journal = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        #expect(journal.status(plan: plan) == "unknown")
        #expect(await server.writes() == ["PATCH /v2/appStoreVersionExperiments/exp-live"])
    }

    @Test("stop is refused before intent unless the experiment is running", arguments: [
        "PREPARE_FOR_SUBMISSION", "WAITING_FOR_REVIEW", "IN_REVIEW", "REJECTED", "notStarted", "ended", "STOPPED", "COMPLETED", "drifted", "future", "malformed", "UNKNOWN",
    ])
    func stopGate(state: String) async throws {
        let server = StorePageServer()
        switch state {
        case "notStarted": await Self.seedExperiment(server, state: "APPROVED")
        case "ended": await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-01T00:00:00Z", endDate: "2026-10-05T00:00:00Z")
        case "STOPPED", "COMPLETED", "UNKNOWN": await Self.seedExperiment(server, state: state, startDate: "2026-10-01T00:00:00Z")
        case "drifted": await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-02T00:00:00Z")
        case "future": await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-11T00:00:00Z")
        case "malformed": await Self.seedExperiment(server, state: "APPROVED", startDate: "not-a-date")
        default: await Self.seedExperiment(server, state: state)
        }
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(
            [StorePageFixture.stop], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.stopExperiment]), observeOnly: false)
            Issue.record("A stop from \(state) must be refused")
        } catch let error as OpsError { #expect(error.code == .interactionRequired) }
        #expect(try store.load(plan: plan).events.count == 1)
        #expect(await server.writes().isEmpty)
    }

    /// A lost stop response is unknown. Cancel would close the journal before
    /// reconcile could record the stop, so it is refused until reconcile runs.
    @Test("lost stop response: unknown, never re-sent, cancel refused until reconcile records it")
    func lostStopThenCancel() async throws {
        let server = StorePageServer()
        await server.setStopTransitions(false)
        await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-01T00:00:00Z")
        await server.loseNextResponse("PATCH /v2/appStoreVersionExperiments/exp-live")
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(
            [StorePageFixture.stop], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        let grant = try StorePageFixture.grant(plan, journal: initial, [.stopExperiment])
        _ = try? await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        var journal = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
        #expect(journal.status(plan: plan) == "unknown" && journal.hasUnresolvedWrite(plan: plan))
        #expect(await server.writes() == ["PATCH /v2/appStoreVersionExperiments/exp-live"])
        // The stop did land; reconcile observes it without another PATCH.
        await server.setState("exp-live", "STOPPED")
        journal = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(journal.finished && !journal.hasUnresolvedWrite(plan: plan))
        #expect(await server.writes() == ["PATCH /v2/appStoreVersionExperiments/exp-live"])
    }

    /// Cancel is terminal. Over an open intent (in flight, unknown, or cut off
    /// by a crash) it would leave whatever ASC did unrecordable, so the journal
    /// refuses it until reconcile closes the intent.
    @Test("an open intent, with or without a recorded unknown, cannot be cancelled")
    func openIntentBlocksCancel() async throws {
        let server = StorePageServer()
        await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-01T00:00:00Z")
        let (plan, store, initial, _, _, root) = try StorePageFixture.context(
            [StorePageFixture.stop], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(!initial.hasUnresolvedWrite(plan: plan))
        let effect = try #require(plan.effects.first), attempt = UUID().uuidString.lowercased()
        let intent = try store.append(plan: plan, expectedHead: initial.head, at: StorePageFixture.now, kind: .intent,
            effectID: effect.id, attemptID: attempt,
            evidence: ["authorization_id": "grant", "authorization_sha256": .string(String(repeating: "a", count: 64))])
        #expect(intent.hasUnresolvedWrite(plan: plan))
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: intent.head, at: StorePageFixture.now, kind: .cancelled)
        }
        let unknown = try store.append(plan: plan, expectedHead: intent.head, at: StorePageFixture.now, kind: .unknown,
            effectID: effect.id, attemptID: attempt, evidence: ["recovery": "observe_exact_recorded_ids_no_replay"])
        #expect(unknown.hasUnresolvedWrite(plan: plan))
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: unknown.head, at: StorePageFixture.now, kind: .cancelled)
        }
        #expect(try store.load(plan: plan).head == unknown.head)
    }

    @Test("a cancel attempted while the stop PATCH is held is refused; the stop is recorded with one PATCH")
    func cancelDuringHeldPatch() async throws {
        let server = StorePageServer()
        await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-01T00:00:00Z")
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(
            [StorePageFixture.stop], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        await server.onWrite {
            let current = try store.load(plan: plan)
            #expect(throws: OpsError.self) {
                _ = try store.append(plan: plan, expectedHead: current.head, at: StorePageFixture.now, kind: .cancelled)
            }
        }
        let journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: initial, [.stopExperiment]), observeOnly: false)
        #expect(journal.finished && !journal.cancelled)
        #expect(await server.writes() == ["PATCH /v2/appStoreVersionExperiments/exp-live"])
    }

    @Test("a submission that gained an unplanned item is never submitted")
    func foreignItemBlocksSubmit() async throws {
        let (plan, store, initial, server, execution, root) = try StorePageFixture.context(StorePageFixture.pagePlan)
        defer { try? FileManager.default.removeItem(at: root) }
        var journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: initial, [.createPage]), observeOnly: false)
        await server.setInjectForeignItem(true)
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: journal, [.submitPageVersion]), observeOnly: false)
        }
        journal = try store.load(plan: plan)
        #expect(journal.status(plan: plan) == "unknown")
        #expect(journal.evidence(plan.effects[1].id)["recovery"] != nil)
        let writes = await server.writes()
        #expect(!writes.contains { $0.hasPrefix("PATCH /v1/reviewSubmissions/") })
        // Reconcile never treats it as submitted either.
        journal = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        let after = await server.writes()
        #expect(journal.status(plan: plan) == "unknown" && after == writes)
    }

    @Test("platforms other than IOS and a second experiment in one plan are refused at plan creation")
    func experimentPlanLimits() throws {
        #expect(throws: OpsError.self) {
            _ = try StorePageFixture.plan([.init(id: "exp", action: .createExperiment, name: "Mac", platform: "MAC_OS", trafficProportion: 30)])
        }
        #expect(throws: OpsError.self) {
            _ = try StorePageFixture.plan([
                .init(id: "a", action: .createExperiment, name: "A", platform: "IOS", trafficProportion: 30),
                .init(id: "b", action: .createExperiment, name: "B", platform: "IOS", trafficProportion: 30),
            ])
        }
    }

    @Test("another draft experiment blocks a create before intent or any POST")
    func otherDraftBlocksCreate() async throws {
        let server = StorePageServer()
        await Self.seedExperiment(server, state: "PREPARE_FOR_SUBMISSION")
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(
            [.init(id: "exp", action: .createExperiment, name: "Different name", platform: "IOS", trafficProportion: 30)], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.createExperiment]), observeOnly: false)
        }
        #expect(try store.load(plan: plan).events.count == 1)
        #expect(await server.writes().isEmpty)
    }

    @Test("an irreversible stop cannot share a plan with an earlier page write")
    func stopRefusedAtPlanCreate() throws {
        let draft = ProductPagePlan.Draft(createdAt: "2026-10-10T00:00:00Z", appID: "app", operations: [
            StorePageFixture.pagePlan[0], StorePageFixture.stop])
        #expect(throws: OpsError.self) { _ = try ProductPagePlan.create(draft) }
    }

    @Test("a stop requires an exact signed baseline and cannot be authorized for another signer")
    func stopIdentity() async throws {
        let unbound = ProductPagePlan.Operation(id: "stop", action: .stopExperiment, experiment: .init(id: "exp-live"))
        #expect(throws: OpsError.self) { _ = try StorePageFixture.plan([unbound]) }
        let server = StorePageServer()
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context([StorePageFixture.stop], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        let ungranted = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: false)
        #expect(ungranted.events.count == 1)
        let other = ProductPageExecution(client: ASCClient(transport: server), now: { StorePageFixture.now }, sleep: {},
            identity: .individual(keyID: "SYNTHKEY02"))
        await #expect(throws: OpsError.self) {
            _ = try await other.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.stopExperiment]), observeOnly: false)
        }
        #expect(try store.load(plan: plan).events.count == 1)
        #expect(await server.history().isEmpty)
    }

    @Test("stop reconciliation requires the original start date and terminal evidence")
    func stopReadbackProof() async throws {
        let server = StorePageServer()
        await server.setStopTransitions(false)
        await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-01T00:00:00Z")
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context([StorePageFixture.stop], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: initial, [.stopExperiment]), observeOnly: false)
        for (state, start, end) in [
            ("STOPPED", "2026-10-02T00:00:00Z", "2026-10-05T00:00:00Z"),
            ("APPROVED", "2026-10-01T00:00:00Z", "2026-10-15T00:00:00Z"),
            ("APPROVED", "2026-10-01T00:00:00Z", "invalid"),
            ("REJECTED", "2026-10-01T00:00:00Z", "2026-10-05T00:00:00Z"),
        ] {
            await Self.seedExperiment(server, state: state, startDate: start, endDate: end)
            let unknown = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
            #expect(unknown.status(plan: plan) == "unknown")
        }
        await Self.seedExperiment(server, state: "APPROVED", startDate: "2026-10-01T00:00:00Z", endDate: "2026-10-09T00:00:00Z")
        let observed = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(observed.finished)
        #expect(await server.writes() == ["PATCH /v2/appStoreVersionExperiments/exp-live"])
    }

    @Test("more than three treatments per experiment is refused at plan creation")
    func treatmentCapInPlan() throws {
        let treatments = (1...4).map { ProductPagePlan.Operation(id: "t\($0)", action: .createTreatment, name: "T\($0)", experiment: .init(id: "exp-live")) }
        #expect(throws: OpsError.self) { _ = try StorePageFixture.plan(treatments) }
        _ = try StorePageFixture.plan(Array(treatments.prefix(3)))
    }

    @Test("existing plus planned treatments over three stop before the first POST")
    func treatmentCapAgainstRemote() async throws {
        let server = StorePageServer()
        await Self.seedExperiment(server, state: "PREPARE_FOR_SUBMISSION")
        for index in 1...2 {
            await server.seed("t-old-\(index)", .init(type: "appStoreVersionExperimentTreatments", attributes: ["name": .string("Old \(index)")],
                relationships: ["appStoreVersionExperimentV2": ("exp-live", "appStoreVersionExperiments")]))
        }
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context([
            .init(id: "t1", action: .createTreatment, name: "New 1", experiment: .init(id: "exp-live")),
            .init(id: "t2", action: .createTreatment, name: "New 2", experiment: .init(id: "exp-live")),
        ], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.createTreatment]), observeOnly: false)
        }
        #expect(try store.load(plan: plan).events.count == 1)
        #expect(await server.writes().isEmpty)
    }

    @Test("an open review submission beyond the first 200 still blocks a store-page submit")
    func openSubmissionOnSecondPage() async throws {
        let operations: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"))]
        let server = StorePageServer(openSubmission: true, closedSubmissions: 200)
        await server.seed("p-existing", .init(type: "appCustomProductPages", attributes: ["name": "Old"], relationships: ["app": ("app", "apps")]))
        await server.seed("v-existing", .init(type: "appCustomProductPageVersions", attributes: ["state": "PREPARE_FOR_SUBMISSION"],
            relationships: ["appCustomProductPage": ("p-existing", "appCustomProductPages")]))
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
        }
        #expect(await server.writes().isEmpty)
        #expect(await server.history().filter { $0.path == "/v1/apps/app/reviewSubmissions" }.count == 2)
    }

    @Test("stop completes only on an observed STOPPED/COMPLETED transition; otherwise it stays unknown", arguments: [true, false])
    func stopNeedsObservedTransition(transitions: Bool) async throws {
        let server = StorePageServer()
        await server.setStopTransitions(transitions)
        await server.seed("exp-live", .init(type: "appStoreVersionExperiments", attributes: ["name": "Live", "platform": "IOS",
            "state": "APPROVED", "startDate": "2026-10-01T00:00:00Z", "trafficProportion": 30], relationships: ["app": ("app", "apps")]))
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(
            [StorePageFixture.stop], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: initial, [.stopExperiment]), observeOnly: false)
        #expect(journal.status(plan: plan) == (transitions ? "complete" : "unknown"))
        #expect(await server.writes() == ["PATCH /v2/appStoreVersionExperiments/exp-live"])
    }

    /// Two locales of one approved page. Only the sealed page/version/locale
    /// may be patched; any other identity or a drifted baseline is 0 writes.
    @Test("promotional text patches only the sealed page/version/locale at its baseline", arguments: [
        "en-ok", "zh-ok", "drifted", "wrongLocale", "wrongVersion", "wrongPage",
    ])
    func promotionalTextIdentity(caseName: String) async throws {
        let server = StorePageServer()
        for page in ["p", "p2"] {
            await server.seed(page, .init(type: "appCustomProductPages", attributes: ["name": .string(page)], relationships: ["app": ("app", "apps")]))
        }
        await server.seed("v", .init(type: "appCustomProductPageVersions", attributes: ["state": "APPROVED"],
            relationships: ["appCustomProductPage": ("p", "appCustomProductPages")]))
        await server.seed("l-en", .init(type: "appCustomProductPageLocalizations",
            attributes: ["locale": "en-US", "promotionalText": .string(caseName == "drifted" ? "Edited elsewhere" : "Old")],
            relationships: ["appCustomProductPageVersion": ("v", "appCustomProductPageVersions")]))
        await server.seed("l-zh", .init(type: "appCustomProductPageLocalizations", attributes: ["locale": "zh-Hans", "promotionalText": "旧"],
            relationships: ["appCustomProductPageVersion": ("v", "appCustomProductPageVersions")]))
        let zh = caseName == "zh-ok"
        let op = ProductPagePlan.Operation(id: "promo", action: .updatePageLocalization,
            page: .init(id: caseName == "wrongPage" ? "p2" : "p"), version: .init(id: caseName == "wrongVersion" ? "v-other" : "v"),
            localizationID: zh ? "l-zh" : "l-en", locale: zh ? "zh-Hans" : (caseName == "wrongLocale" ? "zh-Hans" : "en-US"),
            promotionalText: zh ? "新" : "New", baselinePromotionalText: zh ? "旧" : "Old")
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context([op], server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        let grant = try StorePageFixture.grant(plan, journal: initial, [.updatePageLocalization])
        if caseName.hasSuffix("-ok") {
            let journal = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
            let promo = await server.attribute(op.localizationID!, "promotionalText")
            #expect(journal.finished && promo == .string(op.promotionalText!))
            #expect(await server.writes() == ["PATCH /v1/appCustomProductPageLocalizations/\(op.localizationID!)"])
        } else {
            await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
            #expect(await server.writes().isEmpty)
            #expect(try store.load(plan: plan).events.count == 1)
        }
    }

    @Test("a grant for one action never authorizes another, and an existing page name blocks a duplicate create")
    func grantIsolationAndDuplicateName() async throws {
        let (plan, store, initial, server, execution, root) = try StorePageFixture.context(StorePageFixture.pagePlan)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
        let history = await server.history()
        #expect(journal.events.count == 1 && history.isEmpty)
        await server.seed("p-dup", .init(type: "appCustomProductPages", attributes: ["name": "Hydration"], relationships: ["app": ("app", "apps")]))
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.createPage]), observeOnly: false)
            Issue.record("Duplicate page name must block")
        } catch let error as OpsError { #expect(error.code == .interactionRequired) }
        #expect(await server.writes().isEmpty)
    }
}

@Suite("store-page attempts with no effect and recorded review drafts")
struct ProductPageRecoveryTests {
    private static let pageSubmit: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"))]
    /// An unresolved earlier run of the same page-version submit that recorded the draft.
    private static func origin(_ operation: ProductPagePlan.Operation = pageSubmit[0], target: String? = "v-existing",
        status: String = "unknown") -> ReviewDraftReference {
        .init(runID: UUID().uuidString.lowercased(), operation: operation, target: target, status: status, terminal: false)
    }
    private func seedPage(_ server: StorePageServer, versionState: String = "PREPARE_FOR_SUBMISSION") async {
        await server.seed("p-existing", .init(type: "appCustomProductPages", attributes: ["name": "Old"], relationships: ["app": ("app", "apps")]))
        await server.seed("v-existing", .init(type: "appCustomProductPageVersions", attributes: ["state": .string(versionState)],
            relationships: ["appCustomProductPage": ("p-existing", "appCustomProductPages")]))
    }
    private func seedDraft(_ server: StorePageServer, state: String = "READY_FOR_REVIEW", app: String = "app", item: (String, String)? = nil) async {
        await server.seed("draft", .init(type: "reviewSubmissions", attributes: ["platform": "IOS", "state": .string(state)], relationships: ["app": (app, "apps")]))
        if let item {
            await server.seed("draft-item", .init(type: "reviewSubmissionItems", attributes: ["state": "READY_FOR_REVIEW"],
                relationships: ["reviewSubmission": ("draft", "reviewSubmissions"), item.0: (item.1, item.0 == "appStoreVersion" ? "appStoreVersions" : "appCustomProductPageVersions")]))
        }
    }

    @Test("a 429 closure loads with or without its retry time, and rejects a malformed one", arguments: [
        ("absent", true), ("valid", true), ("malformed", false)])
    func rateLimitClosureShapes(_ retry: String, _ loads: Bool) throws {
        let operations: [ProductPagePlan.Operation] = [.init(id: "exp", action: .createExperiment,
            name: "Icons", platform: "IOS", trafficProportion: 20)]
        let (plan, store, initial, _, _, root) = try StorePageFixture.context(operations)
        defer { try? FileManager.default.removeItem(at: root) }
        let grant = try StorePageFixture.grant(plan, journal: initial, [.createExperiment]).entries[0]
        let attemptID = UUID().uuidString.lowercased()
        let effect = try #require(initial.pending(plan: plan))
        let binding: [String: JSONValue] = ["authorization_id": .string(grant.authorizationID),
            "authorization_sha256": .string(try CanonicalJSON.sha256(of: grant))]
        let intent = try store.append(plan: plan, expectedHead: initial.head, at: StorePageFixture.now,
            kind: .intent, effectID: effect.id, attemptID: attemptID, evidence: binding)
        var closure = binding.merging([
            "reason": "first_write_rejected", "write_attempt_count": 1, "first_write_dispatched": true,
            "http_status": 429, "error_code": "rate_limited",
        ]) { first, _ in first }
        if retry == "valid" { closure["retry_not_before"] = "2026-10-10T00:00:30.000Z" }
        if retry == "malformed" { closure["retry_not_before"] = "soon" }
        let append = { _ = try store.append(plan: plan, expectedHead: intent.head, at: StorePageFixture.now,
            kind: .abortedNoWrite, effectID: effect.id, attemptID: attemptID, evidence: closure) }
        if loads {
            try append()
            let journal = try store.load(plan: plan)
            #expect(journal.status(plan: plan) == (retry == "absent" ? "rate_limited" : "awaiting_authorization"))
            if retry == "absent" {
                let error = #expect(throws: OpsError.self) {
                    try ZeroWriteClosure.remainingWait(journal.events, effectID: effect.id, now: StorePageFixture.now)
                }
                #expect(error?.details?["nextAction"] == "inspect_rate_limit")
            }
        } else {
            #expect(throws: OpsError.self) { try append() }
        }
    }

    @Test("a 4xx other than 408 on the first write closes the attempt; a new grant then writes once more", arguments: [
        (409, true), (422, true), (429, true), (408, false), (500, false), (503, false)])
    func firstWriteRejection(_ status: Int, _ closes: Bool) async throws {
        let operations: [ProductPagePlan.Operation] = [.init(id: "exp", action: .createExperiment, name: "Icons", platform: "IOS", trafficProportion: 20)]
        let (plan, store, initial, server, execution, root) = try StorePageFixture.context(operations)
        defer { try? FileManager.default.removeItem(at: root) }
        await server.reject("POST /v2/appStoreVersionExperiments", status: status)
        let first = try StorePageFixture.grant(plan, journal: initial, [.createExperiment])
        do {
            _ = try await execution.execute(plan: plan, store: store, authorization: first, observeOnly: false)
            Issue.record("The rejected write must surface")
        } catch let error as OpsError {
            #expect(error.details?["nextAction"] == .string(closes ? "review_exact_next_action_and_authorize" : "reconcile_observe_only"))
        }
        var journal = try store.load(plan: plan)
        #expect(journal.status(plan: plan) == (closes ? "awaiting_authorization" : "unknown"))
        guard closes else {
            #expect(!journal.events.contains { $0.kind == .abortedNoWrite })
            #expect(await server.writes() == ["POST /v2/appStoreVersionExperiments"])
            return
        }
        let closure = try #require(journal.events.last)
        #expect(closure.kind == .abortedNoWrite && closure.evidence["reason"] == "first_write_rejected"
            && closure.evidence["http_status"] == .int(status) && closure.evidence["write_attempt_count"] == .int(1))
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: first, observeOnly: false) }
        #expect(try store.load(plan: plan).head == journal.head)
        #expect(await server.writes() == ["POST /v2/appStoreVersionExperiments"])
        let renewed = try StorePageFixture.grant(plan, journal: journal, [.createExperiment], id: "grant-renewed")
        var retrying = execution
        if status == 429 {
            #expect(closure.evidence["retry_not_before"] == "2026-10-10T00:00:30.000Z")
            do {
                _ = try await execution.execute(plan: plan, store: store, authorization: renewed, observeOnly: false)
                Issue.record("A new attempt must wait for the recorded delay")
            } catch let error as OpsError {
                #expect(error.code == .rateLimited && error.details?["retryAfterSeconds"] == .int(30))
            }
            #expect(await server.writes() == ["POST /v2/appStoreVersionExperiments"])
            let later = StorePageFixture.now.addingTimeInterval(30)
            retrying = ProductPageExecution(client: ASCClient(transport: server), now: { later }, sleep: {}, draftLedger: nil)
        }
        journal = try await retrying.execute(plan: plan, store: store, authorization: renewed, observeOnly: false)
        #expect(journal.finished)
        #expect(await server.writes() == ["POST /v2/appStoreVersionExperiments", "POST /v2/appStoreVersionExperiments"])
    }

    @Test("a long Retry-After survives reopening the journal and renewing the grant",
          arguments: [31_536_000, 31_536_001, Int.max])
    func longRateLimit(seconds: Int) async throws {
        let operations: [ProductPagePlan.Operation] = [.init(id: "exp", action: .createExperiment,
            name: "Icons", platform: "IOS", trafficProportion: 20)]
        let (plan, store, initial, server, execution, root) = try StorePageFixture.context(operations)
        defer { try? FileManager.default.removeItem(at: root) }
        let write = "POST /v2/appStoreVersionExperiments"
        await server.reject(write, status: 429, headers: ["retry-after": String(seconds)])
        let first = try StorePageFixture.grant(plan, journal: initial, [.createExperiment])
        await #expect(throws: OpsError.self) {
            try await execution.execute(plan: plan, store: store, authorization: first, observeOnly: false)
        }
        let journal = try store.load(plan: plan)
        let renewed = try StorePageFixture.grant(plan, journal: journal, [.createExperiment], id: "renewed")
        do {
            _ = try await execution.execute(plan: plan, store: store, authorization: renewed, observeOnly: false)
            Issue.record("A renewed grant must respect the earlier refusal")
        } catch let error as OpsError {
            #expect(error.code == .rateLimited)
            if seconds != Int.max { #expect(error.details?["retryAfterSeconds"] == .int(seconds)) }
        }
        #expect(try store.load(plan: plan).head == journal.head)
        #expect(await server.writes() == [write])
    }

    @Test("a rejected item reports adoption only for a registered origin", arguments: [true, false])
    func adoptEmptyDraftAfterRejectedItem(registered: Bool) async throws {
        let server = StorePageServer()
        await seedPage(server)
        await server.reject("POST /v1/reviewSubmissionItems", status: 409)
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(Self.pageSubmit, server: server,
            registerOrigin: registered)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
            Issue.record("The rejected item must surface")
        } catch let error as OpsError {
            if !registered {
                #expect(error.details?["draftRecovery"] == nil)
                #expect(error.details?["recovery_evidence"] != nil)
                return
            }
            guard case .object(let recovery)? = error.details?["draftRecovery"] else { Issue.record("No draft recovery"); return }
            #expect(recovery["submissionID"] == "reviewSubmissions-1" && recovery["field"] == "submissionID")
        }
        let original = try store.load(plan: plan)
        #expect(original.status(plan: plan) == "unknown")
        guard case .object(let rejected)? = original.events.last?.evidence["rejected_write"] else { Issue.record("No rejected write evidence"); return }
        #expect(rejected["http_status"] == .int(409) && rejected["write_index"] == .int(2))

        // A fresh submit is refused by that draft and names it with the run that left it.
        let ledger = StorePageFixture.ledger([(plan, store)])
        let (retryPlan, retryStore, retryInitial, _, retryExecution, retryRoot) = try StorePageFixture.context(Self.pageSubmit, server: server, ledger: ledger)
        defer { try? FileManager.default.removeItem(at: retryRoot) }
        do {
            _ = try await retryExecution.execute(plan: retryPlan, store: retryStore,
                authorization: StorePageFixture.grant(retryPlan, journal: retryInitial, [.submitPageVersion]), observeOnly: false)
            Issue.record("The recorded draft must block a new submission")
        } catch let error as OpsError {
            guard case .object(let recovery)? = error.details?["draftRecovery"] else { Issue.record("No draft recovery"); return }
            #expect(error.details?["submissionID"] == "reviewSubmissions-1" && recovery["originRunID"] == .string(original.runID))
        }

        let adopting: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"), submissionID: "reviewSubmissions-1")]
        let (adoptPlan, adoptStore, adoptInitial, _, adoptExecution, adoptRoot) = try StorePageFixture.context(adopting, server: server, ledger: ledger)
        defer { try? FileManager.default.removeItem(at: adoptRoot) }
        let journal = try await adoptExecution.execute(plan: adoptPlan, store: adoptStore,
            authorization: StorePageFixture.grant(adoptPlan, journal: adoptInitial, [.submitPageVersion]), observeOnly: false)
        #expect(journal.finished)
        #expect(await server.writes() == ["POST /v1/reviewSubmissions", "POST /v1/reviewSubmissionItems",
            "POST /v1/reviewSubmissionItems", "PATCH /v1/reviewSubmissions/reviewSubmissions-1"])
    }

    @Test("an adopted draft that already holds this target is submitted without another item, and a rejected submit closes after its recorded adoption")
    func adoptDraftHoldingTarget() async throws {
        let server = StorePageServer()
        await seedPage(server, versionState: "READY_FOR_REVIEW")
        await seedDraft(server, item: ("appCustomProductPageVersion", "v-existing"))
        await server.reject("PATCH /v1/reviewSubmissions/draft", status: 409)
        let operations: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"), submissionID: "draft")]
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server,
            ledger: StorePageFixture.ledger([], extra: [Self.origin()]))
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
        }
        var journal = try store.load(plan: plan)
        #expect(journal.status(plan: plan) == "awaiting_authorization")
        #expect(journal.events.suffix(3).map(\.kind) == [.intent, .progress, .abortedNoWrite])
        journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: journal, [.submitPageVersion], id: "grant-renewed"), observeOnly: false)
        #expect(journal.finished)
        #expect(await server.writes() == ["PATCH /v1/reviewSubmissions/draft", "PATCH /v1/reviewSubmissions/draft"])
    }

    @Test("a draft is adopted only from an unresolved local run of this exact submit, with valid contents", arguments: [
        "foreign-item", "submitted", "other-app", "other-platform", "no-ledger", "no-origin", "other-target", "origin-awaiting",
        "origin-open", "product-review-awaiting", "retention-unknown"])
    func adoptionRefused(_ scenario: String) async throws {
        let server = StorePageServer()
        await seedPage(server)
        await seedDraft(server, state: scenario == "submitted" ? "WAITING_FOR_REVIEW" : "READY_FOR_REVIEW",
            app: scenario == "other-app" ? "other" : "app", item: scenario == "foreign-item" ? ("appStoreVersion", "asv-other") : nil)
        if scenario == "other-platform" {
            await server.seed("draft", .init(type: "reviewSubmissions", attributes: ["platform": "MAC_OS", "state": "READY_FOR_REVIEW"], relationships: ["app": ("app", "apps")]))
        }
        var references = [Self.origin()], blockers: [ReviewDraftReference] = []
        switch scenario {
        case "no-origin": references = []
        case "other-target": blockers = [Self.origin(target: "v-other")]; references = blockers
        case "origin-awaiting": blockers = [Self.origin(status: "awaiting_authorization")]; references = blockers
        case "origin-open": blockers = [Self.origin(status: "open")]; references = blockers
        case "product-review-awaiting":
            blockers = [Self.origin(.init(id: "review-add", action: .submitProductVersions), target: nil, status: "awaiting_authorization")]
            references += blockers
        case "retention-unknown":
            blockers = [Self.origin(.init(id: "retention-review", action: .submitRetentionMessage, platform: "IOS"), target: nil)]
            references += blockers
        default: break
        }
        let provenance = ["no-origin", "other-target", "origin-awaiting", "origin-open", "product-review-awaiting", "retention-unknown"].contains(scenario)
        let operations: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"), submissionID: "draft")]
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server,
            ledger: scenario == "no-ledger" ? nil : StorePageFixture.ledger([], extra: references))
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try Data(contentsOf: store.url)
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
            Issue.record("The draft must not be adopted")
        } catch let error as OpsError {
            if provenance {
                #expect(error.details?["referencingRunIDs"] == .array(blockers.map(\.runID).sorted().map(JSONValue.string)))
            } else {
                #expect(error.details?["referencingRunIDs"] == nil)
                #expect(error.message.contains("ledger") == (scenario == "no-ledger"))
            }
        }
        #expect(try Data(contentsOf: store.url) == before)
        #expect(await server.writes().isEmpty)
    }

    @Test("an unreadable run ledger refuses adoption and replaces the recovery hint with the run it could not read", arguments: [true, false])
    func unreadableLedger(_ adopting: Bool) async throws {
        let server = StorePageServer()
        await seedPage(server)
        await seedDraft(server)
        let ledger: ProductPageExecution.DraftLedger = { _ in
            throw OpsError(code: .configurationError, message: "Run journal is unreadable.", details: ["unreadableRunDirectory": "/managed/run-a"])
        }
        let operations: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"),
            submissionID: adopting ? "draft" : nil)]
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server, ledger: ledger)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
            Issue.record("An unreadable ledger must fail closed")
        } catch let error as OpsError {
            #expect(error.details?["draftRecovery"] == nil)
            if adopting {
                #expect(error.code == .configurationError && error.message.contains("Run journal is unreadable."))
                #expect(error.details?["unreadableRunDirectory"] == "/managed/run-a" && error.details?["submissionID"] == "draft")
            } else {
                guard case .object(let unavailable)? = error.details?["draftRecoveryUnavailable"] else { Issue.record("No reason for the missing hint"); return }
                #expect(error.details?["submissionID"] == "draft" && unavailable["unreadableRunDirectory"] == "/managed/run-a")
                #expect(unavailable["reason"].map { "\($0)".contains("Run journal is unreadable.") } == true)
            }
        }
        #expect(try store.load(plan: plan).head == initial.head)
        #expect(await server.writes().isEmpty)
    }

    @Test("a run's references to a draft follow its attempt: open intents and closed attempts never become an origin, a recorded unknown does")
    func draftReferencesFromJournal() async throws {
        let server = StorePageServer()
        await seedPage(server)
        await seedDraft(server)
        let (originPlan, originStore, originInitial, _, _, originRoot) = try StorePageFixture.context(Self.pageSubmit, server: server)
        defer { try? FileManager.default.removeItem(at: originRoot) }
        let effect = try #require(originPlan.effects.first), attempt = UUID().uuidString.lowercased()
        #expect(originInitial.draftReferences(plan: originPlan, submissionID: "draft").isEmpty)
        let intent = try originStore.append(plan: originPlan, expectedHead: originInitial.head, at: StorePageFixture.now, kind: .intent,
            effectID: effect.id, attemptID: attempt,
            evidence: ["authorization_id": "grant", "authorization_sha256": .string(String(repeating: "a", count: 64))])
        let created = try originStore.append(plan: originPlan, expectedHead: intent.head, at: StorePageFixture.now, kind: .progress,
            effectID: effect.id, attemptID: attempt, evidence: ["stage": "submission_created", "resource_id": "draft", "submission_id": "draft"])
        let open = created.draftReferences(plan: originPlan, submissionID: "draft")
        #expect(open.map(\.status) == ["open"] && open.first?.target == "v-existing" && open.first?.terminal == false)
        #expect(created.draftReferences(plan: originPlan, submissionID: "other").isEmpty)

        let adopting: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"), submissionID: "draft")]
        let ledger = StorePageFixture.ledger([(originPlan, originStore)])
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(adopting, server: server, ledger: ledger)
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = try StorePageFixture.grant(plan, journal: initial, [.submitPageVersion])
        do {
            _ = try await execution.execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
            Issue.record("An open intent must block adoption")
        } catch let error as OpsError { #expect(error.details?["referencingRunIDs"] == .array([.string(created.runID)])) }
        #expect(await server.writes().isEmpty)

        let unknown = try originStore.append(plan: originPlan, expectedHead: created.head, at: StorePageFixture.now, kind: .unknown,
            effectID: effect.id, attemptID: attempt, evidence: [
                "recovery": "observe_exact_recorded_ids_no_replay", ProductPageJournal.submitDispatched: false,
            ])
        #expect(unknown.draftReferences(plan: originPlan, submissionID: "draft").map(\.status) == ["unknown"])
        // The adopting run's own sealed reference is excluded from its own check.
        #expect(initial.draftReferences(plan: plan, submissionID: "draft").map(\.status) == ["awaiting_authorization"])
        let journal = try await execution.execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
        #expect(journal.finished)
        #expect(await server.writes() == ["POST /v1/reviewSubmissionItems", "PATCH /v1/reviewSubmissions/draft"])
    }

    @Test("an adopted draft holding the target is re-read after adoption, and a failed re-read closes before the submit")
    func adoptedItemRecheckedBeforeSubmit() async throws {
        let server = StorePageServer()
        await seedPage(server, versionState: "READY_FOR_REVIEW")
        await seedDraft(server, item: ("appCustomProductPageVersion", "v-existing"))
        await server.reject("GET /v1/reviewSubmissions/draft/items", status: 429, skip: 2)
        let operations: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"), submissionID: "draft")]
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server,
            ledger: StorePageFixture.ledger([], extra: [Self.origin()]))
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
        }
        let journal = try store.load(plan: plan)
        #expect(journal.events.suffix(3).map(\.kind) == [.intent, .progress, .abortedNoWrite])
        #expect(journal.events.last?.evidence["reason"] == "pre_dispatch_failed")
        #expect(await server.writes().isEmpty)
    }

    @Test("A-2: current and legacy journals block adoption after an unanswered submit", arguments: [false, true])
    func dispatchedSubmitNeverAdopted(legacy: Bool) async throws {
        let server = StorePageServer()
        await seedPage(server)
        // The PATCH gets no definitive answer and ASC still shows the never-submitted draft.
        await server.reject("PATCH /v1/reviewSubmissions/reviewSubmissions-1", status: 503)
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(Self.pageSubmit, server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
            Issue.record("The unanswered submit must surface")
        } catch let error as OpsError { #expect(error.details?["draftRecovery"] == nil) }
        let original = try store.load(plan: plan)
        let sourceStore: ProductPageJournalStore
        if legacy {
            let oldStore = ProductPageJournalStore(url: root.appendingPathComponent("legacy.jsonl"))
            var journal = try oldStore.start(plan: plan, runID: original.runID, at: StorePageFixture.now)
            for event in original.events.dropFirst() {
                var evidence = event.evidence
                evidence.removeValue(forKey: ProductPageJournal.submitDispatched)
                evidence.removeValue(forKey: "write_attempt_count")
                journal = try oldStore.append(plan: plan, expectedHead: journal.head, at: StorePageFixture.now,
                    kind: event.kind, effectID: event.effectID, attemptID: event.attemptID, evidence: evidence)
            }
            sourceStore = oldStore
        } else {
            sourceStore = store
        }
        let source = try sourceStore.load(plan: plan)
        #expect(source.status(plan: plan) == "unknown")
        #expect(source.draftReferences(plan: plan, submissionID: "reviewSubmissions-1").map(\.status) == ["submit_unknown"])

        let ledger = StorePageFixture.ledger([(plan, sourceStore)])
        let (retryPlan, retryStore, retryInitial, _, retryExecution, retryRoot) = try StorePageFixture.context(Self.pageSubmit, server: server, ledger: ledger)
        defer { try? FileManager.default.removeItem(at: retryRoot) }
        do {
            _ = try await retryExecution.execute(plan: retryPlan, store: retryStore,
                authorization: StorePageFixture.grant(retryPlan, journal: retryInitial, [.submitPageVersion]), observeOnly: false)
            Issue.record("The open draft must block a new submission")
        } catch let error as OpsError { #expect(error.details?["draftRecovery"] == nil) }

        let adopting: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"), submissionID: "reviewSubmissions-1")]
        let (adoptPlan, adoptStore, adoptInitial, _, adoptExecution, adoptRoot) = try StorePageFixture.context(adopting, server: server, ledger: ledger)
        defer { try? FileManager.default.removeItem(at: adoptRoot) }
        let before = await server.writes()
        do {
            _ = try await adoptExecution.execute(plan: adoptPlan, store: adoptStore,
                authorization: StorePageFixture.grant(adoptPlan, journal: adoptInitial, [.submitPageVersion]), observeOnly: false)
            Issue.record("Adoption must not resend the submit")
        } catch let error as OpsError { #expect(error.details?["referencingRunIDs"] == .array([.string(original.runID)])) }
        #expect(await server.writes() == before)
    }

    @Test("a submit PATCH Apple definitively refused took no effect, so its draft is still offered and adopted")
    func refusedSubmitStaysAdoptable() async throws {
        let server = StorePageServer()
        await seedPage(server)
        await server.reject("PATCH /v1/reviewSubmissions/reviewSubmissions-1", status: 409)
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(Self.pageSubmit, server: server,
            registerOrigin: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitPageVersion]), observeOnly: false)
            Issue.record("The refused submit must surface")
        } catch let error as OpsError {
            guard case .object(let recovery)? = error.details?["draftRecovery"] else { Issue.record("No draft recovery"); return }
            #expect(recovery["submissionID"] == "reviewSubmissions-1")
        }
        let original = try store.load(plan: plan)
        #expect(original.draftReferences(plan: plan, submissionID: "reviewSubmissions-1").map(\.status) == ["unknown"])
        await server.reject("PATCH /v1/reviewSubmissions/reviewSubmissions-1", status: 409, skip: 1)

        let adopting: [ProductPagePlan.Operation] = [.init(id: "submit", action: .submitPageVersion, version: .init(id: "v-existing"), submissionID: "reviewSubmissions-1")]
        let ledger = StorePageFixture.ledger([(plan, store)])
        let (adoptPlan, adoptStore, adoptInitial, _, adoptExecution, adoptRoot) = try StorePageFixture.context(adopting, server: server, ledger: ledger)
        defer { try? FileManager.default.removeItem(at: adoptRoot) }
        let journal = try await adoptExecution.execute(plan: adoptPlan, store: adoptStore,
            authorization: StorePageFixture.grant(adoptPlan, journal: adoptInitial, [.submitPageVersion]), observeOnly: false)
        #expect(journal.finished)
    }

    @Test("an asset submit left unknown after an item was created offers no draft adoption")
    func partialAssetDraftNotOffered() async throws {
        let server = StorePageServer()
        await ProductPageExecutionTests().seedReviewForRecovery(server)
        await server.reject("POST /v1/reviewSubmissionItems", status: 409, skip: 1)
        let assets = ["IMAGE", "VIDEO"].map { AssetLibraryPlan.LibraryAsset(id: $0.lowercased(), mediaType: $0, fileName: $0 + ".media",
            fileSize: 100, category: "CREATIVE_ASSETS", specID: "spec") }
        let operations: [ProductPagePlan.Operation] = [.init(id: "review-assets", action: .submitLibraryAssets, platform: "IOS", libraryID: "library",
            reviewVersionID: "live", reviewAssets: assets)]
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.submitLibraryAssets]), observeOnly: false)
            Issue.record("The rejected item must surface")
        } catch let error as OpsError { #expect(error.details?["draftRecovery"] == nil) }
        #expect(try store.load(plan: plan).status(plan: plan) == "unknown")
    }

    @Test("a new page version is refused while another is editable or in review", arguments: ["PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW"])
    func versionInReviewBlocksCreate(_ state: String) async throws {
        let server = StorePageServer()
        await seedPage(server, versionState: state)
        let operations: [ProductPagePlan.Operation] = [.init(id: "version", action: .createPageVersion, page: .init(id: "p-existing"))]
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try Data(contentsOf: store.url)
        do {
            _ = try await execution.execute(plan: plan, store: store,
                authorization: StorePageFixture.grant(plan, journal: initial, [.createPageVersion]), observeOnly: false)
            Issue.record("An unfinished version must block")
        } catch let error as OpsError { #expect(error.details?["state"] == .string(state)) }
        #expect(try Data(contentsOf: store.url) == before)
        #expect(await server.writes().isEmpty)
    }

    @Test("an adopted empty asset draft gets only item and submit writes, and a failed read before its first write closes the attempt")
    func adoptEmptyAssetDraft() async throws {
        let server = StorePageServer()
        await ProductPageExecutionTests().seedReviewForRecovery(server)
        await seedDraft(server)
        await server.reject("GET /v1/appAssetLibraryImages/image", status: 429, skip: 1)
        let assets = ["IMAGE", "VIDEO"].map { AssetLibraryPlan.LibraryAsset(id: $0.lowercased(), mediaType: $0, fileName: $0 + ".media",
            fileSize: 100, category: "CREATIVE_ASSETS", specID: "spec") }
        let operations: [ProductPagePlan.Operation] = [.init(id: "review-assets", action: .submitLibraryAssets, platform: "IOS", libraryID: "library",
            reviewVersionID: "live", reviewAssets: assets, submissionID: "draft")]
        let originOperation = ProductPagePlan.Operation(id: "review-assets", action: .submitLibraryAssets, platform: "IOS", libraryID: "library",
            reviewVersionID: "live", reviewAssets: assets)
        let (plan, store, initial, _, execution, root) = try StorePageFixture.context(operations, server: server,
            ledger: StorePageFixture.ledger([], extra: [Self.origin(originOperation, target: nil)]))
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try StorePageFixture.grant(plan, journal: initial, [.submitLibraryAssets])
        do {
            _ = try await execution.execute(plan: plan, store: store, authorization: first, observeOnly: false)
            Issue.record("The rate-limited read must surface")
        } catch let error as OpsError { #expect(error.code == .rateLimited) }
        var journal = try store.load(plan: plan)
        #expect(journal.status(plan: plan) == "awaiting_authorization" && journal.events.last?.evidence["reason"] == "pre_dispatch_failed")
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: first, observeOnly: false) }
        #expect(try store.load(plan: plan).head == journal.head)
        #expect(await server.writes().isEmpty)
        journal = try await execution.execute(plan: plan, store: store,
            authorization: StorePageFixture.grant(plan, journal: journal, [.submitLibraryAssets], id: "grant-renewed"), observeOnly: false)
        #expect(journal.finished)
        #expect(await server.writes() == ["POST /v1/reviewSubmissionItems", "POST /v1/reviewSubmissionItems", "PATCH /v1/reviewSubmissions/draft"])
    }
}

extension ProductPageExecutionTests {
    func seedReviewForRecovery(_ server: StorePageServer) async { await seedReview(server) }
}
