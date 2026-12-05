import Foundation
import Testing
import PellarASC
@testable import PellarCore
@testable import PellarExecution

@Suite("Retention content review lifecycle")
struct RetentionMessageWorkflowTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func seed(_ server: StorePageServer, state: String = "PREPARE_FOR_SUBMISSION", app: String = "app", header: String = "Keep your progress") async {
        await server.seed("message", .init(type: "retentionMessages", attributes: ["referenceName": "Value message"], relationships: ["app": (app, "apps")]))
        await server.seed("version", .init(type: "retentionMessageVersions", attributes: ["state": .string(state)], relationships: ["retentionMessage": ("message", "retentionMessages")]))
        await server.seed("copy", .init(type: "retentionMessageLocalizations", attributes: ["locale": "en-US", "header": .string(header), "body": "Your saved history stays available with your subscription."], relationships: ["retentionMessageVersion": ("version", "retentionMessageVersions")]))
    }
    func prepare(_ server: StorePageServer, recovery: Bool = false) async throws -> ProductPagePlan {
        try await RetentionMessageWorkflow.prepare(client: ASCClient(transport: server), appID: "app", versionID: "version", platform: "IOS",
            submissionID: recovery ? "review" : nil, itemID: recovery ? "item" : nil, at: now)
    }
    func context(_ plan: ProductPagePlan, server: StorePageServer) throws -> (ProductPageJournalStore, ProductPageAuthorization, ProductPageExecution, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retention-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = ProductPageJournalStore(url: root.appendingPathComponent("journal.jsonl")); let journal = try store.start(plan: plan, at: now)
        let auth = ProductPageAuthorization(planHash: plan.planHash, runID: journal.runID, entries: [
            .init(authorizationID: "retention-grant", action: .submitRetentionMessage, confirmationText: "Submit this exact retained message only.",
                authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-60)), expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)),
                scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: .submitRetentionMessage))])
        return (store, auth, ProductPageExecution(client: ASCClient(transport: server), now: { now }, sleep: {}), root)
    }

    @Test("text-only message prepares without writes, submits once and reconciles without redispatch")
    func textOnly() async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server)
        let plan = try await prepare(server); #expect(await server.writes().isEmpty)
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        let result = try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false)
        #expect(result.completed(plan.effects[0].id) != nil)
        #expect(await server.writes() == ["POST /v1/reviewSubmissions", "POST /v1/reviewSubmissionItems", "PATCH /v1/reviewSubmissions/reviewSubmissions-1"])
        _ = try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false)
        #expect(await server.writes().count == 3)
    }

    @Test("no retention authority means no submission writes")
    func noAuthority() async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server); let plan = try await prepare(server)
        let (store, _, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: false)
        #expect(await server.writes().isEmpty)
    }

    @Test("new priced-offer creation remains an explicit schema gap rather than claimed workflow coverage", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func unsupportedNewOfferPricing() throws {
        let catalog = try OfficialAPICatalog.bundled()
        let result = try catalog.schema(name: "RetentionOfferPriceInlineCreate")
        guard case .object(let schema)? = result["schema"], case .object(let properties)? = schema["properties"] else { Issue.record("Price schema has no properties"); return }
        #expect(Set(properties.keys) == ["id", "type"])
        let create = try #require(catalog.operations.first { $0.operationID == "retentionOffers_createInstance" })
        #expect(!create.workflowIDs.contains("retention_messaging"))
        #expect(create.limitations.contains { $0.contains("territory/price-point") })
    }

    @Test("missing copy, foreign app and approved versions never prepare a submission", arguments: ["copy", "app", "approved"])
    func invalidPreparation(_ reason: String) async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server, state: reason == "approved" ? "APPROVED" : "PREPARE_FOR_SUBMISSION", app: reason == "app" ? "other" : "app", header: reason == "copy" ? "  " : "Keep your progress")
        await #expect(throws: OpsError.self) { try await prepare(server) }
        #expect(await server.writes().isEmpty)
    }

    @Test("official query validation rejects the three unsupported includes from the review findings", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"), arguments: [
        ("/v1/subscriptions/subscription", "subscriptionGroup,retentionMessage"),
        ("/v1/reviewSubmissions/review/items", "retentionMessageVersion,reviewSubmission"),
        ("/v1/subscriptionPricePoints/point", "subscription,territory"),
    ])
    func unsupportedIncludes(_ path: String, _ include: String) {
        #expect(throws: OpsError.self) { try RetentionProtocolChecks.validate(.init(path: path, query: ["include": include])) }
    }

    @Test("subscription ownership follows all app group pages and rejects a missing target group", arguments: [false, true])
    func paginatedGroupOwnership(_ foreign: Bool) async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server)
        await server.seed("subscription", .init(type: "subscriptions", attributes: ["name": "Annual"], relationships: ["retentionMessage": ("message", "retentionMessages"), "group": ("target", "subscriptionGroups")]))
        let groups = (0..<201).map { "group-\($0)" } + (foreign ? [] : ["target"])
        for id in groups { await server.seed(id, .init(type: "subscriptionGroups", attributes: [:], relationships: [:])) }
        await server.seedAppSubscriptionGroups(app: "app", ids: groups)
        if foreign { await #expect(throws: OpsError.self) { try await prepare(server) } }
        else { _ = try await prepare(server) }
        #expect(await server.writes().isEmpty)
        #expect(await server.history().contains { $0.path == "/v1/apps/app/subscriptionGroups" && $0.query["cursor"] != nil })
    }

    @Test("changed localized text after consent stops before the first write")
    func changedCopy() async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server); let plan = try await prepare(server)
        await seed(server, header: "Different promise")
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) }
        #expect(await server.writes().isEmpty)
    }

    @Test("lost create, item and submit responses never repeat POST or PATCH", arguments: ["POST /v1/reviewSubmissions", "POST /v1/reviewSubmissionItems", "PATCH /v1/reviewSubmissions/reviewSubmissions-1"])
    func lostResponse(_ path: String) async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server); let plan = try await prepare(server)
        await server.loseNextResponse(path)
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) }
        let before = await server.writes()
        _ = try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false)
        #expect(await server.writes() == before)
    }

    @Test("foreign items do not ride on a retention submission grant")
    func foreignItem() async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server); let plan = try await prepare(server); await server.setInjectForeignItem(true)
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) }
        #expect(!(await server.writes()).contains { $0.hasPrefix("PATCH") })
    }

    @Test("explicit known READY_FOR_REVIEW recovery adopts the original draft without creating duplicates")
    func recoverKnownDraft() async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server, state: "READY_FOR_REVIEW")
        await server.seed("review", .init(type: "reviewSubmissions", attributes: ["platform": "IOS", "state": "READY_FOR_REVIEW"], relationships: ["app": ("app", "apps")]))
        await server.seed("item", .init(type: "reviewSubmissionItems", attributes: ["state": "READY_FOR_REVIEW"], relationships: ["retentionMessageVersion": ("version", "retentionMessageVersions")]))
        await server.seedReviewItems(submission: "review", ids: ["item"])
        let plan = try await prepare(server, recovery: true)
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        let result = try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false)
        #expect(result.completed(plan.effects[0].id) != nil)
        #expect(await server.writes() == ["PATCH /v1/reviewSubmissions/review"])
    }

    @Test("a refused or rate-limited first write allows a new retention grant, including after recorded adoption",
          arguments: [(false, 409), (true, 409), (false, 429), (true, 429)])
    func firstWriteRefusal(_ recovery: Bool, _ status: Int) async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server, state: recovery ? "READY_FOR_REVIEW" : "PREPARE_FOR_SUBMISSION")
        if recovery {
            await server.seed("review", .init(type: "reviewSubmissions", attributes: ["platform": "IOS", "state": "READY_FOR_REVIEW"], relationships: ["app": ("app", "apps")]))
            await server.seed("item", .init(type: "reviewSubmissionItems", attributes: ["state": "READY_FOR_REVIEW"], relationships: ["retentionMessageVersion": ("version", "retentionMessageVersions")]))
            await server.seedReviewItems(submission: "review", ids: ["item"])
        }
        let plan = try await prepare(server, recovery: recovery)
        let firstWrite = recovery ? "PATCH /v1/reviewSubmissions/review" : "POST /v1/reviewSubmissions"
        await server.reject(firstWrite, status: status)
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) }
        let journal = try store.load(plan: plan)
        #expect(journal.events.contains { $0.kind == .progress } == recovery)
        let renewed = ProductPageAuthorization(planHash: plan.planHash, runID: journal.runID, entries: [
            .init(authorizationID: "retention-grant-2", action: .submitRetentionMessage, confirmationText: "Submit this exact retained message only.",
                authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-60)), expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)),
                scopeSHA256: try ProductPageAuthorization.scope(plan: plan, action: .submitRetentionMessage))])
        #expect(journal.status(plan: plan) == "awaiting_authorization")
        #expect(journal.events.last?.evidence["reason"] == "first_write_rejected")
        let later = now.addingTimeInterval(status == 429 ? 30 : 0)
        let retrying = ProductPageExecution(client: ASCClient(transport: server), now: { later }, sleep: {})
        let result = try await retrying.execute(plan: plan, store: store, authorization: renewed, observeOnly: false)
        #expect(result.completed(plan.effects[0].id) != nil)
        #expect((await server.writes()).filter { $0 == firstWrite }.count == 2)

    }

    @Test("an adopted retention draft rechecks its items and content before submitting", arguments: ["changed", "unreadable", "copy"])
    func adoptedDraftRecheckedBeforeSubmit(_ scenario: String) async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server, state: "READY_FOR_REVIEW")
        await server.seed("review", .init(type: "reviewSubmissions", attributes: ["platform": "IOS", "state": "READY_FOR_REVIEW"], relationships: ["app": ("app", "apps")]))
        await server.seed("item", .init(type: "reviewSubmissionItems", attributes: ["state": "READY_FOR_REVIEW"], relationships: ["retentionMessageVersion": ("version", "retentionMessageVersions")]))
        await server.seedReviewItems(submission: "review", ids: ["item"])
        let plan = try await prepare(server, recovery: true)
        if scenario == "unreadable" { await server.reject("GET /v1/reviewSubmissions/review", status: 429, skip: 1) }
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        if scenario == "changed" {
            // The draft gains a foreign item between prepare() and the post-intent re-read.
            await server.seed("foreign", .init(type: "reviewSubmissionItems", attributes: ["state": "READY_FOR_REVIEW"], relationships: ["appStoreVersion": ("asv", "appStoreVersions")]))
            await server.stageReviewItems(on: "GET /v1/reviewSubmissions/review", skip: 1, submission: "review", ids: ["item", "foreign"])
        }
        if scenario == "copy" {
            await server.stageResource(on: "GET /v1/retentionMessageVersions/version", skip: 1, id: "copy",
                resource: .init(type: "retentionMessageLocalizations",
                    attributes: ["locale": "en-US", "header": "Changed after intent", "body": "New text"],
                    relationships: ["retentionMessageVersion": ("version", "retentionMessageVersions")]))
        }
        await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) }
        let journal = try store.load(plan: plan)
        #expect(journal.events.suffix(3).map(\.kind) == [.intent, .progress, .abortedNoWrite])
        #expect(journal.events.last?.evidence["reason"] == "pre_dispatch_failed" && journal.status(plan: plan) == "awaiting_authorization")
        #expect(await server.writes().isEmpty)
    }

    @Test("a definitive refusal of a later retention write stays unknown with that rejection recorded")
    func laterWriteRejected() async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server); let plan = try await prepare(server)
        await server.reject("POST /v1/reviewSubmissionItems", status: 409)
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) }
        let journal = try store.load(plan: plan)
        #expect(journal.status(plan: plan) == "unknown" && journal.events.last?.kind == .unknown)
        guard case .object(let rejected)? = journal.events.last?.evidence["rejected_write"] else { Issue.record("No rejected write evidence"); return }
        #expect(rejected["http_status"] == .int(409) && rejected["write_index"] == .int(2))
        #expect(await server.writes() == ["POST /v1/reviewSubmissions", "POST /v1/reviewSubmissionItems"])
    }

    @Test("offer price-point ownership and price changes are sealed", arguments: [false, true])
    func offerPricing(_ foreign: Bool) async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server)
        await server.seed("subscription", .init(type: "subscriptions", attributes: ["name": "Annual", "productId": "com.example.annual"], relationships: ["retentionMessage": ("message", "retentionMessages"), "group": ("group", "subscriptionGroups")]))
        await server.seed("group", .init(type: "subscriptionGroups", attributes: [:], relationships: [:]))
        await server.seedAppSubscriptionGroups(app: "app", ids: ["group"])
        await server.seed("offer", .init(type: "retentionOffers", attributes: ["offerId": "fixture-offer", "referenceName": "Return offer", "duration": "ONE_MONTH", "offerMode": "PAY_UP_FRONT", "periodCount": 1, "customerEligibilityPaidSubscriptionDurationInMonths": 6], relationships: ["subscription": ("subscription", "subscriptions")]))
        await server.seed("price", .init(type: "retentionOfferPrices", attributes: [:], relationships: ["territory": ("USA", "territories"), "subscriptionPricePoint": ("point", "subscriptionPricePoints")]))
        await server.seedRetentionPrices(offer: "offer", ids: ["price"])
        await server.seed("USA", .init(type: "territories", attributes: ["currency": "USD"], relationships: [:]))
        await server.seed("point", .init(type: "subscriptionPricePoints", attributes: ["customerPrice": "4.99"], relationships: ["territory": ("USA", "territories")]))
        await server.seedSubscriptionPricePoints(subscription: "subscription", ids: foreign ? [] : ["point"])
        if foreign { await #expect(throws: OpsError.self) { try await prepare(server) }; return }
        let plan = try await prepare(server)
        await server.seed("point", .init(type: "subscriptionPricePoints", attributes: ["customerPrice": "9.99"], relationships: ["territory": ("USA", "territories")]))
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) }
        #expect(await server.writes().isEmpty)
    }

    @Test("processed app-owned image is sealed and a changed image cannot be submitted", arguments: ["valid", "foreign", "processing", "placement-failed", "placement-processing", "changed"])
    func image(_ scenario: String) async throws {
        let server = StorePageServer(validateRetentionProtocol: true); await seed(server)
        await server.seed("version", .init(type: "retentionMessageVersions", attributes: ["state": "PREPARE_FOR_SUBMISSION"], relationships: ["retentionMessage": ("message", "retentionMessages"), "placement": ("placement", "appAssetLibraryPlacements")]))
        await server.seed("placement", .init(type: "appAssetLibraryPlacements", attributes: ["placementType": "RETENTION_MESSAGE_ASSET", "placementGroup": "group", "state": .string(scenario == "placement-failed" ? "FAILED" : scenario == "placement-processing" ? "ASSET_PROCESSING" : "PARENT_PREPARE_FOR_SUBMISSION")], relationships: ["retentionMessageVersion": ("version", "retentionMessageVersions"), "image": ("image", "appAssetLibraryImages")]))
        await server.seed("library", .init(type: "appAssetLibraries", attributes: [:], relationships: ["app": ("app", "apps")]))
        func media(_ name: String) -> StorePageServer.Resource {
            .init(type: "appAssetLibraryImages", attributes: ["state": .string(scenario == "processing" ? "AWAITING_UPLOAD" : "PREPARE_FOR_SUBMISSION"), "fileName": .string(name), "fileSize": 100, "specId": "spec"], relationships: ["assetLibrary": (scenario == "foreign" ? "other" : "library", "appAssetLibraries")])
        }
        await server.seed("image", media("image.png"))
        if ["foreign", "processing", "placement-failed", "placement-processing"].contains(scenario) { await #expect(throws: OpsError.self) { try await prepare(server) }; #expect(await server.writes().isEmpty); return }
        let plan = try await prepare(server)
        if scenario == "changed" { await server.seed("image", media("changed.png")) }
        let (store, auth, execution, root) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: root) }
        if scenario == "changed" {
            await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false) }
            #expect(await server.writes().isEmpty)
        } else {
            let result = try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false)
            #expect(result.completed(plan.effects[0].id) != nil)
        }
    }

    @Test("real exact API plans create message, draft and copy, bind subscription, then submit through native review", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func configurationToReview() async throws {
        let server = StorePageServer(validateRetentionProtocol: true), catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let identity = APICredentialIdentity.team(issuerID: "synthetic-issuer", keyID: "SYNTHKEY01")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retention-api-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: root) }
        var sequence = 0
        func apply(_ input: APIOperationInput) async throws -> String? {
            sequence += 1
            let plan = try APIMutationPlan.create(input: input, account: identity, at: now, builder: builder)
            let store = APIMutationJournalStore(url: root.appendingPathComponent("api-\(sequence).jsonl"), builder: builder)
            let journal = try store.start(plan: plan, at: now)
            let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "api-\(sequence)", confirmationText: "Confirm exactly this synthetic configuration effect.", authorizedAt: ISO8601DateFormatter().string(from: now), expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(600)))
            let response = try await OfficialAPIMutationExecution(transport: server, identity: identity, catalog: catalog, now: { now }).apply(plan: plan, authorization: grant, store: store)
            #expect(response.journal.status == "http_succeeded")
            if response.response.body.isEmpty { return nil }
            let value = try JSONDecoder().decode(JSONValue.self, from: response.response.body)
            guard case .object(let fields) = value, case .object(let data)? = fields["data"], case .string(let id)? = data["id"] else { return nil }
            return id
        }
        let message = try #require(await apply(.init(operationID: "retentionMessages_createInstance", body: ["data": ["type": "retentionMessages", "attributes": ["referenceName": "Value message"], "relationships": ["app": ["data": ["type": "apps", "id": "app"]]]]])))
        await server.seed("approved-version", .init(type: "retentionMessageVersions", attributes: ["state": "APPROVED"], relationships: ["retentionMessage": (message, "retentionMessages")]))
        let version = try #require(await apply(.init(operationID: "retentionMessageVersions_createInstance", body: ["data": ["type": "retentionMessageVersions", "relationships": ["retentionMessage": ["data": ["type": "retentionMessages", "id": .string(message)]]]]])))
        _ = try await apply(.init(operationID: "retentionMessageLocalizations_createInstance", body: ["data": ["type": "retentionMessageLocalizations", "attributes": ["locale": "en-US", "header": "Keep your progress", "body": "Your history stays available with your subscription."], "relationships": ["retentionMessageVersion": ["data": ["type": "retentionMessageVersions", "id": .string(version)]]]]]))
        await server.seed("subscription", .init(type: "subscriptions", attributes: ["name": "Annual"], relationships: ["group": ("group", "subscriptionGroups")]))
        await server.seed("group", .init(type: "subscriptionGroups", attributes: [:], relationships: [:]))
        await server.seedAppSubscriptionGroups(app: "app", ids: ["group"])
        _ = try await apply(.init(operationID: "subscriptions_retentionMessage_updateToOneRelationship", path: ["id": "subscription"], body: ["data": ["type": "retentionMessages", "id": .string(message)]]))
        let plan = try await RetentionMessageWorkflow.prepare(client: ASCClient(transport: server), appID: "app", versionID: version, platform: "IOS", at: now)
        let (store, auth, execution, reviewRoot) = try context(plan, server: server); defer { try? FileManager.default.removeItem(at: reviewRoot) }
        let result = try await execution.execute(plan: plan, store: store, authorization: auth, observeOnly: false)
        #expect(result.completed(plan.effects[0].id) != nil)
        #expect(await server.writes().count == 7)
        let published = try await ASCClient(transport: server).retentionResource("retentionMessageVersions", id: "approved-version")
        #expect(published.attribute("state") == "APPROVED")
    }
}

