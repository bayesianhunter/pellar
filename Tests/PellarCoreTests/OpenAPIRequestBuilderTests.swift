import PellarCore
import Foundation
import Testing

@Suite("Unified official operation request builder", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct OpenAPIRequestBuilderTests {
    private func builder() throws -> OpenAPIRequestBuilder { try OfficialAPICatalog.bundled().requestBuilder() }
    private func operation(_ method: String, _ path: String) throws -> String {
        try #require(try OfficialAPICatalog.bundled().operations.first { $0.method == method && $0.path == path }?.operationID)
    }
    private func sample(_ schema: [String: JSONValue]) -> JSONValue {
        if case .array(let values)? = schema["enum"], let first = values.first { return first }
        switch schema["type"] {
        case "array":
            if case .object(let items)? = schema["items"] { return .array([sample(items)]) }
            return .array([])
        case "integer": return 1
        case "number": return .double(1)
        case "boolean": return true
        default: return "synthetic-resource"
        }
    }
    @Test("every official operation is available without generated client classes")
    func completeOperationSet() throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        #expect(builder.operationIDs.count == 1342)
        #expect(Set(builder.operationIDs) == Set(catalog.operations.map(\.operationID)))
    }
    @Test("all 851 official GET requests construct from their required parameter schemas, with a cursor when paged")
    func everyQuery() throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        for operation in catalog.operations where operation.method == "GET" {
            let detail = try catalog.detail(method: "GET", path: operation.path)
            guard case .object(let raw)? = detail["officialOperation"], case .array(let inherited)? = detail["pathParameters"] else { Issue.record("Missing official definitions"); continue }
            var path: [String: JSONValue] = [:], query: [String: JSONValue] = [:]
            let parameters: [JSONValue]
            if case .array(let local)? = raw["parameters"] { parameters = inherited + local } else { parameters = inherited }
            for item in parameters {
                guard case .object(let parameter) = item, parameter["required"] == true,
                      case .string(let name)? = parameter["name"], case .object(let schema)? = parameter["schema"] else { continue }
                let value = sample(schema)
                if parameter["in"] == "path" { path[name] = value }
                else if parameter["in"] == "query" { query[name] = value }
            }
            let paged = parameters.contains { item in
                if case .object(let parameter) = item { return parameter["name"] == "limit" && parameter["in"] == "query" }
                return false
            } || operation.path == "/v1/appAssetLibraryRefData"
            if paged { query["cursor"] = "opaque" }
            let request = try builder.prepare(.init(operationID: operation.operationID, path: path, query: query))
            #expect(request.method == "GET" && !request.isMutation)
            #expect((request.percentEncodedQuery ?? "").contains("cursor=opaque") == paged)
            #expect(!request.percentEncodedPath.contains("{"))
        }
    }
    @Test("a GET collection accepts a links.next cursor; a single resource does not")
    func pagedCollections() throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let page = try builder.prepare(.init(operationID: operation("GET", "/v1/betaGroups"), query: ["limit": 200, "cursor": "opaque"]))
        #expect(page.percentEncodedQuery?.hasSuffix("cursor=opaque") == true)
        #expect(throws: OpsError.self) { _ = try builder.prepare(.init(operationID: operation("GET", "/v1/apps/{id}"), path: ["id": "app-1"], query: ["cursor": "opaque"])) }
    }
    @Test("path and array query values preserve reserved characters without injection")
    func encoding() throws {
        let builder = try builder()
        let show = try builder.prepare(.init(operationID: operation("GET", "/v1/apps/{id}"), path: ["id": "a/b ?#%"] ))
        #expect(show.percentEncodedPath == "/v1/apps/a%2Fb%20%3F%23%25")
        let groups = try builder.prepare(.init(operationID: operation("GET", "/v1/betaGroups"), query: ["filter[name]": .array(["Alpha,Beta", "A&B"])]))
        #expect(groups.percentEncodedQuery == "filter%5Bname%5D=Alpha%2CBeta,A%26B")
    }
    @Test("undefined parameters, missing identities, wrong types, limits and empty enum members fail")
    func invalidInput() throws {
        let builder = try builder(), list = try operation("GET", "/v1/betaGroups"), show = try operation("GET", "/v1/apps/{id}")
        for input in [APIOperationInput(operationID: list, query: ["invented": 1]),
                      .init(operationID: list, query: ["limit": 201]), .init(operationID: list, query: ["limit": "100"]),
                      .init(operationID: show), .init(operationID: show, path: ["id": ".."]), .init(operationID: "not-an-operation")] {
            #expect(throws: OpsError.self) { _ = try builder.prepare(input) }
        }
        let keywords = try operation("GET", "/v1/apps/{id}/searchKeywords")
        #expect(throws: OpsError.self) { _ = try builder.prepare(.init(operationID: keywords, path: ["id": "app-1"], query: ["fields[appKeywords]": .array(["not-allowed"])])) }
        _ = try builder.prepare(.init(operationID: keywords, path: ["id": "app-1"]))
    }
    @Test("JSON bodies are validated, unsupported bodies and header media are rejected")
    func bodies() throws {
        let builder = try builder(), create = try operation("POST", "/v1/betaGroups")
        let body: JSONValue = ["data": ["type": "betaGroups", "attributes": ["name": "Synthetic", "isInternalGroup": false], "relationships": ["app": ["data": ["type": "apps", "id": "app-1"]]]]]
        let request = try builder.prepare(.init(operationID: create, body: body))
        #expect(request.isMutation && request.method == "POST" && request.body == body)
        #expect(try request.requestSHA256.count == 64)
        #expect(throws: OpsError.self) { _ = try builder.prepare(.init(operationID: create)) }
        #expect(throws: OpsError.self) { _ = try builder.prepare(.init(operationID: create, body: ["data": ["type": "betaGroups"]])) }
        #expect(throws: OpsError.self) { _ = try builder.prepare(.init(operationID: create, body: body, accept: "text/html")) }
        #expect(throws: OpsError.self) { _ = try builder.prepare(.init(operationID: operation("GET", "/v1/betaGroups"), body: body)) }
    }
    @Test("input omission and explicit null remain distinct and unknown root intent is rejected")
    func nullAndUnknown() throws {
        let omitted = try JSONDecoder().decode(APIOperationInput.self, from: Data(#"{"operationID":"x"}"#.utf8))
        let clear = try JSONDecoder().decode(APIOperationInput.self, from: Data(#"{"operationID":"x","body":null}"#.utf8))
        #expect(omitted.body == nil)
        #expect(clear.body == JSONValue.null)
        #expect(omitted != clear)
        #expect(throws: OpsError.self) { _ = try JSONDecoder().decode(APIOperationInput.self, from: Data(#"{"operationID":"x","ignoredGrant":null}"#.utf8)) }
    }
    @Test("official binary and vendor media are retained")
    func responseMedia() throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try builder()
        let sales = try #require(catalog.operations.first { $0.path == "/v1/salesReports" && $0.method == "GET" })
        let detail = try catalog.detail(method: sales.method, path: sales.path)
        guard case .object(let op)? = detail["officialOperation"], case .array(let parameters)? = op["parameters"] else { Issue.record("Missing sales parameters"); return }
        var query: [String: JSONValue] = [:]
        for value in parameters {
            guard case .object(let p) = value, p["required"] == true, case .string(let name)? = p["name"], case .object(let s)? = p["schema"] else { continue }
            query[name] = sample(s)
        }
        let request = try builder.prepare(.init(operationID: sales.operationID, query: query))
        #expect(request.accept == "application/a-gzip")
    }
}
