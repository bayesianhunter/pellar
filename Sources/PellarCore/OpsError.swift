/// Raw values and exit codes are agent contract: never rename, renumber or
/// reuse; append new codes with new numbers.
public enum OpsErrorCode: String, CaseIterable, Codable, Sendable {
    case usageError = "usage_error"
    case interactionRequired = "interaction_required"
    case notImplemented = "not_implemented"
    case internalError = "internal_error"
    // sysexits(3) numbers where the meaning fits (75, 77, 78); the rest are appended past them.
    case transportError = "transport_error"
    case authenticationError = "authentication_error"
    case authorizationError = "authorization_error"
    case configurationError = "configuration_error"
    case rateLimited = "rate_limited"
    case remoteStateError = "remote_state_error"
    /// Retrying unchanged input cannot make this safe.
    case integrityError = "integrity_error"

    public var exitCode: Int32 {
        switch self {
        case .usageError: 64
        case .interactionRequired: 66
        case .notImplemented: 69
        case .internalError: 70
        case .transportError: 75
        case .authenticationError: 76
        case .authorizationError: 77
        case .configurationError: 78
        case .rateLimited: 79
        case .remoteStateError: 80
        case .integrityError: 81
        }
    }
}

/// Throw sites normally leave `command` nil; the runner attributes the failure
/// to the deepest subcommand it resolves from the invocation.
public struct OpsError: Error, Equatable, Sendable {
    public var code: OpsErrorCode
    public var message: String
    public var command: String?
    public var details: [String: JSONValue]?

    public init(
        code: OpsErrorCode,
        message: String,
        command: String? = nil,
        details: [String: JSONValue]? = nil
    ) {
        self.code = code
        self.message = message
        self.command = command
        self.details = details
    }
}

/// Remote response prose and paths must not be interpolated into durable journal messages.
public enum DurableErrorSummary {
    public static func message(for error: Error) -> String {
        guard let error = error as? OpsError else { return error.localizedDescription }
        if case .int(let status)? = error.details?["httpStatus"], (100...599).contains(status) {
            return "\(error.code.rawValue) (HTTP \(status))."
        }
        return error.code.rawValue
    }

    public static func evidence(for error: Error) -> [String: JSONValue] {
        guard let error = error as? OpsError else { return [:] }
        var result: [String: JSONValue] = ["error_code": .string(error.code.rawValue)]
        if case .int(let status)? = error.details?["httpStatus"], (100...599).contains(status) {
            result["httpStatus"] = .int(status)
        }
        return result
    }
}
