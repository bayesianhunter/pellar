import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private struct InlineTermsWire: ASCTransporting {
    let input: APIOperationInput
    let reads: [String: JSONValue]
    var omitPaging = false

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method == "POST" {
            #expect(request.path == "/v1/subscriptionPrices")
            let body = try #require(request.body)
            #expect(try CanonicalJSON.value(from: body) == input.body)
            return .init(statusCode: 201, body: Data(#"{"data":{"type":"subscriptionPrices","id":"active-price"}}"#.utf8))
        }
        if request.method == "PATCH" {
            #expect(request.path == "/v1/subscriptions/sub")
            let body = try #require(request.body)
            #expect(try CanonicalJSON.value(from: body) == input.body)
            return try configurationReadResponse(["type": "subscriptions", "id": "sub"])
        }
        #expect(request.method == "GET")
        let resource = try #require(reads[request.path])
        if omitPaging { return .init(statusCode: 200, body: try CanonicalJSON.data(for: ["data": resource])) }
        return try configurationReadResponse(resource)
    }
}

@Suite("Inline subscription PATCH assignments, metadata and clearing",
    .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct SubscriptionInlineChangeTests {
    private let base = "/v1/subscriptions/sub"
    private let offer: JSONValue = ["name": "Season", "offerCode": "season", "duration": "ONE_MONTH",
        "numberOfPeriods": 1, "offerMode": "PAY_UP_FRONT", "targetSubscriptionPlanType": "UPFRONT"]
    private let price: JSONValue = ["type": "subscriptionPromotionalOfferPrices", "id": "price-1"]

    private func input(_ relationships: JSONValue, metadata: JSONValue = [:], included: JSONValue = []) -> APIOperationInput {
        .init(operationID: "subscriptions_updateInstance", path: ["id": "sub"], body: [
            "data": ["type": "subscriptions", "id": "sub", "attributes": metadata, "relationships": relationships],
            "included": included])
    }
    private func verified(_ input: APIOperationInput, _ reads: [String: JSONValue]) async throws -> Bool {
        let wire = InlineTermsWire(input: input, reads: reads)
        return try await applyProductConfiguration(input, transport: wire)["state"] == "matched"
    }

    @Test("Clearing requires explicit empty collections with pagination evidence",
        arguments: [("prices", "subscriptionPrices"), ("introductoryOffers", "subscriptionIntroductoryOffers"),
                    ("promotionalOffers", "subscriptionPromotionalOffers")])
    func clear(_ relationship: String, _ type: String) async throws {
        let change = input([relationship: ["data": []]])
        let path = base + "/" + relationship
        #expect(try await verified(change, [path: []]))
        #expect(try await !verified(change, [path: [["type": .string(type), "id": "leftover"]]]))
        let wire = InlineTermsWire(input: change, reads: [path: []], omitPaging: true)
        let terms = try #require(SubscriptionTermsObservation(input: change))
        await #expect(throws: OpsError.self) { try await terms.matches(transport: wire, catalog: .bundled()) }
    }

    @Test("A mixed PATCH checks the independently read metadata, retained IDs, cleared terms and all inline promotional terms")
    func promotion() async throws {
        let retention: JSONValue = ["type": "retentionMessages", "id": "message"]
        let retained: JSONValue = ["type": "subscriptionPromotionalOffers", "id": "original"]
        let inline: JSONValue = ["type": "subscriptionPromotionalOffers", "id": "${offer}", "attributes": offer,
            "relationships": ["prices": ["data": [price]]]]
        let change = input(["prices": ["data": []], "retentionMessage": ["data": retention],
            "retentionMessageOffers": ["data": []],
            "promotionalOffers": ["data": [retained, ["type": "subscriptionPromotionalOffers", "id": "${offer}"]]]],
            metadata: ["familySharable": true, "name": "Monthly"], included: [inline])
        let remote: JSONValue = ["type": "subscriptionPromotionalOffers", "id": "new", "attributes": offer,
            "relationships": ["subscription": ["data": ["type": "subscriptions", "id": "sub"]]]]
        let subscription: JSONValue = ["type": "subscriptions", "id": "sub", "attributes": ["name": "Monthly", "familySharable": true]]
        let promotionalPrices = "/v1/subscriptionPromotionalOffers/new/relationships/prices"
        let reads: [String: JSONValue] = [base: subscription, base + "/prices": [], base + "/promotionalOffers": [remote, retained],
            base + "/relationships/retentionMessage": retention, base + "/relationships/retentionMessageOffers": [],
            promotionalPrices: [price]]
        #expect(try await verified(change, reads))
        for (pointer, value) in [("/attributes/targetSubscriptionPlanType", "MONTHLY"),
                                 ("/attributes/offerCode", "another"), ("/relationships/subscription/data/id", "other")] {
            let altered = try APIJSONPointer.replacing(in: remote, at: pointer, with: .string(value))
            var drift = reads
            drift[base + "/promotionalOffers"] = [altered, retained]
            #expect(try await !verified(change, drift))
        }
        for (key, value) in [base: try APIJSONPointer.replacing(in: subscription, at: "/attributes/familySharable", with: false),
                             base + "/promotionalOffers": .array([remote]), promotionalPrices: .array([])] {
            var drift = reads
            drift[key] = value
            #expect(try await !verified(change, drift))
        }
    }

    @Test("Price tiers require exact quantities, price points and complete membership under the selected price",
        arguments: [true, false])
    func tiers(_ patch: Bool) async throws {
        let point: JSONValue = ["data": ["type": "subscriptionPricePoints", "id": "point"]]
        let tierPoint: JSONValue = ["data": ["type": "subscriptionPricePoints", "id": "tier-point"]]
        let selection: JSONValue = ["data": [["type": "subscriptionPriceTiers", "id": "${tier}"]]]
        let tier: JSONValue = ["type": "subscriptionPriceTiers", "id": "${tier}", "attributes": ["minQuantity": 10],
            "relationships": ["subscriptionPricePoint": tierPoint]]
        var price: [String: JSONValue] = ["type": "subscriptionPrices", "attributes": ["planType": "UPFRONT", "startDate": .null],
            "relationships": ["subscriptionPricePoint": point, "additionalPriceTiers": selection,
                "subscription": ["data": ["type": "subscriptions", "id": "sub"]]]]
        let change: APIOperationInput
        if patch {
            price["id"] = "${price}"
            change = input(["prices": ["data": [["type": "subscriptionPrices", "id": "${price}"]]]], included: [.object(price), tier])
        } else {
            change = .init(operationID: "subscriptionPrices_createInstance", body: ["data": .object(price), "included": [tier]])
        }
        let active: JSONValue = ["type": "subscriptionPrices", "id": "active-price",
            "attributes": ["planType": "UPFRONT", "startDate": .null, "preserved": false],
            "relationships": ["subscriptionPricePoint": point, "territory": ["data": ["type": "territories", "id": "USA"]]]]
        let remote = try APIJSONPointer.replacing(in: tier, at: "/id", with: "active-tier")
        let path = "/v1/subscriptionPrices/active-price/additionalPriceTiers"
        #expect(try await verified(change, [base + "/prices": [active], path: [remote]]))
        let quantity = patch ? "/included/1/attributes/minQuantity" : "/included/0/attributes/minQuantity"
        let ambiguous = try APIJSONPointer.replacing(in: #require(change.body), at: quantity, with: .null)
        let missing = APIOperationInput(operationID: change.operationID, path: change.path, body: ambiguous)
        #expect(OfficialMutationObservation.manualVerification(missing) != nil)
        for altered in [try APIJSONPointer.replacing(in: remote, at: "/attributes/minQuantity", with: 12),
                        try APIJSONPointer.replacing(in: remote, at: "/relationships/subscriptionPricePoint", with: point)] {
            #expect(try await !verified(change, [base + "/prices": [active], path: [altered]]))
        }
        #expect(try await !verified(change, [base + "/prices": [active], path: []]))
    }

    @Test("Ambiguous billing plans, unresolved price IDs and orphan inline offers require manual verification")
    func ambiguous() throws {
        let linkage: JSONValue = ["promotionalOffers": ["data": [["type": "subscriptionPromotionalOffers", "id": "${offer}"]]]]
        let noPlan = try APIJSONPointer.replacing(in: offer, at: "/targetSubscriptionPlanType", with: .null)
        let examples: [JSONValue] = [
            ["type": "subscriptionPromotionalOffers", "id": "${offer}", "attributes": noPlan],
            ["type": "subscriptionPromotionalOffers", "id": "${other}", "attributes": offer],
            ["type": "subscriptionPromotionalOffers", "id": "${offer}", "attributes": offer, "relationships": [
                "prices": ["data": [["type": "subscriptionPromotionalOfferPrices", "id": "${price}"]]]]],
        ]
        for inline in examples {
            let change = input(linkage, included: [inline])
            #expect(OfficialMutationObservation.manualVerification(change) != nil)
        }
    }
}
