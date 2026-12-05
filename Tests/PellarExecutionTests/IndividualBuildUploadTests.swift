import CryptoKit
import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing

private actor IndividualUploadWire: ASCTransporting {
    let signer: ASCTokenProvider
    var requests: [URLRequest] = []
    init(signer: ASCTokenProvider) { self.signer = signer }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(try URLSessionASCTransport.makeURLRequest(for: request, configuration: .init(), token: signer.token()))
        return .init(statusCode: 201, body: Data(#"{"data":{"type":"buildUploads","id":"synthetic-upload","attributes":{"state":{"state":"AWAITING_UPLOAD"},"cfBundleShortVersionString":"1.0","cfBundleVersion":"42","platform":"IOS"}}}"#.utf8))
    }
}

@Suite("Individual identity REST build upload control plane")
struct IndividualBuildUploadTests {
    @Test func signedReservationUsesIndividualClaims() async throws {
        let key = P256.Signing.PrivateKey()
        let signer = ASCTokenProvider(credentials: .init(identity: .individual(keyID: "PERSONAL01"),
            privateKeyPEM: key.pemRepresentation, privateKeyPath: "/synthetic/personal.p8",
            kindSource: .flag, issuerSource: nil, keySource: .flag, privateKeySource: .flag))
        let wire = IndividualUploadWire(signer: signer)
        let api = ASCBuildUploadAPIClient(client: ASCClient(transport: wire))
        let upload = try await api.createBuildUpload(appID: "6400000001", marketingVersion: "1.0", buildNumber: "42", platform: "IOS")
        #expect(upload.id == "synthetic-upload")
        let requests = await wire.requests
        let request = try #require(requests.first)
        #expect(requests.count == 1 && request.httpMethod == "POST" && request.url?.path == "/v1/buildUploads")
        let bearer = try #require(request.value(forHTTPHeaderField: "Authorization"))
        let segments = bearer.dropFirst("Bearer ".count).split(separator: ".")
        let payload = try JSONDecoder().decode([String: JSONValue].self, from: #require(Base64URL.decode(String(segments[1]))))
        #expect(payload["sub"] == "user" && payload["iss"] == nil)
        let body = try #require(request.httpBody)
        #expect(String(decoding: body, as: UTF8.self).contains("6400000001"))
    }
}
