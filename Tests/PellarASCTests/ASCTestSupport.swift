import PellarASC
import PellarCore
import CryptoKit
import Foundation

/// Transport double that replays a scripted sequence of responses and
/// records every request it saw.
final class ScriptedTransport: ASCTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [ASCResponse]
    private(set) var requests: [ASCRequest] = []

    init(_ responses: [ASCResponse]) {
        self.responses = responses
    }

    convenience init(_ response: ASCResponse) {
        self.init([response])
    }

    func send(_ request: ASCRequest) async throws -> ASCResponse {
        try nextResponse(recording: request)
    }

    private func nextResponse(recording request: ASCRequest) throws -> ASCResponse {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        guard !responses.isEmpty else {
            throw OpsError(code: .internalError, message: "ScriptedTransport ran out of responses")
        }
        return responses.removeFirst()
    }

    var recordedRequests: [ASCRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

enum ASCTestSupport {
    /// Ephemeral P-256 key generated per test run — no key material ever
    /// lives in the repo or fixtures.
    static func makeKeyPEM() -> String {
        P256.Signing.PrivateKey().pemRepresentation
    }

    /// Writes an ephemeral key into a throwaway HOME layout at the standard
    /// discovery location and returns (home, keyID, pem).
    static func makeDiscoverableKey(keyID: String) throws -> (home: URL, pem: String) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("asc-tests-\(UUID().uuidString)")
        let keyDirectory = home.appendingPathComponent(".appstoreconnect/private_keys")
        try FileManager.default.createDirectory(at: keyDirectory, withIntermediateDirectories: true)
        let pem = makeKeyPEM()
        let keyURL = keyDirectory.appendingPathComponent("AuthKey_\(keyID).p8")
        try pem.write(
            to: keyURL,
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: keyURL.path
        )
        return (home, pem)
    }

    static func credentials(pem: String, path: String = "/tmp/test-key.p8") -> ASCCredentials {
        ASCCredentials(
            identity: .team(issuerID: "test-issuer-id", keyID: "TESTKEY123"),
            privateKeyPEM: pem,
            privateKeyPath: path,
            kindSource: .flag, issuerSource: .flag,
            keySource: .flag,
            privateKeySource: .flag
        )
    }

    static func pagedAppsBody(ids: [String], next: String?) -> Data {
        let items = ids
            .map { #"{"type":"apps","id":"\#($0)","attributes":{"name":"App \#($0)","bundleId":"com.example.\#($0)","sku":"SKU\#($0)","primaryLocale":"en-US"}}"# }
            .joined(separator: ",")
        let links = next.map { #","links":{"next":"\#($0)"}"# } ?? ""
        return Data(#"{"data":[\#(items)]\#(links)}"#.utf8)
    }
}
