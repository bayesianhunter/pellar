import PellarCore
import Foundation

extension ASCClient {
    public func listAnalyticsReportRequests(
        appID: String,
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCAnalyticsReportRequestResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v1/apps/\(appID)/analyticsReportRequests",
            baseQuery: [:],
            limit: limit,
            cursor: cursor
        )
    }

    public func getAnalyticsReportRequest(id: String) async throws
        -> ASCAnalyticsReportRequestResource
    {
        try await fetchSingle(path: "/v1/analyticsReportRequests/\(id)")
    }

    public func listAnalyticsReports(
        requestID: String,
        limit: Int,
        cursor: String?,
        name: String? = nil,
        category: String? = nil
    ) async throws -> (items: [ASCAnalyticsReportResource], pagination: ASCPagination) {
        var query: [String: String] = [:]
        if let name { query["filter[name]"] = name }
        if let category { query["filter[category]"] = category }
        return try await fetchPages(
            path: "/v1/analyticsReportRequests/\(requestID)/reports",
            baseQuery: query,
            limit: limit,
            cursor: cursor
        )
    }

    public func getAnalyticsReport(id: String) async throws -> ASCAnalyticsReportResource {
        try await fetchSingle(path: "/v1/analyticsReports/\(id)")
    }

    public func listAnalyticsReportInstances(
        reportID: String,
        granularity: String?,
        processingDate: String?,
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCAnalyticsReportInstanceResource], pagination: ASCPagination) {
        var query: [String: String] = [:]
        if let granularity { query["filter[granularity]"] = granularity }
        if let processingDate { query["filter[processingDate]"] = processingDate }
        return try await fetchPages(
            path: "/v1/analyticsReports/\(reportID)/instances",
            baseQuery: query,
            limit: limit,
            cursor: cursor
        )
    }

    public func getAnalyticsReportInstance(id: String) async throws
        -> ASCAnalyticsReportInstanceResource
    {
        try await fetchSingle(path: "/v1/analyticsReportInstances/\(id)")
    }

    public func listAnalyticsReportSegments(
        instanceID: String,
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCAnalyticsReportSegmentResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v1/analyticsReportInstances/\(instanceID)/segments",
            baseQuery: [:],
            limit: limit,
            cursor: cursor
        )
    }

    public func getAnalyticsReportSegment(id: String) async throws
        -> ASCAnalyticsReportSegmentResource
    {
        try await fetchSingle(path: "/v1/analyticsReportSegments/\(id)")
    }

    /// Hits the path `requests list` uses. `probe()` cannot stand in: keys
    /// without Analytics access can still read `/v1/apps`.
    public func probeAnalyticsAccess(appID: String) async throws {
        _ = try await listAnalyticsReportRequests(appID: appID, limit: 1, cursor: nil)
    }
}
