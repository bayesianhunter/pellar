@testable import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

private actor ProtectedPolicy: ReleaseProjectPolicyProviding {
    var enabled = true
    func hold() { enabled = false }
    func currentPolicy(projectID: String) -> ReleaseProjectPolicySnapshot {
        .init(projectID: projectID, expectedBundleIdentifier: "com.example.protected", ascAppID: "app-1", releaseEnabled: enabled)
    }
}
private actor ProtectedWire: ASCTransporting {
    var scenario: String
    var requests: [ASCRequest] = []
    private var collection: (path: String, response: ASCResponse)?
    private let otherBuilds: Set<String>
    init(_ scenario: String = "valid", otherBuildCount: Int = 0) {
        self.scenario = scenario
        otherBuilds = Set((0..<otherBuildCount).map { "unrelated-\($0)" })
    }
    func change(_ scenario: String) { self.scenario = scenario }
    func serve(_ response: ASCResponse, at path: String) { collection = (path, response) }
    func serveData(_ data: JSONValue, at path: String) throws {
        serve(.init(statusCode: 200, body: try CanonicalJSON.data(for: ["data": data])), at: path)
    }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        if request.method != "GET" {
            if scenario == "lost" { throw URLError(.networkConnectionLost) }
            if scenario == "internal_refused" {
                let failure = #"{"errors":[{"status":"409","code":"STATE_ERROR","detail":"synthetic@example.invalid","meta":{"associatedErrors":{"/v1/betaGroups/private-id":[{"code":"ENTITY_ERROR","source":{"pointer":"/data/relationships/betaGroups/data/0/id"},"detail":"private-id"}]}}}]}"#
                return .init(statusCode: 409, body: Data(failure.utf8))
            }
            if request.path == "/v1/betaTesters" {
                return .init(statusCode: 201, body: Data(#"{"data":{"type":"betaTesters","id":"tester-1"}}"#.utf8))
            }
            return .init(statusCode: 204)
        }
        if let collection, collection.path == request.path { return collection.response }
        func resource(_ type: String, _ id: String, attrs: [String: JSONValue] = [:], rels: [String: JSONValue] = [:]) -> JSONValue {
            ["type": .string(type), "id": .string(id), "attributes": .object(attrs), "relationships": .object(rels)]
        }
        func relation(_ type: String, _ id: String) -> JSONValue { ["data": ["type": .string(type), "id": .string(id)]] }
        let appRelation = relation("apps", scenario == "wrong_app" ? "app-2" : "app-1")
        let internalGroup = scenario.hasPrefix("internal")
        var document: JSONValue
        switch request.path {
        case "/v1/apps/app-1": document = ["data": resource("apps", "app-1", attrs: ["bundleId": "com.example.protected"])]
        case "/v1/apps/app-1/appStoreVersions":
            let existing = scenario == "draft_exists" || scenario == "race" || scenario == "draft_ambiguous"
            let number: JSONValue = existing ? "1.1" : scenario == "draft_newer" ? "1.2" : "1.0"
            let state: JSONValue = existing || scenario == "draft_conflict" ? "PREPARE_FOR_SUBMISSION" : "READY_FOR_DISTRIBUTION"
            let version = resource("appStoreVersions", "version-1", attrs: ["versionString": number,
                "platform": scenario == "draft_platform" ? "TV_OS" : "IOS", "appVersionState": state,
                "appStoreState": state == "READY_FOR_DISTRIBUTION" ? "READY_FOR_SALE" : state])
            document = ["data": .array(scenario == "draft_ambiguous" ? [version, version] : [version])]
            if scenario == "draft_incomplete" { document = ["data": [], "meta": ["paging": ["total": 1]]] }
        case "/v1/betaGroups/group-1":
            document = ["data": resource("betaGroups", "group-1", attrs: ["name": "Synthetic", "isInternalGroup": .bool(internalGroup), "hasAccessToAllBuilds": .bool(internalGroup && !scenario.hasPrefix("internal_manual"))], rels: ["app": appRelation])]
        case "/v1/builds":
            let query = request.preparedTarget?.query?.removingPercentEncoding?.split(separator: "&") ?? []
            guard query.contains("filter[betaGroups]=group-1") else {
                throw OpsError(code: .internalError, message: "Expected a scoped build membership request.")
            }
            var ids = otherBuilds
            if scenario == "internal_manual_assigned" || scenario == "external_assigned" { ids.insert("build-1") }
            if query.contains("filter[id]=build-1") { ids.formIntersection(["build-1"]) }
            let builds: [JSONValue] = ids.map { resource("builds", $0) }
            document = ["data": .array(builds), "meta": ["paging": ["total": .int(builds.count)]]]
        case "/v1/betaGroups/group-1/builds":
            func listed(_ id: String, expired: Bool = false, audience: JSONValue = "APP_STORE_ELIGIBLE") -> JSONValue {
                resource("builds", id, attrs: ["processingState": "VALID", "expired": .bool(expired), "buildAudienceType": audience])
            }
            let builds: [JSONValue] = ["internal_first", "internal_refused"].contains(scenario) ? [listed("build-1")]
                : scenario == "internal_mixed" ? [listed("build-1"), listed("build-2", expired: true)]
                : scenario == "external_mixed" ? [listed("build-1"), listed("build-2", expired: true), listed("build-3", audience: "INTERNAL_ONLY")]
                : scenario == "internal_stale" ? [listed("build-2", expired: true)]
                : scenario == "internal_unproven" ? [listed("build-1"), resource("builds", "build-4")] : []
            document = ["data": .array(builds)]
        case "/v1/betaTesters/tester-1": document = ["data": resource("betaTesters", "tester-1", attrs: ["email": "synthetic@example.invalid", "state": "ACCEPTED"])]
        case "/v1/betaTesters":
            let query = request.preparedTarget?.query?.removingPercentEncoding?.split(separator: "&") ?? []
            let scoped = query.contains("filter[apps]=app-1") && query.contains("filter[email]=synthetic@example.invalid")
            func tester(_ id: String) -> JSONValue { resource("betaTesters", id, attrs: ["email": "synthetic@example.invalid"]) }
            if !scoped { document = ["data": [tester("foreign-a"), tester("foreign-b"), tester("foreign-c")]] }
            else if ["internal_first", "internal_refused", "internal_group_conflict", "internal_redacted"].contains(scenario) { document = ["data": []] }
            else if scenario == "internal_incomplete" { document = ["data": [], "meta": ["paging": ["total": 1]]] }
            else if scenario == "internal_ambiguous" { document = ["data": [tester("tester-1"), tester("tester-2")]] }
            else if scenario == "internal_other_id" { document = ["data": [tester("tester-2")]] }
            else { document = ["data": [tester("tester-1")]] }
        case "/v1/betaTesters/tester-1/apps", "/v1/betaTesters/tester-2/apps":
            document = ["data": [resource("apps", scenario == "internal_foreign" ? "app-2" : "app-1")]]
        case "/v1/betaGroups/group-1/betaTesters":
            let tester = resource("betaTesters", "tester-1", attrs: ["email": "synthetic@example.invalid"])
            if scenario == "internal_redacted" { document = ["data": [resource("betaTesters", "tester-1")]] }
            else { document = ["data": ["internal_member", "internal_group_conflict"].contains(scenario) ? [tester] : []] }
        case "/v1/users":
            let roles: [JSONValue] = scenario == "internal_role" ? ["FINANCE"] : ["DEVELOPER"]
            let user = resource("users", "user-1", attrs: ["username": scenario == "internal_username" ? "other@example.invalid" : "synthetic@example.invalid", "roles": .array(roles), "allAppsVisible": .bool(scenario != "internal_access")])
            document = ["data": scenario == "internal_missing" ? [] : .array([user])]
        case "/v1/users/user-1/visibleApps": document = ["data": []]
        case "/v1/builds/build-1":
            document = ["data": resource("builds", "build-1", attrs: ["version": "1", "processingState": scenario == "processing" ? "PROCESSING" : "VALID", "expired": .bool(scenario == "expired"), "buildAudienceType": scenario.hasPrefix("internal_manual") || scenario == "internal_build" || scenario == "external_internal_only" ? "INTERNAL_ONLY" : "APP_STORE_ELIGIBLE"], rels: ["app": appRelation])]
        case "/v1/builds/build-4":
            document = ["data": resource("builds", "build-4", rels: ["app": appRelation])]
        case "/v1/builds/build-1/buildBetaDetail":
            document = ["data": resource("buildBetaDetails", "detail-1", attrs: ["externalBuildState": scenario == "not_reviewed" ? "WAITING_FOR_BETA_REVIEW" : "READY_FOR_BETA_TESTING", "internalBuildState": "IN_BETA_TESTING"])]
        case "/v1/appStoreVersions/version-1":
            var relationships = ["app": appRelation]
            for key in ["appStoreVersionLocalizations", "build", "appStoreVersionPhasedRelease", "gameCenterAppVersion", "routingAppCoverage", "appStoreReviewDetail", "appStoreVersionSubmission", "appClipDefaultExperience", "appStoreVersionExperiments", "appStoreVersionExperimentsV2", "alternativeDistributionPackage"] { relationships[key] = ["data": .null] }
            if scenario == "bound_build" { relationships["build"] = relation("builds", "build-1") }
            if scenario == "missing_proof" { relationships.removeValue(forKey: "appStoreReviewDetail") }
            if scenario == "clip_replacement" { relationships["appClipDefaultExperience"] = relation("appClipDefaultExperiences", "experience-old") }
            document = ["data": resource("appStoreVersions", "version-1", attrs: ["versionString": "1.0", "platform": "IOS", "appVersionState": scenario == "public" ? "READY_FOR_DISTRIBUTION" : "PREPARE_FOR_SUBMISSION"], rels: relationships)]
        case "/v1/appStoreVersions/version-1/appStoreVersionLocalizations":
            document = ["data": scenario == "populated" ? .array([resource("appStoreVersionLocalizations", "locale-1")]) : []]
        case "/v1/apps/app-1/buildUploads": document = ["data": .array([resource("buildUploads", "upload-1")])]
        case "/v1/buildUploads/upload-1":
            var relationships: [String: JSONValue] = [:]
            for key in ["build", "assetFile", "assetDescriptionFile", "assetSpiFile"] { relationships[key] = ["data": .null] }
            if scenario == "upload_missing" { relationships.removeValue(forKey: "assetFile") }
            document = ["data": resource("buildUploads", "upload-1", attrs: ["state": ["state": scenario == "upload_started" ? "PROCESSING" : "AWAITING_UPLOAD"], "uploadedDate": .null], rels: relationships)]
        case "/v1/buildUploads/upload-1/buildUploadFiles":
            document = ["data": scenario == "upload_files" ? .array([resource("buildUploadFiles", "file-1")]) : []]
            if scenario == "incomplete" { document = ["data": [], "meta": ["paging": ["total": 1]]] }
            if scenario == "foreign_next" { document = ["data": [], "links": ["next": "https://example.invalid/v1/buildUploads/upload-1/buildUploadFiles?cursor=next"]] }
            if scenario == "pagination", request.preparedTarget?.query?.split(separator: "&").contains("cursor=next") != true {
                document = ["data": [], "links": ["next": "https://api.appstoreconnect.apple.com/v1/buildUploads/upload-1/buildUploadFiles?cursor=next"]]
            }
        case "/v1/reviewSubmissions/review-1":
            document = ["data": resource("reviewSubmissions", "review-1", attrs: ["state": scenario == "review_active" ? "IN_REVIEW" : "READY_FOR_REVIEW", "submittedDate": scenario == "review_submitted" ? "2026-10-01T00:00:00Z" : .null], rels: ["app": appRelation])]
        case "/v1/reviewSubmissions/review-1/items":
            document = ["data": .array([resource("reviewSubmissionItems", "item-1", attrs: ["state": scenario == "review_item_approved" ? "APPROVED" : "READY_FOR_REVIEW"], rels: ["appStoreVersion": relation("appStoreVersions", "version-1")])])]
        case "/v2/appStoreVersionExperiments/experiment-1":
            document = ["data": resource("appStoreVersionExperiments", "experiment-1", attrs: ["name": "Draft", "state": scenario == "experiment_running" ? "APPROVED" : "PREPARE_FOR_SUBMISSION", "startDate": scenario == "experiment_started" ? "2026-10-01T00:00:00Z" : .null, "endDate": .null], rels: ["app": appRelation])]
        case "/v2/appStoreVersionExperiments/experiment-1/appStoreVersionExperimentTreatments":
            document = ["data": scenario == "treatments" ? .array([resource("appStoreVersionExperimentTreatments", "treatment-1")]) : []]
        case "/v1/appClipDefaultExperiences/experience-1":
            document = ["data": resource("appClipDefaultExperiences", "experience-1", attrs: ["action": "VIEW"], rels: ["appClip": relation("appClips", "clip-1"), "releaseWithAppStoreVersion": scenario == "clip_assigned" ? relation("appStoreVersions", "version-2") : ["data": .null]])]
        case "/v1/appClips/clip-1": document = ["data": resource("appClips", "clip-1", attrs: ["bundleId": "com.example.protected.clip"], rels: ["app": appRelation])]
        default: throw OpsError(code: .internalError, message: "Unexpected synthetic proof route: " + request.path)
        }
        return .init(statusCode: 200, headers: ["content-type": "application/json"], body: try CanonicalJSON.data(for: document))
    }
}

private actor ProtectedPagingWire: ASCTransporting {
    private let secondStatus: Int?
    private let continuous: Bool
    private(set) var requests: [ASCRequest] = []

    init(secondStatus: Int? = nil, continuous: Bool = false) {
        self.secondStatus = secondStatus
        self.continuous = continuous
    }

    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        if requests.count == 2, let secondStatus {
            return .init(statusCode: secondStatus, headers: ["retry-after": "17"])
        }
        let document: JSONValue
        if requests.count == 1 || continuous {
            document = ["data": [], "links": ["next": .string(
                "https://api.appstoreconnect.apple.com/v1/apps/app-1/appStoreVersions?cursor=page%2B\(requests.count)"
            )]]
        } else {
            document = ["data": [["type": "appStoreVersions", "id": "version-1"]]]
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: document))
    }
}

