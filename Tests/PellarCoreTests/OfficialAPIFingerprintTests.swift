import Foundation
import Testing
@testable import PellarCore

@Suite("A newer Apple specification is usable only where fingerprints are unchanged")
struct OfficialAPIFingerprintTests {
    private static let sourceURL = "https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip"

    private func pinnedDocument() -> [String: Any] {
        func json(_ schema: String) -> [String: Any] { ["application/json": ["schema": ["$ref": "#/components/schemas/" + schema]]] }
        return ["openapi": "3.0.1", "info": ["version": "1.0"], "servers": [["url": "https://api.example.invalid/"]],
            "paths": [
                "/v1/widgets": ["get": ["operationId": "widgets_getCollection",
                    "responses": ["200": ["description": "ok", "content": json("WidgetsResponse")]]]],
                "/v1/gadgets": ["post": ["operationId": "gadgets_createInstance",
                    "requestBody": ["required": true, "content": json("GadgetCreateRequest")],
                    "responses": ["201": ["description": "created"]]]],
            ],
            "components": ["schemas": [
                "WidgetsResponse": ["type": "object", "properties": ["data": ["type": "array", "items": ["$ref": "#/components/schemas/Widget"]]]],
                "Widget": ["type": "object", "properties": ["id": ["type": "string"], "parent": ["$ref": "#/components/schemas/Widget"]]],
                "GadgetCreateRequest": ["type": "object", "properties": ["data": ["$ref": "#/components/schemas/Gadget"]]],
                "Gadget": ["type": "object", "properties": ["name": ["type": "string"]]],
            ]]]
    }

    private func data(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }

    private func pinned() throws -> OfficialAPIFingerprints {
        let bytes = try data(pinnedDocument())
        return OfficialAPIFingerprints.compute(pinnedDocument(), sha256: OfficialAPISpecificationSource.sha256(bytes))
    }

    private func changing(_ edit: (inout [String: Any]) -> Void) -> [String: Any] {
        var document = pinnedDocument(); edit(&document); return document
    }

    private func setSchema(_ document: inout [String: Any], _ name: String, _ value: Any?) {
        var components = document["components"] as! [String: Any], schemas = components["schemas"] as! [String: Any]
        schemas[name] = value; components["schemas"] = schemas; document["components"] = components
    }

    private func setPath(_ document: inout [String: Any], _ path: String, _ value: Any?) {
        var paths = document["paths"] as! [String: Any]
        paths[path] = value; document["paths"] = paths
    }

