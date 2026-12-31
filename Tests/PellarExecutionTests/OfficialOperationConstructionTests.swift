import PellarCore
import Foundation
import Testing

@Suite("Every official operation constructs from independent synthetic input")
struct OfficialOperationConstructionTests {
    @Test("all official inputs, including every mutation and JSON body, actually pass the shared builder", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func everyOperation() throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let generator = try MinimumInputGenerator.pinned()
        var generated = 0, constructed = 0, mutations = 0, bodies = 0
        var methods: [String: Int] = [:]
        for operation in catalog.operations {
            do {
                let input = try generator.input(operationID: operation.operationID, method: operation.method, path: operation.path)
                generated += 1
                let prepared = try builder.prepare(input)
                constructed += 1
                methods[prepared.method, default: 0] += 1
                if prepared.isMutation { mutations += 1 }
                if prepared.body != nil { bodies += 1 }
                #expect(prepared.operationID == operation.operationID)
                #expect(!prepared.percentEncodedPath.contains("{") && !prepared.percentEncodedPath.contains("}"))
            } catch {
                Issue.record("Synthetic construction failed for \(operation.method) \(operation.path) [\(operation.operationID)]: \(error)")
            }
        }
        #expect(generated == 1342)
        #expect(constructed == 1342)
        #expect(mutations == 491)
        #expect(bodies == 374)
        #expect(methods == ["GET": 851, "POST": 187, "PATCH": 165, "DELETE": 139])
        print("Synthetic official construction: generated=\(generated), built=\(constructed), mutations=\(mutations), JSON bodies=\(bodies). No account requests executed.")
    }

    @Test("the independent generator composes required-only branches and reports impossible references/enums")
    func generatorBoundaries() throws {
        let generator = MinimumInputGenerator(document: ["schemas": ["Name": ["type": "string", "enum": ["ONE"]], "Loop": ["$ref": "#/schemas/Loop"]]])
        let schema: JSONValue = ["type": "object", "properties": ["name": ["$ref": "#/schemas/Name"], "count": ["type": "integer", "minimum": 2]], "allOf": [["required": ["name"]]], "anyOf": [["required": ["count"]], ["required": ["other"]]]]
        #expect(try generator.sample([schema], location: "$.fixture") == ["name": "ONE", "count": 2])
        #expect(try generator.sample([["oneOf": [["enum": ["FIRST"]], ["enum": ["SECOND"]]]]], location: "$.fixture") == "FIRST")
        let impossible: [JSONValue] = [["$ref": "#/missing"], ["$ref": "#/schemas/Loop"], ["type": "string", "enum": []]]
        for schema in impossible {
            #expect(throws: GenerationFailure.self) { _ = try generator.sample([schema], location: "$.fixture") }
        }
    }
}

private struct GenerationFailure: Error, CustomStringConvertible {
    let location: String
    let reason: String
    var description: String { "\(location): \(reason)" }
}

/// Test-only synthesis from schema declarations. It does not ask the production
/// validator which candidate to choose and never changes the official schema.
struct MinimumInputGenerator {
    let document: [String: JSONValue]

