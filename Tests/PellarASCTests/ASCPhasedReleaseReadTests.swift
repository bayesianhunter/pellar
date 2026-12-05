import PellarASC
import PellarCore
import Foundation
import Testing

@Suite("Nullable phased-release reads")
struct ASCPhasedReleaseReadTests {
    @Test("an explicit null related resource means no phased release")
    func explicitNull() async throws {
        let wire = ScriptedTransport(.init(statusCode: 200, body: Data(#"{"data":null,"links":{"self":"https://example.invalid/phase"}}"#.utf8)))
        let phase: ASCAppStoreVersionPhasedReleaseResource? = try await ASCClient(transport: wire)
            .getAppStoreVersionPhasedRelease(versionID: "version-1")
        #expect(phase == nil)
        #expect(wire.recordedRequests.count == 1)
        #expect(wire.recordedRequests.first?.method == "GET")
        #expect(wire.recordedRequests.first?.path == "/v1/appStoreVersions/version-1/appStoreVersionPhasedRelease")
    }

    @Test("a configured resource retains its identity and state")
    func configured() async throws {
        let body = #"{"data":{"type":"appStoreVersionPhasedReleases","id":"phase-1","attributes":{"phasedReleaseState":"INACTIVE"}}}"#
        let phase: ASCAppStoreVersionPhasedReleaseResource? = try await ASCClient(
            transport: ScriptedTransport(.init(statusCode: 200, body: Data(body.utf8)))
        ).getAppStoreVersionPhasedRelease(versionID: "version-1")
        #expect(phase?.id == "phase-1")
        #expect(phase?.attributes?.phasedReleaseState == "INACTIVE")
    }

    @Test("missing or malformed resource data never proves absence", arguments: [
        "{}", #"{"links":{"related":"https://example.invalid/phase"}}"#,
        #"{"data":[]}"#, #"{"data":{}}"#,
        #"{"data":{"type":"builds","id":"phase-1"}}"#, "not-json",
    ])
    func malformed(_ body: String) async {
        let client = ASCClient(transport: ScriptedTransport(.init(statusCode: 200, body: Data(body.utf8))))
        await #expect(throws: Error.self) {
            _ = try await client.getAppStoreVersionPhasedRelease(versionID: "version-1")
        }
    }

    @Test("HTTP failures retain their actual status", arguments: [401, 403, 404, 429, 500])
    func httpFailure(_ status: Int) async {
        let client = ASCClient(transport: ScriptedTransport(.init(statusCode: status, body: Data(#"{"data":null}"#.utf8))))
        do {
            _ = try await client.getAppStoreVersionPhasedRelease(versionID: "version-1")
            Issue.record("HTTP failure must not become absence")
        } catch let error as OpsError {
            #expect(error.details?["httpStatus"] == .int(status))
        } catch { Issue.record("Expected classified HTTP failure") }
    }
}
