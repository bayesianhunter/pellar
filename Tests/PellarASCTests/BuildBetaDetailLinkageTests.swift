import Foundation
import PellarASC
import PellarCore
import Testing

@Suite("Build beta detail identity recovery")
struct BuildBetaDetailLinkageTests {
    private func detail(_ relationship: String) -> ASCResponse {
        .init(statusCode: 200, body: Data("""
        {"data":{"type":"buildBetaDetails","id":"detail-1",\
        "attributes":{"externalBuildState":"READY_FOR_BETA_SUBMISSION"},\
        "relationships":{"build":\(relationship)}}}
        """.utf8))
    }

    @Test("Missing or null included build is resolved through the exact relationship endpoint",
          arguments: [#"{"links":{"related":"https://untrusted.invalid/build"}}"#, #"{"data":null}"#])
    func recoversOmittedLinkage(relationship: String) async throws {
        let transport = ScriptedTransport([
            detail(relationship),
            .init(statusCode: 200, body: Data(#"{"data":{"type":"builds","id":"build-1"}}"#.utf8)),
        ])
        let result = try await ASCClient(transport: transport).getBuildBetaDetail(buildID: "build-1")
        #expect(result.relationships?.build?.data == .init(type: "builds", id: "build-1"))
        #expect(result.attributes?.externalBuildState == "READY_FOR_BETA_SUBMISSION")
        #expect(transport.requests.map(\.path) == [
            "/v1/builds/build-1/buildBetaDetail",
            "/v1/buildBetaDetails/detail-1/relationships/build",
        ])
        #expect(transport.recordedRequests.allSatisfy { $0.method == "GET" })
    }

    @Test("A present included linkage is never overwritten, even if it disagrees",
          arguments: ["build-1", "another-build"])
    func preservesIncludedLinkage(buildID: String) async throws {
        let transport = ScriptedTransport([detail("""
        {"data":{"type":"builds","id":"\(buildID)"}}
        """)])
        let result = try await ASCClient(transport: transport).getBuildBetaDetail(buildID: "build-1")
        #expect(result.relationships?.build?.data?.id == buildID)
        #expect(transport.requests.count == 1)
    }

    @Test("Unproven or conflicting fallback linkage cannot establish build identity",
          arguments: [#"{"data":null}"#, #"{}"#,
                      #"{"data":{"type":"builds","id":"another-build"}}"#,
                      #"{"data":{"type":"apps","id":"build-1"}}"#])
    func rejectsUnprovenFallback(body: String) async throws {
        let transport = ScriptedTransport([
            detail(#"{"data":null}"#),
            .init(statusCode: 200, body: Data(body.utf8)),
        ])
        let result = try await ASCClient(transport: transport).getBuildBetaDetail(buildID: "build-1")
        #expect(result.relationships?.build?.data == nil)
        #expect(transport.requests.count == 2)
    }

    @Test("A failed relationship read is propagated without assuming build identity")
    func propagatesReadFailure() async throws {
        let transport = ScriptedTransport([detail(#"{"data":null}"#), .init(statusCode: 403)])
        await #expect(throws: OpsError.self) {
            try await ASCClient(transport: transport).getBuildBetaDetail(buildID: "build-1")
        }
        #expect(transport.requests.count == 2)
    }
}
