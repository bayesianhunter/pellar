import ArgumentParser
import PellarASC
import PellarCore

public struct FeedbackCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "feedback",
        abstract: "Read TestFlight tester feedback and App Store customer reviews.",
        subcommands: [
            FeedbackScreenshotsCommand.self,
            FeedbackCrashesCommand.self,
            FeedbackReviewsCommand.self,
        ]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct FeedbackScreenshotsCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "screenshots",
        abstract: "List TestFlight screenshot/comment feedback for an app, newest first."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions

    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID.")
    var appID: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let (items, pagination) = try await client.listBetaFeedbackScreenshotSubmissions(
            appID: appID,
            limit: paging.limit,
            cursor: paging.cursor
        )
        ASCCommandSupport.emit(
            subcommand: "feedback screenshots",
            data: [
                "items": .array(items.map(FeedbackPresentation.submissionJSON)),
                "pagination": ASCCommandSupport.paginationJSON(pagination),
            ],
            human: FeedbackPresentation.submissionLines(items, pagination: pagination)
        )
    }
}

public struct FeedbackCrashesCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "crashes",
        abstract: "List TestFlight crash feedback for an app, newest first."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions

    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID.")
    var appID: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let (items, pagination) = try await client.listBetaFeedbackCrashSubmissions(
            appID: appID,
            limit: paging.limit,
            cursor: paging.cursor
        )
        ASCCommandSupport.emit(
            subcommand: "feedback crashes",
            data: [
                "items": .array(items.map(FeedbackPresentation.submissionJSON)),
                "pagination": ASCCommandSupport.paginationJSON(pagination),
            ],
            human: FeedbackPresentation.submissionLines(items, pagination: pagination)
        )
    }
}

public struct FeedbackReviewsCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "reviews",
        abstract: "List App Store customer reviews for an app, newest first."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions

    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID.")
    var appID: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let (items, pagination) = try await client.listCustomerReviews(
            appID: appID,
            limit: paging.limit,
            cursor: paging.cursor
        )
        ASCCommandSupport.emit(
            subcommand: "feedback reviews",
            data: [
                "items": .array(items.map(FeedbackPresentation.reviewJSON)),
                "pagination": ASCCommandSupport.paginationJSON(pagination),
            ],
            human: FeedbackPresentation.reviewLines(items, pagination: pagination)
        )
    }
}

/// Apple's attributes pass through verbatim, so a field this binary does not know still
/// reaches `--json`.
enum FeedbackPresentation {
    static func submissionJSON(_ submission: ASCFeedbackSubmissionResource) -> JSONValue {
        .object([
            "id": .string(submission.id),
            "attributes": .object(submission.attributes ?? [:]),
            "relationships": .object(submission.relationships ?? [:]),
        ])
    }

    static func reviewJSON(_ review: ASCCustomerReviewResource) -> JSONValue {
        .object([
            "id": .string(review.id),
            "attributes": .object(review.attributes ?? [:]),
        ])
    }

    static func submissionLines(
        _ items: [ASCFeedbackSubmissionResource],
        pagination: ASCPagination
    ) -> [String] {
        guard !items.isEmpty else { return ["no feedback", ASCCommandSupport.paginationLine(pagination)] }
        var lines: [String] = []
        for item in items {
            let attributes = item.attributes
            let header = [
                string(attributes, "createdDate"),
                string(attributes, "deviceModel"),
                string(attributes, "appPlatform"),
                string(attributes, "osVersion"),
                string(attributes, "email"),
            ].compactMap { $0 }
            lines.append("\(item.id)  " + (header.isEmpty ? "(no attributes)" : header.joined(separator: " · ")))
            if let comment = string(attributes, "comment") {
                for line in comment.split(separator: "\n", omittingEmptySubsequences: false) {
                    lines.append("    \(line)")
                }
            }
            if case .array(let screenshots)? = attributes?["screenshots"], !screenshots.isEmpty {
                lines.append("    screenshots: \(screenshots.count)")
            }
        }
        lines.append(ASCCommandSupport.paginationLine(pagination))
        return lines
    }

    static func reviewLines(
        _ items: [ASCCustomerReviewResource],
        pagination: ASCPagination
    ) -> [String] {
        guard !items.isEmpty else { return ["no reviews", ASCCommandSupport.paginationLine(pagination)] }
        var lines: [String] = []
        for item in items {
            let attributes = item.attributes
            var header: [String] = []
            if case .int(let rating)? = attributes?["rating"] { header.append("\(rating)/5") }
            header += [
                string(attributes, "createdDate"),
                string(attributes, "territory"),
                string(attributes, "reviewerNickname"),
            ].compactMap { $0 }
            lines.append("\(item.id)  " + (header.isEmpty ? "(no attributes)" : header.joined(separator: " · ")))
            if let title = string(attributes, "title") {
                lines.append("    \(title)")
            }
            if let body = string(attributes, "body") {
                for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
                    lines.append("    \(line)")
                }
            }
        }
        lines.append(ASCCommandSupport.paginationLine(pagination))
        return lines
    }

    private static func string(_ attributes: [String: JSONValue]?, _ key: String) -> String? {
        guard case .string(let value)? = attributes?[key], !value.isEmpty else { return nil }
        return value
    }
}
