import PellarASC
import PellarCore
import Foundation
import Testing

private actor OfficialReadFixture: ASCTransporting {
    var calls = 0
    let response: ASCResponse
    init(_ response: ASCResponse) { self.response = response }
    func send(_ request: ASCRequest) -> ASCResponse { calls += 1; return response }
}
@Suite("Official read execution without account access", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct OfficialAPIReadClientTests {
    @Test("mutation refusal precedes transport, and valid reads preserve raw data")
    func readsOnly() async throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let fixture = OfficialReadFixture(.init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(#"{"data":[],"links":{"self":"https://example.invalid"}}"#.utf8)))
        let client = OfficialAPIReadClient(transport: fixture, builder: builder)
        let list = try #require(catalog.operations.first { $0.method == "GET" && $0.path == "/v1/apps" })
        let result = try await client.read(.init(operationID: list.operationID))
        #expect(result.response.body == (await fixture.response).body)
        #expect(result.schemaValidation == "passed")
        let patch = try #require(catalog.operations.first { $0.method == "PATCH" && $0.path == "/v1/apps/{id}" })
        await #expect(throws: OpsError.self) {
            _ = try await client.read(.init(operationID: patch.operationID, path: ["id": "app-1"], body: ["data": ["type": "apps", "id": "app-1", "attributes": ["primaryLocale": "en-US"]]]))
        }
        #expect(await fixture.calls == 1)
    }
    @Test("malformed JSON is a reported validation failure, and remote reflected values do not escape")
    func responseValidationAndErrors() async throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let list = try #require(catalog.operations.first { $0.method == "GET" && $0.path == "/v1/apps" })
        let invalid = OfficialReadFixture(.init(statusCode: 200, headers: ["content-type": "application/json"], body: Data("not-json".utf8)))
        let result = try await OfficialAPIReadClient(transport: invalid, builder: builder).read(.init(operationID: list.operationID))
        #expect(result.schemaValidation == "failed" && result.response.body == Data("not-json".utf8))
        let rejected = OfficialReadFixture(.init(statusCode: 400, body: Data(#"{"errors":[{"detail":"private-value-must-not-escape"}]}"#.utf8)))
        do {
            _ = try await OfficialAPIReadClient(transport: rejected, builder: builder).read(.init(operationID: list.operationID))
            Issue.record("Expected HTTP failure")
        } catch let error as OpsError {
            #expect(!String(describing: error).contains("private-value-must-not-escape"))
            #expect(error.code == .remoteStateError)
        }
    }
}
