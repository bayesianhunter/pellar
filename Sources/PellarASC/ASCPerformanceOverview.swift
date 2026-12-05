import PellarCore
import Foundation

/// The performance endpoint returns an Xcode overview, not a JSON:API `data`
/// envelope. Fields follow Apple's xcodeOverview schema; enum-like
/// values stay strings so new metric categories/devices remain observable.
public struct ASCPerformanceOverview: Codable, Sendable {
    public struct AppMetadata: Codable, Sendable {
        public let bundleId: String?
        public let appId: String?
        public let latestVersion: String?
        public let platform: String?
    }

    public struct Insights: Codable, Sendable {
        public let regressions: [MetricInsight]?
        public let trendingUp: [MetricInsight]?
    }

    public struct MetricInsight: Codable, Sendable {
        public struct Population: Codable, Sendable {
            public let deltaPercentage: Double?
            public let percentile: String?
            public let summaryString: String?
            public let referenceAverageValue: Double?
            public let latestVersionValue: Double?
            public let device: String?
        }

        public let metricCategory: String?
        public let latestVersion: String?
        public let metric: String?
        public let summaryString: String?
        public let referenceVersions: String?
        public let maxLatestVersionValue: Double?
        public let subSystemLabel: String?
        public let highImpact: Bool?
        public let populations: [Population]?
    }

    public struct Category: Codable, Sendable {
        public struct Section: Codable, Sendable {
            public struct Unit: Codable, Sendable {
                public let identifier: String?
                public let displayName: String?
            }

            public struct Dataset: Codable, Sendable {
                public struct FilterCriteria: Codable, Sendable {
                    public let percentile: String?
                    public let device: String?
                    public let deviceMarketingName: String?
                }

                public struct Point: Codable, Sendable {
                    public struct PercentageBreakdown: Codable, Sendable {
                        public let value: Double?
                        public let subSystemLabel: String?
                    }

                    public let version: String?
                    public let value: Double?
                    public let errorMargin: Double?
                    public let percentageBreakdown: PercentageBreakdown?
                }

                public struct RecommendedMetricGoal: Codable, Sendable {
                    public let value: Double?
                    public let detail: String?
                }

                public let filterCriteria: FilterCriteria?
                public let points: [Point]?
                public let recommendedMetricGoal: RecommendedMetricGoal?
            }

            public let identifier: String?
            public let displayName: String?
            public let relevanceScore: Double?
            public let sortOrder: Int?
            public let unit: Unit?
            public let datasets: [Dataset]?
        }

        public let identifier: String?
        public let displayName: String?
        public let sections: [Section]?
    }

    public struct PerformanceSignature: Codable, Sendable {
        public struct MetricsSummary: Codable, Sendable {
            public struct ReferenceVersion: Codable, Sendable {
                public let version: String?
                public let value: Double?
            }

            public let referenceVersions: [ReferenceVersion]?
        }

        public let signatureId: String?
        public let signature: String?
        public let count: Int?
        public let weight: Double?
        public let sourceFile: String?
        public let lineNumber: Int?
        public let trendInfo: String?
        public let metricsSummary: MetricsSummary?
    }

    public struct Signatures: Codable, Sendable {
        public let topHangPoint: [PerformanceSignature]?
        public let topLaunchPoint: [PerformanceSignature]?
        public let topDiskWritePoint: [PerformanceSignature]?
    }

    public let version: String?
    public let appMetadata: AppMetadata?
    public let insights: Insights?
    public let categories: [Category]?
    public let signatures: Signatures?
    public let telemetryIdentifier: String?

    private enum CodingKeys: String, CodingKey {
        case version, appMetadata, insights, categories, signatures, telemetryIdentifier
        static let allOverviewKeys: [Self] = [
            .version, .appMetadata, .insights, .categories, .signatures, .telemetryIdentifier,
        ]
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // All fields are optional in Apple's schema. An empty or JSON:API
        // object is nevertheless not evidence of a performance overview.
        guard CodingKeys.allOverviewKeys.contains(where: { container.contains($0) }) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Expected an Xcode performance overview object."
            ))
        }
        version = try container.decodeIfPresent(String.self, forKey: .version)
        appMetadata = try container.decodeIfPresent(AppMetadata.self, forKey: .appMetadata)
        insights = try container.decodeIfPresent(Insights.self, forKey: .insights)
        categories = try container.decodeIfPresent([Category].self, forKey: .categories)
        signatures = try container.decodeIfPresent(Signatures.self, forKey: .signatures)
        telemetryIdentifier = try container.decodeIfPresent(String.self, forKey: .telemetryIdentifier)
    }
}

extension ASCClient {
    /// Dedicated media type and decoder; this never traverses JSON:API pages.
    public func getPerformanceOverview(
        appID: String,
        deviceTypes: [String] = []
    ) async throws -> ASCPerformanceOverview {
        let path = "/v1/apps/\(appID)/performanceOverviews"
        let mediaType = "application/vnd.apple.xcode-overview+json"
        var query: [String: String] = [:]
        if !deviceTypes.isEmpty { query["filter[deviceType]"] = deviceTypes.joined(separator: ",") }
        let response = try await sendExpectingSuccess(ASCRequest(
            path: path, query: query, accept: mediaType
        ))
        if let contentType = response.headers.first(where: { $0.key.lowercased() == "content-type" })?.value {
            let receivedType = contentType.split(separator: ";", maxSplits: 1)
                .first?.trimmingCharacters(in: .whitespaces).lowercased()
            guard receivedType == mediaType else {
                throw OpsError(
                    code: .transportError,
                    message: "App Store Connect returned an unexpected performance overview content type.",
                    details: ["path": .string(path), "httpStatus": .int(response.statusCode),
                              "contentType": .string(contentType)]
                )
            }
        }
        let overview: ASCPerformanceOverview = try decode(response, path: path)
        if let observedAppID = overview.appMetadata?.appId, observedAppID != appID {
            throw OpsError(
                code: .remoteStateError,
                message: "Performance overview metadata belongs to a different app.",
                details: ["expectedAppId": .string(appID), "observedAppId": .string(observedAppID)]
            )
        }
        return overview
    }
}
