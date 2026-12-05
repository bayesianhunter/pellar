import PellarCore
import Foundation
import Testing

@Suite("OpenAPI schema validation without account access")
struct OpenAPISchemaValidatorTests {
    private let validator = OpenAPISchemaValidator(document: [:])
    private func rejected(_ value: JSONValue, _ schema: JSONValue, mode: OpenAPISchemaValidator.Mode = .request) {
        #expect(throws: OpsError.self) { try validator.validate(value, schema: schema, mode: mode) }
    }

    @Test("primitive types, required presence and empty enums remain distinct")
    func primitives() throws {
        try validator.validate(["name": "fixture", "count": 2], schema: ["type": "object", "required": ["name"], "properties": ["name": ["type": "string"], "count": ["type": "integer"]]])
        rejected(["count": 2], ["type": "object", "required": ["name"]])
        rejected(["name": nil], ["type": "object", "properties": ["name": ["type": "string"]]])
        rejected(true, ["type": "integer"])
        rejected(1.5, ["type": "integer"])
        try validator.validate(1.0, schema: ["type": "integer"])
        rejected("anything", ["type": "string", "enum": []])
        rejected(nil, ["type": "string", "enum": ["ONE"]])
        rejected([1, "wrong"], ["type": "array", "items": ["type": "integer"]])
        try validator.validate([1, 2], schema: ["type": "array", "items": ["type": "integer"]])
    }

    @Test("accepted ASC nullable profile allows explicit null without weakening non-null enums")
    func nullableProfile() throws {
        let doc: [String: JSONValue] = ["components": ["schemas": ["Choice": ["type": "string", "enum": ["ONE", "TWO"]]]]]
        let validator = OpenAPISchemaValidator(document: doc)
        let reference: JSONValue = ["$ref": "#/components/schemas/Choice", "nullable": true]
        try validator.validate(nil, schema: reference)
        try validator.validate("ONE", schema: reference)
        #expect(throws: OpsError.self) { try validator.validate("THREE", schema: reference) }
        #expect(throws: OpsError.self) { try validator.validate(nil, schema: ["$ref": "#/components/schemas/Choice", "nullable": false]) }
        try validator.validate(nil, schema: ["type": "string", "nullable": true, "enum": ["ONE"]])
        rejected("TWO", ["type": "string", "nullable": true, "enum": ["ONE"]])
        let object: JSONValue = ["type": "object", "required": ["choice"], "properties": ["choice": reference]]
        try validator.validate(["choice": nil], schema: object)
        #expect(throws: OpsError.self) { try validator.validate([:], schema: object) }
        // An unrelated $ref sibling does not add a new constraint in OpenAPI 3.0.
        try validator.validate("ONE", schema: ["$ref": "#/components/schemas/Choice", "enum": ["OTHER"]])
    }

    @Test("object additions default to allowed and explicit schemas validate map values")
    func additionalProperties() throws {
        try validator.validate(["unknown": ["nested": true]], schema: ["type": "object"])
        try validator.validate(["known": "x", "unknown": true], schema: ["type": "object", "properties": ["known": ["type": "string"]]])
        rejected(["unknown": true], ["type": "object", "additionalProperties": false])
        try validator.validate(["a": 1, "b": 2], schema: ["type": "object", "additionalProperties": ["type": "integer"]])
        rejected(["a": "wrong"], ["type": "object", "additionalProperties": ["type": "integer"]])
        // allOf validates independently; additionalProperties is local to its own schema.
        rejected(["a": 1, "b": 2], ["allOf": [["properties": ["a": ["type": "integer"]], "additionalProperties": false], ["properties": ["b": ["type": "integer"]]]]])
    }

    @Test("compositions retain common properties, required-only branches and exact oneOf cardinality")
    func composition() throws {
        let schema: JSONValue = ["type": "object", "properties": ["id": ["type": "string"]], "anyOf": [["required": ["id"]], ["required": ["other"]]]]
        try validator.validate(["id": "x"], schema: schema)
        try validator.validate(["id": "x", "other": true], schema: schema)
        rejected(["id": 1], schema)
        rejected([:], schema)
        let one: JSONValue = ["oneOf": [["type": "number"], ["type": "integer"]], "discriminator": ["propertyName": "kind"]]
        try validator.validate(1.5, schema: one)
        rejected(1, one)
        rejected("wrong", one)
        try validator.validate(["id": "x"], schema: ["allOf": [["type": "object"], ["required": ["id"]]]])
        rejected([:], ["allOf": [["type": "object"], ["required": ["id"]]]])
    }

