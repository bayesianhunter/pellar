import PellarCore
import Foundation
import Security

public protocol APIRuntimeValueProviding: Sendable {
    func value(for binding: APIRuntimeValueBinding) throws -> String
}

/// Reads Keychain items only after the exact API grant passes.
public struct RuntimeAPIValueProvider: APIRuntimeValueProviding, Sendable {
    public typealias Loader = @Sendable (_ service: String, _ account: String) throws -> Data
    private let loader: Loader
    private let vault: SecretVault
    public init(vault: SecretVault = OpsContext.current.secretVault,
        loader: @escaping Loader = RuntimeAPIValueProvider.loadKeychain) {
        self.vault = vault; self.loader = loader
    }
    public func value(for binding: APIRuntimeValueBinding) throws -> String {
        let bytes = try loader(binding.service, binding.account)
        if let text = String(data: bytes, encoding: .utf8) { vault.registerSensitive(text) }
        guard bytes.count <= 64 * 1024 else { throw invalid() }
        let result: String
        if let pointer = binding.valuePointer {
            let json: JSONValue
            do { json = try CanonicalJSON.value(from: bytes) } catch { throw invalid() }
            guard case .string(let string) = try APIJSONPointer.value(in: json, at: pointer) else { throw invalid() }
            result = string
        } else {
            guard let string = String(data: bytes, encoding: .utf8) else { throw invalid() }; result = string
        }
        vault.registerSensitive(result)
        guard !result.isEmpty else { throw invalid() }; return result
    }
    public static func loadKeychain(service: String, account: String) throws -> Data {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: account, kSecMatchLimit: kSecMatchLimitOne, kSecReturnData: true]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            throw OpsError(code: .configurationError, message: "The named API runtime value could not be loaded from Keychain.")
        }
        return data
    }
    private func invalid() -> OpsError { .init(code: .configurationError, message: "API runtime value must be bounded nonempty UTF-8, or a named JSON string.") }
}
