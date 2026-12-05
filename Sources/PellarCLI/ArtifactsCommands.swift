import ArgumentParser
import Foundation
import PellarCore

public struct ArtifactsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "artifacts", abstract: "Find exact managed plans and runs without selecting the latest or restoring authorization.",
        subcommands: [ArtifactsListCommand.self, ArtifactsShowCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct ArtifactsListCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List validated per-lane plans and journals; never advances a run.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("lane"), help: "Filter api, product-pages, asset-library, or release.") var lane: String?
    public init() {}
    public func run() throws {
        let selected = try lane.map { value in
            guard let lane = ManagedArtifacts.Lane(rawValue: value) else { throw OpsError(code: .usageError, message: "Unknown artifact lane.") }
            return lane
        }
        var localCatalog: OfficialAPICatalog?
        var apiError: OpsError?
        if (selected == nil || selected == .api), try ManagedArtifacts.hasAPIRecords() {
            do { localCatalog = try OfficialAPICatalog.bundled().withLocalSpecification() }
            catch let error as OpsError where selected == nil { apiError = error }
        }
        var items: [[String: JSONValue]] = [], recordErrors: [JSONValue] = []
        if selected == nil, let localCatalog {
            let api = try OfficialAPIOverrides.$catalog.withValue(localCatalog) { try ManagedArtifacts.apiRecords() }
            items = api.items
            recordErrors = api.errors.map { ["lane": "api", "planHash": .string($0.planHash), "code": .string($0.error.code.rawValue), "message": .string($0.error.message)] }
            items += try ManagedArtifacts.records(lane: nil, includeAPI: false)
        } else {
            items = try OfficialAPIOverrides.$catalog.withValue(localCatalog) {
                try ManagedArtifacts.records(lane: selected, includeAPI: localCatalog != nil)
            }
        }
        var data: [String: JSONValue] = ["items": .array(items.map(JSONValue.object)), "remoteWrites": false]
        var human = try items.map { String(decoding: try CanonicalJSON.data(for: JSONValue.object($0)), as: UTF8.self) }
        if let apiError {
            data["laneErrors"] = [["lane": "api", "code": .string(apiError.code.rawValue), "message": .string(apiError.message)]]
            human.append("API artifacts unavailable: \(apiError.message)")
        }
        if !recordErrors.isEmpty {
            data["laneErrors"] = .array(recordErrors)
            human += recordErrors.compactMap { error -> String? in
                guard case .object(let value) = error, case .string(let hash)? = value["planHash"], case .string(let message)? = value["message"] else { return nil }
                return "API artifact \(hash) unavailable: \(message)"
            }
        }
        ASCCommandSupport.emit(subcommand: "artifacts list", data: data, human: human)
    }
}
public struct ArtifactsShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Inspect one explicit plan hash or run ID with its original typed reader.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("lane"), help: "Exact artifact lane: api, product-pages, asset-library, or release.") var lane: String
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Original project context for the returned continuation.") var project: String?
    @Option(name: .customLong("registry-directory"), help: "Original registry context for the returned continuation.") var registryDirectory: String?
    @Option(name: .customLong("plan-hash"), help: "Full sealed plan SHA-256; exclusive with --run-id.") var planHash: String?
    @Option(name: .customLong("run-id"), help: "Exact original run UUID; exclusive with --plan-hash.") var runID: String?
    public init() {}
    public func run() throws {
        guard let lane = ManagedArtifacts.Lane(rawValue: lane) else { throw OpsError(code: .usageError, message: "Unknown artifact lane.") }
        var location = try ManagedArtifacts.resolve(lane: lane, planHash: planHash, runID: runID)
        location.context = ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory)
        let data = try ManagedArtifacts.inspect(location)
        ASCCommandSupport.emit(subcommand: "artifacts show", data: data,
            human: [String(decoding: try CanonicalJSON.data(for: JSONValue.object(data)), as: UTF8.self)])
    }
}
