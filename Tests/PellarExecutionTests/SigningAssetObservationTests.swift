import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private struct SigningAssetWire: ASCTransporting {
    let type: String
    var method = "POST"
    var attributes: JSONValue = [:]
    var relationships: JSONValue?
    var reads: [String: JSONValue] = [:]
    var readError: ASCResponse?
    var missingReceipt = false
    var target: String { "/v1/" + type + "/target" }

    var input: APIOperationInput {
        if method == "DELETE" { return .init(operationID: type + "_deleteInstance", path: ["id": "target"]) }
        var data: [String: JSONValue] = ["type": .string(type), "attributes": attributes]
        data["relationships"] = relationships
        if method == "PATCH" { data["id"] = "target" }
        return .init(operationID: type + (method == "PATCH" ? "_updateInstance" : "_createInstance"),
            path: method == "PATCH" ? ["id": "target"] : [:], body: ["data": .object(data)])
    }

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method == "GET" {
            if let readError, request.path == target { return readError }
            let data = try #require(reads[request.path])
            return try configurationReadResponse(data)
        }
        #expect(request.method == method && request.path == (method == "POST" ? "/v1/" + type : target))
        let sent = try request.body.map { try CanonicalJSON.value(from: $0) }
        #expect(sent == input.body)
        if method == "DELETE" { return .init(statusCode: 204) }
        if missingReceipt { return .init(statusCode: 201) }
        let receipt: JSONValue = ["data": ["type": .string(type), "id": "target"]]
        return .init(statusCode: method == "POST" ? 201 : 200, body: try CanonicalJSON.data(for: receipt))
    }

    func matches(createdID: String? = "target") async throws -> Bool {
        let reader = try ProtectedAPIReader(transport: self, catalog: .bundled(), requirePageEvidence: true)
        return try await keyAuthorizedMatches(input, reader: reader, createdID: createdID)
    }
}

@Suite("Signing assets", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil,
    "Requires the pinned external Apple schema"))
struct SigningAssetObservationTests {
    @Test("Identifiers and devices require every requested field", arguments: ["bundleIds", "devices", "merchantIds", "passTypeIds"])
    func create(_ type: String) async throws {
        var fields: [String: JSONValue] = ["name": "Synthetic"]
        if type == "devices" || type == "bundleIds" { fields["platform"] = "IOS" }
        if type == "devices" { fields["udid"] = "synthetic-device" }
        else { fields["identifier"] = "example.synthetic" }
        if type == "bundleIds" { fields["seedId"] = "SYNTHETIC1" }
        try await checkFields(type, method: "POST", fields: fields)
    }

    @Test("Updates verify the exact target and changed values", arguments: ["bundleIds", "devices", "merchantIds", "passTypeIds", "certificates"])
    func update(_ type: String) async throws {
        var fields: [String: JSONValue] = type == "certificates" ? ["activated": false] : ["name": "Renamed"]
        if type == "devices" { fields["status"] = "DISABLED" }
        try await checkFields(type, method: "PATCH", fields: fields)
    }

    private func checkFields(_ type: String, method: String, fields: [String: JSONValue]) async throws {
        let row: JSONValue = ["type": .string(type), "id": "target", "attributes": .object(fields)]
        let target = "/v1/" + type + "/target"
        var wire = SigningAssetWire(type: type, method: method, attributes: .object(fields), reads: [target: row])
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "matched")
        if method == "POST" { #expect(try await !wire.matches(createdID: nil)) }
        for name in fields.keys {
            wire.reads[target] = try APIJSONPointer.replacing(in: row, at: "/attributes/" + name, with: .null)
            #expect(try await !wire.matches())
        }
        wire.reads[target] = try APIJSONPointer.replacing(in: row, at: "/id", with: "other")
        await #expect(throws: OpsError.self) { _ = try await wire.matches() }
    }

