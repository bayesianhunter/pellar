import PellarCore

/// Compare the requested resource only. A resource match cannot prove delivery, publication or processing.
struct ResourceMutationObservation {
    let target: APIMutationReadback
    let input: APIOperationInput
    let reader: ProtectedAPIReader

    enum AttributeComparison {
        case fields([String: JSONValue])
        case manual(String)
    }

    // ASC returns a lifecycle state in place of write-only action flags.
    static func attributeComparison(_ input: APIOperationInput) -> AttributeComparison {
        let data = input.body?["data"]
        guard case .object(var attrs) = data?["attributes"] ?? [:] else { return .manual("The requested attributes cannot be compared.") }
        switch input.operationID {
        case "accessibilityDeclarations_updateInstance":
            if let publish = attrs.removeValue(forKey: "publish") {
                guard publish == true else { return .manual("Check the accessibility declaration's publication state.") }
                attrs["state"] = "PUBLISHED"
            }
        case "nominations_createInstance", "nominations_updateInstance":
            let submitted = attrs.removeValue(forKey: "submitted")
            let archived = attrs.removeValue(forKey: "archived")
            switch (submitted, archived) {
            case (nil, nil): break
            case (.bool(true)?, nil), (.bool(true)?, .bool(false)?): attrs["state"] = "SUBMITTED"
            case (.bool(false)?, nil), (.bool(false)?, .bool(false)?): attrs["state"] = "DRAFT"
            case (nil, .bool(true)?): attrs["state"] = "ARCHIVED"
            default: return .manual("The nomination flags do not identify one unambiguous state.")
            }
            if case .object(let relationships)? = data?["relationships"] {
                for (name, link) in relationships {
                    guard let rule = nominationLinks[name], case .array(let ids)? = link["data"], ids.count <= rule.limit else {
                        return .manual("Check the nomination's complete related records beyond the embedded list limit.")
                    }
                }
            }
        case "ciBuildRuns_createInstance":
            if attrs["clean"] != nil || data?["relationships"]?["buildRun"] != nil {
                return .manual("A build run does not expose its clean-build flag or original retry target. Check the Xcode Cloud run and build log.")
            }
        case "appClipAdvancedExperiences_updateInstance" where attrs["removed"] != nil:
            return .manual("Check the App Clip experience on the original App Clip. Removal is not returned as an attribute.")
        default: break
        }
        return .fields(attrs)
    }

    private static let nominationLinks: [String: (type: String, limit: Int)] = [
        "relatedApps": ("apps", 50), "inAppEvents": ("appEvents", 50), "supportedTerritories": ("territories", 200),
    ]

    private var pathID: String? {
        guard case .string(let id)? = input.path["id"], APIMutationJournal.validCreatedID(id) else { return nil }
        return id
    }

    private var preorderIDs: Set<String>? {
        guard input.operationID == "endAppAvailabilityPreOrders_createInstance" else { return nil }
        return input.body?["data"]?["relationships"]?["territoryAvailabilities"]?["data"]?.resourceIDs(ofType: target.resourceType)
    }

    /// A missing child under an arbitrary parent would be a false positive after deletion.
    func verifyParent() async throws {
        guard let parent = target.parentID, let path = target.path else { throw invalidParent }
        if target.resourceType == "gameCenterDetailPlayers", input.body?["data"]?["attributes"]?["blocked"] == true {
            _ = try await reader.one("/v1/gameCenterDetails/{id}", id: parent, type: "gameCenterDetails")
            return
        }
        if target.method == "POST", preorderIDs == nil {
            guard case .object(let rels)? = input.body?["data"]?["relationships"],
                  rels.values.contains(where: { $0["data"]?.resourceID(ofType: parentType(path)) == parent }),
                  target.leaderboardID == nil || rels["gameCenterLeaderboard"]?["data"]?.resourceID(ofType: "gameCenterLeaderboards") == target.leaderboardID
            else { throw invalidParent }
            return
        }
        let ids = preorderIDs ?? Set([pathID].compactMap { $0 })
        guard !ids.isEmpty else { throw invalidParent }
        let rows = try await children(path, parent: parent)
        guard let found = JSONValue.array(rows.map(JSONValue.object)).resourceIDs(ofType: target.resourceType),
              ids.isSubset(of: found) else { throw invalidParent }
    }

    private var invalidParent: OpsError {
        ProtectedAPIAction.rejected("The original parent did not prove the selected child IDs. Verify --parent-id before dispatch.")
    }

    private func parentType(_ path: String) -> String {
        target.leaderboardID == nil ? String(path.split(separator: "/")[1]) : "gameCenterLeaderboardSets"
    }