    @Test("rendering stays byte-identical to the development generator's fingerprints")
    func renderingIsPinned() throws {
        let text = #"{"a/b":"é\"\\\n\u0001/","n":1,"f":1.5,"neg":-3,"big":12345678901,"t":true,"z":null,"arr":[],"obj":{},"nested":[{"k":[1,"x",false]}],"Z":"upper","émoji":"😀"}"#
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8))
        #expect(OfficialAPIFingerprints.fingerprint(["value": value]) == "441d058532a27a33d1ecdd6242c5fae97846864523b5671c2b51b601e45f9149")
    }

    @Test("reformatted bytes with identical content verify completely")
    func identicalContent() throws {
        let reparsed = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: changing { $0["info"] = ["version": "1.1"] }, options: [.prettyPrinted])) as! [String: Any]
        let verified = OfficialAPIFingerprints.verify(reparsed, against: try pinned())
        #expect(verified.complete)
        #expect(verified.operations == ["widgets_getCollection", "gadgets_createInstance"])
        #expect(verified.schemas.count == 4)
    }

    @Test("a changed schema withholds every operation and schema that reaches it")
    func transitiveSchemaChange() throws {
        let newer = changing { setSchema(&$0, "Gadget", ["type": "object", "properties": ["name": ["type": "string", "maxLength": 3]]]) }
        let verified = OfficialAPIFingerprints.verify(newer, against: try pinned())
        #expect(!verified.complete)
        #expect(verified.operations == ["widgets_getCollection"])
        #expect(verified.schemas == ["WidgetsResponse", "Widget"])
    }

    @Test("removed, duplicated, relocated and non-schema-referencing operations are withheld",
          arguments: ["removed", "duplicated", "pathParameters", "servers", "parameterReference"])
    func operationChanges(_ change: String) throws {
        let newer = changing { document in
            switch change {
            case "removed": setPath(&document, "/v1/gadgets", nil)
            case "duplicated": setPath(&document, "/v1/gadgets/{id}", ["get": ["operationId": "gadgets_createInstance"]])
            case "pathParameters":
                var item = (document["paths"] as! [String: Any])["/v1/gadgets"] as! [String: Any]
                item["parameters"] = [["name": "limit", "in": "query", "schema": ["type": "integer"]]]
                setPath(&document, "/v1/gadgets", item)
            case "servers": document["servers"] = [["url": "https://elsewhere.example.invalid/"]]
            default:
                var item = (document["paths"] as! [String: Any])["/v1/gadgets"] as! [String: Any]
                var operation = item["post"] as! [String: Any]
                operation["parameters"] = [["$ref": "#/components/parameters/limit"]]
                item["post"] = operation
                setPath(&document, "/v1/gadgets", item)
            }
        }
        let expected = try pinned()
        let mutated = change == "parameterReference"
            ? OfficialAPIFingerprints(specSHA256: expected.specSHA256,
                operations: OfficialAPIFingerprints.compute(newer, sha256: "").operations, schemas: expected.schemas,
                openapi: expected.openapi, document: expected.document)
            : expected
        let verified = OfficialAPIFingerprints.verify(newer, against: mutated)
        #expect(!verified.complete)
        #expect(!verified.operations.contains("gadgets_createInstance"))
        #expect(verified.operations.contains("widgets_getCollection") == (change != "servers"))
    }

    @Test("added operations and schemas keep existing ones usable but make the file incomplete")
    func additions() throws {
        let newer = changing { document in
            setPath(&document, "/v1/sprockets", ["get": ["operationId": "sprockets_getCollection"]])
            setSchema(&document, "Sprocket", ["type": "string"])
        }
        let verified = OfficialAPIFingerprints.verify(newer, against: try pinned())
        #expect(!verified.complete)
        #expect(verified.operations == ["widgets_getCollection", "gadgets_createInstance"])
        #expect(!verified.schemas.contains("Sprocket"))
    }

    // MARK: catalog gating

    private func catalog() throws -> (OfficialAPICatalog, String) {
        let bytes = try data(pinnedDocument()), hash = OfficialAPISpecificationSource.sha256(bytes)
        let lock = try data(["schemaVersion": "pellar/1.0.0", "specVersion": "1.0", "specSHA256": hash, "sourceURL": Self.sourceURL])
        let expected = try pinned()
        let fingerprints = try data(["specSHA256": hash, "operations": expected.operations, "schemas": expected.schemas,
                                     "openapi": expected.openapi, "document": expected.document])
        func operation(_ method: String, _ path: String, _ id: String, _ resource: String) -> [String: Any] {
            ["method": method, "path": path, "operationID": id, "resource": resource, "scenario": "synthetic", "deprecated": false,
             "integration": "not_integrated", "verification": "not_recorded", "workflowIDs": [], "commands": [], "limitations": [],
             "clientReferences": [], "evidence": []]
        }
        let coverage: [String: Any] = [
            "metadata": ["schemaVersion": "1.0.0", "pathCount": 2, "operationCount": 2, "specSHA256": hash, "specVersion": "1.0", "sourceURL": Self.sourceURL],
            "scenarios": [["id": "synthetic", "title": "Synthetic", "description": "Synthetic", "resources": ["gadgets", "widgets"]]],
            "workflows": [], "historicalEvidence": [], "unlistedClientOperations": [],
            "operations": [operation("POST", "/v1/gadgets", "gadgets_createInstance", "gadgets"), operation("GET", "/v1/widgets", "widgets_getCollection", "widgets")],
            "sourceFilesSHA256": ["Vendor/apple-openapi-lock.json": OfficialAPISpecificationSource.sha256(lock),
                                  "Vendor/apple-openapi-fingerprints.json": OfficialAPISpecificationSource.sha256(fingerprints)]]
        let catalog = try OfficialAPICatalog(specData: nil, coverageData: data(coverage), universalPolicyData: nil, lockData: lock)
        return (catalog.withFingerprints(fingerprints), hash)
    }

    private func newer(_ document: [String: Any], pinned: Bool = false) throws -> OfficialAPISpecification {
        let bytes = try data(document)
        return .init(bytes: bytes, sha256: OfficialAPISpecificationSource.sha256(bytes), pinned: pinned, origin: .download)
    }

    @Test("a command may use a newer file only for operations and schemas whose fingerprints are unchanged")
    func catalogGating() throws {
        let (base, pinnedHash) = try catalog()
        let changed = changing { setSchema(&$0, "Gadget", ["type": "object", "properties": ["name": ["type": "integer"]]]) }
        let catalog = try base.with(newer(changed))
        let status = catalog.specificationStatus()
        #expect(status == .object(["mode": "fingerprint_verified", "origin": "download", "sha256": .string(OfficialAPISpecificationSource.sha256(try data(changed))),
            "pinnedSHA256": .string(pinnedHash), "complete": false, "unavailableOperations": 1, "unavailableSchemas": 2]))

        let builder = try catalog.requestBuilder()
        let prepared = try builder.prepare(.init(operationID: "widgets_getCollection"))
        #expect(prepared.specificationSHA256 == pinnedHash)
        #expect(try catalog.detail(method: "GET", path: "/v1/widgets")["referencedSchemas"] == ["WidgetsResponse"])
        #expect(try catalog.schemaNames(search: nil) == ["Widget", "WidgetsResponse"])
        #expect(try catalog.schema(name: "Widget")["name"] == "Widget")

        let refusals: [() throws -> Void] = [
            { _ = try builder.prepare(.init(operationID: "gadgets_createInstance", body: ["data": ["name": "x"]])) },
            { _ = try catalog.detail(method: "POST", path: "/v1/gadgets") },
            { _ = try catalog.schema(name: "GadgetCreateRequest") },
            { _ = try catalog.settingsCatalog() },
        ]
        for refusal in refusals {
            let error = #expect(throws: OpsError.self) { try refusal() }
            #expect(error?.code == .configurationError)
            #expect(error?.message.contains("Set PELLAR_OPENAPI_SPEC_PATH to the pinned JSON (SHA-256 \(pinnedHash))") == true)
            #expect(error?.message.contains("Apple's current OpenAPI specification") == true)
        }
        let unknown = #expect(throws: OpsError.self) { _ = try catalog.schema(name: "Unknown") }
        #expect(unknown?.code == .usageError)
    }

    @Test("content outside identified operations and schemas changes only completeness",
          arguments: ["pathServers", "securitySchemes", "unidentifiedOperation", "security"])
    func envelopeChanges(_ change: String) throws {
        let newer = changing { document in
            switch change {
            case "pathServers":
                var item = (document["paths"] as! [String: Any])["/v1/widgets"] as! [String: Any]
                item["servers"] = [["url": "https://elsewhere.example.invalid/"]]
                setPath(&document, "/v1/widgets", item)
            case "securitySchemes":
                var components = document["components"] as! [String: Any]
                components["securitySchemes"] = ["itc-bearer-token": ["type": "http", "scheme": "bearer"]]
                document["components"] = components
            case "unidentifiedOperation":
                var item = (document["paths"] as! [String: Any])["/v1/widgets"] as! [String: Any]
                item["delete"] = ["responses": ["204": ["description": "gone"]]]
                setPath(&document, "/v1/widgets", item)
            default: document["security"] = [["itc-bearer-token": []]]
            }
        }
        let verified = OfficialAPIFingerprints.verify(newer, against: try pinned())
        #expect(!verified.complete)
        #expect(verified.operations == ["widgets_getCollection", "gadgets_createInstance"])
    }

    @Test("the document envelope fingerprint is pinned against the development generator")
    func envelopeIsPinned() throws {
        let text = #"{"openapi":"3.0.1","info":{"version":"9"},"security":[{"k":[]}],"components":{"schemas":{"S":{"type":"string"}},"securitySchemes":{"k":{"type":"http"}}},"paths":{"/v1/a":{"servers":[{"url":"https://x.invalid/"}],"get":{"operationId":"a_get"},"summary":"path"}}}"#
        let document = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        #expect(OfficialAPIFingerprints.compute(document, sha256: "").document == "8ace1551bf66e1968d452e81ace4daa63e1a6f1703151334f383374c226097a3")
    }

    @Test("a newer file declaring another OpenAPI version is refused as a whole")
    func openAPIVersionChange() throws {
        let (base, pinnedHash) = try catalog()
        let error = #expect(throws: OpsError.self) { _ = try base.with(newer(changing { $0["openapi"] = "3.1.0" })) }
        #expect(error?.code == .configurationError)
        #expect(error?.message.contains("OpenAPI 3.1.0") == true && error?.message.contains(pinnedHash) == true)
    }

    @Test("a plan sealed under the pinned file stays locally readable when its operation is withheld, but cannot be re-prepared")
    func sealedPlanUnderFallback() throws {
        let (base, pinnedHash) = try catalog()
        let pinnedCatalog = try base.with(newer(pinnedDocument(), pinned: true))
        let account = APICredentialIdentity.team(issuerID: "synthetic-issuer", keyID: "SYNTHKEY01")
        let plan = try APIMutationPlan.create(input: .init(operationID: "gadgets_createInstance", body: ["data": ["name": "x"]]),
            account: account, at: Date(timeIntervalSince1970: 1_800_000_000), builder: pinnedCatalog.requestBuilder())
        let fallback = try base.with(newer(changing { setSchema(&$0, "Gadget", ["type": "object"]) }))
        let builder = try fallback.requestBuilder()
        try plan.validate(builder: builder, localRecordOnly: true)
        let error = #expect(throws: OpsError.self) { try plan.validate(builder: builder) }
        #expect(error?.code == .configurationError && error?.message.contains(pinnedHash) == true)

        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("journal.jsonl")
        let started = try APIMutationJournalStore(url: url, builder: pinnedCatalog.requestBuilder()).start(plan: plan, at: Date())
        let local = APIMutationJournalStore(url: url, builder: builder, localRecordOnly: true)
        #expect(try local.load(plan: plan).runID == started.runID)
        #expect(throws: OpsError.self) { _ = try local.start(plan: plan, at: Date()) }
        let cancelled = try local.cancel(plan: plan, expectedHead: started.head, at: Date())
        #expect(cancelled.status == "cancelled")
        #expect(throws: OpsError.self) { _ = try APIMutationJournalStore(url: url, builder: builder).load(plan: plan) }

        let tampered = APIMutationPlan(draft: plan.draft, planHash: String(repeating: "0", count: 64))
        #expect(throws: OpsError.self) { try tampered.validate(builder: builder, localRecordOnly: true) }
    }

    @Test("pinned bytes load whole and report pinned mode")
    func pinnedMode() throws {
        let (base, pinnedHash) = try catalog()
        let catalog = try base.with(newer(pinnedDocument(), pinned: true))
        #expect(catalog.specificationStatus().apiObject?["mode"] == "pinned")
        #expect(catalog.specificationStatus().apiObject?["sha256"] == .string(pinnedHash))
        _ = try catalog.requestBuilder().prepare(.init(operationID: "gadgets_createInstance", body: ["data": ["name": "x"]]))
        let fallback = try base.with(newer(changing { $0["info"] = ["version": "2.0"] }))
        let input = APIOperationInput(operationID: "widgets_getCollection")
        #expect(try fallback.requestBuilder().prepare(input) == catalog.requestBuilder().prepare(input))
    }

    @Test("embedded fingerprints that do not match the coverage snapshot are refused")
    func tamperedFingerprints() throws {
        let (base, _) = try catalog()
        let tampered = base.withFingerprints(Data(#"{"specSHA256":"x","operations":{},"schemas":{}}"#.utf8))
        let error = #expect(throws: OpsError.self) { _ = try tampered.with(newer(pinnedDocument().merging(["x-extra": true]) { $1 })) }
        #expect(error?.code == .integrityError)
    }
}
