import PellarCore

enum CommerceChangeObservation {
    static func matches(_ input: APIOperationInput, reader: ProtectedAPIReader, createdID: String?) async throws -> Bool? {
        switch input.operationID {
        case "appAvailabilitiesV2_createInstance":
            return try await availability(input, reader: reader, createdID: createdID)
        case "subscriptionPromotionalOffers_createInstance", "winBackOffers_createInstance":
            return try await newOffer(input, reader: reader, createdID: createdID)
        case "subscriptionPromotionalOffers_updateInstance":
            guard case .string(let id)? = input.path["id"],
                  input.body?["data"]?.resourceID(ofType: "subscriptionPromotionalOffers") == id else { return false }
            let row = try await reader.one("/v1/subscriptionPromotionalOffers/{id}", id: id, type: "subscriptionPromotionalOffers")
            return try await prices(input, reader: reader, offer: row)
        default: return nil
        }
    }

    private static func availability(_ input: APIOperationInput, reader: ProtectedAPIReader, createdID: String?) async throws -> Bool {
        guard let data = input.body?["data"],
              let app = data["relationships"]?["app"]?["data"]?.resourceID(ofType: "apps") else { return false }
        let row = try await reader.one("/v1/apps/{id}/appAvailabilityV2", id: app, type: "appAvailabilities", expectedID: createdID)
        guard case .string(let id)? = row["id"], attributesMatch(data["attributes"], row) else { return false }
        let rows = try await reader.list("/v2/appAvailabilities/{id}/territoryAvailabilities", id: id,
            type: "territoryAvailabilities", filters: ["include": ["territory"]])
        return linkedRows(input, rows, relationship: "territoryAvailabilities", type: "territoryAvailabilities") { item, row in
            item["relationships"]?["territory"] != nil && attributesMatch(item["attributes"], row)
        }
    }

    private static func newOffer(_ input: APIOperationInput, reader: ProtectedAPIReader, createdID: String?) async throws -> Bool {
        let winBack = input.operationID == "winBackOffers_createInstance"
        let type = winBack ? "winBackOffers" : "subscriptionPromotionalOffers"
        let key = winBack ? "offerId" : "offerCode"
        let path = winBack ? "/v1/subscriptions/{id}/winBackOffers" : "/v1/subscriptions/{id}/promotionalOffers"
        guard let data = input.body?["data"], data["type"] == .string(type),
              let subscription = data["relationships"]?["subscription"]?["data"]?.resourceID(ofType: "subscriptions"),
              case .string(let code)? = data["attributes"]?[key], !code.isEmpty else { return false }
        let rows = try await reader.list(path, id: subscription, type: type)
        var candidate: [String: JSONValue]?
        for row in rows {
            if let createdID {
                guard row["id"] == .string(createdID) else { continue }
            } else {
                guard case .string(let value)? = row["attributes"]?[key] else { return false }
                guard code == value else { continue }
            }
            guard candidate == nil else { return false }
            candidate = row
        }
        guard let row = candidate, attributesMatch(data["attributes"], row) else { return false }
        if let parent = row["relationships"]?["subscription"], parent["data"]?.resourceID(ofType: "subscriptions") != subscription { return false }
        return try await prices(input, reader: reader, offer: row)
    }

    // Subscription PATCH can link promotional offer price IDs but cannot inline new promotional price resources.
    static func promotionalPriceIDsMatch(_ prices: JSONValue, offerID: String, reader: ProtectedAPIReader) async throws -> Bool {
        let type = "subscriptionPromotionalOfferPrices"
        guard let ids = prices["data"]?.resourceIDs(ofType: type) else { return false }
        let rows = try await reader.list("/v1/subscriptionPromotionalOffers/{id}/relationships/prices", id: offerID, type: type)
        return JSONValue.array(rows.map(JSONValue.object)).resourceIDs(ofType: type) == ids
    }

    private static func prices(_ input: APIOperationInput, reader: ProtectedAPIReader, offer: [String: JSONValue]) async throws -> Bool {
        guard case .string(let id)? = offer["id"] else { return false }
        if offer["type"] == "winBackOffers" {
            // The inline schema has no territory or price point to compare after Apple replaces the temporary ID.
            guard input.body?["included"] == nil || input.body?["included"] == [],
                  let ids = input.body?["data"]?["relationships"]?["prices"]?["data"]?.resourceIDs(ofType: "winBackOfferPrices"),
                  !ids.isEmpty else { return false }
            let rows = try await reader.list("/v1/winBackOffers/{id}/relationships/prices", id: id, type: "winBackOfferPrices")
            return JSONValue.array(rows.map(JSONValue.object)).resourceIDs(ofType: "winBackOfferPrices") == ids
        }
        let rows = try await reader.list("/v1/subscriptionPromotionalOffers/{id}/prices", id: id,
            type: "subscriptionPromotionalOfferPrices", filters: ["include": ["territory", "subscriptionPricePoint"]])
        return linkedRows(input, rows, relationship: "prices", type: "subscriptionPromotionalOfferPrices") { item, row in
            let point = row["relationships"]?["subscriptionPricePoint"]?["data"]
            if let requested = item["relationships"]?["subscriptionPricePoint"] {
                guard let expected = requested["data"]?.resourceID(ofType: "subscriptionPricePoints") else { return false }
                return point?.resourceID(ofType: "subscriptionPricePoints") == expected
            }
            return item["relationships"]?["territory"] != nil && offer["attributes"]?["offerMode"] == "FREE_TRIAL" && point == .null
        }
    }

    private static func linkedRows(_ input: APIOperationInput, _ rows: [[String: JSONValue]], relationship: String, type: String,
                                   inlineMatches: (JSONValue, [String: JSONValue]) -> Bool) -> Bool {
        guard var retained = input.body?["data"]?["relationships"]?[relationship]?["data"]?.resourceIDs(ofType: type),
              retained.count == rows.count, case .array(var inline) = input.body?["included"] ?? [] else { return false }
        for item in inline {
            guard let id = item.resourceID(ofType: type), retained.remove(id) != nil else { return false }
        }
        var markets = Set<String>()
        for row in rows {
            guard case .string(let id)? = row["id"],
                  let territory = row["relationships"]?["territory"]?["data"]?.resourceID(ofType: "territories"),
                  markets.insert(territory).inserted else { return false }
            if retained.remove(id) != nil { continue }
            let candidates = inline.indices.filter { index in
                let item = inline[index]
                if let market = item["relationships"]?["territory"], market["data"]?.resourceID(ofType: "territories") != territory { return false }
                return inlineMatches(item, row)
            }
            guard candidates.count == 1, let index = candidates.first else { return false }
            inline.remove(at: index)
        }
        return retained.isEmpty && inline.isEmpty
    }

    private static func attributesMatch(_ wanted: JSONValue?, _ row: [String: JSONValue]) -> Bool {
        guard case .object(let fields)? = wanted, !fields.isEmpty else { return false }
        return fields.allSatisfy { row["attributes"]?[$0.key] == $0.value }
    }
}
