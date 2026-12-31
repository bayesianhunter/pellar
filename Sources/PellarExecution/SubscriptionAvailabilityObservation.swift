import PellarCore

extension ProtectedAPIReader {
    func matchesSubscriptionAvailability(_ operation: ProductConfiguration, input: APIOperationInput) async throws -> Bool {
        guard let data = input.body?["data"] else { return false }
        let territories = operation == .replaceTerritories ? data : data["relationships"]?["availableTerritories"]?["data"]
        let future = data["attributes"]?["availableInNewTerritories"]
        let resource = operation == .legacyAvailability ? "subscriptionAvailabilities" : "subscriptionPlanAvailabilities"
        let availabilityID: String
        switch operation {
        case .legacyAvailability, .planAvailability:
            guard let subscription = data["relationships"]?["subscription"]?["data"]?.resourceID(ofType: "subscriptions"),
                  territories != nil else { return false }
            let availability: [String: JSONValue]
            if operation == .legacyAvailability {
                availability = try await one("/v1/subscriptions/{id}/subscriptionAvailability", id: subscription,
                    type: resource, expectedID: nil)
            } else {
                guard case .string(let plan)? = data["attributes"]?["planType"] else { return false }
                let plans = try await list("/v1/subscriptions/{id}/planAvailabilities", id: subscription, type: resource)
                let matches = plans.filter { $0["attributes"]?["planType"] == .string(plan) }
                guard matches.count == 1, let match = matches.first else { return false }
                availability = match
            }
            guard case .string(let id)? = availability["id"],
                  future == nil || availability["attributes"]?["availableInNewTerritories"] == future else { return false }
            availabilityID = id
        case .updatePlanAvailability, .replaceTerritories:
            guard case .string(let id)? = input.path["id"], future != nil || territories != nil else { return false }
            if operation == .updatePlanAvailability {
                guard data.resourceID(ofType: resource) == id else { return false }
                if let future {
                    let availability = try await one("/v1/subscriptionPlanAvailabilities/{id}", id: id, type: resource)
                    guard availability["attributes"]?["availableInNewTerritories"] == future else { return false }
                }
            }
            availabilityID = id
        default: return false
        }
        guard let territories else { return true }
        guard let expected = territories.resourceIDs(ofType: "territories") else { return false }
        let rows = try await list("/v1/" + resource + "/{id}/availableTerritories", id: availabilityID, type: "territories")
        return JSONValue.array(rows.map(JSONValue.object)).resourceIDs(ofType: "territories") == expected
    }
}
