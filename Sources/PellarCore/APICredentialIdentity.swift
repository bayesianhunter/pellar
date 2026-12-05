import Foundation

public enum APICredentialIdentity: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case team, individual }
    case team(issuerID: String, keyID: String)
    case individual(keyID: String)

    public var kind: Kind {
        switch self { case .team: .team; case .individual: .individual }
    }
    public var keyID: String {
        switch self { case .team(_, let keyID), .individual(let keyID): keyID }
    }
    public var json: JSONValue {
        switch self {
        case .team(let issuerID, let keyID):
            .object(["kind": "team", "issuerID": .string(issuerID), "keyID": .string(keyID)])
        case .individual(let keyID):
            .object(["kind": "individual", "keyID": .string(keyID)])
        }
    }
    public func validated() throws -> Self {
        guard AssetLibraryPlan.validID(keyID) else { throw Self.invalid() }
        if case .team(let issuerID, _) = self, !AssetLibraryPlan.validID(issuerID) { throw Self.invalid() }
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: json))
        return self
    }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.singleValueContainer().decode([String: JSONValue].self)
        guard case .string(let kind)? = fields["kind"], case .string(let key)? = fields["keyID"] else { throw Self.invalid() }
        switch kind {
        case "team":
            guard Set(fields.keys) == ["kind", "issuerID", "keyID"], case .string(let issuer)? = fields["issuerID"] else { throw Self.invalid() }
            self = .team(issuerID: issuer, keyID: key)
        case "individual":
            guard Set(fields.keys) == ["kind", "keyID"] else { throw Self.invalid() }
            self = .individual(keyID: key)
        default: throw Self.invalid()
        }
        _ = try validated()
    }
    public func encode(to encoder: Encoder) throws {
        _ = try validated()
        var container = encoder.singleValueContainer()
        try container.encode(json)
    }
    private static func invalid() -> OpsError {
        .init(code: .configurationError, message: "Credential identity requires kind and keyID; only team identities require issuerID. Unknown or conflicting identity fields are rejected.")
    }
}
