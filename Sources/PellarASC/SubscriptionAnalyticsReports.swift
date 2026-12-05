import Foundation

/// Documentation-backed report families, not an enum of ASC's `name` values.
/// Discover the account's actual name/ID before selecting a Standard/Detailed
/// resource. Apple's family titles do not promise a wire-name suffix format.
public enum SubscriptionAnalyticsReportKind: String, Codable, CaseIterable, Sendable {
    case state
    case event
}

public enum SubscriptionAnalyticsReportVariant: String, Codable, CaseIterable, Sendable {
    case standard
    case detailed
}

public struct SubscriptionAnalyticsReportDescriptor: Codable, Equatable, Sendable {
    public struct Variant: Codable, Equatable, Sendable {
        public let variant: SubscriptionAnalyticsReportVariant
        public let granularities: [String]
    }

    public let kind: SubscriptionAnalyticsReportKind
    public let title: String
    public let category: String
    public let documentationURL: String
    public let variants: [Variant]

    /// Apple Analytics Reports documentation.
    /// No report IDs, column schema, data availability, or account-specific
    /// report names are inferred from this offline catalog.
    public static let catalog: [Self] = [
        .init(
            kind: .state,
            title: "App Store Subscription State",
            category: "COMMERCE",
            documentationURL: "https://developer.apple.com/documentation/analytics-reports/subscription-state",
            variants: [
                .init(variant: .standard, granularities: ["DAILY"]),
                .init(variant: .detailed, granularities: ["DAILY"]),
            ]
        ),
        .init(
            kind: .event,
            title: "App Store Subscription Event",
            category: "COMMERCE",
            documentationURL: "https://developer.apple.com/documentation/analytics-reports/subscription-event",
            variants: [
                .init(variant: .standard, granularities: ["DAILY"]),
                .init(variant: .detailed, granularities: ["DAILY", "WEEKLY", "MONTHLY"]),
            ]
        ),
    ]
}
