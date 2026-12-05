import PellarASC
import PellarCore
import Foundation
import Testing

private actor ClipReadinessWire: ASCTransporting {
    var requests: [ASCRequest] = []
    let wrongType: Bool
    init(wrongType: Bool = false) { self.wrongType = wrongType }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        let clip: JSONValue = request.query["include"]?.contains("appClipDefaultExperience") == true
            ? ["data": ["type": wrongType ? "apps" : "appClipDefaultExperiences", "id": "experience-1"]]
            : ["links": ["related": "https://api.appstoreconnect.apple.com/v1/appStoreVersions/version-1/appClipDefaultExperience"]]
        let value: JSONValue = request.path.hasSuffix("/relationships/appClipDefaultExperience")
            ? ["data": ["type": wrongType ? "apps" : "appClipDefaultExperiences", "id": "experience-1"]]
            : ["data": ["type": "appStoreVersions", "id": "version-1", "relationships": ["appClipDefaultExperience": clip]]]
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: value))
    }
}
@Suite("Readiness App Clip linkage preserves legacy read queries")
struct ASCAppClipReadinessTests {
    @Test("new readiness reads request actual linkage while legacy reads retain their exact query")
    func linkage() async throws {
        let wire = ClipReadinessWire(), client = ASCClient(transport: wire)
        let legacy = try await client.getAppStoreVersion(id: "version-1")
        let readiness = try await client.getAppClipDefaultExperienceID(versionID: "version-1")
        #expect(legacy.relationships?.appClipDefaultExperience?.data == nil)
        #expect(readiness == "experience-1")
        let requests = await wire.requests
        #expect(requests[0].query == ["include": "build"])
        #expect(requests[1].path == "/v1/appStoreVersions/version-1/relationships/appClipDefaultExperience" && requests[1].query.isEmpty)
    }
    @Test("readiness rejects a conflicting App Clip resource type")
    func conflictingIdentity() async throws {
        let client = ASCClient(transport: ClipReadinessWire(wrongType: true))
        await #expect(throws: OpsError.self) { _ = try await client.getAppClipDefaultExperienceID(versionID: "version-1") }
    }
}


private struct ClipProofResponseWire: ASCTransporting {
    let status: Int
    let document: JSONValue
    func send(_ request: ASCRequest) throws -> ASCResponse { .init(statusCode: status, body: try CanonicalJSON.data(for: document)) }
}
extension ASCAppClipReadinessTests {
    @Test("only explicit null or a related-resource 404 can prove no App Clip", arguments: ["null", "404", "missing", "links_only", "403", "500"])
    func absenceProof(_ scenario: String) async throws {
        let status = Int(scenario) ?? 200
        let document: JSONValue = scenario == "null" ? ["data": .null] : ["links": ["related": "https://api.appstoreconnect.apple.com/v1/appStoreVersions/version-1/appClipDefaultExperience"]]
        let client = ASCClient(transport: ClipProofResponseWire(status: status, document: document))
        if scenario == "null" || scenario == "404" {
            let value = try await client.getAppClipDefaultExperienceID(versionID: "version-1")
            #expect(value == nil)
        } else {
            await #expect(throws: Error.self) { _ = try await client.getAppClipDefaultExperienceID(versionID: "version-1") }
        }
    }
}
