import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private struct IAPConfigurationWire: ASCTransporting {
    let input: APIOperationInput
    let resource: String
    var reads: [String: JSONValue]
    var partial: String?

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method == "POST" {
            #expect(request.path == "/v1/" + resource)
            let sent = try JSONDecoder().decode(JSONValue.self, from: #require(request.body))
            #expect(sent == input.body)
            let result: JSONValue = ["data": ["type": .string(resource), "id": "created"]]
            return .init(statusCode: 201, body: try CanonicalJSON.data(for: result))
        }
        #expect(request.method == "GET")
        var document = try #require(reads[request.path])
        if case .object(var fields) = document, case .array(let rows)? = fields["data"], fields["meta"] == nil {
            fields["meta"] = ["paging": ["total": .int(rows.count)]]
            document = .object(fields)
        }
        return .init(statusCode: request.path == partial ? 206 : 200, body: try CanonicalJSON.data(for: document))
    }
}

@Suite("App price schedules and In-App Purchase configuration", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil,
       "Requires the pinned external Apple schema"))
struct IAPConfigurationObservationTests {
    private let purchase: JSONValue = ["data": ["type": "inAppPurchases", "id": "product"]]
    private let base: JSONValue = ["data": ["type": "territories", "id": "USA"]]
    private let point: JSONValue = ["data": ["type": "inAppPurchasePricePoints", "id": "point"]]

    @Test("An app price schedule matches its app, base territory, retained IDs, inline price points and dates")
    func appPrices() async throws {
        let app: JSONValue = ["data": ["type": "apps", "id": "app-1"]]
        let appPoint: JSONValue = ["data": ["type": "appPricePoints", "id": "app-point"]]
        let dates: JSONValue = ["startDate": .null, "endDate": "2030-01-01"]
        let input = APIOperationInput(operationID: "appPriceSchedules_createInstance", body: [
            "data": ["type": "appPriceSchedules", "relationships": [
                "app": app, "baseTerritory": base, "manualPrices": ["data": [
                    ["type": "appPrices", "id": "retained"], ["type": "appPrices", "id": "${new-price}"]]]]],
            "included": [["type": "appPrices", "id": "${new-price}", "attributes": dates,
                "relationships": ["appPricePoint": appPoint]]],
        ])
        let parent = "/v1/apps/app-1/appPriceSchedule"
        let children = "/v1/appPriceSchedules/app-schedule/manualPrices"
        let schedule: JSONValue = ["data": ["type": "appPriceSchedules", "id": "app-schedule",
            "relationships": ["baseTerritory": base, "app": app]]]
        let prices: JSONValue = ["data": [
            ["type": "appPrices", "id": "assigned", "attributes": dates,
             "relationships": ["appPricePoint": appPoint, "territory": base]],
            ["type": "appPrices", "id": "retained", "attributes": ["startDate": "2030-01-02", "endDate": .null],
             "relationships": ["territory": base, "appPricePoint": ["data": ["type": "appPricePoints", "id": "other"]]]],
        ]]
        let wire = IAPConfigurationWire(input: input, resource: "appPriceSchedules", reads: [parent: schedule, children: prices])
        try await checkSchedule(wire, parent: parent, children: children, pointName: "appPricePoint")
    }

    @Test("An authorized In-App Purchase schedule matches the base territory, retained IDs, inline price points and dates")
    func manualPrices() async throws {
        let retained: JSONValue = ["type": "inAppPurchasePrices", "id": "retained"]
        let price: JSONValue = ["type": "inAppPurchasePrices", "id": "${new-price}"]
        let dates: JSONValue = ["startDate": "2030-01-01", "endDate": .null]
        let input = APIOperationInput(operationID: "inAppPurchasePriceSchedules_createInstance", body: [
            "data": ["type": "inAppPurchasePriceSchedules", "relationships": [
                "inAppPurchase": purchase, "baseTerritory": base, "manualPrices": ["data": [retained, price]]]],
            "included": [["type": "inAppPurchasePrices", "id": "${new-price}", "attributes": dates,
                "relationships": ["inAppPurchaseV2": purchase, "inAppPurchasePricePoint": point]]],
        ])
        let parent = "/v2/inAppPurchases/product/iapPriceSchedule"
        let children = "/v1/inAppPurchasePriceSchedules/schedule/manualPrices"
        let schedule: JSONValue = ["data": ["type": "inAppPurchasePriceSchedules", "id": "schedule",
            "relationships": ["baseTerritory": base]]]
        let prices: JSONValue = ["data": [
            ["type": "inAppPurchasePrices", "id": "assigned", "attributes": dates,
             "relationships": ["inAppPurchasePricePoint": point, "territory": base]],
            ["type": "inAppPurchasePrices", "id": "retained", "attributes": ["startDate": .null, "endDate": "2029-12-31"],
             "relationships": ["territory": base, "inAppPurchasePricePoint": ["data": ["type": "inAppPurchasePricePoints", "id": "old"]]]],
        ]]
        let wire = IAPConfigurationWire(input: input, resource: "inAppPurchasePriceSchedules", reads: [parent: schedule, children: prices])
        try await checkSchedule(wire, parent: parent, children: children, pointName: "inAppPurchasePricePoint")
    }

