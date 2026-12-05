import ArgumentParser
import PellarASC
import PellarCore
import Foundation

public struct AppsPerformanceCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "performance", abstract: "Read the Xcode performance overview for one app."
    )
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID.")
    public var appID: String
    @Option(name: .customLong("device-type"), parsing: .singleValue,
            help: "Optional device-type filter; repeat for multiple official values.")
    public var deviceTypes: [String] = []

    public init() {}

    public func validate() throws {
        guard deviceTypes.allSatisfy({ !$0.isEmpty && !$0.contains(",") }) else {
            throw ValidationError("Each --device-type must be one non-empty value without commas.")
        }
    }

    public func run() async throws {
        let overview = try await ASCCommandSupport.makeClient(credentials: credentials)
            .getPerformanceOverview(appID: appID, deviceTypes: deviceTypes)
        let value = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(overview))
        let regressions = overview.insights?.regressions
        let trending = overview.insights?.trendingUp
        var lines = ["App \(appID): performance overview \(overview.version ?? "unknown format version")"]
        lines.append("\(regressions.map { String($0.count) } ?? "unknown") regression insight(s), "
            + "\(trending.map { String($0.count) } ?? "unknown") trending-up insight(s)")
        for item in regressions ?? [] {
            lines.append("  \(item.metricCategory ?? "unknown metric"): \(item.summaryString ?? item.metric ?? "no summary")")
        }
        ASCCommandSupport.emit(subcommand: "apps performance", data: [
            "appId": .string(appID), "deviceTypes": .array(deviceTypes.map(JSONValue.string)),
            "overview": value,
        ], human: lines)
    }
}

public struct TerritoriesCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "territories", abstract: "Read supported App Store territories.",
        subcommands: [TerritoriesListCommand.self]
    )
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct TerritoriesListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List territory IDs and currencies.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    public init() {}

    public func run() async throws {
        let result = try await ASCCommandSupport.makeClient(credentials: credentials)
            .listTerritories(limit: paging.limit, cursor: paging.cursor)
        try ASCCommandSupport.requireUnique(result.items.map(\.id), noun: "territory")
        ASCCommandSupport.emit(subcommand: "territories list", data: [
            "items": .array(result.items.map { .object([
                "id": .string($0.id),
                "currency": $0.attributes?.currency.map(JSONValue.string) ?? .null,
            ]) }),
            "pagination": ASCCommandSupport.paginationJSON(result.pagination),
        ], human: result.items.map { "\($0.id)  \($0.attributes?.currency ?? "-")" }
            + [ASCCommandSupport.paginationLine(result.pagination)])
    }
}

public struct AppsAvailabilityCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "availability", abstract: "Read configured availability and content statuses by territory."
    )
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID.")
    public var appID: String
    public init() {}

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let availability = try await client.getAppAvailability(appID: appID)
        let result = try await client.listTerritoryAvailabilities(
            appAvailabilityID: availability.id, limit: paging.limit, cursor: paging.cursor
        )
        try AvailabilityCommandSupport.validateRows(result.items)
        ASCCommandSupport.emit(subcommand: "apps availability", data: [
            "appId": .string(appID), "appAvailabilityId": .string(availability.id),
            "availableInNewTerritories": availability.attributes?.availableInNewTerritories.map(JSONValue.bool) ?? .null,
            "items": .array(try result.items.map(AvailabilityCommandSupport.rowJSON)),
            "pagination": ASCCommandSupport.paginationJSON(result.pagination),
        ], human: try result.items.map {
            "\(try $0.validatedTerritoryID())  \($0.observedStatus)  "
                + ($0.attributes?.contentStatuses?.joined(separator: ",") ?? "unknown content status")
        } + [ASCCommandSupport.paginationLine(result.pagination)])
    }
}

public struct AppsAvailabilityPreflightCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "availability-preflight",
        abstract: "Observe current availability in explicit territories; never expand distribution."
    )
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID.")
    public var appID: String
    @Option(name: .customLong("territory"), parsing: .singleValue,
            help: "Required uppercase three-letter territory ID; repeat for each target.")
    public var territories: [String] = []
    public init() {}

    public func validate() throws {
        guard !territories.isEmpty,
              territories.allSatisfy({ $0.utf8.count == 3 && $0.utf8.allSatisfy { (65...90).contains($0) } }) else {
            throw ValidationError("Provide --territory with an uppercase three-letter territory ID for each target.")
        }
        guard Set(territories).count == territories.count else {
            throw ValidationError("Do not repeat the same --territory target.")
        }
    }

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let availability = try await client.getAppAvailability(appID: appID)
        let result = try await client.listTerritoryAvailabilities(
            appAvailabilityID: availability.id, limit: PagingOptions.maxLimit, cursor: nil
        )
        // A missing row in a truncated list says nothing about the territory.
        guard !result.pagination.hasMore else {
            throw OpsError(
                code: .remoteStateError,
                message: "Availability preflight requires a complete territory listing; ASC returned more than the supported traversal limit.",
                details: ["appId": .string(appID), "pagination": ASCCommandSupport.paginationJSON(result.pagination)]
            )
        }
        try AvailabilityCommandSupport.validateRows(result.items)
        let rows = try Dictionary(uniqueKeysWithValues: result.items.map { (try $0.validatedTerritoryID(), $0) })
        var targets: [JSONValue] = []
        var lines: [String] = []
        var allAvailable = true
        for territory in territories {
            if let row = rows[territory] {
                targets.append(try AvailabilityCommandSupport.rowJSON(row))
                allAvailable = allAvailable && row.observedStatus == "available"
                lines.append("\(territory)  \(row.observedStatus)  \(row.attributes?.contentStatuses?.joined(separator: ",") ?? "unknown content status")")
            } else {
                allAvailable = false
                targets.append(.object([
                    "id": .null, "territory": .string(territory), "available": .null,
                    "releaseDate": .null, "preOrderEnabled": .null, "preOrderPublishDate": .null,
                    "contentStatuses": .null, "observedStatus": .string("unknown"),
                    "reason": .string("territory_not_returned"),
                ]))
                lines.append("\(territory)  unknown  territory not returned by ASC")
            }
        }
        lines.append("All requested territories currently available: \(allAvailable)")
        let portalChecks = territories.contains("CHN") ? ChinaMainlandCompliance.checks : []
        lines += portalChecks.map { "[not_verified_by_public_api] \($0.name): \($0.action)" }
        if !portalChecks.isEmpty {
            lines.append("Current CHN availability does not verify these declarations or readiness for a future release.")
        }
        ASCCommandSupport.emit(subcommand: "apps availability-preflight", data: [
            "appId": .string(appID), "appAvailabilityId": .string(availability.id),
            "availableInNewTerritories": availability.attributes?.availableInNewTerritories.map(JSONValue.bool) ?? .null,
            "allRequestedCurrentlyAvailable": .bool(allAvailable), "targets": .array(targets),
            "observationScope": .string("current_storefront_availability"),
            "portalOnlyChecks": .array(portalChecks.map(\.json)),
        ], human: lines)
    }
}

enum AvailabilityCommandSupport {
    static func validateRows(_ rows: [ASCTerritoryAvailabilityResource]) throws {
        try ASCCommandSupport.requireUnique(rows.map(\.id), noun: "territory availability")
        try ASCCommandSupport.requireUnique(try rows.map { try $0.validatedTerritoryID() }, noun: "availability territory")
    }

    static func rowJSON(_ row: ASCTerritoryAvailabilityResource) throws -> JSONValue {
        .object([
            "id": .string(row.id), "territory": .string(try row.validatedTerritoryID()),
            "available": row.attributes?.available.map(JSONValue.bool) ?? .null,
            "releaseDate": row.attributes?.releaseDate.map(JSONValue.string) ?? .null,
            "preOrderEnabled": row.attributes?.preOrderEnabled.map(JSONValue.bool) ?? .null,
            "preOrderPublishDate": row.attributes?.preOrderPublishDate.map(JSONValue.string) ?? .null,
            "contentStatuses": row.attributes?.contentStatuses.map { .array($0.map(JSONValue.string)) } ?? .null,
            "observedStatus": .string(row.observedStatus), "reason": .null,
        ])
    }
}
