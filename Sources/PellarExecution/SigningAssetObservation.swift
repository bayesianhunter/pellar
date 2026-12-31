import PellarCore

enum SigningAssetObservation {
    static func matches(_ input: APIOperationInput, reader: ProtectedAPIReader, createdID: String?) async throws -> Bool? {
        let type = String(input.operationID.prefix { $0 != "_" })
        guard input.operationID == type + "_createInstance" else { return nil }
        guard let id = createdID, let data = input.body?["data"], data["type"] == .string(type),
              case .object(let attributes)? = data["attributes"], !attributes.isEmpty else { return false }
        let links = data["relationships"]
        switch type {
        case "bundleIdCapabilities":
            guard let bundle = links?["bundleId"]?["data"]?.resourceID(ofType: "bundleIds") else { return false }
            let rows = try await reader.list("/v1/bundleIds/{id}/bundleIdCapabilities", id: bundle, type: type)
            guard let actual = rows.first(where: { $0["id"] == .string(id) })?["attributes"],
                  let capability = attributes["capabilityType"], actual["capabilityType"] == capability else { return false }
            guard let settings = attributes["settings"] else { return true }
            return selectionsMatch(settings, actual["settings"])
        case "alternativeDistributionKeys":
            guard case .string(let key)? = attributes["publicKey"], !key.isEmpty else { return false }
            if let app = links?["app"] {
                guard let appID = app["data"]?.resourceID(ofType: "apps") else { return false }
                let row = try await reader.one("/v1/apps/{id}/alternativeDistributionKey", id: appID, type: type, expectedID: nil)
                return row["id"] == .string(id) && row["attributes"]?["publicKey"] == .string(key)
            }
            let keys = try await reader.list("/v1/alternativeDistributionKeys", id: id, type: type, filters: ["exists[app]": false])
            return keys.contains { $0["id"] == .string(id) && $0["attributes"]?["publicKey"] == .string(key) }
        case "certificates":
            // ASC returns the issued certificate, never the CSR. This proves issuance, not private key possession.
            let actual = try await reader.one("/v1/certificates/{id}", id: id, type: type)["attributes"]
            guard case .string(let csr)? = attributes["csrContent"], !csr.isEmpty,
                  let kind = attributes["certificateType"], actual?["certificateType"] == kind,
                  case .string(let content)? = actual?["certificateContent"], !content.isEmpty else { return false }
            return try await certificateLinks(links, id: id, reader: reader)
        case "profiles":
            let actual = try await reader.one("/v1/profiles/{id}", id: id, type: type)["attributes"]
            guard attributes.allSatisfy({ actual?[$0.key] == $0.value }), actual?["profileState"] == "ACTIVE",
                  let links else { return false }
            return try await profileLinks(links, id: id, reader: reader)
        default: return nil
        }
    }

    private static func certificateLinks(_ links: JSONValue?, id: String, reader: ProtectedAPIReader) async throws -> Bool {
        for parent in ["merchantId", "passTypeId"] {
            guard let link = links?[parent] else { continue }
            guard let parentID = link["data"]?.resourceID(ofType: parent + "s") else { return false }
            let certificates = try await reader.list("/v1/" + parent + "s/{id}/relationships/certificates",
                id: parentID, type: "certificates")
            guard certificates.contains(where: { $0["id"] == .string(id) }) else { return false }
        }
        return true
    }

    private static func profileLinks(_ links: JSONValue, id: String, reader: ProtectedAPIReader) async throws -> Bool {
        guard let bundle = links["bundleId"]?["data"]?.resourceID(ofType: "bundleIds") else { return false }
        let linked = try await reader.one("/v1/profiles/{id}/relationships/bundleId", id: id, type: "bundleIds", expectedID: nil)
        guard linked["id"] == .string(bundle) else { return false }
        for name in ["certificates", "devices"] {
            if name == "devices", links[name] == nil { continue }
            guard let expected = links[name]?["data"]?.resourceIDs(ofType: name) else { return false }
            let resources = try await reader.list("/v1/profiles/{id}/relationships/" + name, id: id, type: name)
            guard JSONValue.array(resources.map(JSONValue.object)).resourceIDs(ofType: name) == expected else { return false }
        }
        return true
    }

    // ASC may expand a selection with localized labels and additional disabled options.
    static func selectionsMatch(_ expected: JSONValue, _ actual: JSONValue?, options: Bool = false) -> Bool {
        guard case .array(let selections) = expected, case .array(var available)? = actual else { return expected == actual }
        var seen = Set<String>()
        for item in selections {
            guard case .object(let fields) = item, case .string(let key)? = fields["key"], seen.insert(key).inserted,
                  let index = available.firstIndex(where: { $0["key"] == .string(key) }) else { return false }
            let match = available.remove(at: index)
            for (name, value) in fields {
                if name == "options", !options {
                    guard selectionsMatch(value, match[name], options: true) else { return false }
                } else if match[name] != value { return false }
            }
        }
        for item in available {
            guard options, item["enabled"] == false, case .string(let key)? = item["key"], seen.insert(key).inserted else { return false }
        }
        return true
    }
}
