import Foundation
public protocol ReleaseExecutionClock: Sendable {
    func now() -> Date
    func sleep(seconds: Int) async throws
}

public struct SystemReleaseExecutionClock: ReleaseExecutionClock {
    public init() {}

    public func now() -> Date { Date() }

    public func sleep(seconds: Int) async throws {
        guard seconds > 0 else { return }
        let maximumWholeSeconds = Int(UInt64.max / 1_000_000_000)
        let safeSeconds = min(seconds, maximumWholeSeconds)
        try await Task.sleep(nanoseconds: UInt64(safeSeconds) * 1_000_000_000)
    }
}
