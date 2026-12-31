import Foundation
@testable import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private struct CampaignWire: ASCTransporting {
    let subscription: Bool
    var campaigns: [JSONValue]?
    var prices: [JSONValue]?
    var incomplete = false
    var omitPageEvidence = false
    var priceFilter: String?

    private var type: String { subscription ? "subscriptionOfferCodes" : "inAppPurchaseOfferCodes" }
    private var priceType: String { subscription ? "subscriptionOfferCodePrices" : "inAppPurchaseOfferPrices" }
    var point: String { subscription ? "subscriptionPricePoint" : "pricePoint" }
    private var terms: [String: JSONValue] {
        if subscription {
            return ["name": "Seasonal", "customerEligibilities": ["NEW", "EXPIRED"], "offerMode": "PAY_UP_FRONT",
                    "offerEligibility": "REPLACE_INTRO_OFFERS", "duration": "ONE_MONTH", "numberOfPeriods": 1,
                    "autoRenewEnabled": true, "targetSubscriptionPlanType": "UPFRONT"]
        }
        return ["name": "Seasonal", "customerEligibilities": ["NON_SPENDER", "CHURNED_SPENDER"]]
    }
    func campaign(_ id: String = "campaign-1") -> JSONValue {
        var attributes = terms
        attributes["active"] = true
        attributes["customerEligibilities"] = subscription ? ["EXPIRED", "NEW"] : ["CHURNED_SPENDER", "NON_SPENDER"]
        return ["type": .string(type), "id": .string(id), "attributes": .object(attributes)]
    }
    func price(_ id: String, _ market: String) -> JSONValue {
        let pointType = subscription ? "subscriptionPricePoints" : "inAppPurchasePricePoints"
        return ["type": .string(priceType), "id": .string(id), "relationships": [
            "territory": ["data": ["type": "territories", "id": .string(market)]],
            point: ["data": ["type": .string(pointType), "id": .string("point-" + market)]]]]
    }
    var input: APIOperationInput {
        let parent = subscription ? "subscription" : "inAppPurchase"
        return .init(operationID: type + "_createInstance", body: [
            "data": ["type": .string(type), "attributes": .object(terms), "relationships": [
                parent: ["data": ["type": .string(parent + "s"), "id": "product-1"]],
                "prices": ["data": [["type": .string(priceType), "id": "${usa}"], ["type": .string(priceType), "id": "${can}"]]]]],
            "included": [price("${usa}", "USA"), price("${can}", "CAN")]])
    }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method == "POST" {
            #expect(request.path == "/v1/" + type)
            let payload = try #require(request.body)
            #expect(try CanonicalJSON.value(from: payload) == input.body)
            return .init(statusCode: 201, body: try CanonicalJSON.data(for: ["data": campaign()]))
        }
        #expect(request.method == "GET")
        let parent = subscription ? "/v1/subscriptions/product-1/offerCodes" : "/v2/inAppPurchases/product-1/offerCodes"
        if request.path == parent {
            var document: [String: JSONValue] = ["data": .array(campaigns ?? [campaign()])]
            if !omitPageEvidence {
                document["links"] = ["self": .string("https://api.appstoreconnect.apple.com" + parent)]
            }
            return .init(statusCode: 200, body: try CanonicalJSON.data(for: document))
        }
        #expect(request.path == "/v1/" + type + "/campaign-1/prices")
        #expect(request.preparedTarget?.query?.contains("include=territory," + point) == true)
        let items = prices ?? [price("can", "CAN"), price("usa", "USA")]
        var page: [String: JSONValue] = ["data": .array(items), "meta": ["paging": ["total": .int(items.count + (incomplete ? 1 : 0))]]]
        if let priceFilter {
            #expect(request.preparedTarget?.query?.contains("cursor=") != true)
            let url = "https://api.appstoreconnect.apple.com" + request.path
            let filtered = url + "?filter%5Bterritory%5D=USA,CAN"
            page["links"] = priceFilter == "self" ? ["self": .string(filtered)] :
                ["self": .string(url), "next": .string(filtered + "&cursor=tail")]
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: page))
    }
    func observed(_ createdID: String? = nil) async throws -> String? {
        let reader = try ProtectedAPIReader(transport: self, catalog: .bundled(), requirePageEvidence: true)
        return try await OfferCodeCampaignObservation.matchedID(input: input, reader: reader, createdID: createdID)
    }
}

