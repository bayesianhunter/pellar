import Foundation

/// One official operation invocation. Omitted body and an explicit JSON null are distinct.
public struct APIOperationInput: Codable, Equatable, Sendable {
    public let operationID: String
    public let path: [String: JSONValue]
    public let query: [String: JSONValue]
    public let body: JSONValue?
    public let accept: String?
    public init(operationID: String, path: [String: JSONValue] = [:], query: [String: JSONValue] = [:], body: JSONValue? = nil, accept: String? = nil) {
        self.operationID = operationID; self.path = path; self.query = query; self.body = body; self.accept = accept
    }
    private enum CodingKeys: String, CodingKey { case operationID, path, query, body, accept }
    private struct Key: CodingKey { var stringValue: String; var intValue: Int? { nil }; init?(stringValue: String) { self.stringValue = stringValue }; init?(intValue: Int) { return nil } }
    public init(from decoder: any Decoder) throws {
        let all = try decoder.container(keyedBy: Key.self)
        guard Set(all.allKeys.map(\.stringValue)).isSubset(of: ["operationID", "path", "query", "body", "accept"]) else {
            throw OpsError(code: .usageError, message: "Unknown operation input field.")
        }
        let data = try decoder.container(keyedBy: CodingKeys.self)
        operationID = try data.decode(String.self, forKey: .operationID)
        path = try data.decodeIfPresent([String: JSONValue].self, forKey: .path) ?? [:]
        query = try data.decodeIfPresent([String: JSONValue].self, forKey: .query) ?? [:]
        if data.contains(.body) { body = try data.decode(JSONValue.self, forKey: .body) }
        else { body = Optional<JSONValue>.none }
        accept = try data.decodeIfPresent(String.self, forKey: .accept)
    }
}

/// Constructed only by the shared specification builder; never decoded from a grant or journal.
public struct APIPreparedRequest: Encodable, Equatable, Sendable {
    public let operationID: String
    public let method: String
    public let percentEncodedPath: String
    public let percentEncodedQuery: String?
    public let body: JSONValue?
    public let accept: String
    public let specificationSHA256: String
    public let compatibilityProfile: String
    public var isMutation: Bool { !["GET", "HEAD", "OPTIONS"].contains(method) }
    public var requestSHA256: String { get throws { try CanonicalJSON.sha256(of: self) } }
}
