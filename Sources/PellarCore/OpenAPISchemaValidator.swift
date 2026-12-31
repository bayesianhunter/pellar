import Foundation

/// Formats and discriminators are annotations; composition is always validated.
public struct OpenAPISchemaValidator: Sendable {
    public enum Mode: Sendable { case request, response }
    private let document: [String: JSONValue]

    public init(document: [String: JSONValue]) { self.document = document }

    public func validate(_ value: JSONValue, schema: JSONValue, mode: Mode = .request, location: String = "$") throws {
        var state = State()
        try validate(value, schema: schema, mode: mode, location: location, state: &state)
    }

    /// Apple answers null for a field that has no value, often without declaring it nullable. An optional
    /// null counts as absent and is returned by JSON Pointer. Every other mismatch still fails.
    func validateResponse(_ value: JSONValue, schema: JSONValue, emptyDataAllowed: Bool) throws -> [String] {
        let root = "$.response"
        var state = State(absent: [], emptyData: emptyDataAllowed ? root + "/data" : nil)
        try validate(value, schema: schema, mode: .response, location: root, state: &state)
        return (state.absent ?? []).map { String($0.dropFirst(root.count)) }.sorted()
    }

    private func validate(_ value: JSONValue, schema: JSONValue, mode: Mode, location: String, state: inout State) throws {
        do {
            try inspectJSON(value, location: location, depth: 0, state: &state)
            try check(value, schema: schema, mode: mode, location: location, depth: 0, state: &state)
        } catch let failure as Failure {
            throw OpsError(code: .usageError, message: "JSON does not satisfy the OpenAPI schema.",
                           details: ["location": .string(failure.location), "rule": .string(failure.rule)])
        }
    }

    private struct Failure: Error { let location: String; let rule: String; var fatal = false }
    private struct Visit: Hashable { let pointer: String; let location: String }
    private struct State {
        var remaining = 100_000
        var references: Set<Visit> = []
        /// Optional nulls treated as absent; nil keeps null strict.
        var absent: Set<String>?
        var emptyData: String?
        mutating func step(_ location: String, depth: Int) throws {
            guard depth <= 128, remaining > 0 else { throw Failure(location: location, rule: "validation_budget", fatal: true) }
            remaining -= 1
        }
    }

    private func inspectJSON(_ value: JSONValue, location: String, depth: Int, state: inout State) throws {
        try state.step(location, depth: depth)
        switch value {
        case .double(let number) where !number.isFinite: throw Failure(location: location, rule: "finite_number")
        case .array(let items):
            for item in items { try inspectJSON(item, location: location, depth: depth + 1, state: &state) }
        case .object(let object):
            // Input-controlled dictionary keys are never added to diagnostics.
            for item in object.values { try inspectJSON(item, location: location, depth: depth + 1, state: &state) }
        default: break
        }
    }

