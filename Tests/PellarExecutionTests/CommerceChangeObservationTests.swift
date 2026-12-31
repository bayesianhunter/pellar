import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private struct CommerceWire: ASCTransporting {
    let input: APIOperationInput
    let write: String
    let reads: [String: JSONValue]
    var omitPaging = false

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method == "GET" {
            let resource = try #require(reads[request.path])
            if resource == .null {
                return .init(statusCode: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND"}]}"#.utf8))
            }
            if omitPaging {
                return .init(statusCode: 200, body: try CanonicalJSON.data(for: ["data": resource]))
            }
            return try configurationReadResponse(resource)
        }
        #expect(request.method + " " + request.path == write)
        let body = try request.body.map { try CanonicalJSON.value(from: $0) }
        #expect(body == input.body)
        if request.method == "DELETE" { return .init(statusCode: 204) }
        let type = try #require(input.body?["data"]?["type"])
        let document: JSONValue = ["data": ["type": type, "id": "item"]]
        return .init(statusCode: request.method == "POST" ? 201 : 200, body: try CanonicalJSON.data(for: document))
    }
}

@Suite("App availability and subscription offer readback",
    .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct CommerceChangeObservationTests {
    private func apply(_ input: APIOperationInput, _ write: String, _ reads: [String: JSONValue] = [:], matched: Bool = true) async throws {
        let wire = CommerceWire(input: input, write: write, reads: reads)
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == (matched ? "matched" : "unknown"))
        if !matched { #expect(facts["reason"] != nil) }
    }

    private func matches(_ input: APIOperationInput, _ reads: [String: JSONValue]) async throws -> Bool {
        let wire = CommerceWire(input: input, write: "", reads: reads)
        let reader = try ProtectedAPIReader(transport: wire, catalog: .bundled(), requirePageEvidence: true)
        return try await keyAuthorizedMatches(input, reader: reader, createdID: "item")
    }

    @Test("Requests lacking a parent and direct lookup stay unverified after HTTP success")
    func manualVerification() async throws {
        for type in ["subscriptionPrices", "subscriptionIntroductoryOffers"] {
            try await apply(.init(operationID: type + "_deleteInstance", path: ["id": "item"]), "DELETE /v1/" + type + "/item", matched: false)
        }
        let intro = APIOperationInput(operationID: "subscriptionIntroductoryOffers_updateInstance", path: ["id": "item"],
            body: ["data": ["type": "subscriptionIntroductoryOffers", "id": "item", "attributes": ["endDate": "2027-05-01"]]])
        try await apply(intro, "PATCH /v1/subscriptionIntroductoryOffers/item", matched: false)
        let market = APIOperationInput(operationID: "territoryAvailabilities_updateInstance", path: ["id": "item"],
            body: ["data": ["type": "territoryAvailabilities", "id": "item", "attributes": ["available": true]]])
        try await apply(market, "PATCH /v1/territoryAvailabilities/item", matched: false)
        let end = APIOperationInput(operationID: "endAppAvailabilityPreOrders_createInstance", body: ["data": [
            "type": "endAppAvailabilityPreOrders", "relationships": ["territoryAvailabilities": ["data": [
                ["type": "territoryAvailabilities", "id": "market"]]]]]])
        try await apply(end, "POST /v1/endAppAvailabilityPreOrders", matched: false)
    }

    @Test("Every removed ID must be absent from the subscription relationship", arguments: ["prices", "introductoryOffers"])
    func removed(_ relationship: String) async throws {
        let type: JSONValue = relationship == "prices" ? "subscriptionPrices" : "subscriptionIntroductoryOffers"
        let path = "/v1/subscriptions/sub/relationships/" + relationship
        let input = APIOperationInput(operationID: "subscriptions_" + relationship + "_deleteToManyRelationship", path: ["id": "sub"],
            body: ["data": [["type": type, "id": "first"], ["type": type, "id": "second"]]])
        try await apply(input, "DELETE " + path, [path: [["type": type, "id": "other"]]])
        #expect(try await !matches(input, [path: [["type": type, "id": "second"]]]))
        // An ID Apple can never return is absent from every list, which proves nothing.
        let unresolved = APIOperationInput(operationID: input.operationID, path: input.path, body: ["data": [["type": type, "id": "${price}"]]])
        #expect(try await !matches(unresolved, [path: []]))
        let wire = CommerceWire(input: input, write: "", reads: [path: []], omitPaging: true)
        let reader = try ProtectedAPIReader(transport: wire, catalog: .bundled(), requirePageEvidence: true)
        await #expect(throws: OpsError.self) {
            _ = try await keyAuthorizedMatches(input, reader: reader, createdID: nil)
        }
    }

    @Test("An offer that can still be read does not count as deleted", arguments: ["subscriptionPromotionalOffers", "winBackOffers"])
    func deleted(_ type: String) async throws {
        let input = APIOperationInput(operationID: type + "_deleteInstance", path: ["id": "item"])
        let path = "/v1/" + type + "/item"
        try await apply(input, "DELETE " + path, [path: .null])
        #expect(try await !matches(input, [path: ["type": .string(type), "id": "item"]]))
    }

    @Test("App availability checks the exact storefront settings and future territory policy")
    func availability() async throws {
        let attributes: JSONValue = ["availableInNewTerritories": false]
        let terms: JSONValue = ["available": true, "preOrderEnabled": true, "releaseDate": "2027-03-01"]
        let market: JSONValue = ["territory": ["data": ["type": "territories", "id": "USA"]]]
        let input = APIOperationInput(operationID: "appAvailabilitiesV2_createInstance", body: [
            "data": ["type": "appAvailabilities", "attributes": attributes, "relationships": [
                "app": ["data": ["type": "apps", "id": "app"]],
                "territoryAvailabilities": ["data": [["type": "territoryAvailabilities", "id": "${market}"]]]]],
            "included": [["type": "territoryAvailabilities", "id": "${market}", "attributes": terms, "relationships": market]]])
        let listing = "/v1/apps/app/appAvailabilityV2", regions = "/v2/appAvailabilities/item/territoryAvailabilities"
        let row: JSONValue = ["type": "territoryAvailabilities", "id": "market", "attributes": terms, "relationships": market]
        var reads: [String: JSONValue] = [listing: ["type": "appAvailabilities", "id": "item", "attributes": attributes], regions: [row]]
        try await apply(input, "POST /v2/appAvailabilities", reads)
        reads[regions] = [try APIJSONPointer.replacing(in: row, at: "/attributes/preOrderEnabled", with: false)]
        #expect(try await !matches(input, reads))
        reads[regions] = [row]
        reads[listing] = ["type": "appAvailabilities", "id": "item", "attributes": ["availableInNewTerritories": true]]
        #expect(try await !matches(input, reads))
    }

    @Test("Promotional offer terms and complete prices survive creation and replacement", arguments: [true, false])
    func promotional(create: Bool) async throws {
        let attributes: JSONValue = ["name": "Season", "offerCode": "season", "duration": "ONE_MONTH",
            "numberOfPeriods": 1, "offerMode": "PAY_UP_FRONT", "targetSubscriptionPlanType": "UPFRONT"]
        let terms: JSONValue = ["territory": ["data": ["type": "territories", "id": "USA"]],
            "subscriptionPricePoint": ["data": ["type": "subscriptionPricePoints", "id": "point"]]]
        let prices: JSONValue = ["data": [["type": "subscriptionPromotionalOfferPrices", "id": "${price}"]]]
        let data: JSONValue = create ? ["type": "subscriptionPromotionalOffers", "attributes": attributes,
            "relationships": ["subscription": ["data": ["type": "subscriptions", "id": "sub"]], "prices": prices]]
            : ["type": "subscriptionPromotionalOffers", "id": "item", "relationships": ["prices": prices]]
        let input = APIOperationInput(operationID: create ? "subscriptionPromotionalOffers_createInstance" : "subscriptionPromotionalOffers_updateInstance",
            path: create ? [:] : ["id": "item"], body: ["data": data, "included": [
                ["type": "subscriptionPromotionalOfferPrices", "id": "${price}", "relationships": terms]]])
        let offer: JSONValue = ["type": "subscriptionPromotionalOffers", "id": "item", "attributes": attributes]
        let listing = "/v1/subscriptionPromotionalOffers/item/prices"
        let row: JSONValue = ["type": "subscriptionPromotionalOfferPrices", "id": "price", "relationships": terms]
        var reads: [String: JSONValue] = [listing: [row]]
        if create {
            reads["/v1/subscriptions/sub/promotionalOffers"] = [offer]
            let ambiguous = try APIJSONPointer.replacing(in: #require(input.body), at: "/data/attributes/targetSubscriptionPlanType", with: .null)
            try await apply(.init(operationID: input.operationID, body: ambiguous), "POST /v1/subscriptionPromotionalOffers", matched: false)
        }
        else { reads["/v1/subscriptionPromotionalOffers/item"] = offer }
        try await apply(input, create ? "POST /v1/subscriptionPromotionalOffers" : "PATCH /v1/subscriptionPromotionalOffers/item", reads)
        reads[listing] = [try APIJSONPointer.replacing(in: row, at: "/relationships/subscriptionPricePoint/data/id", with: "other")]
        #expect(try await !matches(input, reads))
    }

    @Test("A free promotion needs the original subscription, exact territory and an explicit null price point")
    func freePromotion() async throws {
        let attributes: JSONValue = ["name": "Season", "offerCode": "season", "duration": "ONE_WEEK",
            "numberOfPeriods": 1, "offerMode": "FREE_TRIAL", "targetSubscriptionPlanType": "UPFRONT"]
        let price: JSONValue = ["type": "subscriptionPromotionalOfferPrices", "id": "${price}"]
        let territory: JSONValue = ["data": ["type": "territories", "id": "USA"]]
        let input = APIOperationInput(operationID: "subscriptionPromotionalOffers_createInstance", body: [
            "data": ["type": "subscriptionPromotionalOffers", "attributes": attributes,
                "relationships": ["subscription": ["data": ["type": "subscriptions", "id": "sub"]], "prices": ["data": [price]]]],
            "included": [["type": "subscriptionPromotionalOfferPrices", "id": "${price}", "relationships": ["territory": territory]]]])
        let offer: JSONValue = ["type": "subscriptionPromotionalOffers", "id": "item", "attributes": attributes]
        let row: JSONValue = ["type": "subscriptionPromotionalOfferPrices", "id": "price",
            "relationships": ["territory": territory, "subscriptionPricePoint": ["data": .null]]]
        let prices = "/v1/subscriptionPromotionalOffers/item/prices"
        let offers = "/v1/subscriptions/sub/promotionalOffers"
        var reads: [String: JSONValue] = [offers: [offer], prices: [row]]
        try await apply(input, "POST /v1/subscriptionPromotionalOffers", reads)
        reads[offers] = [try APIJSONPointer.replacing(in: offer, at: "/attributes/offerMode", with: "PAY_UP_FRONT")]
        #expect(try await !matches(input, reads))
        reads[offers] = [offer]
        for (path, value) in ["/relationships/territory/data/id": JSONValue.string("CAN"),
                              "/relationships/subscriptionPricePoint": [:],
                              "/relationships/subscriptionPricePoint/data": ["type": "subscriptionPricePoints", "id": "paid"]] {
            reads[prices] = [try APIJSONPointer.replacing(in: row, at: path, with: value)]
            #expect(try await !matches(input, reads))
        }
    }

    @Test("Win-back creation checks known prices, and updates verify every requested field")
    func winBack() async throws {
        let terms: JSONValue = ["referenceName": "Season", "offerId": "season", "duration": "ONE_MONTH", "offerMode": "PAY_UP_FRONT",
            "periodCount": 1, "priority": "HIGH", "startDate": "2027-03-01", "customerEligibilityPaidSubscriptionDurationInMonths": 2,
            "customerEligibilityTimeSinceLastSubscribedInMonths": ["minimum": 1, "maximum": 4], "targetSubscriptionPlanType": "UPFRONT"]
        let offer: JSONValue = ["type": "winBackOffers", "id": "item", "attributes": terms]
        let prices: JSONValue = [["type": "winBackOfferPrices", "id": "price"]]
        let data: JSONValue = ["type": "winBackOffers", "attributes": terms, "relationships": [
            "subscription": ["data": ["type": "subscriptions", "id": "sub"]], "prices": ["data": prices]]]
        let input = APIOperationInput(operationID: "winBackOffers_createInstance", body: ["data": data])
        let listing = "/v1/winBackOffers/item/relationships/prices"
        var reads: [String: JSONValue] = ["/v1/subscriptions/sub/winBackOffers": [offer], listing: prices]
        try await apply(input, "POST /v1/winBackOffers", reads)
        let ambiguous = try APIJSONPointer.replacing(in: data, at: "/attributes/targetSubscriptionPlanType", with: .null)
        try await apply(.init(operationID: input.operationID, body: ["data": ambiguous]), "POST /v1/winBackOffers", matched: false)
        reads[listing] = []
        #expect(try await !matches(input, reads))
        let inline = APIOperationInput(operationID: input.operationID, body: ["data": data, "included": prices])
        try await apply(inline, "POST /v1/winBackOffers", ["/v1/subscriptions/sub/winBackOffers": [offer]], matched: false)
        let update = APIOperationInput(operationID: "winBackOffers_updateInstance", path: ["id": "item"],
            body: ["data": ["type": "winBackOffers", "id": "item", "attributes": ["priority": "HIGH"]]])
        let path = "/v1/winBackOffers/item"
        try await apply(update, "PATCH " + path, [path: offer])
        let changed = try APIJSONPointer.replacing(in: offer, at: "/attributes/priority", with: "NORMAL")
        #expect(try await !matches(update, [path: changed]))
    }
}
