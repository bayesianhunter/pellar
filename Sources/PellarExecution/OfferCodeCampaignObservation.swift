import PellarCore

enum OfferCodeCampaignObservation {
    static func matchedID(input: APIOperationInput, reader: ProtectedAPIReader, createdID: String?) async throws -> String? {
        let subscription: Bool
        switch input.operationID {
        case "subscriptionOfferCodes_createInstance": subscription = true
        case "inAppPurchaseOfferCodes_createInstance": subscription = false
        default: return nil
        }
        let campaign = subscription ? "subscriptionOfferCodes" : "inAppPurchaseOfferCodes"
        let price = subscription ? "subscriptionOfferCodePrices" : "inAppPurchaseOfferPrices"
        let parent = subscription ? "subscription" : "inAppPurchase"
        let path = subscription ? "/v1/subscriptions/{id}/offerCodes" : "/v2/inAppPurchases/{id}/offerCodes"
        guard let data = input.body?["data"], data["type"] == .string(campaign),
              case .object(let terms)? = data["attributes"], case .string(let name)? = terms["name"], !name.isEmpty,
              let eligibility = eligibilities(terms["customerEligibilities"]),
              let parentID = data["relationships"]?[parent]?["data"]?.resourceID(ofType: parent + "s"),
              let ids = data["relationships"]?["prices"]?["data"]?.resourceIDs(ofType: price), !ids.isEmpty,
              let included = input.body?["included"], included.resourceIDs(ofType: price) == ids,
              case .array(let prices) = included else { return nil }
        if subscription {
            guard case .string? = terms["targetSubscriptionPlanType"] else { return nil }
        }

        let campaigns = try await reader.list(path, id: parentID, type: campaign)
        var candidate: [String: JSONValue]?
        for row in campaigns {
            if let createdID {
                guard row["id"] == .string(createdID) else { continue }
            } else {
                guard case .string(let observedName)? = row["attributes"]?["name"] else { return nil }
                guard observedName == name else { continue }
            }
            guard candidate == nil else { return nil }
            candidate = row
        }
        guard let row = candidate, case .string(let id)? = row["id"],
              let attributes = row["attributes"], attributes["active"] == true,
              eligibility == eligibilities(attributes["customerEligibilities"]),
              terms.allSatisfy({ $0.key == "customerEligibilities" || attributes[$0.key] == $0.value }) else { return nil }
        if let link = row["relationships"]?[parent], link["data"]?.resourceID(ofType: parent + "s") != parentID { return nil }

        // Inline IDs are local to the POST. Fetch the full price list because an included relationship can be truncated.
        let point = subscription ? "subscriptionPricePoint" : "pricePoint"
        let rows = try await reader.list("/v1/" + campaign + "/{id}/prices", id: id, type: price,
            filters: ["include": ["territory", .string(point)]])
        guard rows.count == prices.count else { return nil }
        let pointType = subscription ? "subscriptionPricePoints" : "inAppPurchasePricePoints"
        var territories = Set<String>(), remaining = prices
        for item in rows {
            guard let actual = item["relationships"],
                  let territory = actual["territory"]?["data"]?.resourceID(ofType: "territories"),
                  territories.insert(territory).inserted else { return nil }
            let candidates = remaining.indices.filter { index in
                guard let wanted = remaining[index]["relationships"] else { return false }
                if let market = wanted["territory"], market["data"]?.resourceID(ofType: "territories") != territory { return false }
                if let requested = wanted[point] {
                    guard let pointID = requested["data"]?.resourceID(ofType: pointType) else { return false }
                    return actual[point]?["data"]?.resourceID(ofType: pointType) == pointID
                }
                return wanted["territory"] != nil && (!subscription || terms["offerMode"] == "FREE_TRIAL") && actual[point]?["data"] == .null
            }
            guard candidates.count == 1, let index = candidates.first else { return nil }
            remaining.remove(at: index)
        }
        return id
    }

    private static func eligibilities(_ value: JSONValue?) -> Set<String>? {
        guard case .array(let values)? = value, !values.isEmpty else { return nil }
        var result = Set<String>()
        for value in values {
            guard case .string(let name) = value, result.insert(name).inserted else { return nil }
        }
        return result
    }
}
