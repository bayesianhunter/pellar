import PellarASC
import PellarCore
import CryptoKit
import Foundation
import Testing

@Suite("ES256 JWT generation")
struct ASCTokenTests {
    private func decodeSegment(_ segment: Substring) throws -> [String: Any] {
        let data = try #require(Base64URL.decode(String(segment)))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("token carries the frozen header and payload claims")
    func claims() throws {
        let pem = ASCTestSupport.makeKeyPEM()
        let epoch = Date(timeIntervalSince1970: 1_754_000_000)
        let provider = ASCTokenProvider(
            credentials: ASCTestSupport.credentials(pem: pem),
            now: { epoch }
        )
        let token = try provider.token()
        let segments = token.split(separator: ".")
        #expect(segments.count == 3)

        let header = try decodeSegment(segments[0])
        #expect(header["alg"] as? String == "ES256")
        #expect(header["kid"] as? String == "TESTKEY123")
        #expect(header["typ"] as? String == "JWT")

        let payload = try decodeSegment(segments[1])
        #expect(payload["iss"] as? String == "test-issuer-id")
        #expect(payload["aud"] as? String == "appstoreconnect-v1")
        #expect(payload["iat"] as? Int == 1_754_000_000)
        #expect(payload["exp"] as? Int == 1_754_000_000 + Int(ASCTokenProvider.tokenLifetime))
    }

    @Test("signature verifies against the key's public half")
    func signatureVerifies() throws {
        let key = P256.Signing.PrivateKey()
        let provider = ASCTokenProvider(
            credentials: ASCTestSupport.credentials(pem: key.pemRepresentation),
            now: { Date(timeIntervalSince1970: 1_754_000_000) }
        )
        let token = try provider.token()
        let segments = token.split(separator: ".")
        let signature = try P256.Signing.ECDSASignature(
            rawRepresentation: try #require(Base64URL.decode(String(segments[2])))
        )
        #expect(
            key.publicKey.isValidSignature(
                signature,
                for: Data("\(segments[0]).\(segments[1])".utf8)
            )
        )
    }

    @Test("token is cached until the refresh leeway boundary and regenerated after it")
    func cacheBoundary() throws {
        let pem = ASCTestSupport.makeKeyPEM()
        let base = 1_754_000_000.0
        let clock = MutableClock(now: Date(timeIntervalSince1970: base))
        let provider = ASCTokenProvider(
            credentials: ASCTestSupport.credentials(pem: pem),
            now: { clock.now }
        )
        let first = try provider.token()

        // Just before the boundary: lifetime - leeway is the last moment the
        // cached token still has more than `refreshLeeway` left.
        clock.now = Date(
            timeIntervalSince1970: base + ASCTokenProvider.tokenLifetime
                - ASCTokenProvider.refreshLeeway - 1
        )
        #expect(try provider.token() == first)

        // At/after the boundary the remaining validity is no longer above
        // the leeway: a fresh token must be minted.
        clock.now = Date(
            timeIntervalSince1970: base + ASCTokenProvider.tokenLifetime
                - ASCTokenProvider.refreshLeeway
        )
        #expect(try provider.token() != first)
    }

    @Test("garbage key material fails as configuration_error naming the path")
    func invalidKey() {
        let provider = ASCTokenProvider(
            credentials: ASCTestSupport.credentials(pem: "not a pem", path: "/tmp/bad.p8"),
            now: { Date(timeIntervalSince1970: 1_754_000_000) }
        )
        #expect {
            _ = try provider.token()
        } throws: { error in
            let ops = error as? OpsError
            return ops?.code == .configurationError && ops?.message.contains("/tmp/bad.p8") == true
        }
    }

    @Test("selfCheck round-trips sign and verify")
    func selfCheck() throws {
        let provider = ASCTokenProvider(
            credentials: ASCTestSupport.credentials(pem: ASCTestSupport.makeKeyPEM()),
            now: { Date(timeIntervalSince1970: 1_754_000_000) }
        )
        try provider.selfCheck()
    }

    @Test("generated tokens are registered with the invocation's secret vault")
    func tokenRegisteredAsSecret() throws {
        let vault = SecretVault()
        let context = OpsContextValue(
            toolName: "pellar",
            mode: GlobalMode(json: true, nonInteractive: true),
            channels: OutputChannels(out: { _ in }, err: { _ in }),
            secretVault: vault
        )
        let token = try OpsContext.$current.withValue(context) {
            try ASCTokenProvider(
                credentials: ASCTestSupport.credentials(pem: ASCTestSupport.makeKeyPEM()),
                now: { Date(timeIntervalSince1970: 1_754_000_000) }
            ).token()
        }
        #expect(vault.redact("leaked: \(token)") == "leaked: [REDACTED]")
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date

    init(now: Date) {
        self.storage = now
    }

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue
        }
    }
}
