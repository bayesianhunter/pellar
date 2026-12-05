import PellarCore
import Foundation

public struct ASCBetaBuildUsage: Codable, Sendable {
    public struct Point: Codable, Sendable {
        public let start: String?
        public let end: String?
        public let values: [String: JSONValue]?
    }
    public let type: String
    public let dataPoints: [Point]?
}

extension ASCClient {
    public func getBuildApp(buildID: String) async throws -> ASCAppResource {
        try await fetchSingle(path: "/v1/builds/\(try Self.assetIdentifier(buildID))/app")
    }

    public func betaBuildUsage(buildID: String) async throws
        -> (items: [ASCBetaBuildUsage], pagination: ASCPagination) {
        let path = "/v1/builds/\(try Self.assetIdentifier(buildID))/metrics/betaBuildUsages"
        // Ungrouped metrics reject limit without groupBy/filter in the live
        // API. Use Apple's unparameterized example; never invent a grouping.
        let response = try await sendExpectingSuccess(.init(path: path))
        let document: ASCPagedDocument<ASCBetaBuildUsage> = try decode(response, path: path)
        guard document.links?.next == nil else {
            throw OpsError(code: .integrityError, message: "Ungrouped build metrics unexpectedly paginated; coverage cannot be established.")
        }
        guard document.data.allSatisfy({ $0.type == "betaBuildUsages" }) else {
            throw OpsError(code: .integrityError, message: "Unexpected TestFlight usage resource type.")
        }
        return (document.data, .init(count: document.data.count, hasMore: false, nextCursor: nil))
    }

    public func buildFeedback(appID: String, buildID: String, crashes: Bool, limit: Int) async throws
        -> (items: [ASCFeedbackSubmissionResource], pagination: ASCPagination) {
        let resource = crashes ? "betaFeedbackCrashSubmissions" : "betaFeedbackScreenshotSubmissions"
        let app = try Self.assetIdentifier(appID)
        let query = ["sort": "-createdDate", "filter[build]": try Self.assetIdentifier(buildID),
            "fields[\(resource)]": "createdDate,deviceModel,osVersion,build"]
        func page(path: String) async throws -> (items: [ASCFeedbackSubmissionResource], pagination: ASCPagination) {
            try await fetchPages(path: path, baseQuery: query, limit: limit, cursor: nil)
        }
        // One literal path per resource: the API surface test reads `path:`
        // literals and cannot resolve an interpolated resource name.
        let result = crashes
            ? try await page(path: "/v1/apps/\(app)/betaFeedbackCrashSubmissions")
            : try await page(path: "/v1/apps/\(app)/betaFeedbackScreenshotSubmissions")
        guard Set(result.items.map(\.id)).count == result.items.count else {
            throw OpsError(code: .integrityError, message: "Feedback pages repeat submission IDs.")
        }
        for item in result.items {
            if case .object(let relationship)? = item.relationships?["build"],
               case .object(let data)? = relationship["data"], let id = data["id"], id != .string(buildID) {
                throw OpsError(code: .integrityError, message: "Feedback response belongs to another build.")
            }
        }
        return result
    }
}
