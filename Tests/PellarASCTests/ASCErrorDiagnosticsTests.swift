import Foundation
import Testing
import PellarCore
@testable import PellarASC

@Suite("ASC durable diagnostic privacy")
struct ASCErrorDiagnosticsTests {
    @Test("tester relationship errors keep field locations without reflecting private values or arbitrary indices")
    func testerPointers() throws {
        let paths = ["/data/0/id", "/data/relationships/betaGroups/data/0/id", "/data/attributes/email",
                     "/data/private-id/id", "/data/relationships/betaGroups/data/tester@example.invalid/id", "/data/12345678/id"]
        let body = try JSONSerialization.data(withJSONObject: ["errors": paths.map {
            ["source": ["pointer": $0], "detail": "tester@example.invalid", "title": "private-id"]
        }])
        let error = ASCClient.classify(.init(statusCode: 409, body: body), path: "/v1/betaGroups/private-id/relationships/betaTesters")
        let live = ASCErrorDiagnostics.liveOutput(for: error)
        #expect(live["ascDiagnostics"] == .array(paths.prefix(3).map { ["pointer": .string($0)] }))
        let durable = ASCErrorDiagnostics.evidence(for: error)
        #expect(durable["ascDiagnostics"] == .array(paths[1...2].map { ["pointer": .string($0)] }))
    }
    @Test("official questionnaire fields survive sanitization but arbitrary fields do not", arguments: Array(AgeRatingAssessment.attributeFields).sorted())
    func questionnairePointers(field: String) throws {
        let body = Data("{\"errors\":[{\"code\":\"ENTITY_ERROR.ATTRIBUTE.REQUIRED\",\"source\":{\"pointer\":\"/data/attributes/\(field)\"},\"detail\":\"PRIVATE_VALUE\"}]}".utf8)
        let rows = ASCErrorDiagnostics.decode(body)
        #expect(rows == [.object(["code": .string("ENTITY_ERROR.ATTRIBUTE.REQUIRED"), "pointer": .string("/data/attributes/" + field)])])
    }
    @Test("unknown fields, resource IDs and reflected prose never reach evidence")
    func discardsReflectedValues() throws {
        let body = Data(#"{"errors":[{"code":"STATE_ERROR.ENTITY_STATE_INVALID","detail":"PRIVATE_VALUE","title":"PRIVATE_VALUE","meta":{"associatedErrors":{"/v1/appStoreVersionLocalizations/PRIVATE_RESOURCE_ID":[{"code":"ENTITY_ERROR.ATTRIBUTE.REQUIRED","source":{"pointer":"/data/attributes/description"},"detail":"PRIVATE_VALUE"}],"/v1/PRIVATE_RESOURCE/PRIVATE_RESOURCE_ID":[{"code":"not an error identifier","source":{"pointer":"/data/attributes/PRIVATE_FIELD"},"detail":"PRIVATE_VALUE"}]}}}]}"#.utf8)
        let error = ASCClient.classify(.init(statusCode: 409, body: body), path: "/v1/PRIVATE_PATH")
        let evidence = ASCErrorDiagnostics.evidence(for: error)
        let text = String(decoding: try CanonicalJSON.data(for: evidence), as: UTF8.self)
        #expect(text.contains("ENTITY_ERROR.ATTRIBUTE.REQUIRED"))
        #expect(text.contains("appStoreVersionLocalizations"))
        #expect(text.contains("/data/attributes/description"))
        #expect(!text.contains("PRIVATE_"))
        #expect(!text.contains("not an error identifier"))
    }

    @Test("recursive associated errors have a bounded durable footprint")
    func boundsAssociatedErrors() throws {
        var error: [String: Any] = ["code": "STATE_ERROR.ENTITY_STATE_INVALID"]
        for _ in 0..<20 {
            error = ["code": "STATE_ERROR.ENTITY_STATE_INVALID",
                     "meta": ["associatedErrors": ["/v1/apps/fixture": [error]]]]
        }
        let body = try JSONSerialization.data(withJSONObject: ["errors": Array(repeating: error, count: 100)])
        let diagnostics = ASCErrorDiagnostics.decode(body)
        #expect(diagnostics.count == 32)
    }
}
