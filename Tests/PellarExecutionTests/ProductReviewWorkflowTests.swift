import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarExecution
@testable import PellarCLI

private actor ProductReviewWire: ASCTransporting {
    var requests: [ASCRequest] = []
    var stage = "PREPARE_FOR_SUBMISSION"
    var copy = "Reviewed copy"
    var foreignVersion = false
    func changeCopy() { copy = "Different metadata" }
    func changeVersionOwner() { foreignVersion = true }
    var rejectSubmit = false
    func rejectNextSubmit() { rejectSubmit = true }
    var submission = false
    var item = false
    var appItem = false
    var buildID = "build"
    var release = "MANUAL"
    var earliestReleaseDate: JSONValue = .null
    var listing = "Reviewed storefront"
    var phase: JSONValue = .null
    var phaseResponse: ASCResponse?
    var screenshots = ["screen-a", "screen-b"]
    var previews = ["video-a", "video-b"]
    var failureAfterItem = false
    var itemID = "item"
    var driftAfterItem: String?
    func setPhase(_ id: String?, state: String = "INACTIVE") {
        phase = id.map { row("appStoreVersionPhasedReleases", $0, ["phasedReleaseState": .string(state)]) } ?? .null
    }
    func replyToPhase(_ response: ASCResponse) { phaseResponse = response }
    func afterItem(_ change: String) { driftAfterItem = change }
    func changeStorefront(_ change: String) {
        switch change {
        case "phase": setPhase(nil)
        case "new-phase": setPhase("different")
        case "phase-state": setPhase("phase", state: "ACTIVE")
        case "screen": screenshots[1] = "replacement"
        case "screen-order": screenshots.reverse()
        case "partial-screens": partialScreens = true
        case "video": previews[1] = "replacement"
        case "video-order": previews.reverse()
        case "promotion": promotionalText = "Different promotion"
        case "interrupt": failureAfterItem = true
        default: preconditionFailure("Unknown synthetic change.")
        }
    }
    func restoreItemRead(replace: Bool) {
        failureAfterItem = false
        if replace { itemID = "replacement" }
    }
    func changeBuild() { buildID = "other" }
    func changeRelease() { release = "AFTER_APPROVAL" }
    func schedule(_ date: String) { release = "SCHEDULED"; earliestReleaseDate = .string(date) }
    func changeListing() { listing = "Different storefront" }
    var promotionalText = "Reviewed promotion"
    var submitted = false
    var complete = false
    var released = false
    var partialScreens = false
    func advanceReview(complete: Bool, released: Bool) {
        self.complete = complete
        self.released = released
    }
    var groupItem = false
    var groupStage = "PREPARE_FOR_SUBMISSION"
    let staleSubmitReadback: Bool
    let approvedGroup: Bool
    let loseResponse: String?
    let approved: Bool
    let unrelated: Bool
    let kind: ProductReviewKind
    init(kind: ProductReviewKind = .inAppPurchase, loseResponse: String? = nil, approved: Bool = true, unrelated: Bool = false, approvedGroup: Bool = true, staleSubmitReadback: Bool = false) {
        self.kind = kind; self.loseResponse = loseResponse; self.approved = approved; self.unrelated = unrelated; self.approvedGroup = approvedGroup; self.staleSubmitReadback = staleSubmitReadback
    }
    func row(_ type: String, _ id: String, _ attrs: [String: JSONValue] = [:], _ relations: [String: (String, String)] = [:]) -> JSONValue {
        .object(["type": .string(type), "id": .string(id), "attributes": .object(attrs),
            "relationships": .object(relations.mapValues { .object(["data": .object(["type": .string($0.0), "id": .string($0.1)])]) })])
    }
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        requests.append(request)
        let path = request.path
        let parentType = kind.parentType
        let versionType = kind.versionType
        let product = row(parentType, "product", kind == .inAppPurchase ? ["inAppPurchaseType": "CONSUMABLE", "productId": "example.product", "name": "Product", "contentHosting": false] : ["productId": "example.product", "name": "Subscription"], kind == .subscription ? ["group": ("subscriptionGroups", "group")] : [:])
        let approvedProduct = row(parentType, "prior", kind == .inAppPurchase ? ["inAppPurchaseType": "CONSUMABLE", "productId": "example.prior"] : ["productId": "example.prior"], kind == .subscription ? ["group": ("subscriptionGroups", "group")] : [:])
        let version = row(versionType, "draft", ["state": .string(stage), "version": 2], [kind.rawValue: (parentType, foreignVersion ? "foreign-parent" : "product")])
        let prior = row(versionType, "approved", ["state": approved ? "APPROVED" : "REJECTED", "version": 1], [kind.rawValue: (parentType, "prior")])
        let group = row("subscriptionGroups", "group", ["referenceName": "Group"])
        let review = row("reviewSubmissions", "submission", ["state": complete ? "COMPLETE" : submitted && !staleSubmitReadback ? "WAITING_FOR_REVIEW" : "READY_FOR_REVIEW", "platform": "IOS"], ["app": ("apps", "101")])
        let groupVersion = row("subscriptionGroupVersions", "group-draft", ["state": .string(groupStage), "version": 2], ["subscriptionGroup": ("subscriptionGroups", "group")])
        let groupReviewItem = row("reviewSubmissionItems", "group-item", ["state": "READY_FOR_REVIEW"], ["subscriptionGroupVersion": ("subscriptionGroupVersions", "group-draft"), "reviewSubmission": ("reviewSubmissions", "submission")])
        let reviewItem = row("reviewSubmissionItems", itemID, ["state": complete ? "APPROVED" : "READY_FOR_REVIEW"], [kind.relationship: (versionType, "draft"), "reviewSubmission": ("reviewSubmissions", "submission")])
        let appState: JSONValue = released ? "READY_FOR_DISTRIBUTION" : submitted ? "WAITING_FOR_REVIEW" : appItem ? "READY_FOR_REVIEW" : "PREPARE_FOR_SUBMISSION"
        let appVersion = row("appStoreVersions", "binary", ["platform": "IOS", "versionString": "1.0", "appVersionState": appState,
            "releaseType": .string(release), "earliestReleaseDate": earliestReleaseDate],
            ["app": ("apps", "101"), "build": ("builds", buildID)])
        let appReviewItem = row("reviewSubmissionItems", "app-item", ["state": complete ? "APPROVED" : "READY_FOR_REVIEW"],
            ["appStoreVersion": ("appStoreVersions", "binary"), "reviewSubmission": ("reviewSubmissions", "submission")])
        var result: JSONValue
        switch path {
        case "/v1/apps/101": result = row("apps", "101", ["bundleId": "com.example.app"])
        case "/v1/apps/101/inAppPurchasesV2": result = .array(kind == .inAppPurchase ? [product, approvedProduct] : [])
        case "/v1/apps/101/subscriptionGroups": result = .array(kind == .subscription ? [group] : [])
        case "/v1/subscriptionGroups/group/subscriptions": result = .array([product, approvedProduct])
        case "/v1/subscriptionGroups/group/versions": result = .array(approvedGroup ? [row("subscriptionGroupVersions", "approved-group", ["state": "APPROVED"], ["subscriptionGroup": ("subscriptionGroups", "group")])] : [groupVersion])
        case "/v1/subscriptionGroupVersions/group-draft": result = groupVersion
        case "/v1/subscriptionGroupVersions/group-draft/localizations": result = .array([row("subscriptionGroupLocalizations", "group-copy", ["locale": "en-US", "name": "Group"])])
        case kind.parentPath + "/prior/versions": result = .array([prior])
        case kind.parentPath + "/product/versions": result = .array([version])
        case "/v1/" + versionType + "/draft": result = version
        case "/v1/" + versionType + "/draft/localizations": result = .array([row("localizations", "copy", ["locale": "en-US", "name": "Product", "description": .string(copy)])])
        case "/v1/" + versionType + "/draft/images": result = .array([])
        case kind.parentPath + "/product/appStoreReviewScreenshot": result = row(kind.screenshotType, "screenshot", ["assetDeliveryState": ["state": "COMPLETE"], "fileName": "review.png", "sourceFileChecksum": "md5"])
        case kind.parentPath + "/product/iapPriceSchedule": result = row("inAppPurchasePriceSchedules", "schedule")
        case "/v1/inAppPurchasePriceSchedules/schedule/manualPrices", "/v1/subscriptions/product/prices": result = .array([row("prices", "price", [:], ["territory": ("territories", "USA"), "pricePoint": ("pricePoints", "point")])])
        case "/v1/inAppPurchasePriceSchedules/schedule/automaticPrices": result = .array([])
        case kind.parentPath + "/product/inAppPurchaseAvailability", "/v1/subscriptions/product/subscriptionAvailability": result = row("availabilities", "availability")
        case "/v1/inAppPurchaseAvailabilities/availability/availableTerritories", "/v1/subscriptionAvailabilities/availability/availableTerritories": result = .array([row("territories", "USA")])
        case "/v1/apps/101/appStoreVersions":
            result = .array(approved ? [row("appStoreVersions", "live", ["platform": "IOS", "appVersionState": "READY_FOR_DISTRIBUTION", "appStoreState": "READY_FOR_SALE"], ["app": ("apps", "101")])] : [appVersion])
        case "/v1/appStoreVersions/binary": result = appVersion
        case "/v1/appStoreVersions/binary/appStoreVersionPhasedRelease":
            if let phaseResponse { return phaseResponse }
            result = phase
        case "/v1/builds/build":
            result = row("builds", "build", ["processingState": "VALID", "version": "42", "expired": false, "buildAudienceType": "APP_STORE_ELIGIBLE"], ["app": ("apps", "101")])
        case "/v1/appStoreVersions/binary/appStoreVersionLocalizations":
            result = .array([row("appStoreVersionLocalizations", "listing", ["locale": "en-US", "description": .string(listing), "promotionalText": .string(promotionalText)])])
        case "/v1/appStoreVersionLocalizations/listing/appScreenshotSets":
            result = .array([row("appScreenshotSets", "screens", ["screenshotDisplayType": "APP_IPHONE_67"])])
        case "/v1/appStoreVersionLocalizations/listing/appPreviewSets":
            result = .array([row("appPreviewSets", "videos", ["previewType": "IPHONE_67"])])
        case "/v1/appScreenshotSets/screens/appScreenshots":
            result = .array(screenshots.map { row("appScreenshots", $0, ["fileName": .string($0 + ".png")]) })
        case "/v1/appPreviewSets/videos/appPreviews":
            result = .array(previews.map { row("appPreviews", $0, ["fileName": .string($0 + ".mov")]) })
        case "/v1/apps/101/reviewSubmissions": result = .array(submission ? [review] : [])
        case "/v1/reviewSubmissions" where request.method == "POST":
            submission = true
            if loseResponse == "submission" { throw OpsError(code: .transportError, message: "Lost submission response") }
            result = review
        case "/v1/reviewSubmissionItems" where request.method == "POST":
            let body = try JSONSerialization.jsonObject(with: request.body!) as! [String: Any]
            let data = body["data"] as? [String: Any]
            let relationships = data?["relationships"] as? [String: Any]
            if relationships?["appStoreVersion"] != nil {
                appItem = true
                result = appReviewItem
                break
            }
            if relationships?["subscriptionGroupVersion"] != nil { groupItem = true; groupStage = "READY_FOR_REVIEW" }
            else { item = true; stage = "READY_FOR_REVIEW" }
            if loseResponse == "item" { throw OpsError(code: .transportError, message: "Lost item response") }
            if let driftAfterItem { changeStorefront(driftAfterItem) }
            result = groupItem && relationships?["subscriptionGroupVersion"] != nil ? groupReviewItem : reviewItem
        case "/v1/reviewSubmissions/submission" where request.method == "PATCH":
            if rejectSubmit {
                rejectSubmit = false
                return .init(statusCode: 409, body: Data(#"{"errors":[{"status":"409","code":"STATE_ERROR"}]}"#.utf8))
            }
            submitted = true; stage = staleSubmitReadback ? "READY_FOR_REVIEW" : "WAITING_FOR_REVIEW"
            if loseResponse == "submit" { throw OpsError(code: .transportError, message: "Lost submit response") }
            result = row("reviewSubmissions", "submission", ["state": "WAITING_FOR_REVIEW", "platform": "IOS"], ["app": ("apps", "101")])
        case "/v1/reviewSubmissions/submission": result = review
        case "/v1/reviewSubmissions/submission/items":
            if failureAfterItem { throw OpsError(code: .transportError, message: "Item readback interrupted") }
            var rows = appItem ? [appReviewItem] : []
            if item { rows.append(reviewItem) }
            if groupItem { rows.append(groupReviewItem) }
            if unrelated { rows.append(row("reviewSubmissionItems", "foreign", [:], ["appStoreVersion": ("appStoreVersions", "other")])) }
            result = .array(rows)
        default: throw OpsError(code: .internalError, message: "Unexpected synthetic path \(request.method) \(path)")
        }
        var response: [String: JSONValue] = ["data": result]
        if case .array(let rows) = result {
            let incomplete = partialScreens && path == "/v1/appScreenshotSets/screens/appScreenshots"
            response["meta"] = ["paging": ["total": .int(rows.count + (incomplete ? 1 : 0))]]
        }
        return .init(statusCode: request.method == "POST" ? 201 : 200, body: try CanonicalJSON.data(for: response))
    }
    func writes() -> [ASCRequest] { requests.filter { $0.method != "GET" } }
}

@Suite("Product version review workflow")
struct ProductReviewWorkflowTests {
    @Test("newcomer N2 follows exact review and screenshot CLI contexts through distinct consent and original-run observation")
    func newcomerN2() async throws {
        let home = try NewcomerCLIReplay(bundle: "com.example.app", appID: "101")
        defer { try? home.save("n2", facts: ["completed": false]); home.cleanup() }
        let wire = ProductReviewWire(loseResponse: "submit")
        let inspected = try await home.invoke(["product-review", "inspect", "--app", "101"] + home.context, wire: wire)
        #expect(NewcomerCLIReplay.data(inspected)["remoteWrites"] == false)
        let prepared = try await home.invoke(["product-review", "prepare", "--app", "101", "--platform", "IOS",
                                             "--target", "inAppPurchase:product:draft"] + home.context, wire: wire)
        let (planPath, journalPath) = try NewcomerCLIReplay.location(prepared)
        let plan = try ProductPageFiles.readPlan(planPath)
        #expect(plan.draft.operations[0].productReview?.snapshot.identity == home.identity)
        try await home.reachGrant(prepared, wire: wire)
        #expect(await wire.writes().isEmpty)
        let store = ProductPageJournalStore(url: journalPath), started = try store.load(plan: plan)
        let grant = try home.pageGrant(plan, journal: started)
        _ = try await home.invoke(["product-review", "run", "--stage", "resume", "--run-id", started.runID,
                                   "--authorization", grant.path] + home.context, wire: wire, success: false)
        let count = await wire.writes().count
        #expect(count == 3)
        let withoutContext = try await home.invoke(["artifacts", "show", "--lane", "product-pages", "--run-id", started.runID], wire: wire)
        guard case .object(let blocked)? = NewcomerCLIReplay.data(withoutContext)["nextAction"] else {
            Issue.record("Missing safe blocked readback action"); return
        }
        #expect(blocked["kind"] == .string("blocked"))
        #expect(await wire.writes().count == count)
        let exact = try await home.invoke(["artifacts", "show", "--lane", "product-pages", "--run-id", started.runID] + home.context, wire: wire)
        let next = try NewcomerCLIReplay.next(exact)
        #expect(next.contains("chosen") && next.contains(home.registry.path) && next.contains("reconcile"))
        _ = try await home.invoke(next, wire: wire)
        #expect(await wire.writes().count == count)
        #expect(try store.load(plan: plan).runID == started.runID)
        let status = try await home.invoke(["product-review", "status", "--run-id", started.runID] + home.context, wire: wire)
        #expect(NewcomerCLIReplay.data(status)["saleNotVerified"] == true)

        let bytes = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4])
        let file = home.root.appendingPathComponent("review.png")
        try bytes.write(to: file)
        let screenshotWire = ReviewScreenshotWire(name: file.lastPathComponent, size: bytes.count,
            md5: ProductReviewScreenshotWorkflow.checksum(bytes), lost: nil)
        let screenshot = try await home.invoke(["product-review", "screenshot-prepare", "--app", "101", "--kind", "inAppPurchase",
                                                "--parent", "product", "--file", file.path] + home.context, wire: screenshotWire)
        try await home.reachGrant(screenshot, wire: screenshotWire)
        let (imagePlanPath, imageJournalPath) = try NewcomerCLIReplay.location(screenshot)
        let imagePlan = try ProductPageFiles.readPlan(imagePlanPath), imageStore = ProductPageJournalStore(url: imageJournalPath)
        let imageJournal = try imageStore.load(plan: imagePlan)
        #expect(imagePlan.planHash != plan.planHash && imageJournal.runID != started.runID)
        let imageGrantPath = try home.pageGrant(imagePlan, journal: imageJournal)
        let imageGrant = try ProductPageFiles.readAuthorization(imageGrantPath)
        let binary = ReviewScreenshotBinary(fail: true)
        let engine = ProductPageExecution(client: ASCClient(transport: screenshotWire), identity: home.identity, binaryTransport: binary)
        await #expect(throws: (any Error).self) {
            _ = try await engine.execute(plan: imagePlan, store: imageStore, authorization: imageGrant, observeOnly: false)
        }
        let imageWrites = await screenshotWire.writes().count, transfers = await binary.count()
        _ = try await engine.execute(plan: imagePlan, store: imageStore, authorization: imageGrant, observeOnly: true)
        #expect(await screenshotWire.writes().count == imageWrites && transfers == 1)
        #expect(await binary.count() == transfers)
        #expect(await screenshotWire.writes().filter { $0.method == "POST" }.count == 1)
        try home.save("n2", facts: ["completed": true, "identity": home.identity.json,
            "reviewRunID": .string(started.runID), "reviewWrites": .int(count), "screenshotRunID": .string(imageJournal.runID),
            "screenshotWrites": .int(imageWrites), "binaryTransfers": .int(transfers), "unknownNotReplayed": true,
            "boundary": "Review CLI is exercised through readback. Screenshot transfer uses the existing injected binary-transport execution seam, not a real upload or a CLI binary transport override."])
    }
    let identity: APICredentialIdentity = .individual(keyID: "synthetic-individual")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    fileprivate func plan(_ wire: ProductReviewWire, kind: ProductReviewKind = .inAppPurchase) async throws -> ProductPagePlan {
        try await ProductReviewWorkflow.prepare(client: ASCClient(transport: wire), appID: "101", platform: "IOS", identity: identity,
            selections: [(kind, "product", "draft")], at: now)
    }
    func store(_ plan: ProductPagePlan) throws -> ProductPageJournalStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("product-review-\(UUID())")
        try AssetLibraryFiles.prepareDirectory(root)
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        _ = try store.start(plan: plan, at: now)
        return store
    }
    func grant(_ plan: ProductPagePlan, _ journal: ProductPageJournal) throws -> ProductPageAuthorization {
        .init(planHash: plan.planHash, runID: journal.runID, entries: [.init(authorizationID: "explicit-product-review-grant", action: .submitProductVersions,
            confirmationText: "Submit only the exact sealed product versions", authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-1)),
            expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)), scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: .submitProductVersions))])
    }
    @Test("subsequent product review persists a separate intent and exact ID for every write", arguments: [ProductReviewKind.inAppPurchase, .subscription])
    func success(kind: ProductReviewKind) async throws {
        let wire = ProductReviewWire(kind: kind), plan = try await plan(wire, kind: kind)
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let authorization = try grant(plan, store.load(plan: plan))
        let journal = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
            .execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
        #expect(journal.finished)
        #expect(journal.events.filter { $0.kind == .intent }.count == 3)
        #expect(journal.events.filter { $0.kind == .completed }.count == 3)
        #expect(await wire.writes().map(\.path) == ["/v1/reviewSubmissions", "/v1/reviewSubmissionItems", "/v1/reviewSubmissions/submission"])
        let status = try await ProductReviewWorkflow.status(client: ASCClient(transport: wire), plan: plan, journal: journal)
        #expect(status["saleNotVerified"] == .bool(true))
        #expect(journal.completed(plan.effects.last!.id)?.evidence["approval_verified"] == .bool(false))
    }
    @Test("lost responses are only observed; no POST or PATCH is dispatched twice", arguments: ["submission", "item", "submit"])
    func lostResponse(stage: String) async throws {
        let wire = ProductReviewWire(loseResponse: stage), plan = try await plan(wire)
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let authorization = try grant(plan, store.load(plan: plan))
        let engine = ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
        do { _ = try await engine.execute(plan: plan, store: store, authorization: authorization, observeOnly: false); Issue.record("Expected lost response") } catch {}
        let before = await wire.writes().count
        let reconciled = try await engine.execute(plan: plan, store: store, authorization: authorization, observeOnly: true)
        #expect(await wire.writes().count == before)
        #expect(stage == "submit" ? reconciled.finished : !reconciled.finished)
    }
    @Test("a refused submit PATCH closes only that phase after its recorded submission, and a new grant submits once more")
    func refusedSubmit() async throws {
        let wire = ProductReviewWire(), plan = try await plan(wire)
        await wire.rejectNextSubmit()
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let engine = ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
        await #expect(throws: OpsError.self) { _ = try await engine.execute(plan: plan, store: store, authorization: grant(plan, store.load(plan: plan)), observeOnly: false) }
        let closed = try store.load(plan: plan)
        #expect(closed.status(plan: plan) == "awaiting_authorization" && closed.pending(plan: plan)?.id == plan.effects.last?.id)
        #expect(closed.events.suffix(3).map(\.kind) == [.intent, .progress, .abortedNoWrite])
        #expect(closed.events.last?.evidence["reason"] == "first_write_rejected")
        let renewed = ProductPageAuthorization(planHash: plan.planHash, runID: closed.runID, entries: [.init(authorizationID: "renewed-product-review-grant",
            action: .submitProductVersions, confirmationText: "Submit only the exact sealed product versions",
            authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-1)), expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)),
            scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: .submitProductVersions))])
        let journal = try await engine.execute(plan: plan, store: store, authorization: renewed, observeOnly: false)
        #expect(journal.finished)
        #expect(await wire.writes().map(\.path) == ["/v1/reviewSubmissions", "/v1/reviewSubmissionItems", "/v1/reviewSubmissions/submission", "/v1/reviewSubmissions/submission"])
    }
    @Test("a new group cannot omit its explicit group-version review target")
    func missingGroup() async throws {
        let wire = ProductReviewWire(kind: .subscription, approvedGroup: false)
        await #expect(throws: OpsError.self) { _ = try await plan(wire, kind: .subscription) }
        #expect(await wire.writes().isEmpty)
    }
    @Test("a subscription and its new group use the exact same submission and separate item intents")
    func newGroup() async throws {
        let wire = ProductReviewWire(kind: .subscription, approvedGroup: false)
        let plan = try await ProductReviewWorkflow.prepare(client: ASCClient(transport: wire), appID: "101", platform: "IOS", identity: identity,
            selections: [(.subscription, "product", "draft"), (.subscriptionGroup, "group", "group-draft")], at: now)
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let journal = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
            .execute(plan: plan, store: store, authorization: grant(plan, store.load(plan: plan)), observeOnly: false)
        #expect(journal.finished)
        #expect(journal.events.filter { $0.kind == .intent }.count == 4)
        #expect(await wire.writes().filter { $0.path == "/v1/reviewSubmissionItems" }.count == 2)
    }
    @Test("missing prior approval requires exact joint submission with zero independent writes")
    func firstType() async throws {
        let wire = ProductReviewWire(approved: false)
        await #expect(throws: OpsError.self) { _ = try await plan(wire) }
        #expect(await wire.writes().isEmpty)
    }
    @Test("first purchase or subscription and group share an exact app review draft from CLI discovery through reconciliation",
          arguments: [ProductReviewKind.inAppPurchase, .subscription])
    func jointReview(kind: ProductReviewKind) async throws {
        let home = try NewcomerCLIReplay(bundle: "com.example.app", appID: "101")
        defer { home.cleanup() }
        let wire = ProductReviewWire(kind: kind, loseResponse: "submit", approved: false, approvedGroup: false)
        if kind == .subscription {
            await wire.changeRelease()
            await wire.setPhase("phase")
        }
        let options = ["--app", "101", "--platform", "IOS"]
        let inspected = try await home.invoke(["product-review", "inspect"] + options + home.context, wire: wire)
        guard case .array(let choices)? = NewcomerCLIReplay.data(inspected)["appStoreVersions"] else {
            Issue.record("Missing app version choices"); return
        }
        #expect(choices.count == 1)
        var selection = ["--target", "\(kind.rawValue):product:draft"]
        if kind == .subscription { selection += ["--target", "subscriptionGroup:group:group-draft"] }
        let command = ["product-review", "prepare"] + options + selection + home.context
        _ = try await home.invoke(command + ["--app-store-version-id", "binary"], wire: wire, success: false)
        let prepared = try await home.invoke(command + ["--app-store-version-id", "binary", "--build-id", "build"], wire: wire)
        let (planPath, journalPath) = try NewcomerCLIReplay.location(prepared)
        let plan = try ProductPageFiles.readPlan(planPath)
        let snapshot = try #require(plan.draft.operations.first?.productReview?.snapshot)
        #expect(snapshot.reviewScope.contains(kind == .subscription ? "automatically" : "manual release"))
        #expect(snapshot.reviewScope.contains(kind == .subscription ? "Phased release phase is INACTIVE" : "No phased release"))
        #expect(snapshot.reviewScope.contains("copyright and App Review details are not sealed"))
        let expectedPhase: JSONValue = kind == .subscription ? ["id": "phase", "state": "INACTIVE"] : .null
        #expect(snapshot.facts["appStoreVersion"]?["phasedRelease"] == expectedPhase)
        #expect(snapshot.itemKeys.first == "appStoreVersion:binary")
        try await home.reachGrant(prepared, wire: wire)
        #expect(await wire.writes().isEmpty)
        let store = ProductPageJournalStore(url: journalPath), started = try store.load(plan: plan)
        let grant = try home.pageGrant(plan, journal: started)
        let run = ["product-review", "run", "--run-id", started.runID] + home.context
        _ = try await home.invoke(run + ["--stage", "resume", "--authorization", grant.path], wire: wire, success: false)
        _ = try await home.invoke(run + ["--stage", "reconcile"], wire: wire)
        let completed = try store.load(plan: plan)
        #expect(completed.finished)
        let observed = try await home.invoke(["product-review", "status", "--run-id", started.runID] + home.context, wire: wire)
        #expect(NewcomerCLIReplay.data(observed)["appStoreVersion"] != nil)
        let writes = await wire.writes()
        #expect(writes.count == (kind == .subscription ? 5 : 4))
        #expect(writes.first?.path == "/v1/reviewSubmissions")
        #expect(writes.last?.path == "/v1/reviewSubmissions/submission" && writes.last?.method == "PATCH")
        let itemRequests = writes.filter { $0.path == "/v1/reviewSubmissionItems" }
        #expect(itemRequests.count == snapshot.itemKeys.count)
        for (key, request) in zip(snapshot.itemKeys, itemRequests) {
            let data = try JSONDecoder().decode(JSONValue.self, from: #require(request.body))
            let relation = key == "appStoreVersion:binary" ? "appStoreVersion" : key.hasPrefix("subscriptionGroup:") ? "subscriptionGroupVersion" : kind.relationship
            #expect(data["data"]?["relationships"]?["reviewSubmission"]?["data"]?["id"] == "submission")
            #expect(data["data"]?["relationships"]?[relation]?["data"]?["id"] == .string(String(key.split(separator: ":")[1])))
        }
    }
    @Test("joint review refuses a changed build, release policy or listing before any write",
          arguments: ["build", "release", "listing", "phase", "new-phase", "phase-state", "screen", "screen-order", "partial-screens", "video", "video-order", "promotion"])
    func jointDrift(change: String) async throws {
        let wire = ProductReviewWire(approved: false)
        let client = ASCClient(transport: wire)
        if change != "release" { await wire.changeRelease() }
        if change != "new-phase" { await wire.setPhase("phase") }
        let plan = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let auth = try grant(plan, store.load(plan: plan))
        switch change {
        case "build": await wire.changeBuild()
        case "release": await wire.changeRelease()
        case "listing": await wire.changeListing()
        default: await wire.changeStorefront(change)
        }
        await #expect(throws: OpsError.self) {
            _ = try await ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity)
                .execute(plan: plan, store: store, authorization: auth, observeOnly: false)
        }
        #expect(await wire.writes().isEmpty)
    }
    @Test("a phased release must be present and unstarted or verifiably absent")
    func phaseEvidence() async throws {
        let wire = ProductReviewWire(approved: false)
        let client = ASCClient(transport: wire)
        for response in [
            ASCResponse(statusCode: 404), ASCResponse(statusCode: 403),
            ASCResponse(statusCode: 200, body: Data("{}".utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":{"type":"appStoreVersionPhasedReleases","id":"phase","attributes":{"phasedReleaseState":"INACTIVE","currentDayNumber":1}}}"#.utf8))
        ] {
            await wire.replyToPhase(response)
            await #expect(throws: OpsError.self) {
                _ = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
                    selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
            }
        }
        await wire.replyToPhase(.init(statusCode: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND"}]}"#.utf8)))
        let plan = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
        #expect(plan.draft.operations.first?.productReview?.snapshot.facts["appStoreVersion"]?["phasedRelease"] == .null)
        #expect(await wire.writes().isEmpty)
    }
    @Test("changes after the final item block joint submission and draft recovery",
          arguments: ["phase", "new-phase", "screen", "screen-order", "video", "video-order", "promotion"])
    func jointBeforeSubmit(change: String) async throws {
        let wire = ProductReviewWire(approved: false)
        let client = ASCClient(transport: wire)
        await wire.changeRelease()
        await wire.setPhase("phase")
        await wire.afterItem(change)
        let plan = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let auth = try grant(plan, store.load(plan: plan))
        await #expect(throws: OpsError.self) {
            _ = try await ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity)
                .execute(plan: plan, store: store, authorization: auth, observeOnly: false)
        }
        let journal = try store.load(plan: plan)
        #expect(ProductReviewWorkflow.completedItems(plan: plan, journal: journal).count == 2)
        #expect(journal.intent(plan.effects.last!.id) == nil)
        await #expect(throws: OpsError.self) {
            _ = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
                selections: [(.inAppPurchase, "product", "draft")], at: now.addingTimeInterval(1), recovery: (plan, journal))
        }
        #expect(await wire.writes().map(\.method) == ["POST", "POST", "POST"])
    }
    @Test("joint submit reconciliation checks the sealed rollout, storefront and scheduled date without resending",
          arguments: ["release", "date", "phase", "screen-order", "video"])
    func jointSubmitReadback(change: String) async throws {
        let wire = ProductReviewWire(loseResponse: "submit", approved: false)
        let client = ASCClient(transport: wire)
        if change == "date" { await wire.schedule("2027-05-01T00:00:00Z") }
        await wire.setPhase("phase")
        let plan = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let auth = try grant(plan, store.load(plan: plan))
        let engine = ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity)
        await #expect(throws: OpsError.self) {
            _ = try await engine.execute(plan: plan, store: store, authorization: auth, observeOnly: false)
        }
        let journal = try store.load(plan: plan)
        let effect = try #require(plan.effects.last)
        let operation = try #require(plan.operation(effect.operationID)?.productReview)
        let evidence = journal.evidence(effect.id)
        #expect(evidence["submission_id"] == "submission")
        switch change {
        case "date": await wire.schedule("2027-05-02T00:00:00Z")
        case "release": await wire.changeRelease()
        default: await wire.changeStorefront(change)
        }
        await #expect(throws: OpsError.self) {
            _ = try await ProductReviewWorkflow.observe(client: client, operation: operation, plan: plan, journal: journal, evidence: evidence)
        }
        _ = try? await engine.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(try store.load(plan: plan).completed(effect.id) == nil)
        #expect(await wire.writes().filter { $0.method == "PATCH" }.count == 1)
    }
    @Test("a joint review reads the storefront four times and closes after a later promotional text change")
    func storefrontReads() async throws {
        let wire = ProductReviewWire(loseResponse: "submit", approved: false)
        let client = ASCClient(transport: wire)
        let plan = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let engine = ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity)
        let authorization = try grant(plan, store.load(plan: plan))
        await #expect(throws: OpsError.self) {
            _ = try await engine.execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
        }
        await wire.changeStorefront("promotion")
        let journal = try await engine.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(journal.finished)
        #expect(await wire.requests.filter { $0.path == "/v1/appScreenshotSets/screens/appScreenshots" }.count == 4)
        #expect(await wire.writes().count == 4)
    }
    @Test("a plan sealed with promotional text in the listing digest still reconciles or recovers without resending", arguments: ["submit", "item"])
    func combinedDigestPlan(lost: String) async throws {
        let wire = ProductReviewWire(loseResponse: lost, approved: false)
        let client = ASCClient(transport: wire)
        let current = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
        let snapshot = try #require(current.draft.operations.first?.productReview?.snapshot)
        var facts = snapshot.facts
        guard case .object(var app)? = facts["appStoreVersion"] else { Issue.record("Missing app version facts"); return }
        app["promotionalTextSHA256"] = nil
        // Sealed by 288ba6d for this same storefront.
        app["listingSHA256"] = "912e3f35edcffe8f1ec2833604440c57512b3a0169a6f8928d3997ac96e3ff32"
        facts["appStoreVersion"] = .object(app)
        let plan = try ProductPagePlan.create(.init(createdAt: current.draft.createdAt, appID: "101", operations: ProductReviewOperation.operations(
            .init(appID: snapshot.appID, bundleID: snapshot.bundleID, platform: snapshot.platform, identity: identity,
                  targets: snapshot.targets, facts: facts, appVersion: snapshot.appVersion))))
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let engine = ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity)
        let authorization = try grant(plan, store.load(plan: plan))
        await #expect(throws: OpsError.self) {
            _ = try await engine.execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
        }
        let writes = await wire.writes().count
        if lost == "submit" {
            #expect(try await engine.execute(plan: plan, store: store, authorization: nil, observeOnly: true).finished)
        } else {
            let recovery = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
                selections: [(.inAppPurchase, "product", "draft")], at: now.addingTimeInterval(1), recovery: (plan, store.load(plan: plan)))
            #expect(recovery.draft.operations.compactMap(\.productReview?.phase) == [.submit])
        }
        #expect(await wire.writes().count == writes)
    }
    @Test("Only a completed review of the released version may reconcile a started rollout with the original ID",
          arguments: ["ACTIVE", "PAUSED", "COMPLETE", "changed-id", "pending-review", "unreleased"])
    func submittedRollout(_ scenario: String) async throws {
        let wire = ProductReviewWire(loseResponse: "submit", approved: false)
        await wire.changeRelease()
        await wire.setPhase("phase")
        let client = ASCClient(transport: wire)
        let plan = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let engine = ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity)
        let authorization = try grant(plan, store.load(plan: plan))
        await #expect(throws: OpsError.self) {
            _ = try await engine.execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
        }
        let succeeded = ["ACTIVE", "PAUSED", "COMPLETE"].contains(scenario)
        await wire.advanceReview(complete: scenario != "pending-review", released: scenario != "unreleased")
        await wire.setPhase(scenario == "changed-id" ? "other" : "phase", state: succeeded ? scenario : "ACTIVE")
        _ = try? await engine.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        let journal = try store.load(plan: plan)
        let effect = try #require(plan.effects.last)
        #expect((journal.completed(effect.id) != nil) == succeeded)
        #expect(await wire.writes().filter { $0.method == "PATCH" }.count == 1)
    }

    @Test("foreign or unplanned review items stop the workflow before adding products")
    func unrelatedItem() async throws {
        let wire = ProductReviewWire(unrelated: true), plan = try await plan(wire)
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let authorization = try grant(plan, store.load(plan: plan))
        await #expect(throws: OpsError.self) {
            _ = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
                .execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
        }
        #expect(await wire.writes().map(\.path) == ["/v1/reviewSubmissions"])
    }
    @Test("a different key kind never executes the sealed individual identity grant")
    func wrongIdentity() async throws {
        let wire = ProductReviewWire(), plan = try await plan(wire)
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let authorization = try grant(plan, store.load(plan: plan))
        await #expect(throws: OpsError.self) {
            _ = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: .team(issuerID: "team", keyID: "synthetic-individual"))
                .execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
        }
        #expect(await wire.writes().isEmpty)
    }
    @Test("fresh metadata and parent-identity drift are rejected before any write", arguments: ["copy", "owner"])
    func preflightDrift(change: String) async throws {
        let wire = ProductReviewWire(), plan = try await plan(wire)
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let authorization = try grant(plan, store.load(plan: plan))
        if change == "copy" { await wire.changeCopy() } else { await wire.changeVersionOwner() }
        await #expect(throws: OpsError.self) {
            _ = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
                .execute(plan: plan, store: store, authorization: authorization, observeOnly: false)
        }
        #expect(await wire.writes().isEmpty)
        #expect(try store.load(plan: plan).events.count == 1)
    }
    @Test("a prepared product review without a grant creates no remote effects")
    func noGrant() async throws {
        let wire = ProductReviewWire(), plan = try await plan(wire)
        let store = try store(plan); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let journal = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
            .execute(plan: plan, store: store, authorization: nil, observeOnly: false)
        #expect(journal.events.count == 1 && !journal.finished)
        #expect(await wire.writes().isEmpty)
    }
    @Test("lost submit with stale-ready readback cannot be replayed through a new recovery plan")
    func staleSubmitRecoveryRefused() async throws {
        let wire = ProductReviewWire(loseResponse: "submit", staleSubmitReadback: true), original = try await plan(wire)
        let store = try store(original); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let auth = try grant(original, store.load(plan: original))
        let client = ASCClient(transport: wire)
        do { _ = try await ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity)
            .execute(plan: original, store: store, authorization: auth, observeOnly: false) } catch {}
        let journal = try store.load(plan: original)
        #expect(journal.intent(original.effects.last!.id) != nil && journal.completed(original.effects.last!.id) == nil)
        #expect(try await client.getReviewSubmission(id: "submission", includeApp: true).attribute("state") == "READY_FOR_REVIEW")
        #expect(await wire.writes().filter { $0.method == "PATCH" }.count == 1)
        var refusal: OpsError?
        do {
            _ = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
                selections: [(.inAppPurchase, "product", "draft")], at: now.addingTimeInterval(1), recovery: (original, journal))
            Issue.record("An unresolved original submit must not produce a recovery plan")
        } catch let error as OpsError { refusal = error }
        #expect(refusal?.code == .interactionRequired)
        #expect(refusal?.details?["originalRunID"] == .string(journal.runID))
        #expect(await wire.writes().filter { $0.method == "PATCH" }.count == 1)
        #expect(try store.load(plan: original).head == journal.head)
    }
    @Test("an item receipt saved before interrupted readback pins its ID for draft recovery")
    func recoveryPinsPendingItem() async throws {
        let wire = ProductReviewWire(approved: false)
        let client = ASCClient(transport: wire)
        await wire.afterItem("interrupt")
        let original = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now, appVersion: .init(versionID: "binary", buildID: "build"))
        let store = try store(original); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let auth = try grant(original, store.load(plan: original))
        await #expect(throws: OpsError.self) {
            _ = try await ProductPageExecution(client: client, now: { now }, sleep: {}, identity: identity)
                .execute(plan: original, store: store, authorization: auth, observeOnly: false)
        }
        let journal = try store.load(plan: original)
        let pending = try #require(journal.pending(plan: original))
        #expect(journal.evidence(pending.id)["item_id"] == "item")
        #expect(journal.completed(pending.id) == nil)
        await wire.restoreItemRead(replace: false)
        let recovery = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now.addingTimeInterval(1), recovery: (original, journal))
        #expect(recovery.draft.operations.first?.productReview?.snapshot.recoveryItems["inAppPurchase:draft"] == "item")
        await wire.restoreItemRead(replace: true)
        await #expect(throws: OpsError.self) {
            _ = try await ProductReviewWorkflow.prepare(client: client, appID: "101", platform: "IOS", identity: identity,
                selections: [(.inAppPurchase, "product", "draft")], at: now.addingTimeInterval(1), recovery: (original, journal))
        }
        #expect(await wire.writes().map(\.method) == ["POST", "POST", "POST"])
        #expect(try store.load(plan: original).head == journal.head)
    }
    @Test("complete known draft recovery uses a new plan and grant without adding another item")
    func knownDraftRecovery() async throws {
        let wire = ProductReviewWire(loseResponse: "item"), original = try await plan(wire)
        let store = try store(original); defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let auth = try grant(original, store.load(plan: original))
        do { _ = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
            .execute(plan: original, store: store, authorization: auth, observeOnly: false) } catch {}
        let recovery = try await ProductReviewWorkflow.prepare(client: ASCClient(transport: wire), appID: "101", platform: "IOS", identity: identity,
            selections: [(.inAppPurchase, "product", "draft")], at: now.addingTimeInterval(1), recovery: (original, store.load(plan: original)))
        #expect(recovery.effects.count == 1 && recovery.planHash != original.planHash)
        #expect(recovery.draft.operations.first?.productReview?.snapshot.recoveryItems == ["inAppPurchase:draft": "item"])
        let recoveredStore = try self.store(recovery); defer { try? FileManager.default.removeItem(at: recoveredStore.url.deletingLastPathComponent()) }
        await #expect(throws: OpsError.self) {
            _ = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
                .execute(plan: recovery, store: recoveredStore, authorization: auth, observeOnly: false)
        }
        let journal = try await ProductPageExecution(client: ASCClient(transport: wire), now: { now }, sleep: {}, identity: identity)
            .execute(plan: recovery, store: recoveredStore, authorization: grant(recovery, recoveredStore.load(plan: recovery)), observeOnly: false)
        #expect(journal.finished)
        #expect(await wire.writes().filter { $0.method == "POST" }.count == 2)
    }
}