    private func children(_ path: String, parent: String) async throws -> [[String: JSONValue]] {
        if let board = target.leaderboardID {
            return try await reader.list(path, id: parent, type: target.resourceType, filters: [
                "filter[gameCenterLeaderboardSet]": [.string(parent)], "filter[gameCenterLeaderboard]": [.string(board)]])
        }
        if target.resourceType == "betaAppClipInvocationLocalizations" {
            let name = target.resourceType
            let doc = try await reader.read(path, id: parent, query: ["include": [.string(name)], "limit[betaAppClipInvocationLocalizations]": 50])
            guard doc["data"]?.resourceID(ofType: "betaAppClipInvocations") == parent,
                  let linkage = doc["data"]?["relationships"]?[name],
                  (linkage["links"]?["next"] ?? .null) == .null, (linkage["meta"]?["paging"]?["nextCursor"] ?? .null) == .null,
                  (doc["links"]?["next"] ?? .null) == .null,
                  let ids = linkage["data"]?.resourceIDs(ofType: name), linkage["meta"]?["paging"]?["total"] == .int(ids.count),
                  case .array(let rows) = doc["included"] ?? [], JSONValue.array(rows).resourceIDs(ofType: name) == ids
            else { throw invalidParent }
            return rows.compactMap { if case .object(let row) = $0 { return row }; return nil }
        }
        if target.kind == .parentList { return try await reader.list(path, id: parent, type: target.resourceType) }
        let document = try await reader.read(path, id: parent, query: [:])
        if document["data"] == .null { return [] }
        guard case .object(let row)? = document["data"], row["type"] == .string(target.resourceType),
              case .string(let id)? = row["id"], APIMutationJournal.validCreatedID(id) else { throw invalidParent }
        return [row]
    }

    func matches(createdID: String?) async throws -> Bool {
        guard let path = target.path else { return false }
        let data = input.body?["data"]
        switch target.kind {
        case .instance:
            guard let id = target.method == "POST" ? createdID : pathID else { return false }
            if target.method == "DELETE" { return try await reader.confirmedMissing(path, id: id) }
            if target.resourceType == "nominations", case .object(let rels)? = data?["relationships"], !rels.isEmpty {
                return try await matchesNomination(path: path, id: id, relationships: rels)
            }
            let include = try await reader.supportedIncludes(path, id: id, relationships: data?["relationships"])
            let row = try await reader.one(path, id: id, type: target.resourceType, include: include)
            return try await matchesFields(row, path: path, id: id)
        case .collection:
            guard let id = pathID else { return false }
            let rows = try await reader.list(path, id: id, type: target.resourceType)
            guard let row = rows.first(where: { $0["id"] == .string(id) }) else { return false }
            return try await matchesFields(row, path: nil, id: id)
        case .embeddedRelationship:
            guard let id = pathID, let data else { return false }
            return try await matchesEmbedded(path: path, id: id, data: data)
        case .relationship, .inverse:
            guard let id = pathID, let data else { return false }
            if case .array(let members) = data {
                guard let name = path.split(separator: "/").last,
                      let type = Self.linkageType(members, fallback: String(name)),
                      let ids = data.resourceIDs(ofType: type), ids.count <= 1000,
                      ids.allSatisfy(PhasedReleasePolicyContext.validResourceID) else { return false }
                if target.kind == .inverse {
                    guard target.method == "DELETE", !ids.isEmpty, ids.count <= 100 else { return false }
                    for member in ids.sorted() {
                        let rows = try await reader.list(path, id: member, type: target.resourceType)
                        if rows.contains(where: { $0["id"] == .string(id) }) { return false }
                    }
                    return true
                }
                let rows = try await reader.list(path, id: id, type: type, preserveOrder: true)
                let result = rows.compactMap { JSONValue.object($0).resourceID(ofType: type) }
                switch target.method {
                case "DELETE": return !ids.isEmpty && ids.isDisjoint(with: result)
                case "POST": return !ids.isEmpty && ids.isSubset(of: result)
                default: return result == members.compactMap { $0.resourceID(ofType: type) }
                }
            }
            let document = try await reader.read(path, id: id, query: [:])
            return Self.sameLinkage(data, document["data"])
        case .parentList, .parentResource:
            guard let parent = target.parentID else { return false }
            let rows = try await children(path, parent: parent)
            if let ids = preorderIDs {
                return !ids.isEmpty && ids.allSatisfy { wanted in
                    rows.contains { $0["id"] == .string(wanted) && $0["attributes"]?["preOrderEnabled"] == false }
                }
            }
            guard let id = target.method == "POST" ? createdID : pathID else { return false }
            let found = rows.filter { $0["id"] == .string(id) }
            if target.method == "DELETE" { return found.isEmpty }
            if target.resourceType == "gameCenterDetailPlayers", data?["attributes"]?["blocked"] == false {
                guard data?["attributes"] == ["blocked": false] else { return false }
                return found.isEmpty && data?.resourceID(ofType: target.resourceType) == id
            }
            guard found.count == 1 else { return false }
            return try await matchesFields(found[0], path: nil, id: id)
        case .responseOnly: return false
        }
    }

