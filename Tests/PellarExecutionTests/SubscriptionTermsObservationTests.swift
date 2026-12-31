@testable import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

private struct SubscriptionTermsWire: ASCTransporting {
    let write: APIOperationInput?
    let prices: [JSONValue]
    let offers: [JSONValue]
    let incomplete: Bool

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method != "GET" {
            let input = try #require(write)
            let payload = try #require(request.body)
            #expect(try CanonicalJSON.value(from: payload) == input.body)
            switch (input.operationID, request.method, request.path) {
            case ("subscriptionPrices_createInstance", "POST", "/v1/subscriptionPrices"):
                return .init(statusCode: 201, body: try CanonicalJSON.data(for: ["data": try #require(prices.first)]))
            case ("subscriptionIntroductoryOffers_createInstance", "POST", "/v1/subscriptionIntroductoryOffers"):
                return .init(statusCode: 201, body: try CanonicalJSON.data(for: ["data": try #require(offers.first)]))
            case ("subscriptions_updateInstance", "PATCH", "/v1/subscriptions/sub-1"):
                return .init(statusCode: 200, body: Data(#"{"data":{"type":"subscriptions","id":"sub-1"}}"#.utf8))
            default: throw OpsError(code: .internalError, message: "Unexpected subscription write.")
            }
        }
        if request.path == "/v1/subscriptions/sub-1" {
            return try configurationReadResponse(["type": "subscriptions", "id": "sub-1", "attributes": ["familySharable": false]])
        }
        #expect(request.preparedTarget?.query?.contains("include=territory,subscriptionPricePoint") == true)
        let items: [JSONValue]
        switch request.path {
        case "/v1/subscriptions/sub-1/prices":
            let query = URLComponents(string: "?" + (request.preparedTarget?.query ?? ""))?.queryItems
            let point = query?.first { $0.name == "filter[subscriptionPricePoint]" }?.value
            items = prices.filter { point == nil || $0["relationships"]?["subscriptionPricePoint"]?["data"]?["id"] == point.map(JSONValue.string) }
        case "/v1/subscriptions/sub-1/introductoryOffers": items = offers
        default: throw OpsError(code: .internalError, message: "Unexpected subscription read.")
        }
        let page: JSONValue = ["data": .array(items), "meta": ["paging": ["total": .int(items.count + (incomplete ? 1 : 0))]]]
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: page))
    }
}

@Suite("Subscription pricing and introductory offer readback",
    .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct SubscriptionTermsObservationTests {
    private let subscription: JSONValue = ["data": ["type": "subscriptions", "id": "sub-1"]]
    private let territory: JSONValue = ["data": ["type": "territories", "id": "USA"]]
    private let point: JSONValue = ["data": ["type": "subscriptionPricePoints", "id": "point-1"]]
    private let priceAttributes: JSONValue = ["startDate": .null, "planType": "UPFRONT"]
    private let trialAttributes: JSONValue = ["offerMode": "FREE_TRIAL", "duration": "TWO_WEEKS", "numberOfPeriods": 1,
        "targetSubscriptionPlanType": "UPFRONT", "startDate": "2027-01-01", "endDate": .null]

    private func price(_ id: String = "price-1", preserved: Bool = false) -> JSONValue {
        ["type": "subscriptionPrices", "id": .string(id), "attributes": ["startDate": .null, "planType": "UPFRONT", "preserved": .bool(preserved)],
         "relationships": ["territory": territory, "subscriptionPricePoint": point]]
    }
    private var trial: JSONValue {
        ["type": "subscriptionIntroductoryOffers", "id": "trial-1", "attributes": trialAttributes, "relationships": ["territory": territory]]
    }
    private func trialWithPoint(_ pricePoint: JSONValue) throws -> JSONValue {
        try APIJSONPointer.replacing(in: trial, at: "/relationships", with: ["territory": territory, "subscriptionPricePoint": pricePoint])
    }
    private func matches(_ input: APIOperationInput, prices: [JSONValue] = [], offers: [JSONValue] = [],
                         incomplete: Bool = false, dispatch: Bool = false) async throws -> Bool {
        let wire = SubscriptionTermsWire(write: dispatch ? input : nil, prices: prices, offers: offers, incomplete: incomplete)
        if dispatch { return try await applyProductConfiguration(input, transport: wire)["state"] == "matched" }
        let catalog = try OfficialAPICatalog.bundled()
        return try await SubscriptionTermsObservation(input: input)?.matches(transport: wire, catalog: catalog) ?? false
    }

    @Test("An immediate price needs a unique non-preserved price with exact plan, territory, date and point")
    func priceReadback() async throws {
        let input = APIOperationInput(operationID: "subscriptionPrices_createInstance", body: [
            "data": ["type": "subscriptionPrices", "attributes": priceAttributes,
                     "relationships": ["subscription": subscription, "territory": territory, "subscriptionPricePoint": point]]])
        #expect(try await matches(input, prices: [price()], dispatch: true))
        #expect(try await !matches(input, prices: [price(preserved: true)]))
        #expect(try await !matches(input, prices: [price(), price("other")]))
        for (pointer, value) in [("/attributes/startDate", "2027-01-01"), ("/attributes/planType", "MONTHLY"),
                                 ("/relationships/territory/data/id", "CAN"), ("/relationships/subscriptionPricePoint/data/id", "other")] {
            let different = try APIJSONPointer.replacing(in: price(), at: pointer, with: .string(value))
            #expect(try await !matches(input, prices: [different]))
        }
        await #expect(throws: OpsError.self) { try await matches(input, prices: [price()], incomplete: true) }
        // 175 markets with six rounds of prices exceed the collection limit unless the read names one price point.
        let history = try (1...1050).map {
            try APIJSONPointer.replacing(in: price("old-\($0)"), at: "/relationships/subscriptionPricePoint/data/id", with: "other")
        }
        let noTerritory = try APIOperationInput(operationID: input.operationID, body: APIJSONPointer.replacing(
            in: #require(input.body), at: "/data/relationships", with: ["subscription": subscription, "subscriptionPricePoint": point]))
        for request in [input, noTerritory] {
            #expect(try await matches(request, prices: history + [price()], dispatch: true))
            #expect(try await !matches(request, prices: history))
        }
    }

    @Test("Two free weeks require the complete terms for the intended plan and market")
    func trialReadback() async throws {
        let input = APIOperationInput(operationID: "subscriptionIntroductoryOffers_createInstance", body: [
            "data": ["type": "subscriptionIntroductoryOffers", "attributes": trialAttributes,
                     "relationships": ["subscription": subscription, "territory": territory]]])
        #expect(try await matches(input, offers: [trial], dispatch: true))
        #expect(try await matches(input, offers: [trialWithPoint(["data": .null])]))
        #expect(try await !matches(input, offers: [trialWithPoint([:])]))
        #expect(try await !matches(input, offers: [trialWithPoint(point)], dispatch: true))
        let noPlan = APIOperationInput(operationID: input.operationID, body: [
            "data": ["type": "subscriptionIntroductoryOffers", "attributes": [
                "offerMode": "FREE_TRIAL", "duration": "TWO_WEEKS", "numberOfPeriods": 1, "startDate": "2027-01-01"],
                "relationships": ["subscription": subscription, "territory": territory]]])
        #expect(OfficialMutationObservation.manualVerification(noPlan) != nil)
        #expect(try await !matches(noPlan, offers: [trial]))
        let changes: [String: JSONValue] = ["/attributes/offerMode": "PAY_UP_FRONT", "/attributes/duration": "ONE_WEEK",
            "/attributes/numberOfPeriods": 2, "/attributes/targetSubscriptionPlanType": "MONTHLY", "/attributes/startDate": .null,
            "/attributes/endDate": "2027-02-01", "/relationships/territory/data/id": "CAN"]
        for (pointer, value) in changes {
            let different = try APIJSONPointer.replacing(in: trial, at: pointer, with: value)
            #expect(try await !matches(input, offers: [different]))
        }
    }

    @Test("A subscription PATCH must account for each inline term and every effect")
    func inlineTerms() async throws {
        func patch(_ attributes: JSONValue = [:], reference: String = "${price}") -> APIOperationInput {
            APIOperationInput(operationID: "subscriptions_updateInstance", path: ["id": "sub-1"], body: [
                "data": ["type": "subscriptions", "id": "sub-1", "attributes": attributes, "relationships": [
                    "prices": ["data": [["type": "subscriptionPrices", "id": .string(reference)]]],
                    "introductoryOffers": ["data": [["type": "subscriptionIntroductoryOffers", "id": "${trial}"]]]]],
                "included": [
                    ["type": "subscriptionIntroductoryOffers", "id": "${trial}", "attributes": trialAttributes,
                     "relationships": ["territory": territory]],
                    ["type": "subscriptionPrices", "id": "${price}", "attributes": priceAttributes,
                     "relationships": ["subscriptionPricePoint": point]]]])
        }
        #expect(try await matches(patch(), prices: [price()], offers: [trial], dispatch: true))
        #expect(try await !matches(patch(), prices: [price()], offers: [trialWithPoint(point)], dispatch: true))
        #expect(try await !matches(patch(), prices: [price()]))
        let kept = try APIJSONPointer.replacing(in: price("kept"), at: "/relationships", with: [
            "territory": ["data": ["type": "territories", "id": "CAN"]],
            "subscriptionPricePoint": ["data": ["type": "subscriptionPricePoints", "id": "other"]]])
        #expect(try await !matches(patch(), prices: [price(), kept], offers: [trial]))
        let history = try (1...1050).map { try APIJSONPointer.replacing(in: kept, at: "/id", with: .string("old-\($0)")) }
        await #expect(throws: OpsError.self) { try await matches(patch(), prices: history + [price()], offers: [trial]) }
        #expect(try await !matches(patch(reference: "${other}"), prices: [price()], offers: [trial]))
        #expect(try await !matches(patch(["familySharable": true]), prices: [price()], offers: [trial]))
    }
}