@Suite("Fixed protected official API preparation and one-dispatch execution", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct ProtectedAPIExecutionTests {
    private let date = Date(timeIntervalSince1970: 1_790_000_000)
    private let account = APICredentialIdentity.team(issuerID: "synthetic", keyID: "SYNTHKEY01")
    private func input(_ action: ProtectedAPIAction) -> APIOperationInput {
        if action == .createDraftVersion {
            return try! AppStoreDraftTarget(appID: "app-1", marketingVersion: "1.1", platform: "IOS").operationInput()
        }
        let target: String
        switch action {
        case .createInternalTester: return invitation
        case .createDraftVersion: target = "app-1"
        case .addGroupTesters: target = "group-1"
        case .addTesterGroups, .addTesterBuilds: target = "tester-1"
        case .addBuildGroups, .addBuildTesters: target = "build-1"
        case .deleteDraftVersion, .bindAppClip: target = "version-1"
        case .deleteEmptyUpload: target = "upload-1"
        case .removeDraftReviewItem: target = "item-1"
        case .deleteUnstartedExperiment: target = "experiment-1"
        case .bindAppClipVersion: target = "experience-1"
        }
        let member: String
        switch action {
        case .addGroupTesters, .addBuildTesters: member = "tester-1"
        case .addTesterGroups, .addBuildGroups: member = "group-1"
        case .addTesterBuilds: member = "build-1"
        case .bindAppClip: member = "experience-1"
        default: member = "version-1"
        }
        let body: JSONValue?
        if let type = action.relationshipType {
            let data: JSONValue = ["type": .string(type), "id": .string(member)]
            body = ["data": action == .bindAppClip || action == .bindAppClipVersion ? data : .array([data])]
        } else { body = nil }
        return .init(operationID: action.operationID, path: ["id": .string(target)], body: body)
    }
    private func executor(_ wire: ProtectedWire, _ policy: ProtectedPolicy) throws -> ProtectedAPIExecution {
        try .init(transport: wire, catalog: OfficialAPICatalog.bundled(), projectPolicy: policy, now: { date })
    }
    @Test("protected pagination sends only a prepared cursor on the original operation")
    func pagingPreservesPreparedRequest() async throws {
        let wire = ProtectedPagingWire()
        let reader = try ProtectedAPIReader(transport: wire, catalog: OfficialAPICatalog.bundled())
        let rows = try await reader.list("/v1/apps/{id}/appStoreVersions", id: "app-1", type: "appStoreVersions")
        #expect(rows.map { $0["id"] } == ["version-1"])
        let requests = await wire.requests
        #expect(requests.map(\.path) == Array(repeating: "/v1/apps/app-1/appStoreVersions", count: 2))
        let second = try #require(requests.last?.preparedTarget?.query)
        #expect(second.contains("cursor=page%2B1"))
        #expect(second.contains("limit=200"))
    }

    @Test("protected pagination classifies a later 429 or 503 like the first page", arguments: [429, 503])
    func pagingPreservesFailureSemantics(_ status: Int) async throws {
        let wire = ProtectedPagingWire(secondStatus: status)
        let reader = try ProtectedAPIReader(transport: wire, catalog: OfficialAPICatalog.bundled())
        do {
            _ = try await reader.list("/v1/apps/{id}/appStoreVersions", id: "app-1", type: "appStoreVersions")
            Issue.record("Expected the second page to fail")
        } catch let error as OpsError {
            #expect(error.code == (status == 429 ? .rateLimited : .transportError))
            #expect(error.details?["retryAfterSeconds"] == (status == 429 ? .int(17) : nil))
        }
        #expect(await wire.requests.count == 2)
    }

    @Test("protected pagination stops at its page budget even when each page is empty")
    func pagingBoundsEmptyPages() async throws {
        let wire = ProtectedPagingWire(continuous: true)
        let reader = try ProtectedAPIReader(transport: wire, catalog: OfficialAPICatalog.bundled())
        do {
            _ = try await reader.list("/v1/apps/{id}/appStoreVersions", id: "app-1", type: "appStoreVersions")
            Issue.record("Expected incomplete collection to be rejected")
        } catch let error as OpsError {
            #expect(error.message.contains("page proof budget"))
        }
        #expect(await wire.requests.count == ProtectedAPIReader.collectionPageLimit)
    }

    @Test("each protected method/path is prepared, revalidated, dispatched exactly once and never replayed", arguments: ProtectedAPIAction.allCases)
    func actions(_ action: ProtectedAPIAction) async throws {
        let wire = ProtectedWire(action == .createInternalTester ? "internal_first" : "valid")
        let policy = ProtectedPolicy(), catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let context = try await executor(wire, policy).prepare(projectID: "synthetic", input: input(action), parentID: action == .removeDraftReviewItem ? "review-1" : nil)
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
        let plan = try APIMutationPlan.create(input: context.input, account: account, policyContext: .protectedOperation(context), at: date, builder: builder)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let planURL = directory.appendingPathComponent("plan.json")
        try APIMutationFiles.writePlan(plan, builder: builder, to: planURL)
        #expect(try APIMutationFiles.readPlan(at: planURL, builder: builder) == plan)
        let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
        let journal = try store.start(plan: plan, at: date), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "consent", confirmationText: action.effectDescription,
            authorizedAt: formatter.string(from: date), expiresAt: formatter.string(from: date.addingTimeInterval(600)))
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, projectPolicy: policy, now: { date })
        let result = try await engine.apply(plan: plan, authorization: grant, store: store)
        #expect(result.journal.status == "http_succeeded")
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        let mutations = await wire.requests.filter { $0.method != "GET" }
        #expect(mutations.count == 1)
        let prepared = try builder.prepare(context.input)
        #expect(mutations[0].method == prepared.method && mutations[0].path == prepared.percentEncodedPath)
        if action == .createInternalTester {
            #expect(mutations[0].path == "/v1/betaTesters" && mutations[0].method == "POST")
            let body = try #require(mutations[0].body)
            #expect(try JSONDecoder().decode(JSONValue.self, from: body) == invitation.body)
            let lookups = await wire.requests.filter { $0.method == "GET" && $0.path == "/v1/betaTesters" }
            #expect(lookups.count == 2)
            let query = try #require(lookups.first?.preparedTarget?.query?.removingPercentEncoding)
            #expect(query.contains("filter[apps]=app-1") && query.contains("filter[email]=synthetic@example.invalid"))
            #expect(await wire.requests.contains { $0.path == "/v1/builds/build-1/buildBetaDetail" })
            #expect(context.witnesses.keys.contains("scope:internal-group/group-1"))
        }
        #expect(!context.witnesses.keys.contains(where: { $0.contains("@") }))
    }
    @Test("unsafe or incomplete observations never prepare a mutation", arguments: [
        (ProtectedAPIAction.addBuildGroups, "internal_manual_assigned"), (.addBuildGroups, "external_assigned"),
        (ProtectedAPIAction.createDraftVersion, "draft_exists"), (.createDraftVersion, "draft_conflict"), (.createDraftVersion, "draft_newer"),
        (.createDraftVersion, "draft_platform"), (.createDraftVersion, "draft_incomplete"), (.createDraftVersion, "draft_ambiguous"),
        (.addBuildGroups, "wrong_app"), (.addBuildGroups, "processing"), (.addBuildGroups, "expired"), (.addBuildGroups, "not_reviewed"), (.addBuildGroups, "external_internal_only"), (.addBuildGroups, "internal_build"),
        (.deleteDraftVersion, "bound_build"), (.deleteDraftVersion, "populated"), (.deleteDraftVersion, "missing_proof"), (.deleteDraftVersion, "public"),
        (.deleteEmptyUpload, "upload_started"), (.deleteEmptyUpload, "upload_files"), (.deleteEmptyUpload, "upload_missing"), (.deleteEmptyUpload, "incomplete"), (.deleteEmptyUpload, "foreign_next"),
        (.removeDraftReviewItem, "review_active"), (.removeDraftReviewItem, "review_submitted"), (.removeDraftReviewItem, "review_item_approved"),
        (.deleteUnstartedExperiment, "experiment_running"), (.deleteUnstartedExperiment, "experiment_started"), (.deleteUnstartedExperiment, "treatments"),
        (.bindAppClip, "clip_assigned"), (.bindAppClip, "clip_replacement"), (.bindAppClip, "bound_build"), (.bindAppClipVersion, "clip_assigned"),
        (.addGroupTesters, "internal_stale"), (.addTesterGroups, "internal_stale"), (.addGroupTesters, "internal_unproven"), (.addGroupTesters, "internal_role"), (.addGroupTesters, "internal_username"), (.addGroupTesters, "internal_missing"), (.addGroupTesters, "internal_access")])
    func unsafe(_ action: ProtectedAPIAction, _ scenario: String) async throws {
        let wire = ProtectedWire(scenario), policy = ProtectedPolicy()
        await #expect(throws: OpsError.self) {
            _ = try await executor(wire, policy).prepare(projectID: "synthetic", input: input(action), parentID: action == .removeDraftReviewItem ? "review-1" : nil)
        }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    private var invitation: APIOperationInput {
        .init(operationID: "betaTesters_createInstance", body: ["data": ["type": "betaTesters",
            "attributes": ["email": "synthetic@example.invalid"],
            "relationships": ["betaGroups": ["data": [["type": "betaGroups", "id": "group-1"]]]]]])
    }
    @Test("build assignment checks exact membership before and after crossing 1,000 group builds", arguments: [1_000, 1_001])
    func largeBuildGroup(_ count: Int) async throws {
        let wire = ProtectedWire(otherBuildCount: count), catalog = try OfficialAPICatalog.bundled()
        let engine = try executor(wire, ProtectedPolicy())
        let context = try await engine.prepare(projectID: "synthetic", input: input(.addBuildGroups))
        let plan = try APIMutationPlan.create(input: context.input, account: account, policyContext: .protectedOperation(context),
            at: date, builder: catalog.requestBuilder())
        try await engine.validate(plan: plan)
        await wire.change("external_assigned")
        let facts = try await OfficialMutationObservation.read(plan: plan, identity: account, transport: wire, catalog: catalog)
        #expect(facts["state"] == "matched")
        await #expect(throws: OpsError.self) { try await engine.validate(plan: plan) }
        let requests = await wire.requests
        let queries = requests.filter { $0.path == "/v1/builds" }
        #expect(queries.count == 4)
        for request in queries {
            let query = try #require(request.preparedTarget?.query?.removingPercentEncoding).split(separator: "&")
            #expect(query.contains("filter[id]=build-1") && query.contains("filter[betaGroups]=group-1"))
        }
        #expect(requests.allSatisfy { $0.method == "GET" && !$0.path.hasSuffix("/relationships/builds") })
    }

    @Test("unrelated builds or incomplete filtered results cannot prove membership or absence")
    func invalidBuildMembership() async throws {
        let wire = ProtectedWire(), catalog = try OfficialAPICatalog.bundled()
        let engine = try executor(wire, ProtectedPolicy())
        let context = try await engine.prepare(projectID: "synthetic", input: input(.addBuildGroups))
        let plan = try APIMutationPlan.create(input: context.input, account: account, policyContext: .protectedOperation(context),
            at: date, builder: catalog.requestBuilder())
        let target: JSONValue = ["type": "builds", "id": "build-1"]
        let other: JSONValue = ["type": "builds", "id": "build-2"]
        let pages: [JSONValue] = [
            ["data": [other], "meta": ["paging": ["total": 1]]],
            ["data": [target, other], "meta": ["paging": ["total": 2]]],
            ["data": [], "meta": ["paging": ["total": 1]]],
            ["data": [target], "meta": ["paging": ["total": 2]]],
            ["data": [], "meta": ["paging": ["nextCursor": "more"]]],
            ["data": []]
        ]
        for page in pages {
            await wire.serve(.init(statusCode: 200, body: try CanonicalJSON.data(for: page)), at: "/v1/builds")
            await #expect(throws: OpsError.self) { _ = try await engine.prepare(projectID: "synthetic", input: input(.addBuildGroups)) }
            await #expect(throws: OpsError.self) {
                _ = try await OfficialMutationObservation.read(plan: plan, identity: account, transport: wire, catalog: catalog)
            }
        }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("internal-only build can reach an exact manual group, and only its confirmed relationship completes observation")
    func internalManualBuild() async throws {
        let wire = ProtectedWire("internal_manual"), policy = ProtectedPolicy(), catalog = try OfficialAPICatalog.bundled()
        let context = try await executor(wire, policy).prepare(projectID: "synthetic", input: input(.addBuildGroups))
        #expect(!context.isInternalEnrollment)
        #expect(context.witnesses["scope:internal-group/group-1"] != nil)
        #expect(context.witnesses["/v1/builds/build-1/buildBetaDetail"] != nil)
        let builder = try catalog.requestBuilder()
        let plan = try APIMutationPlan.create(input: context.input, account: account, policyContext: .protectedOperation(context), at: date, builder: builder)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
        let journal = try store.start(plan: plan, at: date), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "consent", confirmationText: "Only the selected build and internal manual group",
            authorizedAt: formatter.string(from: date), expiresAt: formatter.string(from: date.addingTimeInterval(600)))
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, projectPolicy: policy, now: { date })
        _ = try await engine.apply(plan: plan, authorization: grant, store: store)
        for scenario in ["internal_manual", "external_assigned", "internal_manual_assigned"] {
            await wire.change(scenario)
            let facts = try await OfficialMutationObservation.read(plan: plan, identity: account, transport: wire, catalog: catalog)
            #expect(facts["state"] == (scenario == "internal_manual_assigned" ? "matched" : "unknown"))
        }
        let invalidBuilds: [JSONValue] = [
            ["processingState": "VALID", "buildAudienceType": "INTERNAL_ONLY"],
            ["processingState": "VALID", "expired": false],
            ["processingState": "VALID", "expired": true, "buildAudienceType": "INTERNAL_ONLY"],
            ["processingState": "PROCESSING", "expired": false, "buildAudienceType": "INTERNAL_ONLY"]
        ]
        for attributes in invalidBuilds {
            try await wire.serveData(["type": "builds", "id": "build-1", "attributes": attributes,
                "relationships": ["app": ["data": ["type": "apps", "id": "app-1"]]]], at: "/v1/builds/build-1")
            let facts = try await OfficialMutationObservation.read(plan: plan, identity: account, transport: wire, catalog: catalog)
            #expect(facts["state"] == "unknown")
        }
        let invalidDetails: [JSONValue] = [
            ["externalBuildState": "IN_BETA_TESTING"], ["internalBuildState": "MISSING_EXPORT_COMPLIANCE"]
        ]
        for attributes in invalidDetails {
            try await wire.serveData(["type": "buildBetaDetails", "id": "detail-1", "attributes": attributes],
                                     at: "/v1/builds/build-1/buildBetaDetail")
            let facts = try await OfficialMutationObservation.read(plan: plan, identity: account, transport: wire, catalog: catalog)
            #expect(facts["state"] == "unknown")
        }
        #expect(await wire.requests.filter { $0.method != "GET" }.map(\.path) == ["/v1/builds/build-1/relationships/betaGroups"])
    }
    @Test("existing tester discovery distinguishes membership from an available tester without creating another",
        arguments: ["internal", "internal_member"])
    func existingEnrollment(_ scenario: String) async throws {
        let wire = ProtectedWire(scenario)
        let error = await #expect(throws: OpsError.self) {
            _ = try await executor(wire, ProtectedPolicy()).prepare(projectID: "synthetic", input: invitation)
        }
        #expect(error?.details?["existingTesterID"] == "tester-1")
        #expect(error?.details?["alreadyEnrolled"] == .bool(scenario == "internal_member"))
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    @Test("first enrollment rejects missing proofs, external groups and contradictory app or group records",
        arguments: ["valid", "internal_role", "internal_missing", "internal_access", "internal_username",
                    "internal_stale", "internal_unproven", "internal_ambiguous", "internal_group_conflict", "internal_incomplete", "internal_redacted"])
    func unsafeFirstEnrollment(_ scenario: String) async throws {
        let wire = ProtectedWire(scenario)
        await #expect(throws: OpsError.self) {
            _ = try await executor(wire, ProtectedPolicy()).prepare(projectID: "synthetic", input: invitation)
        }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    @Test("a partial response or an unconsumed cursor cannot prove tester absence")
    func incompleteEnrollmentCollections() async throws {
        let wire = ProtectedWire("internal_first")
        let engine = try executor(wire, ProtectedPolicy())
        let pages: [(Int, JSONValue)] = [
            (206, ["data": []]),
            (200, ["data": [], "errors": [["status": "503"]]]),
            (200, ["data": [], "meta": ["paging": ["nextCursor": "more"]]]),
            (200, ["data": [], "meta": ["paging": ["total": "1"]]])
        ]
        for (status, page) in pages {
            await wire.serve(.init(statusCode: status, body: try CanonicalJSON.data(for: page)), at: "/v1/betaTesters")
            await #expect(throws: OpsError.self) { _ = try await engine.prepare(projectID: "synthetic", input: invitation) }
        }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    @Test("first enrollment rechecks internal eligibility as builds and beta review progress")
    func invitationBuildChanges() async throws {
        let wire = ProtectedWire("internal_first")
        let engine = try executor(wire, ProtectedPolicy())
        let detailPath = "/v1/builds/build-1/buildBetaDetail"
        func detail(_ internalState: JSONValue, external: JSONValue = "READY_FOR_BETA_TESTING") -> JSONValue {
            ["type": "buildBetaDetails", "id": "detail-1", "attributes": ["internalBuildState": internalState, "externalBuildState": external]]
        }
        try await wire.serveData(detail("READY_FOR_BETA_TESTING"), at: detailPath)
        let context = try await engine.prepare(projectID: "synthetic", input: invitation)
        let plan = try APIMutationPlan.create(input: invitation, account: account, policyContext: .protectedOperation(context),
            at: date, builder: OfficialAPICatalog.bundled().requestBuilder())
        try await wire.serveData([["type": "betaTesters", "id": "other", "attributes": ["email": "other@example.invalid"]]],
            at: "/v1/betaGroups/group-1/betaTesters")
        try await engine.validate(plan: plan)
        try await wire.serveData(detail("READY_FOR_BETA_TESTING", external: "WAITING_FOR_BETA_REVIEW"), at: detailPath)
        try await engine.validate(plan: plan)
        try await wire.serveData(detail("IN_BETA_TESTING"), at: detailPath)
        try await engine.validate(plan: plan)
        try await wire.serveData([
            ["type": "builds", "id": "build-1", "attributes": ["processingState": "VALID", "expired": false, "buildAudienceType": "APP_STORE_ELIGIBLE"]],
            ["type": "builds", "id": "build-2", "attributes": ["processingState": "PROCESSING"]]
        ], at: "/v1/betaGroups/group-1/builds")
        try await engine.validate(plan: plan)
        func group(automatic: Bool) -> JSONValue {
            ["type": "betaGroups", "id": "group-1",
             "attributes": ["name": "Synthetic", "isInternalGroup": true, "hasAccessToAllBuilds": .bool(automatic)],
             "relationships": ["app": ["data": ["type": "apps", "id": "app-1"]],
                 "builds": ["data": [["type": "builds", "id": "build-1"]]]]]
        }
        try await wire.serveData(group(automatic: true), at: "/v1/betaGroups/group-1")
        try await engine.validate(plan: plan)
        try await wire.serveData(group(automatic: false), at: "/v1/betaGroups/group-1")
        await #expect(throws: OpsError.self) { try await engine.validate(plan: plan) }
        try await wire.serveData([["type": "users", "id": "replacement",
            "attributes": ["username": "synthetic@example.invalid", "roles": ["ADMIN"], "allAppsVisible": true]]], at: "/v1/users")
        await #expect(throws: OpsError.self) { try await engine.validate(plan: plan) }
        try await wire.serveData(detail("EXPIRED"), at: detailPath)
        await #expect(throws: OpsError.self) { try await engine.validate(plan: plan) }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    @Test("internal enrollment tolerates installation and other app access but requires the selected app",
          arguments: [ProtectedAPIAction.addGroupTesters, .addTesterGroups])
    func enrollmentTesterChanges(_ action: ProtectedAPIAction) async throws {
        let wire = ProtectedWire("internal")
        let engine = try executor(wire, ProtectedPolicy())
        let context = try await engine.prepare(projectID: "synthetic", input: input(action))
        let plan = try APIMutationPlan.create(input: context.input, account: account, policyContext: .protectedOperation(context),
            at: date, builder: OfficialAPICatalog.bundled().requestBuilder())
        let app: JSONValue = ["type": "apps", "id": "app-1"]
        let other: JSONValue = ["type": "apps", "id": "app-2"]
        try await wire.serveData(["type": "betaTesters", "id": "tester-1",
            "attributes": ["email": "synthetic@example.invalid", "state": "INSTALLED"],
            "relationships": ["apps": ["data": [app]]]], at: "/v1/betaTesters/tester-1")
        try await engine.validate(plan: plan)
        try await wire.serveData([app, other], at: "/v1/betaTesters/tester-1/apps")
        try await engine.validate(plan: plan)
        try await wire.serveData([other], at: "/v1/betaTesters/tester-1/apps")
        await #expect(throws: OpsError.self) { try await engine.validate(plan: plan) }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    @Test("a new tester, membership or lost permission stops before intent and a 409 cannot be replayed",
          arguments: ["internal", "internal_member", "internal_access", "internal_refused"])
    func invitationApply(_ scenario: String) async throws {
        let wire = ProtectedWire("internal_first"), policy = ProtectedPolicy(), catalog = try OfficialAPICatalog.bundled()
        let context = try await executor(wire, policy).prepare(projectID: "synthetic", input: invitation)
        let builder = try catalog.requestBuilder()
        let plan = try APIMutationPlan.create(input: invitation, account: account, policyContext: .protectedOperation(context), at: date, builder: builder)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
        let journal = try store.start(plan: plan, at: date), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "consent", confirmationText: "Invite the synthetic tester",
            authorizedAt: formatter.string(from: date), expiresAt: formatter.string(from: date.addingTimeInterval(600)))
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, projectPolicy: policy, now: { date })
        await wire.change(scenario)
        let refused = scenario == "internal_refused"
        let error = await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        if refused {
            let details = try #require(error?.details)
            #expect(details["httpStatus"] == 409 && details["automaticReplayAllowed"] == false)
            let diagnostics = try CanonicalJSON.string(for: details)
            #expect(diagnostics.contains("STATE_ERROR") && diagnostics.contains("/data/relationships/betaGroups/data/0/id"))
            #expect(!diagnostics.contains("@") && !diagnostics.contains("private-id"))
        }
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        #expect(try store.load(plan: plan).status == (refused ? "http_rejected" : "awaiting_authorization"))
        #expect(await wire.requests.filter { $0.method != "GET" }.count == (refused ? 1 : 0))
        #expect(!(try String(contentsOf: store.url, encoding: .utf8)).contains("@"))
    }
    @Test("readback verifies the exact app, tester and internal group without claiming email delivery",
        arguments: [ProtectedAPIAction.createInternalTester, .addGroupTesters, .addTesterGroups])
    func enrollmentObservation(_ action: ProtectedAPIAction) async throws {
        let wire = ProtectedWire(action == .createInternalTester ? "internal_first" : "internal")
        let context = try await executor(wire, ProtectedPolicy()).prepare(projectID: "synthetic", input: input(action))
        let catalog = try OfficialAPICatalog.bundled()
        let plan = try APIMutationPlan.create(input: context.input, account: account, policyContext: .protectedOperation(context), at: date, builder: catalog.requestBuilder())
        for scenario in ["internal_first", "internal", "internal_other_id", "internal_member"] {
            await wire.change(scenario)
            let facts = try await OfficialMutationObservation.read(plan: plan, identity: account, transport: wire, catalog: catalog)
            let verified = scenario == "internal_member"
            #expect(facts["state"] == (verified ? "matched" : "unknown"))
            #expect(facts["invitationDeliveryVerified"] == false && facts["creationAttributionVerified"] == false)
            if verified { #expect(facts["testerIDs"] == ["tester-1"] && facts["appID"] == "app-1") }
            #expect(!(try CanonicalJSON.string(for: facts)).contains("@"))
        }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    @Test("neither enrollment direction accepts foreign, ambiguous, replaced or enrolled testers",
        arguments: [ProtectedAPIAction.addGroupTesters, .addTesterGroups],
        ["internal_first", "internal_foreign", "internal_ambiguous", "internal_other_id", "internal_member"])
    func unsafeMembership(_ action: ProtectedAPIAction, _ scenario: String) async throws {
        let wire = ProtectedWire(scenario)
        let error = await #expect(throws: OpsError.self) {
            _ = try await executor(wire, ProtectedPolicy()).prepare(projectID: "synthetic", input: input(action))
        }
        if scenario == "internal_member" {
            #expect(error?.message.contains("tester-1") == true && error?.message.contains("group-1") == true)
        }
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    @Test("internal group membership uses positive team/audience proofs", arguments: [ProtectedAPIAction.addGroupTesters, .addTesterGroups])
    func internalGroups(_ action: ProtectedAPIAction) async throws {
        let wire = ProtectedWire("internal"), policy = ProtectedPolicy()
        let context = try await executor(wire, policy).prepare(projectID: "synthetic", input: input(action))
        #expect(context.witnesses.keys.contains("scope:internal-group/group-1"))
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
    }
    @Test("group enrollment skips builds the listing proves ineligible and proves the rest", arguments: [
        (ProtectedAPIAction.addGroupTesters, "internal_mixed"), (.addTesterGroups, "internal_mixed"),
        (.addGroupTesters, "external_mixed"), (.addTesterGroups, "external_mixed")])
    func groupBuildFilter(_ action: ProtectedAPIAction, _ scenario: String) async throws {
        let wire = ProtectedWire(scenario), policy = ProtectedPolicy()
        let context = try await executor(wire, policy).prepare(projectID: "synthetic", input: input(action))
        #expect(context.witnesses.keys.contains("/v1/builds/build-1/buildBetaDetail") == (scenario == "external_mixed"))
        let paths = await wire.requests.map(\.path)
        #expect(paths.contains("/v1/builds/build-1/buildBetaDetail"))
        #expect(!paths.contains("/v1/builds/build-2") && !paths.contains("/v1/builds/build-3"))
    }
    @Test("registry holds, fact drift, stale enrollment proofs, absent policy ports and lost responses prevent dispatch or replay",
          arguments: ["hold", "drift", "no_port", "lost", "forged", "legacyEnrollment"])
    func applyGates(_ scenario: String) async throws {
        let legacy = scenario == "legacyEnrollment"
        let wire = ProtectedWire(legacy ? "internal" : "valid"), policy = ProtectedPolicy()
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let context = try await executor(wire, policy).prepare(projectID: "synthetic", input: input(legacy ? .addGroupTesters : .addBuildGroups))
        let sealed = ProtectedAPIPolicyContext(projectID: context.projectID,
            policySHA256: scenario == "forged" ? String(repeating: "f", count: 64) : context.policySHA256,
            appID: context.appID, bundleID: context.bundleID, action: context.action, input: context.input, parentID: nil,
            witnesses: legacy ? ["scope:internal-group/group-1": String(repeating: "0", count: 64)] : context.witnesses, at: date)
        let plan = try APIMutationPlan.create(input: context.input, account: account, policyContext: .protectedOperation(sealed), at: date, builder: builder)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
        let journal = try store.start(plan: plan, at: date), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "consent", confirmationText: "Grant exact synthetic group access",
            authorizedAt: formatter.string(from: date), expiresAt: formatter.string(from: date.addingTimeInterval(600)))
        if scenario == "hold" { await policy.hold() }
        if scenario == "drift" { await wire.change("expired") }
        if scenario == "lost" { await wire.change("lost") }
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, projectPolicy: scenario == "no_port" ? nil : policy, now: { date })
        let failure = await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        if legacy { #expect(failure?.message.contains("facts or project policy changed") == true) }
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        #expect(await wire.requests.filter { $0.method != "GET" }.count == (scenario == "lost" ? 1 : 0))
        #expect(try store.load(plan: plan).status == (scenario == "lost" ? "unknown" : "awaiting_authorization"))
    }
    @Test("documented pagination extracts only a same-resource cursor")
    func pagination() async throws {
        let wire = ProtectedWire("pagination"), policy = ProtectedPolicy()
        _ = try await executor(wire, policy).prepare(projectID: "synthetic", input: input(.deleteEmptyUpload))
        #expect(await wire.requests.contains { $0.preparedTarget?.query?.split(separator: "&").contains("cursor=next") == true })
    }
    @Test("concurrent draft creation is re-read before intent and blocks a duplicate POST")
    func draftRace() async throws {
        let wire = ProtectedWire(), policy = ProtectedPolicy(), catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let context = try await executor(wire, policy).prepare(projectID: "synthetic", input: input(.createDraftVersion))
        let plan = try APIMutationPlan.create(input: context.input, account: account, policyContext: .protectedOperation(context), at: date, builder: builder)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
        let journal = try store.start(plan: plan, at: date), formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "consent",
            confirmationText: "Create only the synthetic 1.1 draft", authorizedAt: formatter.string(from: date),
            expiresAt: formatter.string(from: date.addingTimeInterval(600)))
        await wire.change("race")
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, projectPolicy: policy, now: { date })
        await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
        #expect(try store.load(plan: plan).status == "awaiting_authorization")
        #expect(await wire.requests.allSatisfy { $0.method == "GET" })
        let facts = try await OfficialMutationObservation.read(plan: plan, identity: account, transport: wire, catalog: catalog)
        #expect(facts["resourceID"] == "version-1" && facts["state"] == "matched" && facts["creationAttributionVerified"] == false)
    }

}
