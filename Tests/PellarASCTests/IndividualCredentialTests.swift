import CryptoKit
import Foundation
import PellarASC
import PellarCore
import Testing

private struct IndividualDoctorWire: ASCTransporting {
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        #expect(request.method == "GET" && request.path == "/v1/apps")
        return .init(statusCode: 200, body: Data(#"{"data":[]}"#.utf8))
    }
}

@Suite("Individual credential signing and resolution")
struct IndividualCredentialTests {
    @Test(arguments: APICredentialIdentity.Kind.allCases)
    func claimsAndSignature(kind: APICredentialIdentity.Kind) throws {
        let key = P256.Signing.PrivateKey()
        let identity: APICredentialIdentity = kind == .team ? .team(issuerID: "synthetic-team", keyID: "SYNTHKEY01") : .individual(keyID: "SYNTHKEY01")
        let credentials = ASCCredentials(identity: identity, privateKeyPEM: key.pemRepresentation, privateKeyPath: "/synthetic/key.p8",
            kindSource: .flag, issuerSource: kind == .team ? .flag : nil, keySource: .flag, privateKeySource: .flag)
        let provider = ASCTokenProvider(credentials: credentials, now: { Date(timeIntervalSince1970: 1_790_000_000) })
        let token = try provider.token(), segments = token.split(separator: ".").map(String.init)
        let header = try JSONDecoder().decode([String: JSONValue].self, from: #require(Base64URL.decode(segments[0])))
        let payload = try JSONDecoder().decode([String: JSONValue].self, from: #require(Base64URL.decode(segments[1])))
        #expect(header == ["alg": "ES256", "kid": "SYNTHKEY01", "typ": "JWT"])
        #expect(payload["iat"] == .int(1_790_000_000) && payload["exp"] == .int(1_790_000_900))
        #expect(payload["aud"] == "appstoreconnect-v1")
        #expect(payload["iss"] == (kind == .team ? "synthetic-team" : nil))
        #expect(payload["sub"] == (kind == .individual ? "user" : nil))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: #require(Base64URL.decode(segments[2])))
        #expect(key.publicKey.isValidSignature(signature, for: Data((segments[0] + "." + segments[1]).utf8)))
        #expect(try provider.token() == token)
        try provider.selfCheck()
    }
    @Test func identityOnlyAndKindPrecedence() throws {
        let individual = ASCLocalProfile(name: "personal", identity: .individual(keyID: "SYNTHKEY01"), privateKeyPath: "/must-not-read/key.p8")
        try ASCOverrides.$environment.withValue(["ASC_ISSUER_ID": "unrelated-team"]) { () throws in
            #expect(try ASCCredentialsResolver.identity(flags: .init(localProfile: individual)) == individual.identity)
            #expect(throws: OpsError.self) { _ = try ASCCredentialsResolver.identity(flags: .init(issuerID: "explicit-team", localProfile: individual)) }
        }
        try ASCOverrides.$environment.withValue([:]) { () throws in
            #expect(throws: OpsError.self) { _ = try ASCCredentialsResolver.identity(flags: .init(keyID: "SYNTHKEY01")) }
            #expect(try ASCCredentialsResolver.identity(flags: .init(issuerID: "explicit-team", keyID: "SYNTHKEY01")) == .team(issuerID: "explicit-team", keyID: "SYNTHKEY01"))
            let team = ASCLocalProfile(name: "team", identity: .team(issuerID: "synthetic-team", keyID: "OTHERKEY01"), privateKeyPath: "/must-not-read/team.p8")
            #expect(throws: OpsError.self) { _ = try ASCCredentialsResolver.identity(flags: .init(keyKind: .individual, keyID: "SYNTHKEY01", localProfile: team)) }
            #expect(try ASCCredentialsResolver.identity(flags: .init(keyKind: .individual, keyID: "SYNTHKEY01", privateKeyPath: "/must-not-read/personal.p8", localProfile: team)) == individual.identity)
        }
        try ASCOverrides.$environment.withValue(["ASC_ISSUER_ID": "env-team", "ASC_KEY_ID": "SYNTHKEY01", "ASC_PRIVATE_KEY_PATH": "/must-not-read/env.p8"]) { () throws in
            #expect(try ASCCredentialsResolver.identity(flags: .init()) == .team(issuerID: "env-team", keyID: "SYNTHKEY01"))
        }
    }
    @Test func secureResolutionAndDoctor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = root.appendingPathComponent("ApiKey_PERSONAL01.p8")
        try P256.Signing.PrivateKey().pemRepresentation.write(to: key, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let flags = ASCCredentialFlags(keyKind: .individual, keyID: "PERSONAL01", privateKeyPath: key.path)
        try await ASCOverrides.$environment.withValue(["ASC_ISSUER_ID": "unrelated-team"]) { () async throws in
            let resolved = try ASCCredentialsResolver.resolve(flags: flags)
            #expect(resolved.identity == .individual(keyID: "PERSONAL01") && resolved.issuerSource == nil)
            let report = await ASCOverrides.$transport.withValue(IndividualDoctorWire()) {
                await ASCDoctor.run(flags: flags)
            }
            #expect(report.failure == nil)
            #expect(report.checks.first { $0.id == "credentials" }?.detail?.contains("individual") == true)
            #expect(report.checks.first { $0.id == "credentials" }?.detail?.contains("issuerId") == false)
        }
    }
    @Test func portableProfileRejectsOldShape() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("profile.json")
        try Data(#"{"schemaVersion":"1.0.0","identity":{"kind":"individual","keyID":"SYNTHKEY01"},"privateKeyPath":"/must-not-read/key.p8"}"#.utf8).write(to: path)
        let profile = try ASCLocalProfile.load(name: "personal", configPath: path.path)
        #expect(profile.identity == .individual(keyID: "SYNTHKEY01"))
        try ASCOverrides.$environment.withValue(["ASC_CONFIG_PATH": path.path, "ASC_ISSUER_ID": "unrelated-team"]) { () throws in
            #expect(try ASCCredentialsResolver.identity(flags: .init()) == profile.identity)
        }
        try Data(#"{"schemaVersion":"1.0.0","issuerID":"old-team","keyID":"SYNTHKEY01","privateKeyPath":"/must-not-read/key.p8"}"#.utf8).write(to: path)
        #expect(throws: OpsError.self) { _ = try ASCLocalProfile.load(name: "old", configPath: path.path) }
    }
}