    @Test("Deletion needs an explicit not-found response on the same asset",
          arguments: ["bundleIds", "merchantIds", "passTypeIds", "certificates", "profiles", "alternativeDistributionKeys"])
    func deletion(_ type: String) async throws {
        let missing = ASCResponse(statusCode: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND"}]}"#.utf8))
        var wire = SigningAssetWire(type: type, method: "DELETE", readError: missing)
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "matched")
        wire.readError = nil
        wire.reads[wire.target] = ["type": .string(type), "id": "target"]
        #expect(try await !wire.matches())
    }

    @Test("An unstructured 404 or a denied GET cannot prove certificate revocation")
    func unconfirmedDeletion() async throws {
        var wire = SigningAssetWire(type: "certificates", method: "DELETE", readError: .init(statusCode: 404))
        #expect(try await !wire.matches())
        for body in [#"{"errors":[{"status":"404","code":"OTHER"}]}"#,
                     #"{"errors":[{"status":"404","code":"NOT_FOUND"}],"data":{"id":"target"}}"#,
                     #"{"errors":[{"status":"404","code":"NOT_FOUND"},{"status":"403","code":"FORBIDDEN"}]}"#] {
            wire.readError = .init(statusCode: 404, body: Data(body.utf8))
            #expect(try await !wire.matches())
        }
        wire.readError = .init(statusCode: 403)
        await #expect(throws: OpsError.self) { _ = try await wire.matches() }
    }

