import Foundation

/// The wire form is frozen: one line, sorted keys, unescaped slashes, and
/// all five keys present with explicit `null`s.
public struct Envelope: Equatable, Sendable {
    public let ok: Bool
    public let command: String
    public let data: JSONValue?
    public let error: ErrorPayload?
    public let contractVersion: String

    public struct ErrorPayload: Equatable, Sendable {
        public let code: String
        public let message: String
        public let details: JSONValue?

        init(code: String, message: String, details: [String: JSONValue]? = nil) {
            self.code = code
            self.message = message
            self.details = details.map { .object($0) }
        }
    }

    /// Private so a contract-violating shape cannot be constructed.
    private init(
        ok: Bool,
        command: String,
        data: JSONValue?,
        error: ErrorPayload?,
        contractVersion: String = ContractInfo.version
    ) {
        self.ok = ok
        self.command = command
        self.data = data
        self.error = error
        self.contractVersion = contractVersion
    }

    public static func success(command: String, data: [String: JSONValue]?) -> Envelope {
        Envelope(ok: true, command: command, data: data.map { .object($0) }, error: nil)
    }

    public static func failure(
        command: String,
        code: OpsErrorCode,
        message: String,
        details: [String: JSONValue]? = nil
    ) -> Envelope {
        Envelope(
            ok: false,
            command: command,
            data: nil,
            error: ErrorPayload(code: code.rawValue, message: message, details: details)
        )
    }
}

extension Envelope.ErrorPayload: Codable {
    private enum CodingKeys: String, CodingKey {
        case code, message, details
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let details = try container.decodeIfPresent(JSONValue.self, forKey: .details)
        switch details {
        case .none, .some(.object):
            break
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .details,
                in: container,
                debugDescription: "error.details must be an object when present"
            )
        }
        self.code = try container.decode(String.self, forKey: .code)
        self.message = try container.decode(String.self, forKey: .message)
        self.details = details
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .code)
        try container.encode(message, forKey: .message)
        // Omitted when absent, unlike the top-level explicit nulls.
        try container.encodeIfPresent(details, forKey: .details)
    }
}

extension Envelope: Codable {
    private enum CodingKeys: String, CodingKey {
        case ok, command, data, error, contractVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let ok = try container.decode(Bool.self, forKey: .ok)
        let data = try container.decodeIfPresent(JSONValue.self, forKey: .data)
        let error = try container.decodeIfPresent(ErrorPayload.self, forKey: .error)

        switch data {
        case .none, .some(.object):
            break
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .data,
                in: container,
                debugDescription: "data must be an object or null"
            )
        }
        guard ok == (error == nil) else {
            throw DecodingError.dataCorruptedError(
                forKey: .ok,
                in: container,
                debugDescription: "ok must be true iff error is null"
            )
        }
        guard ok || data == nil else {
            throw DecodingError.dataCorruptedError(
                forKey: .data,
                in: container,
                debugDescription: "data must be null on failure"
            )
        }

        self.ok = ok
        self.command = try container.decode(String.self, forKey: .command)
        self.data = data
        self.error = error
        self.contractVersion = try container.decode(String.self, forKey: .contractVersion)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ok, forKey: .ok)
        try container.encode(command, forKey: .command)
        // Not encodeIfPresent: nil must serialize as explicit null.
        try container.encode(data, forKey: .data)
        try container.encode(error, forKey: .error)
        try container.encode(contractVersion, forKey: .contractVersion)
    }
}

public enum EnvelopeEncoding {
    public static func encode(_ envelope: Envelope) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(envelope),
            let string = String(data: data, encoding: .utf8)
        else {
            // Unreachable; keeps stdout valid JSON in --json mode regardless.
            return #"{"command":"unknown","contractVersion":"\#(ContractInfo.version)","data":null,"error":{"code":"internal_error","message":"envelope encoding failed"},"ok":false}"#
        }
        return string
    }
}
