import Foundation

/// Strict JSON pointers for runtime-value locations; no creation or array append.
public enum APIJSONPointer {
    public static func escape(_ token: String) -> String { token.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1") }
    public static func tokens(_ pointer: String) throws -> [String] {
        if pointer.isEmpty { return [] }
        guard pointer.hasPrefix("/"), pointer.utf8.count <= 4096 else { throw invalid() }
        let parts = pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 128 else { throw invalid() }
        return try parts.map { part in
            var output = "", iterator = part.makeIterator()
            while let character = iterator.next() {
                if character != "~" { output.append(character); continue }
                switch iterator.next() { case "0": output.append("~"); case "1": output.append("/"); default: throw invalid() }
            }
            return output
        }
    }
    public static func value(in value: JSONValue, at pointer: String) throws -> JSONValue {
        var current = value
        for token in try tokens(pointer) {
            switch current {
            case .object(let object): guard let next = object[token] else { throw invalid() }; current = next
            case .array(let array): guard let index = index(token, count: array.count) else { throw invalid() }; current = array[index]
            default: throw invalid()
            }
        }
        return current
    }
    public static func replacing(in value: JSONValue, at pointer: String, with replacement: JSONValue) throws -> JSONValue {
        try replace(value, tokens: ArraySlice(tokens(pointer)), replacement: replacement)
    }
    private static func replace(_ value: JSONValue, tokens: ArraySlice<String>, replacement: JSONValue) throws -> JSONValue {
        guard let token = tokens.first else { return replacement }
        switch value {
        case .object(var object):
            guard let child = object[token] else { throw invalid() }
            object[token] = try replace(child, tokens: tokens.dropFirst(), replacement: replacement); return .object(object)
        case .array(var array):
            guard let index = index(token, count: array.count) else { throw invalid() }
            array[index] = try replace(array[index], tokens: tokens.dropFirst(), replacement: replacement); return .array(array)
        default: throw invalid()
        }
    }
    private static func index(_ token: String, count: Int) -> Int? {
        guard let index = Int(token), index >= 0, index < count, String(index) == token else { return nil }; return index
    }
    private static func invalid() -> OpsError { .init(code: .configurationError, message: "A runtime JSON pointer is invalid or does not identify an existing value.") }
}
