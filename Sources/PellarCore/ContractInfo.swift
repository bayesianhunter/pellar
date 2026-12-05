/// Bump only when machine behaviour changes (output, commands, flags, error
/// codes, plan semantics). File formats carry their own versions.
public enum ContractInfo {
    public static let version = "0.66.0"
}

/// Raw values are contract-frozen. `productionVerified` is earned only by a
/// real production run.
public enum CapabilityStatus: String, Sendable {
    case planned
    case implemented
    case productionVerified = "production_verified"
}