    @Test("local JSON pointers support escaping, percent encoding and array indexes")
    func references() throws {
        let doc: [String: JSONValue] = ["schemas": ["a/b~c": ["type": "string"], "with space": ["type": "integer"], "": ["type": "boolean"]], "choices": [["enum": ["YES"]]]]
        let validator = OpenAPISchemaValidator(document: doc)
        try validator.validate("x", schema: ["$ref": "#/schemas/a~1b~0c"])
        try validator.validate(1, schema: ["$ref": "#/schemas/with%20space"])
        try validator.validate(true, schema: ["$ref": "#/schemas/"])
        try validator.validate("YES", schema: ["$ref": "#/choices/0"])
        for reference in ["https://example.invalid/schema", "#/missing", "#/schemas/a~2b", "#/choices/01"] {
            #expect(throws: OpsError.self) { try validator.validate("x", schema: ["$ref": .string(reference)]) }
        }
        #expect(throws: OpsError.self) { try validator.validate(1, schema: ["$ref": "#/schemas/a~1b~0c"]) }
    }

    @Test("numeric bounds preserve large integers and numeric enum equality")
    func numbers() throws {
        let schema: JSONValue = ["type": "integer", "minimum": 1, "maximum": 9_007_199_254_740_991]
        try validator.validate(9_007_199_254_740_991, schema: schema)
        rejected(9_007_199_254_740_992, schema)
        rejected(0, schema)
        try validator.validate(.int(Int.max), schema: ["type": "integer", "minimum": .int(Int.max), "maximum": .int(Int.max)])
        rejected(.int(Int.max - 1), ["minimum": .int(Int.max)])
        rejected(.int(Int.max), ["minimum": .double(Double(Int.max))])
        try validator.validate(.int(Int.min), schema: ["enum": [.double(Double(Int.min))]])
        try validator.validate(["a": [1.0]], schema: ["enum": [["a": [1]]]])
        rejected(true, ["enum": [1]])
        rejected(1, ["minimum": 1, "exclusiveMinimum": true])
        rejected(2, ["maximum": 2, "exclusiveMaximum": true])
        try validator.validate(1.5, schema: ["type": "number", "minimum": 1, "maximum": 2])
        try validator.validate(1.0e300, schema: ["type": "number"])
        rejected(.double(.infinity), [:])
        rejected(.double(.nan), [:])
    }

    @Test("patterns match substrings and unknown formats remain annotations")
    func patternsAndFormats() throws {
        try validator.validate("prefix-AB-suffix", schema: ["type": "string", "pattern": "[A-Z]{2}"])
        rejected("lowercase", ["type": "string", "pattern": "[A-Z]{2}"])
        rejected("x", ["type": "string", "pattern": "["])
        try validator.validate("fixture", schema: ["type": "string", "format": "future-format"])
        try validator.validate("not-a-date", schema: ["type": "string", "format": "date-time"])
        rejected("x", ["type": "string", "minLength": 1])
    }

    @Test("readOnly and writeOnly change required presence by request or response mode")
    func modes() throws {
        let schema: JSONValue = ["type": "object", "required": ["read", "write"], "properties": ["read": ["type": "string", "readOnly": true], "write": ["type": "string", "writeOnly": true]]]
        try validator.validate(["write": "x"], schema: schema, mode: .request)
        try validator.validate(["read": "x"], schema: schema, mode: .response)
        rejected(["read": "x"], schema, mode: .request)
        rejected(["write": "x"], schema, mode: .response)
    }

