import ArgumentParser
import PellarCore
import PellarASC
import Foundation

public struct OfficialAPICommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "api", abstract: "Discover and validate official operations, read explicitly, or execute one exactly authorized mutation.",
        subcommands: [OfficialAPISummaryCommand.self, OfficialAPIScenariosCommand.self, OfficialAPIListCommand.self, OfficialAPIShowCommand.self, OfficialAPISchemaCommand.self, OfficialAPIValidateCommand.self, OfficialAPIReadCommand.self, OfficialAPIPlanCommand.self, OfficialAPIRunCommand.self], defaultSubcommand: OfficialAPISummaryCommand.self)
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
private func emitCatalog(_ command: String, _ payload: [String: JSONValue]) {
    var data = payload
    data["networkRequests"] = .bool(OfficialAPIOverrides.downloaded); data["credentialAccess"] = false
    if data["officialSpecification"] == nil { data["officialSpecification"] = (try? OfficialAPICatalog.bundled().specificationStatus()) ?? nil }
    ASCCommandSupport.emit(subcommand: "api " + command, data: data, human: ["Official API catalog; use --json for detailed results."])
}
public struct OfficialAPISummaryCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "summary", abstract: "Count official operations, integration and recorded verification independently.")
    @OptionGroup public var global: GlobalOptions
    public init() {}
    public func run() throws {
        let catalog = try OfficialAPICatalog.bundled()
        var summary = try catalog.summary()
        summary["officialSpecification"] = catalog.localSpecificationStatus()
        emitCatalog("summary", summary)
    }
}
public struct OfficialAPIScenariosCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "scenarios", abstract: "List all official scenarios, Pellar workflows and gaps.")
    @OptionGroup public var global: GlobalOptions
    public init() {}
    public func run() throws { emitCatalog("scenarios", ["items": .array(try OfficialAPICatalog.bundled().scenarioSummary())]) }
}
public struct OfficialAPIListCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "Search every official operation, including operations Pellar has not integrated.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Scope discovery to one app and omit operations explicitly denied for their configured identity.") public var app: String?
    @Option(name: .customLong("project"), help: "Project whose profile routes to use for app-scoped discovery.") public var project: String?
    @Option(name: .customLong("search"), help: "Case-insensitive text matched against method, path, operation ID, resource, scenario and commands.") public var search: String?
    @Option(name: .customLong("scenario"), help: "Exact scenario ID from api scenarios.") public var scenario: String?
    @Option(name: .customLong("resource"), help: "Exact official resource name.") public var resource: String?
    @Option(name: .customLong("method"), help: "HTTP method, case-insensitive: GET, POST, PATCH, DELETE, PUT, HEAD, OPTIONS or TRACE.") public var method: String?
    @Option(name: .customLong("integration"), help: "not_integrated, client_only or workflow_available.") var integrationOption: APIIntegrationOption?
    @Option(name: .customLong("verification"), help: "not_recorded, synthetic or production_verified; scoped records only.") var verificationOption: APIVerificationOption?
    @Option(name: .customLong("access"), help: "read_cli, write_plan, native_workflow_required or owner_action_required; independent of native integration.") var accessOption: APIAccessOption?
    @Option(name: .customLong("verification-stage"), help: "native_workflow (default), request_construction or transport_execution; never promotes fixture results to live verification.") var verificationStageOption: APIVerificationStageOption?
    public var integration: String? { integrationOption?.rawValue }
    public var verification: String? { verificationOption?.rawValue }
    public var access: String? { accessOption?.rawValue }
    public var verificationStage: String? { verificationStageOption?.rawValue }
    @Option(name: .customLong("limit"), help: "Rows to return, 1–100.") public var limit: Int = 25
    @Option(name: .customLong("offset"), help: "Rows to skip; nonnegative.") public var offset: Int = 0
    public init() {}
    public func run() throws {
        guard (1...100).contains(limit), offset >= 0 else { throw OpsError(code: .usageError, message: "Catalog --limit is 1...100 and --offset must be nonnegative.") }
        let catalog = try OfficialAPICatalog.bundled()
        let denied = try OperationAccess.deniedOperations(app: app, project: project, credentials: credentials)
        let rows = try catalog.filtered(search: search, scenario: scenario, resource: resource, method: method, integration: integration, verification: verification,
            access: access, verificationStage: verificationStage).filter { !denied.contains($0.operationID) }
        let start = min(offset, rows.count), end = start + min(limit, rows.count - start)
        emitCatalog("list", ["official": .object(catalog.metadata), "total": .int(rows.count), "offset": .int(offset),
            "verificationStage": .string(verificationStage ?? "native_workflow"),
            "nextOffset": end < rows.count ? .int(end) : .null, "items": .array(try rows[start..<end].map { try catalog.operationDescription($0.operationID) })])
    }
}
public struct OfficialAPIShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Read exact official query/body/response schemas and Pellar evidence for one method/path.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("method"), help: "HTTP method of the operation, case-insensitive.") public var method: String
    @Option(name: .customLong("path"), help: "Exact official path template, e.g. /v1/apps/{id}.") public var path: String
    public init() {}
    public func run() throws { emitCatalog("show", try OfficialAPICatalog.bundled().detail(method: method, path: path)) }
}
public struct OfficialAPISchemaCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "schema", abstract: "Read any official schema, or search schema names without credentials.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("name"), help: "Exact official schema name; exclusive with --search.") public var name: String?
    @Option(name: .customLong("search"), help: "Case-insensitive text matched against schema names.") public var search: String?
    @Option(name: .customLong("limit"), help: "Names to return, 1–100.") public var limit: Int = 25
    @Option(name: .customLong("offset"), help: "Names to skip; nonnegative.") public var offset: Int = 0
    public init() {}
    public func run() throws {
        let catalog = try OfficialAPICatalog.bundled()
        if let name {
            guard search == nil else { throw OpsError(code: .usageError, message: "Use either --name or --search for schema lookup.") }
            emitCatalog("schema", try catalog.schema(name: name)); return
        }
        guard (1...100).contains(limit), offset >= 0 else { throw OpsError(code: .usageError, message: "Catalog --limit is 1...100 and --offset must be nonnegative.") }
        let names = try catalog.schemaNames(search: search), start = min(offset, names.count)
        let end = start + min(limit, names.count - start)
        emitCatalog("schema", ["total": .int(names.count), "items": .array(names[start..<end].map(JSONValue.string)), "nextOffset": end < names.count ? .int(end) : .null])
    }
}