    private func checkSchedule(_ wire: IAPConfigurationWire, parent: String, children: String, pointName: String) async throws {
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "matched")
        let catalog = try OfficialAPICatalog.bundled().withLocalSpecification()
        var mismatches = [(parent, "/data/relationships/baseTerritory/data/id"),
            (children, "/data/0/relationships/\(pointName)/data/id"), (children, "/data/0/relationships/\(pointName)/data/type"),
            (children, "/data/0/attributes/startDate"), (children, "/data/0/attributes/endDate"), (children, "/data/1/id")]
        if wire.resource == "appPriceSchedules" { mismatches.append((parent, "/data/relationships/app/data/id")) }
        for (path, pointer) in mismatches {
            var changed = wire
            changed.reads[path] = try APIJSONPointer.replacing(in: #require(wire.reads[path]), at: pointer, with: "different")
            let match = try await IAPConfigurationObservation.matches(input: wire.input, transport: changed, catalog: catalog)
            #expect(!match, "\(pointer)")
        }
        var partial = wire
        partial.partial = children
        await #expect(throws: OpsError.self) {
            _ = try await IAPConfigurationObservation.matches(input: wire.input, transport: partial, catalog: catalog)
        }
    }

    @Test("Clearing an app price schedule requires a complete empty manual list under the same base territory")
    func clearSchedule() async throws {
        let app: JSONValue = ["data": ["type": "apps", "id": "app-1"]]
        let input = APIOperationInput(operationID: "appPriceSchedules_createInstance", body: [
            "data": ["type": "appPriceSchedules", "relationships": ["app": app, "baseTerritory": base, "manualPrices": ["data": []]]]])
        let schedule: JSONValue = ["data": ["type": "appPriceSchedules", "id": "schedule",
            "relationships": ["baseTerritory": base, "app": app]]]
        let path = "/v1/appPriceSchedules/schedule/manualPrices"
        var wire = IAPConfigurationWire(input: input, resource: "appPriceSchedules",
            reads: ["/v1/apps/app-1/appPriceSchedule": schedule, path: ["data": []]])
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched")
        wire.reads[path] = ["data": [], "meta": ["paging": ["total": 1]]]
        let catalog = try OfficialAPICatalog.bundled()
        await #expect(throws: OpsError.self) {
            _ = try await IAPConfigurationObservation.matches(input: input, transport: wire, catalog: catalog)
        }
    }

    @Test("Availability requires all and only the chosen territories and the same future-territory policy")
    func availability() async throws {
        let usa: JSONValue = ["type": "territories", "id": "USA"]
        let can: JSONValue = ["type": "territories", "id": "CAN"]
        let input = APIOperationInput(operationID: "inAppPurchaseAvailabilities_createInstance", body: [
            "data": ["type": "inAppPurchaseAvailabilities", "attributes": ["availableInNewTerritories": false],
                "relationships": ["inAppPurchase": purchase, "availableTerritories": ["data": [usa, can]]]],
        ])
        let parent = "/v2/inAppPurchases/product/inAppPurchaseAvailability"
        let children = "/v1/inAppPurchaseAvailabilities/availability/availableTerritories"
        let availability: JSONValue = ["data": ["type": "inAppPurchaseAvailabilities", "id": "availability",
            "attributes": ["availableInNewTerritories": false]]]
        let wire = IAPConfigurationWire(input: input, resource: "inAppPurchaseAvailabilities",
            reads: [parent: availability, children: ["data": [can, usa]]])
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched")
        let catalog = try OfficialAPICatalog.bundled().withLocalSpecification()
        var changed = wire
        changed.reads[parent] = try APIJSONPointer.replacing(in: availability, at: "/data/attributes/availableInNewTerritories", with: true)
        #expect(try await !IAPConfigurationObservation.matches(input: input, transport: changed, catalog: catalog))
        changed = wire
        changed.reads[children] = ["data": [usa, can, ["type": "territories", "id": "HKG"]]]
        #expect(try await !IAPConfigurationObservation.matches(input: input, transport: changed, catalog: catalog))
        changed = wire
        changed.partial = children
        await #expect(throws: OpsError.self) {
            _ = try await IAPConfigurationObservation.matches(input: input, transport: changed, catalog: catalog)
        }
    }
}
