import PellarCore
import Foundation

extension ASCClient {
    public func listSandboxTesters(
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCSandboxTesterResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v2/sandboxTesters",
            baseQuery: [:],
            limit: limit,
            cursor: cursor
        )
    }
}