public struct OfficialAPIValidateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "validate", abstract: "Validate one operation input against the pinned official specification without credentials; fetches the public schema if absent.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("input"), help: "Private JSON operationID/path/query/body/accept input. Values are not echoed.") public var input: String
    public init() {}
    public func run() throws {
        let value = try OfficialAPIInputFile.read(input)
        let request = try OfficialAPICatalog.bundled().requestBuilder().prepare(value)
        emitCatalog("validate", ["operationID": .string(request.operationID), "method": .string(request.method),
            "isMutation": .bool(request.isMutation), "requestSHA256": .string(try request.requestSHA256),
            "specificationSHA256": .string(request.specificationSHA256), "compatibilityProfile": .string(request.compatibilityProfile),
            "authorized": false, "validation": "passed"])
    }
}

enum OfficialAPIInputFile {
    static func read(_ path: String) throws -> APIOperationInput {
        if path == "-" {
            return try ManagedArtifacts.withInputFile(path, maximumBytes: 4 * 1024 * 1024) { try read($0.path) }
        }
        guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: path, maximumBytes: 4 * 1024 * 1024,
            requiresPrivateOwnership: true, subject: "API operation input") else {
            throw OpsError(code: .usageError, message: "API operation input is missing.")
        }
        do { return try JSONDecoder().decode(APIOperationInput.self, from: bytes) }
        catch let error as OpsError { throw error }
        catch { throw OpsError(code: .usageError, message: "API operation input must contain correctly typed operationID/path/query/body/accept fields.") }
    }
}
