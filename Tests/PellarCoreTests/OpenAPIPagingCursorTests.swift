import Foundation
import PellarCore
import Testing

@Suite("Paged collection cursors in the generic read lane")
struct OpenAPIPagingCursorTests {
    private func builder() throws -> OpenAPIRequestBuilder {
        let limit: JSONValue = ["name": "limit", "in": "query", "schema": ["type": "integer", "maximum": 200]]
        let id: JSONValue = ["name": "id", "in": "path", "required": true, "schema": ["type": "string"]]
        let ok: JSONValue = ["200": ["description": "ok", "content": ["application/json": ["schema": ["type": "object"]]]]]
        let spec: JSONValue = ["openapi": "3.0.1", "paths": [
            "/v1/things": [
                "get": ["operationId": "things_getCollection", "parameters": [limit], "responses": ok],
                "post": ["operationId": "things_createInstance", "parameters": [limit], "responses": ok],
            ],
            "/v1/things/{id}": ["get": ["operationId": "things_getInstance", "parameters": [id], "responses": ok]],
            "/v1/catalog": ["get": ["operationId": "catalog_getCollection", "responses": ["200": ["description": "ok", "content": ["application/json": ["schema": ["$ref": "#/components/schemas/CatalogResponse"]]]]]]],
        ], "components": ["schemas": [
            "PagedDocumentLinks": ["type": "object", "properties": ["next": ["type": "string"]]],
            "CatalogResponse": ["type": "object", "properties": ["data": ["type": "array"], "links": ["$ref": "#/components/schemas/PagedDocumentLinks"]]],
        ]]]
        return try OpenAPIRequestBuilder(specification: CanonicalJSON.data(for: spec))
    }

    @Test("a GET collection with a declared limit or paged links accepts the opaque cursor from links.next")
    func cursorOnCollection() throws {
        let request = try builder().prepare(.init(operationID: "things_getCollection", query: ["limit": 200, "cursor": "eyJvZmZzZXQiOjIwMH0=&x"]))
        #expect(request.percentEncodedQuery == "limit=200&cursor=eyJvZmZzZXQiOjIwMH0%3D%26x")
        let unlimited = try builder().prepare(.init(operationID: "catalog_getCollection", query: ["cursor": "next"]))
        #expect(unlimited.percentEncodedQuery == "cursor=next")
    }

    @Test("cursor stays undeclared for single resources, mutations and malformed tokens", arguments: [
        APIOperationInput(operationID: "things_getInstance", path: ["id": "thing-1"], query: ["cursor": "next"]),
        .init(operationID: "things_createInstance", query: ["cursor": "next"]),
        .init(operationID: "things_getCollection", query: ["cursor": ""]),
        .init(operationID: "things_getCollection", query: ["cursor": 2]),
        .init(operationID: "things_getCollection", query: ["cursor": "line\nbreak"]),
        .init(operationID: "things_getCollection", query: ["cursor": .string(String(repeating: "a", count: OpenAPIRequestBuilder.maximumCursorBytes + 1))]),
        .init(operationID: "things_getCollection", query: ["offset": 200]),
    ])
    func cursorRefused(_ input: APIOperationInput) throws {
        let builder = try builder()
        #expect(throws: OpsError.self) { _ = try builder.prepare(input) }
    }
}
