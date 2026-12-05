import Foundation
import Testing
import PellarCore
import PellarASC
import PellarExecution

private enum CreativeFixture {
    static let date = Date(timeIntervalSince1970: 1_790_000_000)
    static let header = "PRODUCT_PAGE_HEADER_ASSET"
    static let search = "APP_STORE_SEARCH_RESULTS_ASSET"
    static func reference(limit: Int = 1) -> AssetLibraryReference {
        let types = [header, search]
        return .init(id: "ref", attributes: [
            "features": [["featureId": "APP_STORE_VERSIONS", "placementPolicies": .array(types.map { type in
                ["placementType": .string(type), "groupLimits": [["groupIds": ["DEFAULT_PROFILE"], "maxCount": .int(limit)]]]
            })]],
            "placementProfileGroups": [["placementProfileGroupId": "DEFAULT_PROFILE", "displayClassId": "DEFAULT", "platform": "ANY"]],
            "displayClasses": [["displayClassId": "DEFAULT"]],
            "placementTypes": .array(types.map { type in ["placementTypeId": .string(type), "acceptsAssetCategories": ["CREATIVE_ASSETS"],
                "specMappings": [["placementGroupId": "DEFAULT_PROFILE", "specs": ["creative-image"]]]] }),
            "imageSpecs": [["specId": "creative-image", "compatiblePlacementTypes": .array(types.map(JSONValue.string))]], "videoSpecs": []])
    }
    static let asset = AssetLibraryPlan.LibraryAsset(id: "search-image", mediaType: "IMAGE", fileName: "search.png", fileSize: 1234, category: "CREATIVE_ASSETS", specID: "creative-image")
    static func plan(independent: Bool, limit: Int = 1) throws -> AssetLibraryPlan {
        let target = AssetLibraryPlan.Target(id: "target", localizationID: "locale", locale: "en-US", placementType: search,
            placementGroup: "DEFAULT_PROFILE", displayClass: "DEFAULT", platform: "ANY",
            baseline: [.init(id: "header-placement", assetID: "header-image", mediaType: "IMAGE", placementType: header)],
            order: [.init(placementID: "header-placement"), .init(assetID: asset.id)], orderingPolicy: independent ? .independentSlots : nil)
        return try .create(.init(createdAt: ISO8601DateFormatter().string(from: date), appID: "app", libraryID: "library",
            reference: reference(limit: limit), files: [], targets: [target], assets: [asset]))
    }
    static func retentionPlan(limit: Int = 1) throws -> AssetLibraryPlan {
        let raw = try CanonicalJSON.string(for: reference(limit: limit))
            .replacingOccurrences(of: "APP_STORE_VERSIONS", with: "RETENTION_MESSAGING")
            .replacingOccurrences(of: header, with: "RETENTION_MESSAGE_ASSET")
        var object = try JSONDecoder().decode(AssetLibraryReference.self, from: Data(raw.utf8)).attributes
        if case .array(var features)? = object["features"], case .object(var feature) = features[0], case .array(let policies)? = feature["placementPolicies"] {
            feature["placementPolicies"] = .array([policies[0]]); features[0] = .object(feature); object["features"] = .array(features)
        }
        let target = AssetLibraryPlan.Target(id: "target", localizationID: "version", locale: "en-US", feature: "RETENTION_MESSAGING", placementType: "RETENTION_MESSAGE_ASSET",
            placementGroup: "DEFAULT_PROFILE", displayClass: "DEFAULT", platform: "ANY", baseline: [], order: [.init(assetID: asset.id)], orderingPolicy: .independentSlots)
        return try .create(.init(createdAt: ISO8601DateFormatter().string(from: date), appID: "app", libraryID: "library",
            reference: .init(id: "ref", attributes: object), files: [], targets: [target], assets: [asset]))
    }
    static func grant(_ plan: AssetLibraryPlan, _ journal: AssetLibraryJournal) throws -> AssetLibraryAuthorization {
        .init(planHash: plan.planHash, runID: journal.runID, entries: try [AssetLibraryAction.createPlacements, .orderPlacements].filter { action in plan.effects.contains { $0.action == action } }.map { action in
            .init(authorizationID: "synthetic-consent-" + action.rawValue, action: action, confirmationText: "Bind synthetic creative assets only.",
                authorizedAt: ISO8601DateFormatter().string(from: date), expiresAt: ISO8601DateFormatter().string(from: date.addingTimeInterval(600)),
                scopeSHA256: try AssetLibraryAuthorization.scope(plan: plan, action: action))
        })
    }
}
private actor CreativeBinary: BuildUploadBinaryTransporting {
    func upload(operation: ASCUploadOperation, bytes: Data) async throws -> BuildUploadBinaryResponse {
        throw OpsError(code: .internalError, message: "Creative reuse must not upload.")
    }
}
private actor CreativeWire: ASCTransporting {
    let plan: AssetLibraryPlan
    var requests: [ASCRequest] = []
    var created = false
    var drift = "none"
    init(_ plan: AssetLibraryPlan) { self.plan = plan }
    func change(_ value: String) { drift = value }
    static func link(_ type: String, _ id: String) -> JSONValue { ["data": ["type": .string(type), "id": .string(id)]] }
    func placement(_ id: String, _ asset: String, _ type: String) -> JSONValue {
        ["type": "appAssetLibraryPlacements", "id": .string(id),
         "attributes": ["mediaType": "IMAGE", "placementType": .string(type), "placementGroup": "DEFAULT_PROFILE", "state": "ACTIVE"],
         "relationships": ["image": Self.link("appAssetLibraryImages", asset), (plan.draft.targets[0].feature == "RETENTION_MESSAGING" ? "retentionMessageVersion" : "appStoreVersionLocalization"): Self.link(plan.draft.targets[0].feature == "RETENTION_MESSAGING" ? "retentionMessageVersions" : "appStoreVersionLocalizations", plan.draft.targets[0].localizationID)]]
    }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        var data: JSONValue
        switch (request.method, request.path) {
        case ("GET", "/v1/apps/app/assetLibrary"): data = ["type": "appAssetLibraries", "id": "library"]
        case ("GET", "/v1/appAssetLibraryRefData/ref"):
            data = ["type": "appAssetLibraryRefData", "id": "ref", "attributes": .object(drift == "reference" ? CreativeFixture.reference(limit: 2).attributes : plan.draft.reference.attributes)]
        case ("GET", "/v1/appAssetLibraryImages/search-image"):
            data = media()
        case ("GET", "/v1/appAssetLibraries/library/images"):
            data = [media()]
        case ("GET", "/v1/retentionMessageVersions/version"):
            data = ["type": "retentionMessageVersions", "id": "version", "attributes": ["state": drift == "parent" ? "APPROVED" : "PREPARE_FOR_SUBMISSION"], "relationships": ["retentionMessage": Self.link("retentionMessages", "message")]]
        case ("GET", "/v1/apps/app/retentionMessages"):
            data = [["type": "retentionMessages", "id": drift == "foreign" ? "other" : "message"]]
        case ("GET", "/v1/retentionMessageVersions/version/relationships/placement"):
            data = created ? ["type": "appAssetLibraryPlacements", "id": "search-placement"] : .null
        case ("GET", "/v1/appStoreVersionLocalizations/locale"):
            data = ["type": "appStoreVersionLocalizations", "id": "locale", "attributes": ["locale": "en-US"],
                    "relationships": ["appStoreVersion": Self.link("appStoreVersions", "version")]]
        case ("GET", "/v1/appStoreVersions/version"):
            data = ["type": "appStoreVersions", "id": "version", "attributes": ["appVersionState": drift == "parent" ? "READY_FOR_DISTRIBUTION" : "PREPARE_FOR_SUBMISSION"],
                    "relationships": ["app": Self.link("apps", "app")]]
        case ("GET", "/v1/appStoreVersionLocalizations/locale/placements"):
            var items = [placement("header-placement", "header-image", CreativeFixture.header)]
            if created { items.insert(placement("search-placement", drift == "identity" ? "wrong-image" : "search-image", CreativeFixture.search), at: 0) }
            if drift == "extra" { items.append(placement("extra-placement", "extra-image", CreativeFixture.header)) }
            data = .array(items)
            if drift == "incomplete" {
                return .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(["data": data,
                    "links": ["next": "https://api.appstoreconnect.apple.com/v1/appStoreVersionLocalizations/locale/placements?cursor=again"]])))
            }
        case ("POST", "/v1/appAssetLibraryPlacements"):
            if drift.hasPrefix("reject_create_"), let status = Int(drift.dropFirst("reject_create_".count)) {
                let code = status == 409 ? "ENTITY_ERROR.ATTRIBUTE.INVALID" : "SERVER_ERROR"
                let body = Data(#"{"errors":[{"status":"\#(status)","code":"\#(code)","detail":"PRIVATE_REFLECTED_VALUE","source":{"pointer":"/data/attributes/placementType"}}]}"#.utf8)
                return .init(statusCode: status, body: body)
            }
            created = true
            data = placement("search-placement", "search-image", plan.draft.targets[0].placementType)
        case ("GET", "/v1/appAssetLibraryPlacements/search-placement"):
            data = placement("search-placement", "search-image", plan.draft.targets[0].placementType)
        case ("POST", "/v1/appAssetLibraryPlacementOrderingRequests"):
            return .init(statusCode: 409, body: Data(#"{"errors":[{"status":"409","code":"ENTITY_ERROR.ATTRIBUTE.INVALID","detail":"PRIVATE_REFLECTED_VALUE","source":{"pointer":"/data/relationships/orderedPlacements"}}]}"#.utf8))
        default: throw OpsError(code: .internalError, message: "Unexpected synthetic route: " + request.path)
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: JSONValue.object(["data": data])))
    }
    private func media() -> JSONValue {
        ["type": "appAssetLibraryImages", "id": "search-image", "attributes": ["fileName": "search.png", "fileSize": 1234,
            "category": "CREATIVE_ASSETS", "specId": "creative-image", "state": "PREPARE_FOR_SUBMISSION"]]
    }
}

