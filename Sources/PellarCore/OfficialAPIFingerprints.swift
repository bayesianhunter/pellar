import CryptoKit
import Foundation

/// The rendering must stay byte-identical to `AppleUpstream.fingerprints`, which writes
/// `Vendor/apple-openapi-fingerprints.json`.
struct OfficialAPIFingerprints: Decodable, Sendable {
    let specSHA256: String
    let operations: [String: String]
    let schemas: [String: String]
    let openapi: String
    /// Everything outside identified operations and component schemas, except `info`.
    let document: String

    static let methods = ["delete", "get", "head", "options", "patch", "post", "put", "trace"]
    private static let schemaPrefix = "#/components/schemas/"

    static func decode(_ data: Data) throws -> Self {
        guard let value = try? JSONDecoder().decode(Self.self, from: data), value.specSHA256.count == 64,
              !value.operations.isEmpty else {
            throw OpsError(code: .integrityError, message: "Embedded Apple OpenAPI fingerprints could not be decoded.")
        }
        return value
    }

    struct Verification: Sendable {
        let operations: Set<String>
        let schemas: Set<String>
        let complete: Bool
    }

    /// Fails closed: any non-schema reference, duplicated operation ID or missing fingerprint makes the
    /// dependent operation or schema unusable.
    static func verify(_ document: [String: Any], against pinned: Self) -> Verification {
        let (operationRecords, duplicated) = operations(in: document)
        let schemaValues = schemas(in: document)
        var usableSchemas = Set<String>(), schemaReferences: [String: Set<String>] = [:]
        for (name, value) in schemaValues where pinned.schemas[name] == fingerprint(["value": value]) {
            guard let found = references(in: value) else { continue }
            usableSchemas.insert(name); schemaReferences[name] = found
        }
        var changed = true
        while changed {
            let closed = usableSchemas.filter { schemaReferences[$0]!.isSubset(of: usableSchemas) }
            changed = closed.count != usableSchemas.count
            usableSchemas = closed
        }
        var usableOperations = Set<String>()
        for (id, record) in operationRecords where !duplicated.contains(id) && pinned.operations[id] == record.hash {
            guard let found = record.references, found.isSubset(of: usableSchemas) else { continue }
            usableOperations.insert(id)
        }
        let complete = duplicated.isEmpty && usableOperations == Set(pinned.operations.keys) && usableOperations.count == operationRecords.count
            && usableSchemas == Set(pinned.schemas.keys) && usableSchemas.count == schemaValues.count
            && fingerprint(envelope(document)) == pinned.document
        return .init(operations: usableOperations, schemas: usableSchemas, complete: complete)
    }

    static func compute(_ document: [String: Any], sha256: String) -> Self {
        .init(specSHA256: sha256, operations: operations(in: document).records.mapValues(\.hash),
              schemas: schemas(in: document).mapValues { fingerprint(["value": $0]) },
              openapi: document["openapi"] as? String ?? "", document: fingerprint(envelope(document)))
    }

    /// Must match `AppleUpstream.envelope` in the development tools.
    static func envelope(_ document: [String: Any]) -> [String: Any] {
        var result = document
        result.removeValue(forKey: "info")
        if let paths = document["paths"] as? [String: Any] {
            result["paths"] = paths.mapValues { value -> Any in
                guard let item = value as? [String: Any] else { return value }
                return item.filter { key, value in !(methods.contains(key) && (value as? [String: Any])?["operationId"] is String) }
            }
        }
        if var components = document["components"] as? [String: Any] {
            components.removeValue(forKey: "schemas")
            result["components"] = components
        }
        return result
    }

    private static func operations(in document: [String: Any]) -> (records: [String: (hash: String, references: Set<String>?)], duplicated: Set<String>) {
        let servers = document["servers"] ?? [Any]()
        var records: [String: (hash: String, references: Set<String>?)] = [:], duplicated = Set<String>()
        for (path, value) in document["paths"] as? [String: Any] ?? [:] {
            guard let item = value as? [String: Any] else { continue }
            let parameters = item["parameters"] ?? [Any]()
            for method in methods {
                guard let operation = item[method] as? [String: Any], let id = operation["operationId"] as? String else { continue }
                if records[id] != nil { duplicated.insert(id); continue }
                let record: [String: Any] = ["path": path, "method": method, "definition": operation, "parameters": parameters, "servers": servers]
                records[id] = (fingerprint(record), references(in: [operation, parameters]))
            }
        }
        return (records, duplicated)
    }

    private static func schemas(in document: [String: Any]) -> [String: Any] {
        (document["components"] as? [String: Any])?["schemas"] as? [String: Any] ?? [:]
    }

    static func fingerprint(_ value: Any) -> String {
        var rendered = ""
        render(value, depth: 0, into: &rendered)
        rendered += "\n"
        return SHA256.hash(data: Data(rendered.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func render(_ value: Any, depth: Int, into output: inout String) {
        let indent = String(repeating: "  ", count: depth), next = indent + "  "
        if let object = value as? [String: Any] {
            if object.isEmpty { output += "{}"; return }
            output += "{\n"
            for (index, key) in object.keys.sorted().enumerated() {
                if index > 0 { output += ",\n" }
                output += next
                render(key, depth: depth + 1, into: &output)
                output += ": "
                render(object[key]!, depth: depth + 1, into: &output)
            }
            output += "\n" + indent + "}"
            return
        }
        if let array = value as? [Any] {
            if array.isEmpty { output += "[]"; return }
            output += "[\n"
            for (index, item) in array.enumerated() {
                if index > 0 { output += ",\n" }
                output += next
                render(item, depth: depth + 1, into: &output)
            }
            output += "\n" + indent + "]"
            return
        }
        // A scalar that cannot be serialized renders as a value no fingerprint can match.
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]) else {
            output += "\u{0}"; return
        }
        output += String(decoding: data, as: UTF8.self)
    }

    /// Schema names reached by local references, or nil when any reference is not a component schema.
    private static func references(in value: Any) -> Set<String>? {
        var found = Set<String>()
        func walk(_ value: Any) -> Bool {
            if let object = value as? [String: Any] {
                if let reference = object["$ref"] {
                    guard let text = reference as? String, text.hasPrefix(schemaPrefix) else { return false }
                    let name = String(text.dropFirst(schemaPrefix.count))
                    guard !name.isEmpty, !name.contains("/") else { return false }
                    found.insert(name.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~"))
                }
                return object.values.allSatisfy(walk)
            }
            if let array = value as? [Any] { return array.allSatisfy(walk) }
            return true
        }
        return walk(value) ? found : nil
    }
}
