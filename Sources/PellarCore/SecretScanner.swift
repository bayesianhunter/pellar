import CryptoKit
import CoreFoundation
import Foundation
enum SecretScanner {
    private static let forbiddenKeyFragments = [
        "token", "secret", "password", "privatekey", "private_key", "credential",
    ]

    static func rejectSecrets(in data: Data) throws {
        let value = try JSONSerialization.jsonObject(with: data)
        var findings: [String] = []
        inspect(value, path: "$", findings: &findings)
        if !findings.isEmpty {
            throw ReleasePlanValidationError(issues: findings)
        }
    }

    static func containsSecretValue(_ string: String) -> Bool {
        string.range(of: "BEGIN ([A-Z0-9]+ )*PRIVATE KEY", options: .regularExpression) != nil
            || string.range(
                of: #"eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#,
                options: .regularExpression
            ) != nil
    }

    private static func inspect(_ value: Any, path: String, findings: inout [String]) {
        if let object = value as? [String: Any] {
            for (key, child) in object {
                let normalized = key.lowercased().replacingOccurrences(of: "-", with: "_")
                if forbiddenKeyFragments.contains(where: { normalized.contains($0) }) {
                    findings.append("secret-bearing key is forbidden at \(path).\(key)")
                }
                inspect(child, path: "\(path).\(key)", findings: &findings)
            }
        } else if let array = value as? [Any] {
            for (index, child) in array.enumerated() {
                inspect(child, path: "\(path)[\(index)]", findings: &findings)
            }
        } else if let string = value as? String, containsSecretValue(string) {
            findings.append("secret-like value is forbidden at \(path)")
        }
    }
}
