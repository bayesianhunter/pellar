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
    var submitted = false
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
        let review = row("reviewSubmissions", "submission", ["state": submitted && !staleSubmitReadback ? "WAITING_FOR_REVIEW" : "READY_FOR_REVIEW", "platform": "IOS"], ["app": ("apps", "101")])
        let groupVersion = row("subscriptionGroupVersions", "group-draft", ["state": .string(groupStage), "version": 2], ["subscriptionGroup": ("subscriptionGroups", "group")])
        let groupReviewItem = row("reviewSubmissionItems", "group-item", ["state": "READY_FOR_REVIEW"], ["subscriptionGroupVersion": ("subscriptionGroupVersions", "group-draft"), "reviewSubmission": ("reviewSubmissions", "submission")])
        let reviewItem = row("reviewSubmissionItems", "item", ["state": "READY_FOR_REVIEW"], [kind.relationship: (versionType, "draft"), "reviewSubmission": ("reviewSubmissions", "submission")])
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
        case "/v1/apps/101/appStoreVersions": result = .array([row("appStoreVersions", "live", ["platform": "IOS", "appVersionState": "READY_FOR_DISTRIBUTION", "appStoreState": "READY_FOR_SALE"], ["app": ("apps", "101")])])
        case "/v1/apps/101/reviewSubmissions": result = .array(submission ? [review] : [])
        case "/v1/reviewSubmissions" where request.method == "POST":
            submission = true
            if loseResponse == "submission" { throw OpsError(code: .transportError, message: "Lost submission response") }
            result = review
        case "/v1/reviewSubmissionItems" where request.method == "POST":
            let body = try JSONSerialization.jsonObject(with: request.body!) as! [String: Any]
            let data = body["data"] as? [String: Any]
            let relationships = data?["relationships"] as? [String: Any]
            if relationships?["subscriptionGroupVersion"] != nil { groupItem = true; groupStage = "READY_FOR_REVIEW" }
            else { item = true; stage = "READY_FOR_REVIEW" }
            if loseResponse == "item" { throw OpsError(code: .transportError, message: "Lost item response") }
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
            result = .array((item ? [reviewItem] : []) + (groupItem ? [groupReviewItem] : []) + (unrelated ? [row("reviewSubmissionItems", "foreign", [:], ["appStoreVersion": ("appStoreVersions", "other")])] : []))
        default: throw OpsError(code: .internalError, message: "Unexpected synthetic path \(request.method) \(path)")
        }
        return .init(statusCode: request.method == "POST" ? 201 : 200, body: try CanonicalJSON.data(for: ["data": result]))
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
    @Test("missing prior same-type approval blocks the first-type unconfirmed route with zero writes")
    func firstType() async throws {
        let wire = ProductReviewWire(approved: false)
        await #expect(throws: OpsError.self) { _ = try await plan(wire) }
        #expect(await wire.writes().isEmpty)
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
