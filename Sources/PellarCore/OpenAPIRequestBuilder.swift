import CryptoKit
import Foundation

/// No I/O or authorization.
public struct OpenAPIRequestBuilder: Sendable {
    public static let compatibilityProfile = "asc-oas-3.0.1-explicit-nullable-v1"
    public static let maximumCursorBytes = 4096
    private let document: [String: JSONValue]
    let specificationSHA256: String
    private let definitions: [String: Definition]
    private var unavailable: Set<String> = []
    private var unavailableError: (@Sendable (String) -> OpsError)?
    private struct Definition: Sendable {
        let method: String
        let path: String
        let parameters: [[String: JSONValue]]
        let raw: [String: JSONValue]
    }
    public init(specification: Data) throws {
        guard case .object(let object) = try CanonicalJSON.value(from: specification), case .object(let paths)? = object["paths"] else {
            throw Self.invalid("Official specification must contain a paths object.")
        }
        try self.init(document: object, sha256: SHA256.hash(data: specification).map { String(format: "%02x", $0) }.joined(), paths: paths)
    }
    /// `unavailable` operations exist in the pinned specification but not verifiably in `document`.
    init(document: [String: JSONValue], sha256: String, unavailable: Set<String> = [],
         unavailableError: (@Sendable (String) -> OpsError)? = nil) throws {
        guard case .object(let paths)? = document["paths"] else { throw Self.invalid("Official specification has no paths.") }
        try self.init(document: document, sha256: sha256, paths: paths)
        self.unavailable = unavailable
        self.unavailableError = unavailableError
    }
    func isUnavailable(_ operationID: String) -> Bool { unavailable.contains(operationID) && unavailableError != nil }
    private func definition(_ operationID: String) throws -> Definition? {
        if unavailable.contains(operationID), let unavailableError { throw unavailableError(operationID) }
        return definitions[operationID]
    }
    private init(document: [String: JSONValue], sha256: String, paths: [String: JSONValue]) throws {
        var definitions: [String: Definition] = [:]
        for (path, item) in paths {
            guard case .object(let pathItem) = item else { throw Self.invalid("Invalid official path item.") }
            let inherited = try Self.parameters(pathItem["parameters"], document: document)
            for (method, value) in pathItem where ["get", "post", "patch", "delete", "put", "head", "options", "trace"].contains(method) {
                guard case .object(let op) = value, case .string(let id)? = op["operationId"], !id.isEmpty, definitions[id] == nil,
                      path.range(of: #"^/v[0-9]+/[^?#\x00-\x20]+$"#, options: .regularExpression) != nil else {
                    throw Self.invalid("Official operation identity or path is invalid/duplicated.")
                }
                var merged = Dictionary(uniqueKeysWithValues: inherited.map { (Self.parameterKey($0), $0) })
                for parameter in try Self.parameters(op["parameters"], document: document) { merged[Self.parameterKey(parameter)] = parameter }
                definitions[id] = .init(method: method.uppercased(), path: path, parameters: merged.keys.sorted().compactMap { merged[$0] }, raw: op)
            }
        }
        self.document = document; self.specificationSHA256 = sha256; self.definitions = definitions
    }
    public var operationIDs: [String] { definitions.keys.sorted() }
    public func prepare(_ input: APIOperationInput) throws -> APIPreparedRequest {
        guard let op = try definition(input.operationID) else { throw Self.invalid("Unknown official operationID; inspect the catalog first.") }
        let validator = OpenAPISchemaValidator(document: document)
        let pathParameters = op.parameters.filter { $0["in"] == "path" }
        let queryParameters = op.parameters.filter { $0["in"] == "query" }
        guard op.parameters.allSatisfy({ [JSONValue.string("path"), .string("query")].contains($0["in"] ?? .null) }) else {
            throw Self.invalid("This parameter location needs an explicit serializer; it cannot be silently omitted.")
        }
        let declaredQuery = Set(queryParameters.compactMap { $0["name"]?.requestString })
        // Apple's links.next carries `cursor` on paged collections without declaring it.
        let pagedCursor = op.method == "GET" && !declaredQuery.contains("cursor")
            && (declaredQuery.contains("limit") || Self.pagedResponse(op.raw, document: document))
        guard Set(input.path.keys).isSubset(of: Set(pathParameters.compactMap { $0["name"]?.requestString })),
              Set(input.query.keys).isSubset(of: pagedCursor ? declaredQuery.union(["cursor"]) : declaredQuery) else {
            throw Self.invalid("An undeclared path or query parameter was supplied.")
        }
        var path = op.path
        for parameter in pathParameters {
            guard let name = parameter["name"]?.requestString, let schema = parameter["schema"], let value = input.path[name] else { throw Self.invalid("A required path parameter is missing.") }
            try validator.validate(value, schema: schema, location: "$.path." + name)
            let raw = try Self.scalar(value)
            guard !raw.isEmpty, raw != ".", raw != ".." else { throw Self.invalid("A path parameter must identify one nonempty resource segment.") }
            path = path.replacingOccurrences(of: "{" + name + "}", with: Self.encode(raw))
        }
        guard !path.contains("{"), !path.contains("}") else { throw Self.invalid("Path template has an unresolved parameter.") }
        var query: [(String, String)] = []
        for parameter in queryParameters {
            guard let name = parameter["name"]?.requestString, let schema = parameter["schema"] else { throw Self.invalid("Query parameter schema is incomplete.") }
            guard let value = input.query[name] else {
                if parameter["required"] == true { throw Self.invalid("A required query parameter is missing.") }
                continue
            }
            try validator.validate(value, schema: schema, location: "$.query." + name)
            guard parameter["style"] == nil || parameter["style"] == "form" else { throw Self.invalid("Unsupported query serialization style.") }
            let key = Self.encode(name)
            if case .array(let values) = value {
                let encoded = try values.map { Self.encode(try Self.scalar($0)) }
                if parameter["explode"] == true { query += encoded.map { (key, $0) } }
                else { query.append((key, encoded.joined(separator: ","))) }
            } else { query.append((key, Self.encode(try Self.scalar(value)))) }
        }
        if pagedCursor, let value = input.query["cursor"] {
            guard case .string(let token) = value, !token.isEmpty, token.utf8.count <= Self.maximumCursorBytes,
                  !token.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                throw Self.invalid("cursor must be the nonempty opaque token from the previous page's links.next.")
            }
            query.append(("cursor", Self.encode(token)))
        }
        var requestBody: [String: JSONValue]?
        if let raw = op.raw["requestBody"] { requestBody = try Self.object(raw, document: document) }
        if let body = input.body {
            guard let requestBody, case .object(let content)? = requestBody["content"], case .object(let json)? = content["application/json"], let schema = json["schema"] else {
                throw Self.invalid("This operation does not declare a JSON request body.")
            }
            try validator.validate(body, schema: schema, location: "$.body")
        } else if requestBody?["required"] == true { throw Self.invalid("This operation requires an explicit request body.") }
        let mediaTypes = try Self.responseMediaTypes(op.raw, document: document)
        let accept = input.accept ?? (mediaTypes.contains("application/json") ? "application/json" : mediaTypes.sorted().first ?? "application/json")
        guard !accept.contains("\r"), !accept.contains("\n"), mediaTypes.isEmpty || mediaTypes.contains(accept) else { throw Self.invalid("Accept must be an officially declared response media type.") }
        return .init(operationID: input.operationID, method: op.method, percentEncodedPath: path,
                     percentEncodedQuery: query.isEmpty ? nil : query.map { $0.0 + "=" + $0.1 }.joined(separator: "&"),
                     body: input.body, accept: accept, specificationSHA256: specificationSHA256, compatibilityProfile: Self.compatibilityProfile)
    }
    public struct ResponseValidation: Equatable, Sendable {
        public let status: String
        /// JSON Pointers of nulls that were treated as absent.
        public var nullFields: [String] = []
        public var passed: Bool { status == "passed" || status == "passed_with_compatibility" }
        public var json: [String: JSONValue] {
            var facts: [String: JSONValue] = ["schemaValidation": .string(status)]
            if !nullFields.isEmpty { facts["schemaCompatibility"] = ["omittedNullFields": .array(nullFields.map(JSONValue.string))] }
            return facts
        }
    }
    private func nullFields(inJSONResponse value: JSONValue, operationID: String, statusCode: Int, contentType: String) throws -> [String] {
        guard let op = try definition(operationID), case .object(let responses)? = op.raw["responses"],
              let raw = responses[String(statusCode)] ?? responses["default"] else { throw Self.invalid("Response status is not declared in the official operation.") }
        let response = try Self.object(raw, document: document)
        let media = contentType.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        guard case .object(let content)? = response["content"], case .object(let representation)? = content[media], let schema = representation["schema"] else {
            throw Self.invalid("Response does not declare this JSON representation.")
        }
        return try OpenAPISchemaValidator(document: document).validateResponse(value, schema: schema,
            emptyDataAllowed: operationID.contains("_getToOne"))
    }
    public func responseValidation(body: Data, operationID: String, statusCode: Int, contentType: String?) -> ResponseValidation {
        if statusCode == 204 { return .init(status: "not_applicable") }
        let media = contentType ?? ""
        let type = media.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard type == "application/json" || type.hasSuffix("+json") else {
            return .init(status: type.isEmpty ? "missing_content_type" : "not_applicable")
        }
        do {
            let nulls = try nullFields(inJSONResponse: CanonicalJSON.value(from: body), operationID: operationID, statusCode: statusCode, contentType: media)
            return .init(status: nulls.isEmpty ? "passed" : "passed_with_compatibility", nullFields: nulls)
        } catch { return .init(status: "failed") }
    }
    private static func responseMediaTypes(_ operation: [String: JSONValue], document: [String: JSONValue]) throws -> Set<String> {
        guard case .object(let responses)? = operation["responses"] else { return [] }
        var result = Set<String>()
        for (status, raw) in responses where status.hasPrefix("2") {
            let response = try object(raw, document: document)
            if case .object(let content)? = response["content"] { result.formUnion(content.keys) }
        }
        return result
    }
    private static func pagedResponse(_ operation: [String: JSONValue], document: [String: JSONValue]) -> Bool {
        guard case .object(let responses)? = operation["responses"], let raw = responses["200"],
              let response = try? object(raw, document: document), case .object(let content)? = response["content"],
              case .object(let json)? = content["application/json"], let reference = json["schema"],
              let schema = try? object(reference, document: document), case .object(let properties)? = schema["properties"],
              case .object(let links)? = properties["links"] else { return false }
        return links["$ref"] == .string("#/components/schemas/PagedDocumentLinks")
    }
    private static func parameters(_ value: JSONValue?, document: [String: JSONValue]) throws -> [[String: JSONValue]] {
        guard let value else { return [] }
        guard case .array(let list) = value else { throw invalid("Parameter declarations must be an array.") }
        let parameters = try list.map { try object($0, document: document) }
        guard parameters.allSatisfy({ $0["name"]?.requestString != nil && $0["in"]?.requestString != nil }), Set(parameters.map(parameterKey)).count == parameters.count else {
            throw invalid("Parameter identities are missing or duplicated.")
        }
        return parameters
    }
    private static func parameterKey(_ parameter: [String: JSONValue]) -> String { (parameter["in"]?.requestString ?? "") + ":" + (parameter["name"]?.requestString ?? "") }
    private static func object(_ value: JSONValue, document: [String: JSONValue]) throws -> [String: JSONValue] {
        var current = value, visited = Set<String>()
        while case .object(let object) = current, case .string(let ref)? = object["$ref"] {
            guard ref.hasPrefix("#/"), visited.insert(ref).inserted else { throw invalid("References must be local and acyclic at this level.") }
            current = .object(document)
            for part in ref.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
                let key = part.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                guard case .object(let node) = current, let child = node[key] else { throw invalid("An official local reference is unresolved.") }; current = child
            }
        }
        guard case .object(let result) = current else { throw invalid("Expected an official object definition.") }; return result
    }
    private static func scalar(_ value: JSONValue) throws -> String {
        switch value {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .double(let value) where value.isFinite: return String(value)
        case .bool(let value): return value ? "true" : "false"
        default: throw invalid("Only scalar parameter values may be serialized.")
        }
    }
    private static func encode(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"))! }
    private static func invalid(_ reason: String) -> OpsError { .init(code: .usageError, message: reason) }
}
private extension JSONValue {
    var requestString: String? { if case .string(let value) = self { return value }; return nil }
}
