import PellarCore
import CryptoKit
import Foundation

/// RFC 4648 §5 base64url without padding, as required by JWT.
public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        return Data(base64Encoded: base64)
    }
}

/// Generates and caches short-lived ES256 JWTs for the App Store Connect API.
///
/// Tokens live 15 minutes (under Apple's 20-minute cap) and are reused until
/// less than `refreshLeeway` remains, so a paginated command signs once. The
/// clock is injected for boundary tests; generated tokens are registered with
/// the invocation's `SecretVault` before being returned.
public final class ASCTokenProvider: @unchecked Sendable {
    public static let tokenLifetime: TimeInterval = 900
    public static let refreshLeeway: TimeInterval = 60
    public static let audience = "appstoreconnect-v1"

    private let credentials: ASCCredentials
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var cached: (token: String, expiresAt: Date)?

    public init(credentials: ASCCredentials, now: @escaping @Sendable () -> Date = { Date() }) {
        self.credentials = credentials
        self.now = now
    }

    public func token() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let currentTime = now()
        if let cached, cached.expiresAt.timeIntervalSince(currentTime) > Self.refreshLeeway {
            return cached.token
        }
        let (token, expiresAt) = try generate(at: currentTime)
        cached = (token, expiresAt)
        return token
    }

    private func generate(at currentTime: Date) throws -> (token: String, expiresAt: Date) {
        let privateKey: P256.Signing.PrivateKey
        do {
            privateKey = try P256.Signing.PrivateKey(pemRepresentation: credentials.privateKeyPEM)
        } catch {
            throw OpsError(
                code: .configurationError,
                message: "Private key at \(credentials.privateKeyPath) is not a valid ES256 (P-256) key.",
                details: ["privateKeyPath": .string(credentials.privateKeyPath)]
            )
        }
        let issuedAt = Int(currentTime.timeIntervalSince1970)
        let expiry = issuedAt + Int(Self.tokenLifetime)
        // Serialized by hand so the segments stay minimal and deterministic;
        // claim order inside a segment is irrelevant to verifiers.
        _ = try credentials.identity.validated()
        let header = String(decoding: try CanonicalJSON.data(for: ["alg": "ES256", "kid": credentials.identity.keyID, "typ": "JWT"]), as: UTF8.self)
        var claims: [String: JSONValue] = ["iat": .int(issuedAt), "exp": .int(expiry), "aud": .string(Self.audience)]
        switch credentials.identity {
        case .team(let issuer, _): claims["iss"] = .string(issuer)
        case .individual: claims["sub"] = "user"
        }
        let payload = String(decoding: try CanonicalJSON.data(for: claims), as: UTF8.self)
        let signingInput = "\(Base64URL.encode(Data(header.utf8))).\(Base64URL.encode(Data(payload.utf8)))"
        let signature: P256.Signing.ECDSASignature
        do {
            signature = try privateKey.signature(for: Data(signingInput.utf8))
        } catch {
            throw OpsError(
                code: .internalError,
                message: "ES256 signing failed: \(error.localizedDescription)"
            )
        }
        let token = "\(signingInput).\(Base64URL.encode(signature.rawRepresentation))"
        OpsContext.current.secretVault.register(token)
        return (token, Date(timeIntervalSince1970: TimeInterval(expiry)))
    }

    /// Local sign/verify round trip for `doctor`'s jwt check: proves the key
    /// parses and produces signatures the matching public key accepts,
    /// without calling Apple.
    public func selfCheck() throws {
        let token = try {
            lock.lock()
            defer { lock.unlock() }
            cached = nil
            return try generate(at: now()).token
        }()
        let segments = token.split(separator: ".")
        guard
            segments.count == 3,
            let signatureData = Base64URL.decode(String(segments[2])),
            let privateKey = try? P256.Signing.PrivateKey(pemRepresentation: credentials.privateKeyPEM),
            let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signatureData),
            privateKey.publicKey.isValidSignature(
                signature,
                for: Data("\(segments[0]).\(segments[1])".utf8)
            )
        else {
            throw OpsError(
                code: .configurationError,
                message: "JWT self-check failed: generated signature did not verify against the key's public half."
            )
        }
    }
}
