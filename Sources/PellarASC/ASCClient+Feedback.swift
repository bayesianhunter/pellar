import PellarCore
import Foundation

extension ASCClient {
    /// Read-only by design: deleting feedback or replying to a review is a
    /// decision about a person, not release plumbing.
    public func listBetaFeedbackScreenshotSubmissions(
        appID: String,
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCFeedbackSubmissionResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v1/apps/\(appID)/betaFeedbackScreenshotSubmissions",
            baseQuery: ["sort": "-createdDate"],
            limit: limit,
            cursor: cursor
        )
    }

    public func listBetaFeedbackCrashSubmissions(
        appID: String,
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCFeedbackSubmissionResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v1/apps/\(appID)/betaFeedbackCrashSubmissions",
            baseQuery: ["sort": "-createdDate"],
            limit: limit,
            cursor: cursor
        )
    }

    public func listCustomerReviews(
        appID: String,
        limit: Int,
        cursor: String?
    ) async throws -> (items: [ASCCustomerReviewResource], pagination: ASCPagination) {
        try await fetchPages(
            path: "/v1/apps/\(appID)/customerReviews",
            baseQuery: ["sort": "-createdDate"],
            limit: limit,
            cursor: cursor
        )
    }
}