enum RetentionProtocolChecks {
    static let catalog = try! OfficialAPICatalog.bundled()
    static let builder = Result<OpenAPIRequestBuilder?, Error> {
        guard ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil else { return nil }
        return try catalog.requestBuilder()
    }
    static func validate(_ request: ASCRequest) throws {
        let parts = request.path.split(separator: "/").map(String.init)
        let matches = catalog.operations.filter { op in
            let pattern = op.path.split(separator: "/").map(String.init)
            return op.method == request.method && pattern.count == parts.count && zip(pattern, parts).allSatisfy { $0 == $1 || ($0.hasPrefix("{") && $0.hasSuffix("}")) }
        }
        let op = try #require(matches.first)
        #expect(matches.count == 1)
        guard let builder = try builder.get() else { return }
        var path: [String: JSONValue] = [:]
        for (key, value) in zip(op.path.split(separator: "/").map(String.init), parts) where key.hasPrefix("{") {
            path[String(key.dropFirst().dropLast())] = .string(value)
        }
        var query: [String: JSONValue] = [:]
        // Cursors come from the server's opaque paging links, outside the declared initial query schema.
        for (key, value) in request.query where key != "cursor" {
            if key == "limit", let integer = Int(value) { query[key] = .int(integer) }
            else if key == "include" || key == "sort" || key.hasPrefix("filter[") || key.hasPrefix("fields[") {
                query[key] = .array(value.split(separator: ",").map { .string(String($0)) })
            } else { query[key] = .string(value) }
        }
        let body = try request.body.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        _ = try builder.prepare(.init(operationID: op.operationID, path: path, query: query, body: body))
    }
}
