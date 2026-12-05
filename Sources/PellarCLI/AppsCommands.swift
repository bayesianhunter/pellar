import ArgumentParser
import PellarASC
import PellarCore

public struct AppsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "apps",
        abstract: "Read App Store Connect app records.",
        subcommands: [
            AppsListCommand.self, AppsShowCommand.self, AppsAgeRatingCommand.self,
            AppsPerformanceCommand.self, AppsAvailabilityCommand.self, AppsAvailabilityPreflightCommand.self,
        ]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct AppsListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List apps visible to the API key."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let (items, pagination) = try await client.listApps(
            limit: paging.limit,
            cursor: paging.cursor
        )
        ASCCommandSupport.emit(
            subcommand: "apps list",
            data: [
                "items": .array(items.map(ASCCommandSupport.appJSON)),
                "pagination": ASCCommandSupport.paginationJSON(pagination),
            ],
            human: items.map(ASCCommandSupport.appLine)
                + [ASCCommandSupport.paginationLine(pagination)]
        )
    }
}

public struct AppsShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one app by its App Store Connect ID."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Argument(help: "App Store Connect app ID (e.g. 1234567890).")
    public var appId: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let app = try await client.getApp(id: appId)
        ASCCommandSupport.emit(
            subcommand: "apps show",
            data: ["app": ASCCommandSupport.appJSON(app)],
            human: [ASCCommandSupport.appLine(app)]
        )
    }
}


/// Never writes: the questionnaire is a legal declaration about the app, not a release step.
public struct AppsAgeRatingCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "age-rating",
        abstract: "Show the age rating questionnaire App Store Connect holds for an app."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID.")
    var appID: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        var rows: [JSONValue] = []
        var human: [String] = []
        for info in try await client.listAppInfos(appID: appID) {
            let declaration = try await client.getAgeRatingDeclaration(appInfoID: info.id)
            let attributes = declaration.attributes ?? [:]
            let answered = attributes.filter { $0.value != .null }
            let unanswered = attributes.filter { $0.value == .null }.keys.sorted()
            let issues = AgeRatingAssessment.issues(in: attributes)
            let ratings = try await client.listTerritoryAgeRatings(appInfoID: info.id)
            let ratingRows: [JSONValue] = ratings.map { rating in
                let territory = rating.relationships?.territory?.data?.id
                let value = rating.attributes?.appStoreAgeRating
                return .object([
                    "id": .string(rating.id), "territory": territory.map(JSONValue.string) ?? .null,
                    "rating": value.map(JSONValue.string) ?? .null,
                ])
            }
            rows.append(.object([
                "appInfoID": .string(info.id),
                "appInfoState": info.attributes?.state.map(JSONValue.string) ?? .null,
                "ageRatingDeclarationID": .string(declaration.id),
                "answered": .object(answered),
                "unanswered": .array(unanswered.map(JSONValue.string)),
                "questionnaireIssues": .array(issues.map(JSONValue.string)),
                "definitionsURL": .string(AgeRatingAssessment.definitionsURL),
                "territoryAgeRatings": .array(ratingRows),
                "verificationScope": .string("public_api_only; owner must judge content and applicable portal declarations"),
            ]))
            human.append(
                "app info \(info.id) (\(info.attributes?.state ?? "unknown state")): "
                    + "\(answered.count) non-null attributes, \(unanswered.count) null attributes"
            )
            if !unanswered.isEmpty {
                human.append("  null attributes (may be optional/conditional): " + unanswered.joined(separator: ", "))
            }
            human.append("  questionnaire issues: " + (issues.isEmpty ? "none (content accuracy not verified)" : issues.joined(separator: ", ")))
            human.append("  territory ratings: " + ratings.map {
                "\($0.relationships?.territory?.data?.id ?? "unknown")=\($0.attributes?.appStoreAgeRating ?? "unknown")"
            }.joined(separator: ", "))
            human.append("  definitions: " + AgeRatingAssessment.definitionsURL)
        }
        ASCCommandSupport.emit(
            subcommand: "apps age-rating",
            data: ["items": .array(rows)],
            human: human.isEmpty ? ["no app info records"] : human
        )
    }
}