    private func check(_ value: JSONValue, schema: JSONValue, mode: Mode, location: String,
                       depth: Int, state: inout State) throws {
        try state.step(location, depth: depth)
        guard case .object(let fields) = schema else { throw Failure(location: location, rule: "schema_object", fatal: true) }
        // Apple's explicit nullable permits null even beside $ref or a non-null enum.
        // That is not evidence a live endpoint accepts clearing the field.
        if value == .null && fields["nullable"] == .bool(true) { return }
        if let reference = fields["$ref"] {
            guard case .string(let reference) = reference else { throw Failure(location: location, rule: "local_reference", fatal: true) }
            let (pointer, target) = try resolve(reference, location: location, state: &state)
            let visit = Visit(pointer: pointer, location: location)
            guard state.references.insert(visit).inserted else { throw Failure(location: location, rule: "reference_cycle", fatal: true) }
            defer { state.references.remove(visit) }
            // Other Reference Object siblings are ignored under OpenAPI 3.0.
            try check(value, schema: target, mode: mode, location: location, depth: depth + 1, state: &state)
            return
        }
        // Unsupported rules are rejected, not ignored, so the accepted input never widens silently.
        for keyword in ["not", "multipleOf", "minLength", "maxLength", "minItems", "maxItems", "uniqueItems", "minProperties", "maxProperties"] where fields[keyword] != nil {
            throw Failure(location: location, rule: "unsupported_schema_keyword", fatal: true)
        }
        if let type = fields["type"] {
            guard case .string(let type) = type else { throw Failure(location: location, rule: "schema_type", fatal: true) }
            let valid: Bool
            switch (type, value) {
            case ("object", .object), ("array", .array), ("string", .string), ("boolean", .bool),
                 ("number", .int), ("number", .double), ("integer", .int): valid = true
            case ("integer", .double(let number)): valid = number.rounded(.towardZero) == number
            case ("object", _), ("array", _), ("string", _), ("boolean", _), ("number", _), ("integer", _): valid = false
            default: throw Failure(location: location, rule: "schema_type", fatal: true)
            }
            guard valid else { throw Failure(location: location, rule: "type") }
        }
        if let enumeration = fields["enum"] {
            guard case .array(let cases) = enumeration else { throw Failure(location: location, rule: "schema_enum", fatal: true) }
            var matched = false
            for candidate in cases where !matched { matched = try equivalent(value, candidate, location: location, depth: depth + 1, state: &state) }
            guard matched else { throw Failure(location: location, rule: "enum") }
        }
        for keyword in ["allOf", "anyOf", "oneOf"] {
            guard let composition = fields[keyword] else { continue }
            guard case .array(let branches) = composition, !branches.isEmpty else { throw Failure(location: location, rule: "schema_composition", fatal: true) }
            var matches = 0
            for branch in branches {
                let absent = state.absent
                do {
                    try check(value, schema: branch, mode: mode, location: location, depth: depth + 1, state: &state)
                    matches += 1
                } catch let failure as Failure {
                    if failure.fatal || keyword == "allOf" { throw failure }
                    state.absent = absent
                }
            }
            guard keyword == "allOf" || (keyword == "anyOf" ? matches > 0 : matches == 1) else {
                throw Failure(location: location, rule: keyword)
            }
        }
        switch value {
        case .object(let object):
            let properties: [String: JSONValue]
            if let declared = fields["properties"] {
                guard case .object(let declared) = declared else { throw Failure(location: location, rule: "schema_properties", fatal: true) }
                properties = declared
            } else { properties = [:] }
            var requiredNames: Set<String> = []
            if let required = fields["required"] {
                guard case .array(let required) = required else { throw Failure(location: location, rule: "schema_required", fatal: true) }
                for name in required {
                    guard case .string(let name) = name else { throw Failure(location: location, rule: "schema_required", fatal: true) }
                    requiredNames.insert(name)
                    if let property = properties[name], try excludedFromRequired(property, mode: mode, location: location, state: &state) { continue }
                    guard object[name] != nil else { throw Failure(location: location, rule: "required") }
                }
            }
            for name in object.keys.sorted() {
                if let property = properties[name], let item = object[name] {
                    let path = location + "/" + escape(name)
                    do { try check(item, schema: property, mode: mode, location: path, depth: depth + 1, state: &state) }
                    catch let failure as Failure where !failure.fatal && item == .null && state.absent != nil
                        && (!requiredNames.contains(name) || path == state.emptyData) { state.absent?.insert(path) }
                } else if let additional = fields["additionalProperties"] {
                    switch additional {
                    case .bool(true): break
                    case .bool(false): throw Failure(location: location, rule: "additionalProperties")
                    case .object:
                        try check(object[name]!, schema: additional, mode: mode, location: location + "/*", depth: depth + 1, state: &state)
                    default: throw Failure(location: location, rule: "schema_additionalProperties", fatal: true)
                    }
                }
            }
        case .array(let values):
            if let items = fields["items"] {
                for (index, item) in values.enumerated() {
                    try check(item, schema: items, mode: mode, location: location + "/" + String(index), depth: depth + 1, state: &state)
                }
            } else if fields["type"] == .string("array") {
                throw Failure(location: location, rule: "schema_items", fatal: true)
            }
        case .int, .double:
            for (bound, exclusive, ascending) in [("minimum", "exclusiveMinimum", true), ("maximum", "exclusiveMaximum", false)] {
                guard let limit = fields[bound] else { continue }
                guard let order = numericOrder(value, limit), fields[exclusive] == nil || fields[exclusive] == .bool(true) || fields[exclusive] == .bool(false) else {
                    throw Failure(location: location, rule: "schema_numeric_bound", fatal: true)
                }
                let isExclusive = fields[exclusive] == .bool(true)
                guard ascending ? (isExclusive ? order > 0 : order >= 0) : (isExclusive ? order < 0 : order <= 0) else {
                    throw Failure(location: location, rule: bound)
                }
            }
        case .string(let text):
            if let pattern = fields["pattern"] {
                guard case .string(let pattern) = pattern, let expression = try? NSRegularExpression(pattern: pattern) else {
                    throw Failure(location: location, rule: "schema_pattern", fatal: true)
                }
                guard expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { throw Failure(location: location, rule: "pattern") }
            }
        default: break
        }
    }

