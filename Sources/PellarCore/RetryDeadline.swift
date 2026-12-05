import Foundation

/// When App Store Connect accepts a rate-limited request again, recorded in
/// journal evidence and read back against an injected clock.
public struct RetryDeadline: Equatable, Sendable {
    /// The two evidence encodings journals hold; each site reads the one it wrote.
    public enum Encoding: String, Sendable {
        /// ISO 8601 with milliseconds, written by effect closures and TestFlight attempts.
        case iso = "retry_not_before"
        /// Seconds since 1970, written by build-upload and screenshot checkpoints.
        case epoch = "resume_after_epoch"
    }

    /// The longest wait reported, so a corrupt or far-future deadline still converts to `Int`.
    public static let maximumWaitSeconds = Int.max / 2
    /// 9999-12-31T23:59:59Z, the last instant a four-digit ISO year can hold.
    private static let latestISOEpoch: TimeInterval = 253_402_300_799

    public let date: Date

    public init(seconds: Int, after now: Date) {
        date = now.addingTimeInterval(TimeInterval(seconds))
    }

    /// The deadline recorded under `encoding`, or nil when absent or malformed.
    public init?(_ encoding: Encoding, in evidence: [String: JSONValue]) {
        switch (encoding, evidence[encoding.rawValue]) {
        case (.iso, .string(let text)?):
            guard let date = Self.isoFormatter().date(from: text) else { return nil }
            self.date = date
        case (.epoch, .double(let seconds)?):
            date = Date(timeIntervalSince1970: seconds)
        case (.epoch, .int(let seconds)?): // a whole-second number reloads as an integer
            date = Date(timeIntervalSince1970: TimeInterval(seconds))
        default:
            return nil
        }
    }

    /// The evidence entry for `encoding`; empty when ISO cannot represent the
    /// deadline. ISO rounds up to a whole second so the recorded time is never early.
    public func evidence(_ encoding: Encoding) -> [String: JSONValue] {
        switch encoding {
        case .iso:
            let whole = date.timeIntervalSince1970.rounded(.up)
            guard whole <= Self.latestISOEpoch else { return [:] }
            return [encoding.rawValue: .string(Self.isoFormatter().string(from: Date(timeIntervalSince1970: whole)))]
        case .epoch:
            return [encoding.rawValue: .double(date.timeIntervalSince1970)]
        }
    }

    /// Whole seconds left at `now`, or nil once the deadline has passed.
    public func remainingSeconds(at now: Date) -> Int? {
        let seconds = date.timeIntervalSince(now).rounded(.up)
        guard seconds > 0 else { return nil }
        return seconds < Double(Self.maximumWaitSeconds) ? Int(seconds) : Self.maximumWaitSeconds
    }

    private static func isoFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}
