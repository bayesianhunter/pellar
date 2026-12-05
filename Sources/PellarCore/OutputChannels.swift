import Foundation

/// All output goes through these two closures, which enforces the stdout/stderr split.
public struct OutputChannels: Sendable {
    /// Machine-facing results only.
    public var out: @Sendable (String) -> Void
    public var err: @Sendable (String) -> Void

    public init(
        out: @escaping @Sendable (String) -> Void,
        err: @escaping @Sendable (String) -> Void
    ) {
        self.out = out
        self.err = err
    }

    public static let standard = OutputChannels(
        out: { line in print(line) },
        err: { line in FileHandle.standardError.write(Data((line + "\n").utf8)) }
    )
}
