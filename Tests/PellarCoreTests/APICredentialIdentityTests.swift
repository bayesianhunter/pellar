import Foundation
import PellarCore
import Testing

@Suite("Typed credential identity")
struct APICredentialIdentityTests {
    @Test func strictVariants() throws {
        for identity: APICredentialIdentity in [.team(issuerID: "synthetic-team", keyID: "SYNTHKEY01"), .individual(keyID: "SYNTHKEY01")] {
            let bytes = try CanonicalJSON.data(for: identity)
            #expect(try JSONDecoder().decode(APICredentialIdentity.self, from: bytes) == identity)
            #expect(try CanonicalJSON.data(for: identity.json) == bytes)
        }
        for raw in [
            #"{"issuerID":"synthetic","keyID":"SYNTHKEY01"}"#,
            #"{"kind":"individual","issuerID":null,"keyID":"SYNTHKEY01"}"#,
            #"{"kind":"individual","issuerID":"synthetic","keyID":"SYNTHKEY01"}"#,
            #"{"kind":"team","keyID":"SYNTHKEY01"}"#,
            #"{"kind":"individual","keyID":""}"#,
            #"{"kind":"individual","keyID":"SYNTHKEY01","sub":"user"}"#,
            #"{"kind":"other","keyID":"SYNTHKEY01"}"#,
        ] {
            #expect(throws: Error.self) { _ = try JSONDecoder().decode(APICredentialIdentity.self, from: Data(raw.utf8)) }
        }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema")) func hashBindsKind() throws {
        let identities: [APICredentialIdentity] = [.team(issuerID: "team-a", keyID: "SYNTHKEY01"),
            .team(issuerID: "team-b", keyID: "SYNTHKEY01"), .individual(keyID: "SYNTHKEY01")]
        #expect(Set(try identities.map { try CanonicalJSON.sha256(of: $0) }).count == 3)
        let catalog = try OfficialAPICatalog.bundled()
        let operation = try #require(catalog.operations.first { $0.method == "PATCH" && $0.path == "/v1/webhooks/{id}" })
        let input = APIOperationInput(operationID: operation.operationID, path: ["id": "synthetic"],
            body: ["data": ["type": "webhooks", "id": "synthetic", "attributes": ["name": "Synthetic"]]])
        let plans = try identities.map { try APIMutationPlan.create(input: input, account: $0, at: Date(timeIntervalSince1970: 1_790_000_000), builder: catalog.requestBuilder()) }
        #expect(Set(plans.map(\.planHash)).count == 3)
    }
}
