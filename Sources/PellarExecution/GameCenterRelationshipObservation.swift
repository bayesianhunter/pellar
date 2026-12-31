import PellarCore

extension ResourceMutationObservation {
    func matchesEmbedded(path: String, id: String, data: JSONValue) async throws -> Bool {
        let parts = input.operationID.split(separator: "_")
        guard parts.count == 3, input.path["id"] == .string(id), target.path == path else { return false }
        let name = String(parts[1])
        let type: String, many: Bool
        switch name {
        case "achievementsV2": (type, many) = ("gameCenterAchievements", true)
        case "leaderboardsV2": (type, many) = ("gameCenterLeaderboards", true)
        case "challengesMinimumPlatformVersions": (type, many) = ("appStoreVersions", true)
        case "activity": (type, many) = ("gameCenterActivities", false)
        case "challenge": (type, many) = ("gameCenterChallenges", false)
        case "leaderboardV2": (type, many) = ("gameCenterLeaderboards", false)
        default: return false
        }
        var query: [String: JSONValue] = ["include": [.string(name)]]
        if many { query["limit[\(name)]"] = 50 }
        let document = try await reader.read(path, id: id, query: query)
        guard document["errors"] == nil, (document["links"]?["next"] ?? .null) == .null,
              let parent = document["data"], parent.resourceID(ofType: target.resourceType) == id,
              let relationship = parent["relationships"]?[name], let actual = relationship["data"],
              (relationship["links"]?["next"] ?? .null) == .null,
              (relationship["meta"]?["paging"]?["nextCursor"] ?? .null) == .null else { return false }
        if !many {
            guard target.method == "PATCH", let expectedID = data.resourceID(ofType: type),
                  APIMutationJournal.validCreatedID(expectedID) else { return false }
            return actual.resourceID(ofType: type) == expectedID
        }
        // These embedded lists have no independent relationship GET for the next page.
        guard case .array(let members) = data, case .array(let rows) = actual,
              let paging = relationship["meta"]?["paging"], paging["total"] == .int(rows.count),
              case .int(let limit)? = paging["limit"], (1...50).contains(limit), rows.count <= limit,
              let expectedIDs = data.resourceIDs(ofType: type), let actualIDs = actual.resourceIDs(ofType: type),
              expectedIDs.allSatisfy(APIMutationJournal.validCreatedID),
              actualIDs.allSatisfy(APIMutationJournal.validCreatedID) else { return false }
        switch target.method {
        case "POST": return !expectedIDs.isEmpty && expectedIDs.isSubset(of: actualIDs)
        case "DELETE": return !expectedIDs.isEmpty && expectedIDs.isDisjoint(with: actualIDs)
        case "PATCH": return members.map { $0["id"] } == rows.map { $0["id"] }
        default: return false
        }
    }
}
