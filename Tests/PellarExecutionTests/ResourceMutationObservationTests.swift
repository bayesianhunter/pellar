import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private actor ResourceWire: ASCTransporting {
    let rows: [String: JSONValue]
    let wrongReceipt: Bool
    var calls: [String] = []

    init(_ rows: [String: JSONValue], wrongReceipt: Bool = false) {
        self.rows = rows
        self.wrongReceipt = wrongReceipt
    }

    func send(_ request: ASCRequest) throws -> ASCResponse {
        calls.append(request.method + " " + request.path)
        if request.method == "GET" {
            guard let value = rows[request.path] else { throw URLError(.badURL) }
            if value == .null {
                return .init(statusCode: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND"}]}"#.utf8))
            }
            return try configurationReadResponse(value)
        }
        if request.method == "POST" {
            let type: JSONValue = wrongReceipt ? "apps" : .string(String(request.path.split(separator: "/").last ?? ""))
            return .init(statusCode: 201, body: try CanonicalJSON.data(for: ["data": ["type": type, "id": "new-id"]]))
        }
        return .init(statusCode: 204)
    }
}

@Suite("Exact operation resource evidence",
       .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct ResourceMutationObservationTests {
    private let identity = APICredentialIdentity.individual(keyID: "SYNTHKEY01")
    private let group: JSONValue = ["type": "subscriptionGroups", "id": "new-id", "attributes": ["referenceName": "Synthetic"]]

    private func dispatch(_ input: APIOperationInput, parent: String? = nil, wire: ResourceWire,
                          after: ResourceWire? = nil) async throws -> Bool {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let readback = try #require(try APIMutationReadback.resolve(input, catalog: catalog, parentID: parent))
        let plan = try APIMutationPlan.create(input: input, account: identity, at: Date(), builder: builder, readback: readback)
        let url = directory.appendingPathComponent("plan.json")
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: plan), to: url.path)
        #expect(try APIMutationFiles.readPlan(at: url, builder: builder) == plan)
        let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
        let run = try store.start(plan: plan, at: Date())
        let formatter = ISO8601DateFormatter()
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: run.runID, authorizationID: "synthetic",
            confirmationText: "Apply one synthetic change", authorizedAt: formatter.string(from: Date().addingTimeInterval(-2)),
            expiresAt: formatter.string(from: Date().addingTimeInterval(600)))
        let executor = OfficialAPIMutationExecution(transport: wire, identity: identity, catalog: catalog)
        _ = try await executor.apply(plan: plan, authorization: grant, store: store)
        let receipt = try store.load(plan: plan)
        let facts = try await OfficialMutationObservation.read(plan: plan, identity: identity, transport: after ?? wire,
            catalog: catalog, createdID: receipt.createdResourceID)
        let final = try store.recordObservation(plan: plan, journal: receipt, facts: facts, at: Date())
        return final.businessReadbackVerified
    }

    @Test("A new group needs a typed receipt, exact fields and the original app relationship",
          arguments: ["ok", "other-app", "wrong-type", "stale"])
    func createGroup(scenario: String) async throws {
        let input = APIOperationInput(operationID: "subscriptionGroups_createInstance", body: [
            "data": ["type": "subscriptionGroups", "attributes": ["referenceName": "Synthetic"],
                     "relationships": ["app": ["data": ["type": "apps", "id": "app-1"]]]]])
        let rows: JSONValue = scenario == "other-app" ? [] : .array([group])
        let wire = ResourceWire(["/v1/apps/app-1/subscriptionGroups": rows,
                                 "/v1/subscriptionGroups/new-id": scenario == "stale" ? ["type": "subscriptionGroups", "id": "new-id"] : group],
                                wrongReceipt: scenario == "wrong-type")
        let verified = try await dispatch(input, wire: wire)
        #expect(verified == (scenario == "ok"))
        if scenario == "wrong-type" { #expect(await wire.calls.count == 1) }
    }

    @Test("Every parent-only operation requires a safe sealed parent for automatic verification",
          arguments: ["bundleIdCapabilities_updateInstance", "bundleIdCapabilities_deleteInstance",
                      "subscriptionIntroductoryOffers_updateInstance", "subscriptionIntroductoryOffers_deleteInstance",
                      "subscriptionPrices_deleteInstance", "territoryAvailabilities_updateInstance", "endAppAvailabilityPreOrders_createInstance"])
    func childRoute(id: String) throws {
        let catalog = try OfficialAPICatalog.bundled(), input = APIOperationInput(operationID: id)
        let route = try #require(try APIMutationReadback.resolve(input, catalog: catalog, parentID: "parent"))
        #expect(route.needsParent && route.parentID == "parent")
        #expect(throws: OpsError.self) { try APIMutationReadback.resolve(input, catalog: catalog, parentID: "../wrong") }
    }

    @Test("The wrong parent prevents dispatch even if the child would appear absent")
    func beforeDeletion() async throws {
        let path = "/v1/subscriptions/sub/prices"
        let input = APIOperationInput(operationID: "subscriptionPrices_deleteInstance", path: ["id": "item"])
        let empty = ResourceWire([path: []])
        await #expect(throws: OpsError.self) { _ = try await dispatch(input, parent: "sub", wire: empty) }
        #expect(await empty.calls == ["GET " + path])
        let before = ResourceWire([path: [["type": "subscriptionPrices", "id": "item"]]])
        #expect(try await dispatch(input, parent: "sub", wire: before, after: empty))
        #expect(await before.calls == ["GET " + path, "DELETE /v1/subscriptionPrices/item"])
        #expect(try await !dispatch(input, parent: "sub", wire: before))
    }

    @Test("Ordered screenshot replacements cannot be proven by a sorted set")
    func order() async throws {
        let a: JSONValue = ["type": "appScreenshots", "id": "a"]
        let b: JSONValue = ["type": "appScreenshots", "id": "b"]
        let input = APIOperationInput(operationID: "appScreenshotSets_appScreenshots_replaceToManyRelationship",
            path: ["id": "set"], body: ["data": [b, a]])
        let path = "/v1/appScreenshotSets/set/relationships/appScreenshots"
        #expect(try await dispatch(input, wire: ResourceWire([path: [b, a]])))
        #expect(try await !dispatch(input, wire: ResourceWire([path: [a, b]])))
    }

    @Test("An unobservable notification is never promoted to a resource match")
    func notification() throws {
        let route = try #require(try APIMutationReadback.resolve(.init(operationID: "buildBetaNotifications_createInstance"), catalog: .bundled()))
        #expect(route.kind == .responseOnly && route.path == nil)
    }

    @Test("Publishing an accessibility declaration requires PUBLISHED and all edited attributes",
          arguments: ["published", "draft", "replaced", "other-setting", "echo"])
    func publish(_ scenario: String) async throws {
        let input = APIOperationInput(operationID: "accessibilityDeclarations_updateInstance", path: ["id": "declaration"], body: [
            "data": ["type": "accessibilityDeclarations", "id": "declaration", "attributes": ["publish": true, "supportsVoiceover": true]]])
        var attrs: [String: JSONValue] = ["supportsVoiceover": .bool(scenario != "other-setting")]
        if scenario == "echo" { attrs["publish"] = true }
        else { attrs["state"] = scenario == "draft" ? "DRAFT" : scenario == "replaced" ? "REPLACED" : "PUBLISHED" }
        let wire = ResourceWire(["/v1/accessibilityDeclarations/declaration": [
            "type": "accessibilityDeclarations", "id": "declaration", "attributes": .object(attrs)]])
        #expect(try await dispatch(input, wire: wire) == (scenario == "published"))
    }

    @Test("Nomination actions require the requested state and reject conflicting flags",
          arguments: ["submit", "archive", "wrong-state", "conflict"])
    func nominationAction(_ scenario: String) async throws {
        var attrs: [String: JSONValue] = [:]
        if scenario != "archive" { attrs["submitted"] = true }
        if scenario == "archive" || scenario == "conflict" { attrs["archived"] = true }
        let input = APIOperationInput(operationID: "nominations_updateInstance", path: ["id": "nomination"], body: [
            "data": ["type": "nominations", "id": "nomination", "attributes": .object(attrs)]])
        let wire = ResourceWire(["/v1/nominations/nomination": ["type": "nominations", "id": "nomination",
            "attributes": ["state": scenario == "submit" ? "SUBMITTED" : "ARCHIVED"]]])
        #expect(try await dispatch(input, wire: wire) == (scenario == "submit" || scenario == "archive"))
        if scenario == "conflict" { #expect(await wire.calls == ["PATCH /v1/nominations/nomination"]) }
    }

    @Test("Creating a draft nomination needs the complete related app set and a draft state",
          arguments: ["ok", "partial", "other-app", "submitted"])
    func nominationCreation(_ scenario: String) async throws {
        var attrs: [String: JSONValue] = ["name": "Nomination", "type": "APP_LAUNCH", "description": "Test",
            "publishStartDate": "2027-01-01T00:00:00Z", "submitted": false]
        let input = APIOperationInput(operationID: "nominations_createInstance", body: ["data": ["type": "nominations",
            "attributes": .object(attrs), "relationships": ["relatedApps": ["data": [["type": "apps", "id": "app"]]]]]])
        attrs.removeValue(forKey: "submitted")
        attrs["state"] = scenario == "submitted" ? "SUBMITTED" : "DRAFT"
        let links: JSONValue = ["data": [["type": "apps", "id": scenario == "other-app" ? "other" : "app"]],
                                "meta": ["paging": ["limit": 50, "total": scenario == "partial" ? 2 : 1]]]
        let wire = ResourceWire(["/v1/nominations/new-id": ["type": "nominations", "id": "new-id", "attributes": .object(attrs),
            "relationships": ["relatedApps": links]]])
        #expect(try await dispatch(input, wire: wire) == (scenario == "ok"))
    }

    @Test("Capability updates accept expanded labels and disabled options only under the selected bundle",
          arguments: ["ok", "extra-enabled", "disabled", "other-type", "other-id"])
    func capabilityUpdate(_ scenario: String) async throws {
        let path = "/v1/bundleIds/bundle/bundleIdCapabilities"
        let input = APIOperationInput(operationID: "bundleIdCapabilities_updateInstance", path: ["id": "cap"], body: [
            "data": ["type": "bundleIdCapabilities", "id": "cap", "attributes": ["capabilityType": "ICLOUD",
                "settings": [["key": "ICLOUD_VERSION", "options": [["key": "XCODE_6", "enabled": true]]]]]]])
        let before = ResourceWire([path: [["type": "bundleIdCapabilities", "id": "cap"]]])
        let options: JSONValue = [["key": "XCODE_5", "enabled": .bool(scenario == "extra-enabled")],
                                  ["key": "XCODE_6", "enabled": .bool(scenario != "disabled")]]
        let row: JSONValue = ["type": "bundleIdCapabilities", "id": scenario == "other-id" ? "other" : "cap",
            "attributes": ["capabilityType": scenario == "other-type" ? "APPLE_PAY" : "ICLOUD",
                "settings": [["key": "ICLOUD_VERSION", "name": "Version", "options": options]]]]
        let verified = try await dispatch(input, parent: "bundle", wire: before, after: ResourceWire([path: [row]]))
        #expect(verified == (scenario == "ok"))
        #expect(await before.calls == ["GET " + path, "PATCH /v1/bundleIdCapabilities/cap"])
    }
}
