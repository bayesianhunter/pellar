import ArgumentParser
import PellarASC
import PellarCore

public struct SandboxTestersCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "sandbox-testers",
        abstract: "Read App Store Connect Sandbox Apple Accounts.",
        subcommands: [SandboxTestersListCommand.self]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct SandboxTestersListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List Sandbox Apple Accounts visible to the API key."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions

    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let (items, pagination) = try await client.listSandboxTesters(
            limit: paging.limit,
            cursor: paging.cursor
        )
        ASCCommandSupport.emit(
            subcommand: "sandbox-testers list",
            data: [
                "items": .array(items.map(ASCCommandSupport.sandboxTesterJSON)),
                "pagination": ASCCommandSupport.paginationJSON(pagination),
            ],
            human: items.map(ASCCommandSupport.sandboxTesterLine)
                + [ASCCommandSupport.paginationLine(pagination)]
        )
    }
}