    @Test("recursive values progress while non-progressing refs and budget exhaustion fail")
    func recursionAndBudgets() throws {
        let doc: [String: JSONValue] = ["schemas": ["Node": ["type": "object", "properties": ["next": ["$ref": "#/schemas/Node", "nullable": true]]], "Loop": ["$ref": "#/schemas/Loop"]]]
        let validator = OpenAPISchemaValidator(document: doc)
        try validator.validate(["next": ["next": nil]], schema: ["$ref": "#/schemas/Node"])
        #expect(throws: OpsError.self) { try validator.validate([:], schema: ["$ref": "#/schemas/Loop"]) }
        #expect(throws: OpsError.self) { try validator.validate([:], schema: ["anyOf": [[:], ["$ref": "#/schemas/Loop"]]]) }
        var deep: JSONValue = nil
        for _ in 0..<150 { deep = .array([deep]) }
        rejected(deep, [:])
        rejected(.array(Array(repeating: .null, count: 100_001)), [:])
    }

    @Test("failures expose rule and structural location without input values or dynamic keys")
    func privateDiagnostics() throws {
        let secret = "private-fixture-value-do-not-emit"
        do {
            try validator.validate([secret: .string(secret)], schema: ["additionalProperties": ["type": "integer"]])
            Issue.record("Expected validation failure")
        } catch let error as OpsError {
            #expect(error.code == .usageError)
            #expect(error.details?["location"] == "$/*")
            #expect(!String(describing: error).contains(secret))
        }
    }

    private func official() throws -> [String: JSONValue] {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"])))
        guard case .object(let document) = try JSONDecoder().decode(JSONValue.self, from: bytes) else { throw OpsError(code: .usageError, message: "Expected official fixture document.") }
        return document
    }

    @Test("original Asset Library placement schema checks both common fields and required-only anyOf", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func officialPlacement() throws {
        let validator = OpenAPISchemaValidator(document: try official())
        let schema: JSONValue = ["$ref": "#/components/schemas/AppAssetLibraryPlacementCreateRequest"]
        let image: JSONValue = ["data": ["type": "appAssetLibraryImages", "id": "image-fixture"]]
        let locale: JSONValue = ["data": ["type": "appEventLocalizations", "id": "locale-fixture"]]
        let attributes: JSONValue = ["placementType": "EVENT_CARD_ASSET"]
        try validator.validate(["data": ["type": "appAssetLibraryPlacements", "attributes": attributes, "relationships": ["image": image, "appEventLocalization": locale]]], schema: schema)
        #expect(throws: OpsError.self) { try validator.validate(["data": ["type": "appAssetLibraryPlacements", "attributes": attributes, "relationships": ["appEventLocalization": locale]]], schema: schema) }
        #expect(throws: OpsError.self) { try validator.validate(["data": ["type": "WRONG", "attributes": attributes, "relationships": ["image": image, "appEventLocalization": locale]]], schema: schema) }
        #expect(throws: OpsError.self) { try validator.validate(["data": ["type": "appAssetLibraryPlacements", "attributes": ["placementType": 7], "relationships": ["image": image, "appEventLocalization": locale]]], schema: schema) }
    }

    @Test("original Asset Library ordering schema requires placement group and ordered relationship", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func officialOrdering() throws {
        let validator = OpenAPISchemaValidator(document: try official())
        let schema: JSONValue = ["$ref": "#/components/schemas/AppAssetLibraryPlacementOrderingRequestCreateRequest"]
        let ordered: JSONValue = ["data": [["type": "appAssetLibraryPlacements", "id": "placement-fixture"]]]
        let locale: JSONValue = ["data": ["type": "appStoreVersionLocalizations", "id": "locale-fixture"]]
        try validator.validate(["data": ["type": "appAssetLibraryPlacementOrderingRequests", "attributes": ["placementGroup": "fixture"], "relationships": ["orderedPlacements": ordered, "appStoreVersionLocalization": locale]]], schema: schema)
        #expect(throws: OpsError.self) { try validator.validate(["data": ["type": "appAssetLibraryPlacementOrderingRequests", "attributes": ["placementGroup": "fixture"], "relationships": ["appStoreVersionLocalization": locale]]], schema: schema) }
        #expect(throws: OpsError.self) { try validator.validate(["data": ["type": "appAssetLibraryPlacementOrderingRequests", "attributes": [:], "relationships": ["orderedPlacements": ordered, "appStoreVersionLocalization": locale]]], schema: schema) }
        #expect(throws: OpsError.self) { try validator.validate(["data": ["type": "appAssetLibraryPlacementOrderingRequests", "attributes": ["placementGroup": 7], "relationships": ["orderedPlacements": ordered, "appStoreVersionLocalization": locale]]], schema: schema) }
    }
}
