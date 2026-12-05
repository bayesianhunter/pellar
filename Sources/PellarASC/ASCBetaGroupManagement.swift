import PellarCore
import Foundation

extension ASCBetaGroupResource {
    /// Exact mutable/read-only configuration snapshot, preserving unknowns.
    public var configuration: [String: JSONValue] {
        ["name": attributes?.name.map(JSONValue.string) ?? .null,
         "isInternalGroup": attributes?.isInternalGroup.map(JSONValue.bool) ?? .null,
         "hasAccessToAllBuilds": attributes?.hasAccessToAllBuilds.map(JSONValue.bool) ?? .null,
         "publicLinkEnabled": attributes?.publicLinkEnabled.map(JSONValue.bool) ?? .null,
         "publicLinkLimitEnabled": attributes?.publicLinkLimitEnabled.map(JSONValue.bool) ?? .null,
         "publicLinkLimit": attributes?.publicLinkLimit.map(JSONValue.int) ?? .null]
    }
}

extension ASCClient {
    /// Official POST/PATCH shapes; no transport retry or lifecycle inference.
    public func createBetaGroup(appID: String, attributes: [String: JSONValue]) async throws -> ASCBetaGroupResource {
        let body: JSONValue = .object(["data": .object(["type": .string("betaGroups"), "attributes": .object(attributes),
            "relationships": .object(["app": .object(["data": .object(["type": .string("apps"), "id": .string(appID)])])])])])
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/betaGroups", body: CanonicalJSON.data(for: body)))
    }
    public func updateBetaGroup(id: String, attributes: [String: JSONValue]) async throws -> ASCBetaGroupResource {
        let body: JSONValue = .object(["data": .object(["type": .string("betaGroups"), "id": .string(id), "attributes": .object(attributes)])])
        return try await sendAndDecodeSingle(.init(method: "PATCH", path: "/v1/betaGroups/\(id)", body: CanonicalJSON.data(for: body)))
    }
}