    private func excludedFromRequired(_ schema: JSONValue, mode: Mode, location: String, state: inout State) throws -> Bool {
        var current = schema
        var visited: Set<String> = []
        while case .object(let fields) = current {
            if let reference = fields["$ref"] {
                guard case .string(let reference) = reference else { throw Failure(location: location, rule: "local_reference", fatal: true) }
                let (pointer, target) = try resolve(reference, location: location, state: &state)
                guard visited.insert(pointer).inserted else { throw Failure(location: location, rule: "reference_cycle", fatal: true) }
                current = target
            } else {
                switch mode {
                case .request: return fields["readOnly"] == .bool(true)
                case .response: return fields["writeOnly"] == .bool(true)
                }
            }
        }
        throw Failure(location: location, rule: "schema_object", fatal: true)
    }

    private func resolve(_ reference: String, location: String, state: inout State) throws -> (String, JSONValue) {
        guard reference.hasPrefix("#"), let pointer = String(reference.dropFirst()).removingPercentEncoding,
              pointer.isEmpty || pointer.hasPrefix("/") else { throw Failure(location: location, rule: "local_reference", fatal: true) }
        var current: JSONValue = .object(document)
        for token in pointer.isEmpty ? [] : pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init) {
            try state.step(location, depth: 0)
            let name = try unescape(token, location: location)
            if case .object(let object) = current, let next = object[name] { current = next }
            else if case .array(let values) = current, let index = Int(name), index >= 0, String(index) == name, index < values.count { current = values[index] }
            else { throw Failure(location: location, rule: "local_reference", fatal: true) }
        }
        return (pointer, current)
    }

    private func unescape(_ token: String, location: String) throws -> String {
        var output = "", iterator = token.makeIterator()
        while let character = iterator.next() {
            if character != "~" { output.append(character); continue }
            switch iterator.next() {
            case "0": output.append("~")
            case "1": output.append("/")
            default: throw Failure(location: location, rule: "local_reference", fatal: true)
            }
        }
        return output
    }
    private func escape(_ token: String) -> String { token.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1") }

    private func equivalent(_ lhs: JSONValue, _ rhs: JSONValue, location: String, depth: Int, state: inout State) throws -> Bool {
        try state.step(location, depth: depth)
        if let order = numericOrder(lhs, rhs) { return order == 0 }
        switch (lhs, rhs) {
        case (.array(let a), .array(let b)):
            guard a.count == b.count else { return false }
            for (a, b) in zip(a, b) where try !equivalent(a, b, location: location, depth: depth + 1, state: &state) { return false }
            return true
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            for (key, value) in a {
                guard let other = b[key], try equivalent(value, other, location: location, depth: depth + 1, state: &state) else { return false }
            }
            return true
        default: return lhs == rhs
        }
    }

    /// Compare mixed JSON numbers without rounding Int64 through Double.
    private func numericOrder(_ lhs: JSONValue, _ rhs: JSONValue) -> Int? {
        func order<T: Comparable>(_ a: T, _ b: T) -> Int { a < b ? -1 : a > b ? 1 : 0 }
        func mixed(_ integer: Int, _ number: Double) -> Int? {
            guard number.isFinite else { return nil }
            if number >= Double(Int.max) { return -1 }
            if number < Double(Int.min) { return 1 }
            let truncated = Int(number)
            if integer != truncated { return order(integer, truncated) }
            return order(Double(integer), number)
        }
        switch (lhs, rhs) {
        case (.int(let a), .int(let b)): return order(a, b)
        case (.double(let a), .double(let b)) where a.isFinite && b.isFinite: return order(a, b)
        case (.int(let a), .double(let b)): return mixed(a, b)
        case (.double(let a), .int(let b)): return mixed(b, a).map { -$0 }
        default: return nil
        }
    }
}
