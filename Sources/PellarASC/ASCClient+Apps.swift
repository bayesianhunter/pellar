import PellarCore
import Foundation

extension ASCClient {
    public func listApps(
        limit: Int,
        cursor: String?,
        bundleID: String? = nil
    ) async throws -> (items: [ASCAppResource], pagination: ASCPagination) {
        let query = bundleID.map { ["filter[bundleId]": $0] } ?? [:]
        return try await fetchPages(path: "/v1/apps", baseQuery: query, limit: limit, cursor: cursor)
    }

    public func getApp(id: String) async throws -> ASCAppResource {
        try await fetchSingle(path: "/v1/apps/\(id)")
    }

    /// Cheapest authenticated call, used by `doctor`'s connectivity check.
    public func probe() async throws {
        _ = try await listApps(limit: 1, cursor: nil)
    }
}
