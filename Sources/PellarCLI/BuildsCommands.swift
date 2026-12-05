import ArgumentParser
import PellarASC
import PellarCore

public struct BuildsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "builds",
        abstract: "Read App Store Connect build records.",
        subcommands: [BuildsListCommand.self, BuildsShowCommand.self, BuildsStatusCommand.self, BuildHealthCommand.self]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct BuildsListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List builds, newest first."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions

    @Option(
        name: .customLong("app"),
        help: "Only builds of this App Store Connect app ID."
    )
    public var app: String?

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let (items, pagination) = try await client.listBuilds(
            appID: app,
            limit: paging.limit,
            cursor: paging.cursor
        )
        ASCCommandSupport.emit(
            subcommand: "builds list",
            data: [
                "items": .array(items.map(ASCCommandSupport.buildJSON)),
                "pagination": ASCCommandSupport.paginationJSON(pagination),
            ],
            human: items.map(ASCCommandSupport.buildLine)
                + [ASCCommandSupport.paginationLine(pagination)]
        )
    }
}

public struct BuildsShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one build by its App Store Connect ID."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Argument(help: "App Store Connect build ID.")
    public var buildId: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let build = try await client.getBuild(id: buildId)
        ASCCommandSupport.emit(
            subcommand: "builds show",
            data: ["build": ASCCommandSupport.buildJSON(build)],
            human: [ASCCommandSupport.buildLine(build)]
        )
    }
}

public struct BuildsStatusCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Report a build's processing state (agent-friendly poll target)."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Argument(help: "App Store Connect build ID.")
    public var buildId: String

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let build = try await client.getBuild(id: buildId)
        let state = build.attributes?.processingState
        // Unknown states report null: an agent polling `isTerminal` must not read that as done.
        ASCCommandSupport.emit(
            subcommand: "builds status",
            data: [
                "id": .string(build.id),
                "processingState": state.map(JSONValue.string) ?? .null,
                "isTerminal": ASCBuildProcessingState.isTerminal(state).map(JSONValue.bool) ?? .null,
                "isValid": ASCBuildProcessingState.isValid(state).map(JSONValue.bool) ?? .null,
            ],
            human: ["\(build.id)  \(state ?? "-")"]
        )
    }
}
