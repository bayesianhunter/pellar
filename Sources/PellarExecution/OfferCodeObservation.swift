import PellarCore

enum OfferCodeObservation {
    static func matchedID(input: APIOperationInput, reader: ProtectedAPIReader, createdID: String?) async throws -> String? {
        guard let data = input.body?["data"], case .string(let type)? = data["type"],
              case .object(let attributes)? = data["attributes"] else { return nil }
        let campaign: String
        switch type {
        case "subscriptionOfferCodes", "subscriptionOfferCodeCustomCodes", "subscriptionOfferCodeOneTimeUseCodes":
            campaign = "subscriptionOfferCodes"
        case "inAppPurchaseOfferCodes", "inAppPurchaseOfferCodeCustomCodes", "inAppPurchaseOfferCodeOneTimeUseCodes":
            campaign = "inAppPurchaseOfferCodes"
        default: return nil
        }
        if input.operationID == type + "_updateInstance" {
            guard let id = data.resourceID(ofType: type), input.path["id"] == .string(id),
                  case .bool(let active)? = attributes["active"] else { return nil }
            let row = try await reader.one("/v1/" + type + "/{id}", id: id, type: type)
            return row["attributes"]?["active"] == .bool(active) ? id : nil
        }

        // Several batches from the same campaign can have identical counts, environments and expiration dates.
        guard input.operationID == type + "_createInstance", type != campaign, let createdID,
              let id = data["relationships"]?["offerCode"]?["data"]?.resourceID(ofType: campaign) else { return nil }
        let collection = type.hasSuffix("CustomCodes") ? "customCodes" : "oneTimeUseCodes"
        let rows = try await reader.list("/v1/" + campaign + "/{id}/" + collection, id: id, type: type)
        guard let row = rows.first(where: { $0["id"] == .string(createdID) }),
              let observed = row["attributes"], observed["active"] == true,
              attributes.allSatisfy({ observed[$0.key] == $0.value }) else { return nil }
        if let link = row["relationships"]?["offerCode"]?["data"], link.resourceID(ofType: campaign) != id { return nil }
        return createdID
    }
}
