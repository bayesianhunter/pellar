import Foundation
import PellarASC
import PellarCore
import Testing

private actor SubscriptionRejectionWire: ASCTransporting {
    let status: Int
    let code: String
    private(set) var calls = 0

    init(status: Int, code: String) { self.status = status; self.code = code }

    func send(_ request: ASCRequest) throws -> ASCResponse {
        calls += 1
        let body: JSONValue = ["errors": [["code": .string(code), "detail": "synthetic-private-value"]]]
        return ASCResponse(statusCode: status, body: try CanonicalJSON.data(for: body))
    }
}

@Suite("Subscription price refusal recovery",
       .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct SubscriptionPriceRejectionTests {
    @Test("Only a refused price with an unsupported territory calls for independent availability and price consent",
          arguments: ["price", "offer", "other-code", "other-status"])
    func refusal(scenario: String) async throws {
        let offer = scenario == "offer"
        var relationships: [String: JSONValue] = [
            "subscription": ["data": ["type": "subscriptions", "id": "sub-1"]],
            "territory": ["data": ["type": "territories", "id": "USA"]],
        ]
        if !offer {
            relationships["subscriptionPricePoint"] = ["data": ["type": "subscriptionPricePoints", "id": "point-1"]]
        }
        let attributes: JSONValue = offer
            ? ["offerMode": "FREE_TRIAL", "duration": "TWO_WEEKS", "numberOfPeriods": 1,
               "targetSubscriptionPlanType": "UPFRONT", "startDate": "2027-01-01", "endDate": .null]
            : ["startDate": .null, "planType": "UPFRONT"]
        let type = offer ? "subscriptionIntroductoryOffers" : "subscriptionPrices"
        let input = APIOperationInput(operationID: type + "_createInstance", body: [
            "data": ["type": .string(type), "attributes": attributes, "relationships": .object(relationships)]])
        let status = scenario == "other-status" ? 400 : 409
        let code = scenario == "other-code" ? "ENTITY_ERROR.ATTRIBUTE.INVALID" : "ENTITY_ERROR.RELATIONSHIP.UNSUPPORTED_TERRITORY"
        let wire = SubscriptionRejectionWire(status: status, code: code)
        let error = await #expect(throws: OpsError.self) { _ = try await applyProductConfiguration(input, transport: wire) }
        let refusal = try #require(error)
        #expect(refusal.code == .remoteStateError)
        #expect(refusal.details?["httpStatus"] == .int(status))
        #expect(refusal.details?["status"] == "http_rejected")
        #expect(refusal.details?["automaticReplayAllowed"] == false)
        #expect(refusal.details?["ascDiagnostics"] == .array([.object(["code": .string(code)])]))
        #expect(!refusal.message.contains("synthetic-private-value"))
        #expect(refusal.message.contains("Check plan availability for that territory") == (scenario == "price"))
        if scenario == "price" {
            #expect(refusal.message.contains("separate consent before changing availability"))
            #expect(refusal.message.contains("fresh consent for a new price plan"))
        }
        #expect(await wire.calls == 1)
    }
}
