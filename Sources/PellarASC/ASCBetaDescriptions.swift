import PellarCore
import Foundation

/// Separate from `ASCBetaAppLocalizationResource` so release fixtures and schemas keep their shape.
public struct ASCBetaDescriptionResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable { public let locale: String?; public let description: String? }
    public struct Relationships: Decodable, Sendable { public let app: ASCToOneRelationship? }
    public let id: String
    public let type: String?
    public let attributes: Attributes?
    public let relationships: Relationships?
    public var configuration: [String: JSONValue] {
        ["locale": attributes?.locale.map(JSONValue.string) ?? .null,
         "description": attributes?.description.map(JSONValue.string) ?? .null]
    }
}

extension ASCClient {
    public func listBetaDescriptions(appID: String) async throws -> [ASCBetaDescriptionResource] {
        try await fetchAll(
            path: "/v1/betaAppLocalizations", query: ["filter[app]": appID, "include": "app"], bound: 1000,
            incomplete: OpsError(code: .remoteStateError, message: "Cannot prove locale uniqueness from a partial localization list."))
    }
    public func getBetaDescription(id: String) async throws -> ASCBetaDescriptionResource {
        try await sendAndDecodeSingle(.init(path: "/v1/betaAppLocalizations/\(id)", query: ["include": "app"]))
    }
    public func createBetaDescription(appID: String, attributes: [String: JSONValue]) async throws -> ASCBetaDescriptionResource {
        let body: JSONValue = .object(["data": .object(["type": "betaAppLocalizations", "attributes": .object(attributes),
            "relationships": .object(["app": .object(["data": .object(["type": "apps", "id": .string(appID)])])])])])
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/betaAppLocalizations", body: CanonicalJSON.data(for: body)))
    }
    public func updateBetaDescription(id: String, description: JSONValue) async throws -> ASCBetaDescriptionResource {
        let body: JSONValue = .object(["data": .object(["type": "betaAppLocalizations", "id": .string(id), "attributes": .object(["description": description])])])
        return try await sendAndDecodeSingle(.init(method: "PATCH", path: "/v1/betaAppLocalizations/\(id)", body: CanonicalJSON.data(for: body)))
    }
}
