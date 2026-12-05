import CryptoKit
import CoreFoundation
import Foundation
public enum CanonicalJSON {
    public static func value(from data: Data) throws -> JSONValue {
        try jsonValue(JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed))
    }
    public static func data<T: Encodable>(for value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    public static func string<T: Encodable>(for value: T) throws -> String {
        guard let string = String(data: try data(for: value), encoding: .utf8) else {
            throw ReleasePlanValidationError(issues: ["canonical JSON is not UTF-8"])
        }
        return string
    }

    public static func sha256<T: Encodable>(of value: T) throws -> String {
        SHA256.hash(data: try data(for: value)).map { String(format: "%02x", $0) }.joined()
    }

    public static func object<T: Encodable>(from value: T) throws -> [String: JSONValue] {
        let raw = try JSONSerialization.jsonObject(with: data(for: value))
        guard let dictionary = raw as? [String: Any] else {
            throw ReleasePlanValidationError(issues: ["canonical value is not a JSON object"])
        }
        return try dictionary.mapValues(jsonValue)
    }

    private static func jsonValue(_ value: Any) throws -> JSONValue {
        switch value {
        case is NSNull: return .null
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return .bool(value.boolValue)
            }
            if let integer = Int(value.stringValue) { return .int(integer) }
            if let integer = Int(exactly: value.doubleValue) { return .int(integer) }
            return .double(value.doubleValue)
        case let value as String: return .string(value)
        case let value as [Any]: return .array(try value.map(jsonValue))
        case let value as [String: Any]: return .object(try value.mapValues(jsonValue))
        default:
            throw ReleasePlanValidationError(issues: ["unsupported canonical JSON value"])
        }
    }
}
