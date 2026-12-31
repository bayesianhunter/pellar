import PellarCore

enum TeamAndSubmissionObservation {
    static func matches(_ input: APIOperationInput, reader: ProtectedAPIReader, createdID: String?) async throws -> Bool? {
        let data = input.body?["data"]
        switch input.operationID {
        case "inAppPurchaseSubmissions_createInstance", "subscriptionSubmissions_createInstance":
            let iap = input.operationID == "inAppPurchaseSubmissions_createInstance"
            let type = iap ? "inAppPurchases" : "subscriptions"
            let relationship = iap ? "inAppPurchaseV2" : "subscription"
            guard let id = data?["relationships"]?[relationship]?["data"]?.resourceID(ofType: type) else { return false }
            let row = try await reader.one(iap ? "/v2/inAppPurchases/{id}" : "/v1/subscriptions/{id}", id: id, type: type)
            return inReview(row["attributes"]?["state"])
        case "subscriptionGroupSubmissions_createInstance":
            guard let id = data?["relationships"]?["subscriptionGroup"]?["data"]?.resourceID(ofType: "subscriptionGroups") else { return false }
            // A group has no review state of its own. A second draft makes its target ambiguous.
            let versions = try await reader.list("/v1/subscriptionGroups/{id}/versions", id: id, type: "subscriptionGroupVersions")
            var reviewing = 0
            for version in versions {
                if let group = version["relationships"]?["subscriptionGroup"]?["data"], group.resourceID(ofType: "subscriptionGroups") != id { return false }
                guard case .string(let state)? = version["attributes"]?["state"] else { return false }
                if inReview(.string(state)) { reviewing += 1 }
                else if !["APPROVED", "REPLACED_WITH_NEW_VERSION", "REJECTED", "DEVELOPER_REJECTED"].contains(state) { return false }
            }
            return reviewing == 1
        case "userInvitations_createInstance":
            guard let createdID, let data, data["type"] == "userInvitations" else { return false }
            return try await teamMember(data, reader: reader, type: "userInvitations", id: createdID)
        default: break
        }

        guard case .string(let id)? = input.path["id"] else { return false }
        switch input.operationID {
        case "users_updateInstance":
            guard let data, data.resourceID(ofType: "users") == id else { return false }
            return try await teamMember(data, reader: reader, type: "users", id: id)
        case "users_visibleApps_createToManyRelationship", "users_visibleApps_deleteToManyRelationship", "users_visibleApps_replaceToManyRelationship":
            guard let wanted = data?.resourceIDs(ofType: "apps") else { return false }
            let user = try await reader.one("/v1/users/{id}", id: id, type: "users")
            guard user["attributes"]?["allAppsVisible"] == false else { return false }
            let current = try await visibleApps(reader: reader, type: "users", id: id)
            switch input.operationID {
            case "users_visibleApps_createToManyRelationship": return !wanted.isEmpty && wanted.isSubset(of: current)
            case "users_visibleApps_deleteToManyRelationship": return !wanted.isEmpty && wanted.isDisjoint(with: current)
            default: return wanted == current
            }
        default: return nil
        }
    }

    private static func inReview(_ state: JSONValue?) -> Bool {
        state == "WAITING_FOR_REVIEW" || state == "IN_REVIEW"
    }

    private static func teamMember(_ data: JSONValue, reader: ProtectedAPIReader, type: String, id: String) async throws -> Bool {
        let row = try await reader.one("/v1/" + type + "/{id}", id: id, type: type)
        guard case .object(let attributes) = data["attributes"] ?? [:], let current = row["attributes"] else { return false }
        for (key, value) in attributes {
            if key == "roles" {
                guard let wanted = roles(value), roles(current[key]) == wanted else { return false }
            } else if value == .null || current[key] != value { return false }
        }
        guard let apps = data["relationships"]?["visibleApps"] else { return !attributes.isEmpty }
        guard current["allAppsVisible"] == false, let wanted = apps["data"]?.resourceIDs(ofType: "apps") else { return false }
        return try await visibleApps(reader: reader, type: type, id: id) == wanted
    }

    private static func visibleApps(reader: ProtectedAPIReader, type: String, id: String) async throws -> Set<String> {
        let rows = try await reader.list("/v1/" + type + "/{id}/visibleApps", id: id, type: "apps")
        return Set(rows.compactMap { if case .string(let id)? = $0["id"] { id } else { nil } })
    }

    private static func roles(_ value: JSONValue?) -> Set<String>? {
        guard case .array(let values)? = value else { return nil }
        let roles = Set<String>(values.compactMap { if case .string(let role) = $0 { role } else { nil } })
        return roles.count == values.count ? roles : nil
    }
}