    static func pinned() throws -> Self {
        let path = try #require(ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard case .object(let document) = try JSONDecoder().decode(JSONValue.self, from: data) else {
            throw GenerationFailure(location: "$", reason: "Official document is not an object")
        }
        return .init(document: document)
    }

    func input(operationID: String, method: String, path: String) throws -> APIOperationInput {
        guard let pathItem = document["paths"]?.constructionObject?[path]?.constructionObject,
              let operation = pathItem[method.lowercased()]?.constructionObject else {
            throw GenerationFailure(location: path, reason: "Operation definition is missing")
        }
        var parameters: [String: [String: JSONValue]] = [:]
        for raw in [pathItem["parameters"], operation["parameters"]] {
            guard let raw else { continue }
            guard case .array(let list) = raw else { throw GenerationFailure(location: path, reason: "Parameter declarations are not an array") }
            for value in list {
                let parameter = try resolve(value, location: path)
                guard let name = parameter["name"]?.constructionString, let place = parameter["in"]?.constructionString else { throw GenerationFailure(location: path, reason: "Parameter identity is missing") }
                parameters[place + ":" + name] = parameter
            }
        }
        var pathValues: [String: JSONValue] = [:], query: [String: JSONValue] = [:]
        for key in parameters.keys.sorted() {
            let parameter = parameters[key]!
            guard parameter["required"] == true || parameter["in"] == "path" else { continue }
            guard let schema = parameter["schema"], let name = parameter["name"]?.constructionString else { throw GenerationFailure(location: path + "/" + key, reason: "Required parameter has no schema/name") }
            let value = try sample([schema], location: path + "/" + key)
            switch parameter["in"] {
            case "path": pathValues[name] = value
            case "query": query[name] = value
            default: throw GenerationFailure(location: path + "/" + key, reason: "Required parameter location needs a generator")
            }
        }
        var body: JSONValue?
        if let raw = operation["requestBody"] {
            let definition = try resolve(raw, location: path + "/requestBody")
            guard let schema = definition["content"]?.constructionObject?["application/json"]?.constructionObject?["schema"] else {
                throw GenerationFailure(location: path + "/requestBody", reason: "Declared body is not a JSON schema")
            }
            // Also exercise declared optional request bodies rather than omit them.
            body = try sample([schema], location: path + "/requestBody")
        }
        return .init(operationID: operationID, path: pathValues, query: query, body: body)
    }

    func sample(_ schemas: [JSONValue], location: String, depth: Int = 0) throws -> JSONValue {
        guard depth < 64 else { throw GenerationFailure(location: location, reason: "Required schema recursion exceeds the synthesis bound") }
        var fields: [[String: JSONValue]] = []
        for schema in schemas { fields += try expand(schema, location: location, depth: depth) }
        let enumerations = fields.compactMap { $0["enum"]?.constructionArray }
        if let first = enumerations.first {
            guard let candidate = first.first(where: { candidate in enumerations.allSatisfy { $0.contains(candidate) } }) else {
                throw GenerationFailure(location: location, reason: "No value satisfies the explicit enum intersection")
            }
            return candidate
        }
        let types = Set(fields.compactMap { $0["type"]?.constructionString })
        guard types.count <= 1 || types == ["number", "integer"] else { throw GenerationFailure(location: location, reason: "Conflicting declared types") }
        let type = types.contains("integer") ? "integer" : types.first
        let properties = fields.compactMap { $0["properties"]?.constructionObject }
        let required = fields.flatMap { $0["required"]?.constructionArray ?? [] }
        if type == "object" || !properties.isEmpty || !required.isEmpty {
            var object: [String: JSONValue] = [:]
            for raw in required {
                guard let name = raw.constructionString else { throw GenerationFailure(location: location, reason: "Required member is not a name") }
                let child = properties.compactMap { $0[name] }
                object[name] = try sample(child, location: location + "/" + name, depth: depth + 1)
            }
            return .object(object)
        }
        switch type {
        case "array":
            let items = fields.compactMap { $0["items"] }
            guard !items.isEmpty else { throw GenerationFailure(location: location, reason: "Array items schema is missing") }
            return .array([try sample(items, location: location + "/0", depth: depth + 1)])
        case "integer", "number":
            let minimum = fields.compactMap { $0["minimum"]?.constructionNumber }.max()
            let maximum = fields.compactMap { $0["maximum"]?.constructionNumber }.min()
            let number = min(max(1, minimum ?? 1), maximum ?? Double.greatestFiniteMagnitude)
            if type == "integer", let integer = Int(exactly: number) { return .int(integer) }
            return .double(number)
        case "boolean": return false
        case "string", nil: return "synthetic-resource"
        default: throw GenerationFailure(location: location, reason: "No generator for the declared schema type")
        }
    }

    private func expand(_ schema: JSONValue, location: String, depth: Int) throws -> [[String: JSONValue]] {
        guard depth < 64 else { throw GenerationFailure(location: location, reason: "Composition exceeds the synthesis bound") }
        let fields = try resolve(schema, location: location)
        var result = [fields]
        for keyword in ["allOf", "anyOf", "oneOf"] {
            guard let raw = fields[keyword] else { continue }
            guard let branches = raw.constructionArray, !branches.isEmpty else { throw GenerationFailure(location: location, reason: "Composition has no schema branches") }
            for (index, branch) in (keyword == "allOf" ? branches : [branches[0]]).enumerated() {
                result += try expand(branch, location: location + "/" + keyword + "/" + String(index), depth: depth + 1)
            }
        }
        return result
    }

    private func resolve(_ schema: JSONValue, location: String) throws -> [String: JSONValue] {
        var current = schema, visited = Set<String>()
        while let fields = current.constructionObject {
            guard let raw = fields["$ref"] else { return fields }
            guard let reference = raw.constructionString, reference.hasPrefix("#/"), visited.insert(reference).inserted else { throw GenerationFailure(location: location, reason: "Reference is external, malformed or cyclic") }
            current = .object(document)
            for token in reference.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
                let name = token.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                guard let child = current.constructionObject?[name] else { throw GenerationFailure(location: location, reason: "Unresolved reference " + reference) }
                current = child
            }
        }
        throw GenerationFailure(location: location, reason: "Expected schema object")
    }
}

private extension JSONValue {
    var constructionObject: [String: JSONValue]? { if case .object(let value) = self { return value }; return nil }
    var constructionArray: [JSONValue]? { if case .array(let value) = self { return value }; return nil }
    var constructionString: String? { if case .string(let value) = self { return value }; return nil }
    var constructionNumber: Double? {
        switch self { case .int(let value): return Double(value); case .double(let value): return value; default: return nil }
    }
}
