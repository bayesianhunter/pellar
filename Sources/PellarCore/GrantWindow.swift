import Foundation

/// When a grant may be used: from `authorizedAt` up to, but not including,
/// `expiresAt`. Every grant layer reads its timestamps here, so a value one
/// layer accepts is never refused by another.
public struct GrantWindow: Equatable, Sendable {
    public let authorizedAt: Date
    public let expiresAt: Date

    /// Nil when either timestamp is malformed or the window is empty.
    public init?(authorizedAt: String, expiresAt: String) {
        guard let start = Self.timestamp(authorizedAt),
              let end = Self.timestamp(expiresAt),
              start < end
        else { return nil }
        self.authorizedAt = start
        self.expiresAt = end
    }

    public var duration: TimeInterval { expiresAt.timeIntervalSince(authorizedAt) }

    /// Issued at or before `now`; a grant dated in the future is never valid.
    public func hasBegun(at now: Date) -> Bool { authorizedAt <= now }

    public func isCurrent(at now: Date) -> Bool { hasBegun(at: now) && now < expiresAt }

    public func contains(_ instant: Date) -> Bool { authorizedAt <= instant && instant < expiresAt }

    /// Whether the grant may authorize a write at `now`: issued by then, no
    /// longer than `maximumDuration`, and unexpired unless `allowingExpired`.
    public func permits(at now: Date, maximumDuration: TimeInterval, allowingExpired: Bool = false) -> Bool {
        hasBegun(at: now) && (allowingExpired || now < expiresAt) && duration <= maximumDuration
    }

    /// An RFC 3339 instant, with or without fractional seconds.
    public static func timestamp(_ raw: String) -> Date? {
        let whole = ISO8601DateFormatter()
        if let date = whole.date(from: raw) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw)
    }
}
