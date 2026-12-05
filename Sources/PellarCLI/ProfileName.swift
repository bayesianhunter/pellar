import Foundation
import PellarCore

/// Profile labels are case-sensitive user text, not key IDs or permission claims.
enum ProfileName {
    static func isKeyID(_ value: String) -> Bool {
        value.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil
    }
    static func isValid(_ value: String) -> Bool {
        value != "none" && !isKeyID(value)
            && value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z"#, options: .regularExpression) != nil
    }
    static func require(_ value: String, code: OpsErrorCode = .usageError) throws {
        guard isValid(value) else {
            throw OpsError(code: code, message: "Invalid profile name: use 1–64 ASCII letters, digits, '-', '_' or '.', starting with a letter or digit; 'none' and Apple key-ID-shaped names are reserved.")
        }
    }
}
