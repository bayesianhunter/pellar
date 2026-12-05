import ArgumentParser
import PellarCore

/// Declared on every command so ArgumentParser accepts them in any position; the effective
/// mode is always `CLIRunner`'s raw-argument scan, never these parsed values.
public struct GlobalOptions: ParsableArguments {
    @Flag(
        name: .customLong("json"),
        help: "Emit exactly one machine-readable JSON envelope on stdout."
    )
    public var json = false

    @Flag(
        name: .customLong("non-interactive"),
        help: "Never prompt; commands that would need input fail with interaction_required."
    )
    public var nonInteractive = false

    static var continuationArguments: [String] {
        let mode = OpsContext.current.mode
        return (mode.json ? ["--json"] : []) + (mode.nonInteractive ? ["--non-interactive"] : [])
    }

    public init() {}
}