@Suite("Offer code campaign readback",
    .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct OfferCodeCampaignObservationTests {
    @Test("A territory-filtered price page cannot prove the entire campaign", arguments: ["self", "next"])
    func filteredPrices(_ link: String) async throws {
        let wire = CampaignWire(subscription: true, priceFilter: link)
        await #expect(throws: OpsError.self) { _ = try await wire.observed() }
    }

    @Test("An explicit territory filter can prove only its requested scope", arguments: [true, false])
    func scopedPrices(_ matching: Bool) async throws {
        let reader = try ProtectedAPIReader(transport: CampaignWire(subscription: true, priceFilter: "self"),
            catalog: .bundled(), requirePageEvidence: true)
        let filters: [String: JSONValue] = ["include": ["territory", "subscriptionPricePoint"],
            "filter[territory]": matching ? ["USA", "CAN"] : ["USA"]]
        func prices() async throws -> Int {
            try await reader.list("/v1/subscriptionOfferCodes/{id}/prices", id: "campaign-1",
                type: "subscriptionOfferCodePrices", filters: filters).count
        }
        if matching { #expect(try await prices() == 2) }
        else { await #expect(throws: OpsError.self) { _ = try await prices() } }
    }

    @Test("A typed receipt cannot establish campaign membership without page evidence", arguments: [true, false])
    func missingPageEvidence(subscription: Bool) async throws {
        let wire = CampaignWire(subscription: subscription, omitPageEvidence: true)
        await #expect(throws: OpsError.self) { _ = try await applyProductConfiguration(wire.input, transport: wire) }
    }

    @Test("Campaign creation verifies the returned ID under the product and all prices", arguments: [true, false])
    func creation(subscription: Bool) async throws {
        var wire = CampaignWire(subscription: subscription)
        #expect(try await wire.observed() == "campaign-1")
        #expect(try await wire.observed("missing") == nil)
        wire.campaigns = [wire.campaign(), wire.campaign("campaign-2")]
        #expect(try await wire.observed() == nil)
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "matched" && facts["resourceID"] == "campaign-1")
        #expect(facts["creationAttributionVerified"] == false)
    }

    @Test("A matching name cannot hide changed eligibility, renewal terms, duration, plan or status")
    func terms() async throws {
        var wire = CampaignWire(subscription: true)
        let changes: [String: JSONValue] = ["active": false, "customerEligibilities": ["NEW"], "duration": "TWO_WEEKS",
            "autoRenewEnabled": false, "targetSubscriptionPlanType": "MONTHLY", "offerEligibility": "STACK_WITH_INTRO_OFFERS"]
        for (key, value) in changes {
            wire.campaigns = [try APIJSONPointer.replacing(in: wire.campaign(), at: "/attributes/" + key, with: value)]
            #expect(try await wire.observed("campaign-1") == nil)
        }
    }

    @Test("The entire market and price point set must match", arguments: [true, false])
    func pricing(subscription: Bool) async throws {
        var wire = CampaignWire(subscription: subscription)
        let usa = wire.price("usa", "USA")
        wire.prices = [usa]
        #expect(try await wire.observed() == nil)
        wire.prices = [usa, wire.price("other", "USA")]
        #expect(try await wire.observed() == nil)
        let changed = try APIJSONPointer.replacing(in: wire.price("can", "CAN"), at: "/relationships/" + wire.point + "/data/id", with: "other")
        wire.prices = [usa, changed]
        #expect(try await wire.observed() == nil)
        wire.prices = nil
        wire.incomplete = true
        await #expect(throws: OpsError.self) { try await wire.observed() }
    }
}
