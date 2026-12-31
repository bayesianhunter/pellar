import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private struct AvailabilityWire: ASCTransporting {
    let method: String
    let path: String
    let body: JSONValue
    var extraTerritory = false
    var future = false
    var duplicatePlan = false
    var omitPageEvidence = false

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method != "GET" {
            #expect(request.method == method && request.path == path)
            let sent = try JSONDecoder().decode(JSONValue.self, from: #require(request.body))
            #expect(sent == body)
            return .init(statusCode: method == "POST" ? 201 : 204)
        }
        let plan: JSONValue = ["type": "subscriptionPlanAvailabilities", "id": "plan",
            "attributes": ["planType": "UPFRONT", "availableInNewTerritories": .bool(future)]]
        let rows: JSONValue
        switch request.path {
        case "/v1/subscriptions/sub/planAvailabilities":
            rows = duplicatePlan ? [plan, ["type": "subscriptionPlanAvailabilities", "id": "another",
                "attributes": ["planType": "UPFRONT"]]] : [plan]
        case "/v1/subscriptionPlanAvailabilities/plan": rows = plan
        case "/v1/subscriptions/sub/subscriptionAvailability":
            rows = ["type": "subscriptionAvailabilities", "id": "legacy", "attributes": ["availableInNewTerritories": .bool(future)]]
        case "/v1/subscriptionPlanAvailabilities/plan/availableTerritories",
             "/v1/subscriptionAvailabilities/legacy/availableTerritories":
            if body["data"] == [] { rows = []; break }
            let ids = extraTerritory ? ["CAN", "USA", "GBR"] : ["CAN", "USA"]
            rows = .array(ids.map { ["type": "territories", "id": .string($0)] })
        default: throw OpsError(code: .internalError, message: "Unexpected availability read.")
        }
        var document: [String: JSONValue] = ["data": rows]
        if !omitPageEvidence {
            document["links"] = ["self": .string("https://api.appstoreconnect.apple.com" + request.path)]
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: document))
    }
}

@Suite("Subscription markets", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil,
    "Requires the pinned external Apple schema"))
struct SubscriptionAvailabilityObservationTests {
    @Test("An empty territory replacement needs positive proof of an empty collection")
    func clearMarkets() async throws {
        let body: JSONValue = ["data": []]
        let input = APIOperationInput(operationID: ProductConfiguration.replaceTerritories.rawValue, path: ["id": "plan"], body: body)
        let path = "/v1/subscriptionPlanAvailabilities/plan/relationships/availableTerritories"
        let complete = AvailabilityWire(method: "PATCH", path: path, body: body)
        #expect(try await applyProductConfiguration(input, transport: complete)["state"] == "matched")
        let unproven = AvailabilityWire(method: "PATCH", path: path, body: body, omitPageEvidence: true)
        await #expect(throws: OpsError.self) { _ = try await applyProductConfiguration(input, transport: unproven) }
    }

    @Test("The complete market set and requested future-market policy must match the exact plan", arguments: [
        ProductConfiguration.planAvailability, .legacyAvailability, .updatePlanAvailability, .replaceTerritories,
    ])
    func markets(_ operation: ProductConfiguration) async throws {
        let territories: JSONValue = [["type": "territories", "id": "USA"], ["type": "territories", "id": "CAN"]]
        let resource = operation == .legacyAvailability ? "subscriptionAvailabilities" : "subscriptionPlanAvailabilities"
        var attributes: [String: JSONValue] = ["availableInNewTerritories": false]
        var relationships: [String: JSONValue] = ["availableTerritories": ["data": territories]]
        let create = operation == .planAvailability || operation == .legacyAvailability
        if create { relationships["subscription"] = ["data": ["type": "subscriptions", "id": "sub"]] }
        if operation == .planAvailability { attributes["planType"] = "UPFRONT" }
        var data: [String: JSONValue] = ["type": .string(resource), "attributes": .object(attributes), "relationships": .object(relationships)]
        if !create { data["id"] = "plan" }
        let replace = operation == .replaceTerritories
        let body: JSONValue = ["data": replace ? territories : .object(data)]
        let input = APIOperationInput(operationID: operation.rawValue, path: create ? [:] : ["id": "plan"], body: body)
        let path = "/v1/" + resource + (create ? "" : "/plan") + (replace ? "/relationships/availableTerritories" : "")
        var wire = AvailabilityWire(method: create ? "POST" : "PATCH", path: path, body: body)
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched")
        let unproven = AvailabilityWire(method: wire.method, path: path, body: body, omitPageEvidence: true)
        await #expect(throws: OpsError.self) { _ = try await applyProductConfiguration(input, transport: unproven) }
        func mismatches(_ response: AvailabilityWire) async throws -> Bool {
            let reader = try ProtectedAPIReader(transport: response, catalog: .bundled(), requirePageEvidence: true)
            return try await !reader.matchesSubscriptionAvailability(operation, input: input)
        }
        wire.extraTerritory = true
        #expect(try await mismatches(wire))
        if !replace {
            wire.extraTerritory = false
            wire.future = true
            #expect(try await mismatches(wire))
        }
        if operation == .planAvailability {
            wire.future = false
            wire.duplicatePlan = true
            #expect(try await mismatches(wire))
        }
    }
}
