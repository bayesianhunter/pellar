import PellarCore
import Foundation

/// Called only at the authorized write boundary. The password must never reach
/// a plan, authorization, journal, evidence or report.
public struct RuntimeReviewSecretProvider: ReviewSecretProviding, Sendable {
    public typealias KeychainLoader = @Sendable (_ service: String) async throws -> Data

    private let reader: KeychainSecretReader
    private let secretVault: SecretVault

    public init(
        secretVault: SecretVault = OpsContext.current.secretVault,
        keychainLoader: KeychainLoader? = nil
    ) {
        self.reader = keychainLoader.map { loader in
            KeychainSecretReader(loader: { service, _ in try await loader(service) })
        } ?? .shared
        self.secretVault = secretVault
    }

    public func reviewAccount(
        for locator: ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator
    ) async throws -> (name: String, password: String) {
        let raw = try await reader.read(service: locator.identifier, account: "pellar")
        if let value = String(data: raw, encoding: .utf8) { secretVault.register(value) }
        guard raw.count <= 16_384 else {
            throw OpsError(
                code: .configurationError,
                message: "Review credential payload exceeds the 16 KiB runtime limit."
            )
        }
        let value: Payload
        do {
            let object = try JSONSerialization.jsonObject(with: raw)
            guard let dictionary = object as? [String: Any],
                  Set(dictionary.keys) == ["name", "password"] else {
                throw OpsError(
                    code: .configurationError,
                    message: "Review credential payload must contain exactly name and password."
                )
            }
            value = try JSONDecoder().decode(Payload.self, from: raw)
        } catch let error as OpsError {
            throw error
        } catch {
            throw OpsError(
                code: .configurationError,
                message: "Review credential payload is not valid strict JSON."
            )
        }
        guard !value.name.isEmpty, !value.password.isEmpty else {
            throw OpsError(
                code: .configurationError,
                message: "Review credential name and password must be nonempty."
            )
        }
        // Register before handing them to any adapter or network seam.
        secretVault.registerSensitive(value.name)
        secretVault.registerSensitive(value.password)
        return (value.name, value.password)
    }

    private struct Payload: Decodable {
        let name: String
        let password: String
    }
}