@Suite("Independent creative slots never imply a shared display sequence")
struct AssetLibraryCreativeOrderingTests {
    private func context(_ independent: Bool) throws -> (URL, AssetLibraryPlan, AssetLibraryJournalStore, CreativeWire, AssetLibraryExecution, AssetLibraryJournal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try AssetLibraryFiles.prepareDirectory(root)
        let plan = try CreativeFixture.plan(independent: independent), store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), wire = CreativeWire(plan)
        let execution = AssetLibraryExecution(client: .init(transport: wire), binaryTransport: CreativeBinary(), now: { CreativeFixture.date }, sleep: {})
        return (root, plan, store, wire, execution, try store.start(plan: plan, at: CreativeFixture.date))
    }
    private func historicalUnknown(plan: AssetLibraryPlan, store: AssetLibraryJournalStore, wire: CreativeWire,
        execution: AssetLibraryExecution, journal: AssetLibraryJournal) async throws -> AssetLibraryJournal {
        let all = try CreativeFixture.grant(plan, journal)
        let createOnly = AssetLibraryAuthorization(planHash: plan.planHash, runID: journal.runID,
            entries: all.entries.filter { $0.action == .createPlacements })
        let placed = try await execution.execute(plan: plan, store: store, authorization: createOnly, observeOnly: false)
        let effect = plan.effects.last!, attempt = UUID().uuidString.lowercased()
        let evidence: [String: JSONValue] = ["target_id": "target", "ordered_placement_ids": ["header-placement", "search-placement"],
            "authorization_id": "synthetic-old-consent", "authorization_sha256": .string(String(repeating: "a", count: 64))]
        let intent = try store.append(plan: plan, expectedHead: placed.head, at: CreativeFixture.date, kind: .intent,
            effectID: effect.id, attemptID: attempt, evidence: evidence)
        return try store.append(plan: plan, expectedHead: intent.head, at: CreativeFixture.date, kind: .unknown,
            effectID: effect.id, attemptID: attempt, evidence: ["target_id": "target", "ordered_placement_ids": ["header-placement", "search-placement"],
                "write_attempt_count": 1, "recovery": "observe_exact_recorded_ids_no_replay"])
    }
    @Test("retention image uses an app-owned editable version and singleton placement without ordering", arguments: ["valid", "parent", "foreign"])
    func retentionPlacement(_ fault: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try AssetLibraryFiles.prepareDirectory(root); defer { try? FileManager.default.removeItem(at: root) }
        let plan = try CreativeFixture.retentionPlan(), store = AssetLibraryJournalStore(url: root.appendingPathComponent("journal.jsonl")), wire = CreativeWire(plan)
        await wire.change(fault)
        let execution = AssetLibraryExecution(client: .init(transport: wire), binaryTransport: CreativeBinary(), now: { CreativeFixture.date }, sleep: {})
        let journal = try store.start(plan: plan, at: CreativeFixture.date), grant = try CreativeFixture.grant(plan, journal)
        if fault == "valid" {
            let result = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false)
            #expect(result.finished)
            let writes = await wire.requests.filter { $0.method != "GET" }
            #expect(writes.map(\.path) == ["/v1/appAssetLibraryPlacements"])
            let body = try #require(writes.first?.body)
            let text = String(decoding: body, as: UTF8.self)
            #expect(text.contains("retentionMessageVersion") && !text.contains("appStoreVersionLocalization"))
        } else {
            await #expect(throws: OpsError.self) { try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
            #expect(await wire.requests.allSatisfy { $0.method == "GET" })
        }
        #expect(throws: OpsError.self) { try CreativeFixture.retentionPlan(limit: 2) }
    }
    @Test("safe material diagnostics stay in live output and ambiguous journal entries", arguments: [409, 503])
    func diagnostics(_ status: Int) async throws {
        let (root, plan, store, wire, execution, journal) = try context(true)
        defer { try? FileManager.default.removeItem(at: root) }
        await wire.change("reject_create_\(status)")
        let code = status == 409 ? "ENTITY_ERROR.ATTRIBUTE.INVALID" : "SERVER_ERROR"
        do {
            _ = try await execution.execute(plan: plan, store: store, authorization: CreativeFixture.grant(plan, journal), observeOnly: false)
            Issue.record("Expected a material error")
        } catch let error as OpsError {
            let details = try #require(error.details)
            let text = try CanonicalJSON.string(for: details)
            #expect(details["httpStatus"] == .int(status))
            #expect(text.contains(code) && text.contains("/data/attributes/placementType"))
            #expect(!text.contains("PRIVATE_REFLECTED_VALUE"))
        }
        let event = try #require(store.load(plan: plan).events.last)
        let text = try CanonicalJSON.string(for: event.evidence)
        if status == 409 {
            #expect(event.kind == .abortedNoWrite && event.evidence["http_status"] == .int(status))
            #expect(event.evidence["ascDiagnostics"] == nil)
        } else {
            #expect(event.kind == .unknown && event.evidence["httpStatus"] == .int(status))
            #expect(text.contains(code) && text.contains("/data/attributes/placementType"))
        }
        #expect(!text.contains("PRIVATE_REFLECTED_VALUE"))
    }
    @Test("new singleton plans place and verify exact membership without an ordering POST")
    func newPlan() async throws {
        let (root, plan, store, wire, execution, journal) = try context(true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(plan.effects.map(\.action) == [.createPlacements])
        let result = try await execution.execute(plan: plan, store: store, authorization: CreativeFixture.grant(plan, journal), observeOnly: false)
        #expect(result.finished && result.status(plan: plan) == "complete")
        #expect(await wire.requests.filter { $0.method != "GET" }.map(\.path) == ["/v1/appAssetLibraryPlacements"])
    }
    @Test("undispatched legacy singleton ordering stops before intent or POST")
    func legacyNeverDispatchesAgain() async throws {
        let (root, plan, store, wire, execution, journal) = try context(false)
        defer { try? FileManager.default.removeItem(at: root) }
        let grant = try CreativeFixture.grant(plan, journal)
        let createOnly = AssetLibraryAuthorization(planHash: plan.planHash, runID: journal.runID, entries: grant.entries.filter { $0.action == .createPlacements })
        let placed = try await execution.execute(plan: plan, store: store, authorization: createOnly, observeOnly: false)
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: grant, observeOnly: false) }
        #expect(try store.load(plan: plan).head == placed.head)
        #expect(await wire.requests.filter { $0.path == "/v1/appAssetLibraryPlacementOrderingRequests" }.isEmpty)
    }
    @Test("the no-order policy is refused if the reference permits more than one asset")
    func notSingleton() {
        #expect(throws: OpsError.self) { _ = try CreativeFixture.plan(independent: true, limit: 2) }
    }
    @Test("legacy unknown resolves only membership, preserves every old byte and never claims ordering success")
    func legacyRecovery() async throws {
        let (root, plan, store, wire, execution, journal) = try context(false)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await historicalUnknown(plan: plan, store: store, wire: wire, execution: execution, journal: journal)
        let before = try Data(contentsOf: store.url), old = try store.load(plan: plan)
        #expect(old.status(plan: plan) == "unknown")
        let writes = await wire.requests.filter { $0.method != "GET" }.count
        let resolved = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(resolved.status(plan: plan) == "complete_with_non_applicable_ordering")
        #expect(resolved.orderingResolutions.count == 1 && resolved.completed(plan.effects.last!.id) == nil)
        #expect(resolved.orderingResolutions[0].evidence["ordering_request_success_verified"] == false)
        #expect(try Data(contentsOf: store.url).starts(with: before))
        #expect(await wire.requests.filter { $0.method != "GET" }.count == writes)
        let again = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true)
        #expect(again.head == resolved.head)
    }
    @Test("journal resolution rejects forged success, changed scope, changed reference or missing member proof", arguments: ["success", "scope", "reference", "members"])
    func forgedResolution(_ fault: String) async throws {
        let (root, plan, store, wire, execution, journal) = try context(false)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try await historicalUnknown(plan: plan, store: store, wire: wire, execution: execution, journal: journal)
        let effect = plan.effects.last!
        var proof: [String: JSONValue] = ["reason": "independent_single_asset_slots", "observation": "membership_matched", "target_id": "target",
            "ordered_placement_ids": ["header-placement", "search-placement"], "observed_placement_ids": ["search-placement", "header-placement"],
            "reference_sha256": .string(try CanonicalJSON.sha256(of: plan.draft.reference)), "processing_observation": "ready",
            "ordering_request_success_verified": false, "recovery_write_attempt_count": 0,
            "observed_at": .string(ISO8601DateFormatter().string(from: CreativeFixture.date))]
        switch fault {
        case "success": proof["ordering_request_success_verified"] = true
        case "scope": proof["ordered_placement_ids"] = ["other-placement", "search-placement"]
        case "reference": proof["reference_sha256"] = .string(String(repeating: "b", count: 64))
        default: proof["observed_placement_ids"] = ["header-placement", "header-placement"]
        }
        #expect(throws: OpsError.self) {
            _ = try store.append(plan: plan, expectedHead: old.head, at: CreativeFixture.date, kind: .orderingNotApplicable,
                effectID: effect.id, attemptID: old.intent(effect.id)!.attemptID, evidence: proof)
        }
        #expect(try store.load(plan: plan).head == old.head)
    }
    @Test("changed, extra, unreadable, noneditable or reference-drifted placements cannot close an old unknown", arguments: ["identity", "extra", "incomplete", "parent", "reference"])
    func recoveryGuards(_ drift: String) async throws {
        let (root, plan, store, wire, execution, journal) = try context(false)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await historicalUnknown(plan: plan, store: store, wire: wire, execution: execution, journal: journal)
        let before = try store.load(plan: plan).head, writes = await wire.requests.filter { $0.method != "GET" }.count
        await wire.change(drift)
        await #expect(throws: OpsError.self) { _ = try await execution.execute(plan: plan, store: store, authorization: nil, observeOnly: true) }
        #expect(try store.load(plan: plan).head == before)
        #expect(await wire.requests.filter { $0.method != "GET" }.count == writes)
    }
}