    @Test("Issuance verifies the returned certificate and its requested parent without copying the CSR into evidence",
          arguments: [("DEVELOPMENT", ""), ("PASS_TYPE_ID", "passTypeId"), ("APPLE_PAY", "merchantId")])
    func certificate(kind: String, parent: String) async throws {
        let csr: JSONValue = """
        -----BEGIN CERTIFICATE REQUEST-----
        MIHTMHsCAQAwGTEXMBUGA1UEAwwOU3ludGhldGljIFRlc3QwWTATBgcqhkjOPQIB
        BggqhkjOPQMBBwNCAARQplkApAOHLzeiMDgVxuhSQ2JhRN5LVMNEWzMcOwEHLg2J
        h9sJnmBeyOCOUCyfzF8eagngy71fp2WGh9hQP9xwoAAwCgYIKoZIzj0EAwIDSAAw
        RQIhAPmwYUef21ktOkUA0ydC5xlz5sH2BQp1fqZgaptC+4WKAiAllk+PF95cV0qe
        6oSDQfKMT1s4k3nVBxMHteJlq86pxA==
        -----END CERTIFICATE REQUEST-----
        """
        let row: JSONValue = ["type": "certificates", "id": "target",
            "attributes": ["certificateType": .string(kind), "certificateContent": "synthetic-certificate"]]
        let path = "/v1/certificates/target", links = "/v1/" + parent + "s/parent/relationships/certificates"
        var wire = SigningAssetWire(type: "certificates", attributes: ["csrContent": csr, "certificateType": .string(kind)], reads: [path: row])
        if !parent.isEmpty {
            wire.relationships = [parent: ["data": ["type": .string(parent + "s"), "id": "parent"]]]
            wire.reads[links] = [["type": "certificates", "id": "target"]]
        }
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "matched")
        let encoded = try CanonicalJSON.string(for: facts)
        #expect(!encoded.contains("CERTIFICATE REQUEST") && !encoded.contains("synthetic-certificate"))
        wire.reads[path] = try APIJSONPointer.replacing(in: row, at: "/attributes/certificateType", with: "DISTRIBUTION")
        #expect(try await !wire.matches())
        wire.reads[path] = row
        if !parent.isEmpty {
            wire.reads[links] = [["type": "certificates", "id": "other"]]
            #expect(try await !wire.matches())
        }
        wire.missingReceipt = true
        let unknown = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(unknown["state"] == "unknown" && unknown["reason"] != nil)
    }

    @Test("An active profile must bind the selected bundle and exact device and certificate sets")
    func profile() async throws {
        let bundle: JSONValue = ["type": "bundleIds", "id": "bundle"]
        let cert: JSONValue = ["type": "certificates", "id": "cert"]
        let device: JSONValue = ["type": "devices", "id": "device"]
        let path = "/v1/profiles/target", links = path + "/relationships/"
        let row: JSONValue = ["type": "profiles", "id": "target", "attributes": [
            "name": "Development", "profileType": "IOS_APP_DEVELOPMENT", "profileState": "ACTIVE"]]
        let wire = SigningAssetWire(type: "profiles", attributes: ["name": "Development", "profileType": "IOS_APP_DEVELOPMENT"],
            relationships: ["bundleId": ["data": bundle], "certificates": ["data": [cert]], "devices": ["data": [device]]],
            reads: [path: row, links + "bundleId": bundle, links + "certificates": [cert], links + "devices": [device]])
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "matched")
        let mismatches: [String: JSONValue] = [
            path: try APIJSONPointer.replacing(in: row, at: "/attributes/profileState", with: "INVALID"),
            links + "bundleId": ["type": "bundleIds", "id": "other"], links + "certificates": [],
            links + "devices": [device, ["type": "devices", "id": "extra"]],
        ]
        for (key, value) in mismatches {
            var changed = wire
            changed.reads[key] = value
            #expect(try await !changed.matches())
        }
    }

    @Test("Alternative distribution keys match the selected app or team and public key", arguments: [true, false])
    func distributionKey(appScoped: Bool) async throws {
        let path = appScoped ? "/v1/apps/app/alternativeDistributionKey" : "/v1/alternativeDistributionKeys"
        let row: JSONValue = ["type": "alternativeDistributionKeys", "id": "target", "attributes": ["publicKey": "synthetic-key"]]
        var wire = SigningAssetWire(type: "alternativeDistributionKeys", attributes: ["publicKey": "synthetic-key"],
            reads: [path: appScoped ? row : [row]])
        if appScoped { wire.relationships = ["app": ["data": ["type": "apps", "id": "app"]]] }
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "matched")
        #expect(try await !wire.matches(createdID: "other"))
        wire.attributes = ["publicKey": "other-key"]
        #expect(try await !wire.matches())
    }

    @Test("Capabilities match only the returned ID under the selected bundle with the requested settings")
    func capability() async throws {
        let path = "/v1/bundleIds/bundle/bundleIdCapabilities"
        let attributes: JSONValue = ["capabilityType": "ICLOUD",
            "settings": [["key": "ICLOUD_VERSION", "options": [["key": "XCODE_6", "enabled": true]]]]]
        let row: JSONValue = ["type": "bundleIdCapabilities", "id": "target", "attributes": ["capabilityType": "ICLOUD",
            "settings": [["key": "ICLOUD_VERSION", "name": "Version", "options": [
                ["key": "XCODE_5", "enabled": false], ["key": "XCODE_6", "enabled": true]]]]]]
        var wire = SigningAssetWire(type: "bundleIdCapabilities", attributes: attributes,
            relationships: ["bundleId": ["data": ["type": "bundleIds", "id": "bundle"]]], reads: [path: [row]])
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "matched")
        #expect(try await !wire.matches(createdID: "other"))
        wire.reads[path] = [try APIJSONPointer.replacing(in: row, at: "/attributes/settings/0/options/1/enabled", with: false)]
        #expect(try await !wire.matches())
    }

    @Test("Capability edits without the parent bundle require a manual check", arguments: ["PATCH", "DELETE"])
    func unscopedCapability(_ method: String) async throws {
        let wire = SigningAssetWire(type: "bundleIdCapabilities", method: method, attributes: ["capabilityType": "ICLOUD"])
        let facts = try await applyProductConfiguration(wire.input, transport: wire)
        #expect(facts["state"] == "unknown" && facts["reason"] != nil)
        #expect(try await !wire.matches())
    }
}
