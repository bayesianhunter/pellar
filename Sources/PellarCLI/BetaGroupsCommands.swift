import ArgumentParser
import PellarASC
import PellarCore

public struct BetaGroupsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "beta-groups",
        abstract: "Inspect, create and configure TestFlight groups through independent plans.",
        subcommands: [BetaGroupsListCommand.self, BetaGroupsShowCommand.self, BetaGroupsSetupCommand.self, BetaGroupsPrepareCommand.self, BetaGroupsPlanCommand.self, BetaGroupsRunCommand.self]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct BetaGroupsListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List TestFlight beta groups for one app."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions

    @Option(
        name: .customLong("app"),
        help: "App Store Connect app ID whose beta groups will be listed."
    )
    public var app: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let (items, pagination) = try await client.listBetaGroups(
            appID: app,
            limit: paging.limit,
            cursor: paging.cursor
        )
        try ASCCommandSupport.requireUnique(items.map(\.id), noun: "beta group")
        for item in items {
            try ASCCommandSupport.validateBetaGroupScope(
                item, appID: app, relationshipRequired: false
            )
        }
        ASCCommandSupport.emit(
            subcommand: "beta-groups list",
            data: [
                "items": .array(items.map {
                    ASCCommandSupport.betaGroupJSON(
                        $0, scopedAppID: app, appScopeEvidence: "request_path"
                    )
                }),
                "pagination": ASCCommandSupport.paginationJSON(pagination),
            ],
            human: items.map(ASCCommandSupport.betaGroupLine)
                + [ASCCommandSupport.paginationLine(pagination)]
        )
    }
}

public struct BetaGroupsShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one TestFlight beta group by App Store Connect ID."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(
        name: .customLong("app"),
        help: "Expected App Store Connect app ID for identity validation."
    )
    public var app: String

    @Argument(help: "App Store Connect beta group ID.")
    public var betaGroupId: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let group = try await client.getBetaGroup(id: betaGroupId)
        guard group.id == betaGroupId else {
            throw OpsError(
                code: .remoteStateError,
                message: "Beta group response ID \(group.id) did not match requested ID \(betaGroupId)."
            )
        }
        try ASCCommandSupport.validateBetaGroupScope(
            group, appID: app, relationshipRequired: true
        )
        ASCCommandSupport.emit(
            subcommand: "beta-groups show",
            data: [
                "betaGroup": ASCCommandSupport.betaGroupJSON(
                    group, appScopeEvidence: "response_relationship"
                )
            ],
            human: [ASCCommandSupport.betaGroupLine(group)]
        )
    }
}