    // Nominations expose related apps, events and territories only through bounded includes.
    private func matchesNomination(path: String, id: String, relationships: [String: JSONValue]) async throws -> Bool {
        var query: [String: JSONValue] = ["include": .array(relationships.keys.sorted().map(JSONValue.string))]
        for name in relationships.keys {
            guard let rule = Self.nominationLinks[name] else { return false }
            query["limit[" + name + "]"] = .int(rule.limit)
        }
        let document = try await reader.read(path, id: id, query: query)
        guard (document["links"]?["next"] ?? .null) == .null,
              let resource = document["data"], resource.resourceID(ofType: "nominations") == id,
              case .object(let row) = resource else { return false }
        return try await matchesFields(row, path: nil, id: id)
    }

    private func matchesFields(_ row: [String: JSONValue], path: String?, id: String) async throws -> Bool {
        guard case .object(let data)? = input.body?["data"], data["type"] == .string(target.resourceType),
              data["id"] == nil || data["id"] == .string(id),
              input.body?["included"] == nil || input.body?["included"] == [],
              Set(data.keys).isSubset(of: ["type", "id", "attributes", "relationships"]),
              case .fields(let attrs) = Self.attributeComparison(input),
              case .object(let rels) = data["relationships"] ?? [:],
              !attrs.isEmpty || !rels.isEmpty || target.method == "POST" else { return false }
        for (name, expected) in attrs {
            let actual = row["attributes"]?[name]
            if input.operationID == "bundleIdCapabilities_updateInstance", name == "settings" {
                guard SigningAssetObservation.selectionsMatch(expected, actual) else { return false }
            } else if actual != expected { return false }
        }
        for (name, rel) in rels {
            guard let expected = rel["data"] else { return false }
            if target.resourceType == "nominations" {
                guard let rule = Self.nominationLinks[name], let link = row["relationships"]?[name],
                      let ids = expected.resourceIDs(ofType: rule.type), link["data"]?.resourceIDs(ofType: rule.type) == ids,
                      (link["links"]?["next"] ?? .null) == .null, let paging = link["meta"]?["paging"],
                      (paging["nextCursor"] ?? .null) == .null, paging["total"] == .int(ids.count),
                      case .int(let limit)? = paging["limit"], (1...rule.limit).contains(limit), ids.count <= limit else { return false }
                continue
            }
            if let path, await reader.hasRead(path + "/relationships/" + name) {
                let relationship = path + "/relationships/" + name
                if case .array(let members) = expected {
                    guard let type = Self.linkageType(members, fallback: name),
                          expected.resourceIDs(ofType: type) != nil else { return false }
                    let actual = try await reader.list(relationship, id: id, type: type, preserveOrder: true)
                    guard members.compactMap({ $0.resourceID(ofType: type) }) ==
                            actual.compactMap({ JSONValue.object($0).resourceID(ofType: type) }) else { return false }
                } else {
                    let document = try await reader.read(relationship, id: id, query: [:])
                    guard Self.sameLinkage(expected, document["data"]) else { return false }
                }
            } else {
                // Embedded to-many data may be a truncated first page.
                if case .array = expected { return false }
                if let value = row["relationships"]?[name]?["data"] {
                    guard Self.sameLinkage(expected, value) else { return false }
                } else if let scope = target.path, let parent = target.parentID,
                          expected.resourceID(ofType: parentType(scope)) == parent {
                    continue
                } else if let board = target.leaderboardID, expected.resourceID(ofType: "gameCenterLeaderboards") == board {
                    continue
                } else {
                    guard case .string(let parentType)? = expected["type"],
                          let parentID = expected.resourceID(ofType: parentType),
                          let reverse = await reader.reverseCollection(parentType: parentType, childType: target.resourceType)
                    else { return false }
                    let children = try await reader.list(reverse, id: parentID, type: target.resourceType)
                    guard children.contains(where: { $0["id"] == .string(id) }) else { return false }
                }
            }
        }
        return true
    }

    private static func linkageType(_ members: [JSONValue], fallback: String) -> String? {
        if members.isEmpty { return fallback }
        guard case .string(let type)? = members.first?["type"] else { return nil }
        return type
    }

    private static func sameLinkage(_ expected: JSONValue, _ actual: JSONValue?) -> Bool {
        if expected == .null { return actual == .null }
        guard case .string(let type)? = expected["type"], let id = expected.resourceID(ofType: type) else { return false }
        return actual?.resourceID(ofType: type) == id
    }
}
