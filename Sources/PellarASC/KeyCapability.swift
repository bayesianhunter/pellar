import PellarCore

/// A configuration route is either a probed read capability or an exact locked ASC operation.
public struct KeyCapability: RawRepresentable, Hashable, Sendable, Comparable {
    public let rawValue: String
    public static let analyticsReports = Self(known: "analytics_reports")
    public static let probed: [Self] = [.analyticsReports]
    private static let operationIDs = Set((try? OfficialAPICatalog.bundled().operations.map(\.operationID)) ?? [])

    private init(known: String) { rawValue = known }
    public init?(rawValue: String) {
        guard rawValue == Self.analyticsReports.rawValue || Self.operationIDs.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var appleRoles: [String] { self == .analyticsReports ? ["Admin", "Finance", "Sales"] : [] }
    public var remedy: String {
        "Use --profile to select an identity with access to this app, or configure its analytics_reports route."
    }
}
