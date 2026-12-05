import Foundation

/// Task-local seams for deterministic tests: substitute the process
/// environment (credential resolution, key discovery) or the wire transport
/// (fixture responses) without touching global state. Production code never
/// sets these; `nil` means "use the real thing".
public enum ASCOverrides {
    @TaskLocal public static var environment: [String: String]?
    @TaskLocal public static var transport: (any ASCTransporting)?

    public static var effectiveEnvironment: [String: String] {
        environment ?? ProcessInfo.processInfo.environment
    }
}
