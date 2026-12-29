import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

public enum ReportsCLIOverrides {
    @TaskLocal public static var signedSegmentDownloader: (any SignedSegmentDownloading)?
}

public struct ReportRequestsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "requests", abstract: "Discover existing Analytics Report Requests.",
        subcommands: [ReportRequestsListCommand.self, ReportRequestsShowCommand.self]
    )
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct ReportRequestsListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List existing report requests for an explicit app ID.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("app"), help: "App Store Connect app ID.") public var appID: String
    public init() {}
    public func run() async throws {
        let page = try await ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports).listAnalyticsReportRequests(appID: appID, limit: paging.limit, cursor: paging.cursor)
        try ASCCommandSupport.requireUnique(page.items.map(\.id), noun: "report request")
        ASCCommandSupport.emit(subcommand: "reports requests list", data: [
            "appId": .string(appID), "items": .array(page.items.map(ASCCommandSupport.reportRequestJSON)),
            "pagination": ASCCommandSupport.paginationJSON(page.pagination),
        ], human: page.items.map { "\($0.id)  \($0.attributes?.accessType ?? "-")" } + [ASCCommandSupport.paginationLine(page.pagination)])
    }
}

public struct ReportRequestsShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one existing report request by ID.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @Argument(help: "Analytics Report Request ID.") public var requestID: String
    public init() {}
    public func run() async throws {
        let item = try await ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports).getAnalyticsReportRequest(id: requestID)
        guard item.id == requestID else { throw OpsError(code: .remoteStateError, message: "Report request detail ID mismatched the requested ID.") }
        ASCCommandSupport.emit(subcommand: "reports requests show", data: ["request": ASCCommandSupport.reportRequestJSON(item)], human: ["\(item.id)  \(item.attributes?.accessType ?? "-")"])
    }
}

public struct AnalyticsReportsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "reports", abstract: "Discover and download Analytics Reports and compare acquisition offline.",
        subcommands: [ReportsDoctorCommand.self, ReportRequestsCommand.self,
            AnalyticsReportsListCommand.self, AnalyticsReportsShowCommand.self,
            AnalyticsReportsDownloadCommand.self, AcquisitionReportCommand.self, PageReportCommand.self, AnalyticsSubscriptionReportsCommand.self,
            ReportInstancesCommand.self, ReportSegmentsCommand.self]
    )
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct AnalyticsReportsListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List reports for an explicit request ID.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("request"), help: "Analytics Report Request ID.") public var requestID: String
    @Option(name: .customLong("name"), help: "Exact ASC report name from discovery.") public var name: String?
    @Option(name: .customLong("category"), help: "Optional APP_USAGE, APP_STORE_ENGAGEMENT, COMMERCE, FRAMEWORK_USAGE, or PERFORMANCE filter.") var categoryOption: AnalyticsReportCategoryOption?
    public var category: String? { categoryOption?.rawValue }
    public init() {}
    public func validate() throws {
        if let name, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.contains(",") {
            throw ValidationError("--name must be one nonempty exact report name; comma-separated selections are not supported.")
        }
    }
    public func run() async throws {
        let page = try await ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports).listAnalyticsReports(requestID: requestID, limit: paging.limit, cursor: paging.cursor, name: name, category: category)
        try ASCCommandSupport.requireUnique(page.items.map(\.id), noun: "report")
        guard page.items.allSatisfy({ item in
            (name == nil || item.attributes?.name == name)
                && (category == nil || item.attributes?.category == category)
        }) else {
            throw OpsError(code: .remoteStateError, message: "Report discovery returned an item outside the explicit name/category filters.")
        }
        ASCCommandSupport.emit(subcommand: "reports list", data: [
            "requestId": .string(requestID), "items": .array(page.items.map(ASCCommandSupport.analyticsReportJSON)),
            "filters": .object(["name": name.map(JSONValue.string) ?? .null, "category": category.map(JSONValue.string) ?? .null]),
            "pagination": ASCCommandSupport.paginationJSON(page.pagination),
        ], human: page.items.map { "\($0.id)  \($0.attributes?.category ?? "-")  \($0.attributes?.name ?? "-")" } + [ASCCommandSupport.paginationLine(page.pagination)])
    }
}

public struct AnalyticsReportsShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one report by ID.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @Argument(help: "Analytics Report ID.") public var reportID: String
    public init() {}
    public func run() async throws {
        let item = try await ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports).getAnalyticsReport(id: reportID)
        guard item.id == reportID else { throw OpsError(code: .remoteStateError, message: "Report detail ID mismatched the requested ID.") }
        ASCCommandSupport.emit(subcommand: "reports show", data: ["report": ASCCommandSupport.analyticsReportJSON(item)], human: ["\(item.id)  \(item.attributes?.category ?? "-")  \(item.attributes?.name ?? "-")"])
    }
}

public struct AnalyticsReportsDownloadCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "download", abstract: "Download every raw segment for one explicit request/report/instance chain.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("request"), help: "Analytics Report Request ID.") public var requestID: String
    @Option(name: .customLong("report"), help: "Analytics Report ID.") public var reportID: String
    @Option(name: .customLong("instance"), help: "Analytics Report Instance ID.") public var instanceID: String
    @Option(name: .customLong("output"), help: "Optional destination; otherwise use private per-identity storage for this exact report chain.") public var output: String?
    @Option(name: .customLong("resume-policy"), help: "Partial policy: restart (default) or range.") var resumePolicy: ReportResumePolicyOption = .restart
    @Flag(name: .customLong("overwrite"), help: "Explicitly replace conflicting completed output.") public var overwrite = false
    public init() {}
    public func run() async throws {
        let destination: String
        if let output { destination = output }
        else {
            let identity = try ASCCredentialsResolver.identity(flags: credentials.flags(project: project, capability: .analyticsReports))
            destination = try ManagedArtifacts.reportDirectory(identity: identity, request: requestID, report: reportID, instance: instanceID)
        }
        let client = try ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports)
        let result = try await AnalyticsReportDownloadService(
            client: client,
            downloader: ReportsCLIOverrides.signedSegmentDownloader ?? URLSessionSignedSegmentDownloader()
        ).download(
            requestID: requestID, reportID: reportID, instanceID: instanceID,
            outputDirectory: URL(fileURLWithPath: destination).standardizedFileURL,
            resumePolicy: ReportResumePolicy(rawValue: resumePolicy.rawValue)!, overwrite: overwrite
        )
        let encoded = try JSONEncoder().encode(result.manifest)
        let manifestJSON = try JSONDecoder().decode(JSONValue.self, from: encoded)
        ASCCommandSupport.emit(subcommand: "reports download", data: [
            "manifest": manifestJSON,
            "artifacts": .object(["lane": "reports", "outputPath": .string(destination), "manifestPath": .string(result.manifestURL.path)]),
            "nextAction": .null,
            "continuations": .object(["download": .array((["pellar", "reports", "download", "--request", requestID,
                "--report", reportID, "--instance", instanceID, "--output", destination, "--resume-policy", resumePolicy.rawValue]
                + (project.map { ["--project", $0] } ?? []) + ManagedArtifacts.credentialArguments(credentials)).map(JSONValue.string))]),
            "idempotent": .bool(result.idempotent),
        ], human: ["completed  \(result.manifest.segments.count) segment(s)  \(result.manifestURL.path)"])
    }
}

public struct ReportInstancesCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "instances", abstract: "Discover Analytics Report Instances.", subcommands: [ReportInstancesListCommand.self, ReportInstancesShowCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct ReportInstancesListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List instances for an explicit report ID.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("report"), help: "Analytics Report ID.") public var reportID: String
    @Option(name: .customLong("granularity"), help: "Optional DAILY, WEEKLY, or MONTHLY filter.") public var granularity: String?
    @Option(name: .customLong("processing-date"), help: "Optional YYYY-MM-DD processing date filter.") public var processingDate: String?
    public init() {}
    public func run() async throws {
        let page = try await ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports).listAnalyticsReportInstances(reportID: reportID, granularity: granularity, processingDate: processingDate, limit: paging.limit, cursor: paging.cursor)
        try ASCCommandSupport.requireUnique(page.items.map(\.id), noun: "report instance")
        ASCCommandSupport.emit(subcommand: "reports instances list", data: [
            "reportId": .string(reportID), "items": .array(page.items.map(ASCCommandSupport.reportInstanceJSON)),
            "pagination": ASCCommandSupport.paginationJSON(page.pagination),
        ], human: page.items.map { "\($0.id)  \($0.attributes?.granularity ?? "-")  \($0.attributes?.processingDate ?? "-")" } + [ASCCommandSupport.paginationLine(page.pagination)])
    }
}

public struct ReportInstancesShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one report instance by ID.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @Argument(help: "Analytics Report Instance ID.") public var instanceID: String
    public init() {}
    public func run() async throws {
        let item = try await ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports).getAnalyticsReportInstance(id: instanceID)
        guard item.id == instanceID else { throw OpsError(code: .remoteStateError, message: "Report instance detail ID mismatched the requested ID.") }
        ASCCommandSupport.emit(subcommand: "reports instances show", data: ["instance": ASCCommandSupport.reportInstanceJSON(item)], human: ["\(item.id)  \(item.attributes?.granularity ?? "-")  \(item.attributes?.processingDate ?? "-")"])
    }
}

public struct ReportSegmentsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "segments", abstract: "Discover raw report segment metadata without exposing signed URLs.", subcommands: [ReportSegmentsListCommand.self, ReportSegmentsShowCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct ReportSegmentsListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List segments in API order for an explicit instance ID.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("instance"), help: "Analytics Report Instance ID.") public var instanceID: String
    public init() {}
    public func run() async throws {
        let page = try await ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports).listAnalyticsReportSegments(instanceID: instanceID, limit: paging.limit, cursor: paging.cursor)
        try ASCCommandSupport.requireUnique(page.items.map(\.id), noun: "report segment")
        ASCCommandSupport.emit(subcommand: "reports segments list", data: [
            "instanceId": .string(instanceID), "items": .array(page.items.enumerated().map { ASCCommandSupport.reportSegmentJSON($0.element, responseOrdinal: $0.offset + 1) }),
            "pagination": ASCCommandSupport.paginationJSON(page.pagination),
            "order": .string("current_api_response_only_no_semantic_ordering"),
        ], human: page.items.enumerated().map { "\($0.offset + 1)  \($0.element.id)  \($0.element.attributes?.sizeInBytes ?? -1)" } + [ASCCommandSupport.paginationLine(page.pagination)])
    }
}

public struct ReportSegmentsShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one segment's metadata without exposing its signed URL.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    @Argument(help: "Analytics Report Segment ID.") public var segmentID: String
    public init() {}
    public func run() async throws {
        let item = try await ASCCommandSupport.makeClient(credentials: credentials, project: project, capability: .analyticsReports).getAnalyticsReportSegment(id: segmentID)
        guard item.id == segmentID else { throw OpsError(code: .remoteStateError, message: "Report segment detail ID mismatched the requested ID.") }
        ASCCommandSupport.emit(subcommand: "reports segments show", data: ["segment": ASCCommandSupport.reportSegmentJSON(item, responseOrdinal: nil)], human: ["\(item.id)  \(item.attributes?.sizeInBytes ?? -1)"])
    }
}
