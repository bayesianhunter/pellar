import ArgumentParser
import PellarASC
import PellarCore
import Foundation

public struct AnalyticsSubscriptionReportsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "subscriptions",
        abstract: "Discover the documented subscription report families before selecting exact ASC report IDs.",
        subcommands: [AnalyticsSubscriptionReportsCatalogCommand.self]
    )
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct AnalyticsSubscriptionReportsCatalogCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "catalog",
        abstract: "Show the offline subscription state/event report catalog and supported granularities."
    )
    @OptionGroup public var global: GlobalOptions
    public init() {}
    public func run() throws {
        let encoded = try JSONEncoder().encode(SubscriptionAnalyticsReportDescriptor.catalog)
        let catalog = try JSONDecoder().decode(JSONValue.self, from: encoded)
        ASCCommandSupport.emit(
            subcommand: "reports subscriptions catalog",
            data: [
                "catalog": catalog,
                "source": .string("apple_documentation"),
                "accountAvailabilityObserved": .bool(false),
                "selection": .object([
                    "discoveryCommand": .string("reports list --request <requestId> --category COMMERCE"),
                    "exactNameCommand": .string("reports list --request <requestId> --category COMMERCE --name <observedExactName>"),
                    "instancesCommand": .string("reports instances list --report <reportId>"),
                    "downloadCommand": .string("reports download --request <requestId> --report <reportId> --instance <instanceId> --output <directory>"),
                    "reportNameSource": .string("observed_asc_name"),
                    "downloadFormat": .string("raw_segments_with_verified_manifest"),
                ]),
            ],
            human: SubscriptionAnalyticsReportDescriptor.catalog.map { descriptor in
                "\(descriptor.kind.rawValue)  \(descriptor.title)  \(descriptor.documentationURL)"
            } + ["Discover the actual report name and ID under an existing request; select an explicit instance before raw download."]
        )
    }
}
