/// Shared by every pre-parse scan so they never disagree on eligible tokens.
public enum ArgumentScan {
    /// Stops at `--` and skips the value slot after each value-taking option,
    /// so `--key-id --version` cannot short-circuit into `version`.
    public static func scannableTokens(
        in arguments: [String],
        valueTakingOptions: Set<String> = []
    ) -> [String] {
        var tokens: [String] = []
        var skipNext = false
        for argument in arguments {
            if skipNext {
                skipNext = false
                continue
            }
            if argument == "--" { break }
            if valueTakingOptions.contains(argument) {
                tokens.append(argument)
                skipNext = true
                continue
            }
            tokens.append(argument)
        }
        return tokens
    }
}

/// Derived from a raw argument scan, so flags work on either side of the subcommand.
public struct GlobalMode: Equatable, Sendable {
    public var json: Bool
    public var nonInteractive: Bool

    public init(json: Bool, nonInteractive: Bool) {
        self.json = json
        self.nonInteractive = nonInteractive
    }

    public init(scanning arguments: [String], valueTakingOptions: Set<String> = []) {
        var json = false
        var nonInteractive = false
        for argument in ArgumentScan.scannableTokens(
            in: arguments,
            valueTakingOptions: valueTakingOptions
        ) {
            if argument == "--json" { json = true }
            if argument == "--non-interactive" { nonInteractive = true }
        }
        self.init(json: json, nonInteractive: nonInteractive)
    }
}

/// Task-local so parallel tests never collide.
public struct OpsContextValue: Sendable {
    public var toolName: String
    public var mode: GlobalMode
    public var channels: OutputChannels
    public var capabilities: [String: CapabilityStatus]
    public var secretVault: SecretVault

    public init(
        toolName: String,
        mode: GlobalMode,
        channels: OutputChannels,
        capabilities: [String: CapabilityStatus] = [:],
        secretVault: SecretVault = SecretVault()
    ) {
        self.toolName = toolName
        self.mode = mode
        self.channels = channels
        self.capabilities = capabilities
        self.secretVault = secretVault
    }

    public static let standard = OpsContextValue(
        toolName: "pellar",
        mode: GlobalMode(json: false, nonInteractive: false),
        channels: .standard
    )
}

public enum OpsContext {
    @TaskLocal public static var current: OpsContextValue = .standard
}

public enum Interaction {
    /// In `--non-interactive` mode a prompt must fail fast instead of blocking on stdin.
    public static func requireAllowed(feature: String, command: String) throws {
        if OpsContext.current.mode.nonInteractive {
            throw OpsError(
                code: .interactionRequired,
                message: "\(feature) requires interactive input, which is not available in --non-interactive mode.",
                command: command
            )
        }
    }
}
