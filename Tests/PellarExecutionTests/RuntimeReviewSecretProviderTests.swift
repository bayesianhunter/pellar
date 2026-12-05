import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("runtime review secrets")
struct RuntimeReviewSecretProviderTests {
    private let keychainLocator = ReleasePlan.TestFlightIntent.ReviewAccess
        .RuntimeLoginLocator(scheme: .keychain, identifier: "com.example.review-login")

    @Test("repeated use of one review credential reads Keychain once")
    func repeatedCredentialRead() async throws {
        let reads = ReadCount()
        let provider = RuntimeReviewSecretProvider(keychainLoader: { _ in
            reads.increment()
            return Data(#"{"name":"review-user","password":"review-password"}"#.utf8)
        })
        _ = try await provider.reviewAccount(for: keychainLocator)
        _ = try await provider.reviewAccount(for: keychainLocator)
        #expect(reads.value == 1)
    }

    private final class ReadCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    @Test("keychain payload is strict, ephemeral, and immediately redacted")
    func strictPayload() async throws {
        let vault = SecretVault()
        let raw = #"{"name":"review-user","password":"review-password"}"#
        let provider = RuntimeReviewSecretProvider(
            secretVault: vault,
            keychainLoader: { _ in Data(raw.utf8) }
        )

        let account = try await provider.reviewAccount(for: keychainLocator)

        #expect(account.name == "review-user")
        #expect(account.password == "review-password")
        #expect(vault.redact(raw) == "[REDACTED]")
        #expect(vault.redact(account.name) == "[REDACTED]")
        #expect(vault.redact(account.password) == "[REDACTED]")
    }

    @Test("unknown credential fields fail closed")
    func unknownField() async {
        let provider = RuntimeReviewSecretProvider(
            keychainLoader: { _ in
                Data(
                    #"{"name":"review-user","password":"review-password","token":"forbidden"}"#
                        .utf8
                )
            }
        )
        await #expect {
            _ = try await provider.reviewAccount(for: keychainLocator)
        } throws: { ($0 as? OpsError)?.code == .configurationError }
    }

    @Test("keychain locator uses only the service identifier and redacts returned bytes")
    func keychainPayload() async throws {
        let vault = SecretVault()
        let raw = Data(#"{"name":"keychain-user","password":"keychain-password"}"#.utf8)
        let provider = RuntimeReviewSecretProvider(
            secretVault: vault,
            keychainLoader: { service in
                #expect(service == "com.example.review-login")
                return raw
            }
        )

        let account = try await provider.reviewAccount(for: keychainLocator)

        #expect(account.name == "keychain-user")
        #expect(vault.redact(String(decoding: raw, as: UTF8.self)) == "[REDACTED]")
    }
}
