import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private struct OfferCodeWire: ASCTransporting {
    let input: APIOperationInput
    let type: String
    let readPath: String
    var observed: JSONValue
    var missingReceipt = false
    var omitPageEvidence = false

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method == "GET" {
            try #require(request.path == readPath)
            var document: [String: JSONValue] = ["data": observed]
            if !omitPageEvidence {
                document["links"] = ["self": .string("https://api.appstoreconnect.apple.com" + readPath)]
            }
            return .init(statusCode: 200, body: try CanonicalJSON.data(for: document))
        }
        let creating = input.path.isEmpty
        #expect(request.method == (creating ? "POST" : "PATCH"))
        #expect(request.path == "/v1/" + type + (creating ? "" : "/target"))
        let sent = try CanonicalJSON.value(from: #require(request.body))
        #expect(sent == input.body)
        if missingReceipt { return .init(statusCode: 201) }
        let receipt: JSONValue = ["data": ["type": .string(type), "id": "target"]]
        return .init(statusCode: creating ? 201 : 200, body: try CanonicalJSON.data(for: receipt))
    }

    func match(createdID: String? = nil) async throws -> String? {
        let reader = try ProtectedAPIReader(transport: self, catalog: .bundled(), requirePageEvidence: true)
        return try await OfferCodeObservation.matchedID(input: input, reader: reader, createdID: createdID)
    }
}

@Suite("Offer code configuration", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil,
    "Requires the pinned external Apple schema"))
struct OfferCodeObservationTests {
    @Test("Only the returned active code or batch under the requested offer can match",
          arguments: ["subscription", "inAppPurchase"], [true, false])
    func create(family: String, custom: Bool) async throws {
        let campaign = family + "OfferCodes", type = family + (custom ? "OfferCodeCustomCodes" : "OfferCodeOneTimeUseCodes")
        let collection = custom ? "customCodes" : "oneTimeUseCodes"
        let terms: [String: JSONValue] = custom
            ? ["numberOfCodes": 500, "customCode": "SYNTHETIC", "expirationDate": .null]
            : ["numberOfCodes": 500, "expirationDate": "2030-01-01", "environment": "SANDBOX"]
        let input = APIOperationInput(operationID: type + "_createInstance", body: ["data": [
            "type": .string(type), "attributes": .object(terms),
            "relationships": ["offerCode": ["data": ["type": .string(campaign), "id": "campaign"]]],
        ]])
        var actual = terms
        actual["active"] = true
        let row: JSONValue = ["type": .string(type), "id": "target", "attributes": .object(actual)]
        let wire = OfferCodeWire(input: input, type: type, readPath: "/v1/" + campaign + "/campaign/" + collection, observed: [row])
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched" && facts["resourceID"] == "target")
        #expect(try !CanonicalJSON.string(for: facts).contains("SYNTHETIC"))
        if custom {
            #expect(facts["valuesReadInput"] == nil)
        } else {
            let expected: JSONValue = ["operationID": .string(type + "_values_getToOneRelated"),
                "path": ["id": "target"], "accept": "text/csv"]
            #expect(facts["valuesReadInput"] == expected)
        }
        var unproven = wire
        unproven.omitPageEvidence = true
        await #expect(throws: OpsError.self) { _ = try await applyProductConfiguration(input, transport: unproven) }
        var missing = wire
        missing.missingReceipt = true
        let unknown = try await applyProductConfiguration(input, transport: missing)
        #expect(unknown["state"] == "unknown" && unknown["resourceID"] == nil && unknown["valuesReadInput"] == nil)
        #expect(unknown["reason"] != nil)
        #expect(try await wire.match() == nil)
        #expect(try await wire.match(createdID: "another") == nil)
        for key in actual.keys {
            var changed = wire
            changed.observed = try APIJSONPointer.replacing(in: wire.observed, at: "/0/attributes/" + key, with: "different")
            #expect(try await changed.match(createdID: "target") == nil, "Mismatched \(key)")
        }
    }

    @Test("Offer, custom code and batch updates verify the exact resource and activation state",
          arguments: ["subscription", "inAppPurchase"], ["OfferCodes", "OfferCodeCustomCodes", "OfferCodeOneTimeUseCodes"])
    func update(family: String, suffix: String) async throws {
        let type = family + suffix
        let row: JSONValue = ["type": .string(type), "id": "target", "attributes": ["active": false]]
        let input = APIOperationInput(operationID: type + "_updateInstance", path: ["id": "target"], body: ["data": row])
        var wire = OfferCodeWire(input: input, type: type, readPath: "/v1/" + type + "/target", observed: row)
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched" && facts["resourceID"] == "target")
        wire.observed = try APIJSONPointer.replacing(in: row, at: "/attributes/active", with: true)
        #expect(try await wire.match() == nil)
        wire.observed = try APIJSONPointer.replacing(in: row, at: "/id", with: "another")
        await #expect(throws: OpsError.self) { _ = try await wire.match() }
    }
}
