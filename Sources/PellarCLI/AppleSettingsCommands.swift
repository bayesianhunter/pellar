import ArgumentParser
import Foundation
import PellarCore
import PellarASC

public struct AppleSettingsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "settings", abstract: "Inspect the Apple settings inventory and source-change coverage gaps; never read account state or authorize writes.",
        subcommands: [AppleSettingsListCommand.self, AppleSettingsGapsCommand.self, AppleSettingsDiffCommand.self], defaultSubcommand: AppleSettingsListCommand.self)
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

private func emitSettings(_ command: String, _ report: [String: JSONValue]) {
    var data = report
    data["credentialAccess"] = false; data["networkRequests"] = .bool(OfficialAPIOverrides.downloaded)
    data["officialSpecification"] = (try? OfficialAPICatalog.bundled().specificationStatus()) ?? nil
    ASCCommandSupport.emit(subcommand: "settings " + command, data: data,
        human: ["Settings inventory only; no app values or release readiness verified. Use --json for settings and gaps."])
}

public struct AppleSettingsListCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List official resource fields and tracked help properties with explicit coverage boundaries.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Case-insensitive setting ID or coverage text.") public var search: String?
    @Option(name: .long, help: "Rows per page, 1–200.") public var limit: Int = 25
    @Option(name: .long, help: "Rows to skip; nonnegative.") public var offset: Int = 0
    public init() {}
    public func run() throws { emitSettings("list", try Self.page(AppleSettingsCatalog.bundled().report(search: search), limit: limit, offset: offset)) }
    public func validate() throws { try Self.validatePaging(limit: limit, offset: offset) }
    static func validatePaging(limit: Int, offset: Int) throws {
        guard (1...200).contains(limit), offset >= 0 else {
            throw ValidationError("Settings --limit must be 1–200 and --offset nonnegative.")
        }
    }
    static func page(_ report: [String: JSONValue], limit: Int, offset: Int) throws -> [String: JSONValue] {
        try validatePaging(limit: limit, offset: offset)
        guard case .array(let items)? = report["items"] else {
            throw OpsError(code: .integrityError, message: "Settings inventory is missing its items.")
        }
        let start = min(offset, items.count), end = start + min(limit, items.count - start)
        var result = report
        result["items"] = .array(Array(items[start..<end])); result["offset"] = .int(offset)
        result["nextOffset"] = end < items.count ? .int(end) : .null
        return result
    }
}

public struct AppleSettingsGapsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "gaps", abstract: "List schema-only and manual settings gaps; these are not observed failures of an app.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Case-insensitive setting ID or coverage text.") public var search: String?
    @Option(name: .long, help: "Rows per page, 1–200.") public var limit: Int = 25
    @Option(name: .long, help: "Rows to skip; nonnegative.") public var offset: Int = 0
    public init() {}
    public func validate() throws { try AppleSettingsListCommand.validatePaging(limit: limit, offset: offset) }
    public func run() throws { emitSettings("gaps", try AppleSettingsListCommand.page(AppleSettingsCatalog.bundled().report(search: search, gapsOnly: true), limit: limit, offset: offset)) }
}

public struct AppleSettingsDiffCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "diff", abstract: "Compare supplied public OpenAPI JSON and/or official help HTML against pinned settings sources; no update, consent or account operation.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("spec"), help: "Candidate OpenAPI JSON file, at most 16 MiB; comparison only, not trusted or installed.") public var spec: String?
    @Option(name: .customLong("help-html"), help: "Candidate required-properties official help HTML, at most 4 MiB; content source must be verified separately.") public var helpHTML: String?
    @Flag(name: .long, help: "Return interaction_required with the gap report when supplied official sources require coverage review.") public var check: Bool = false
    public init() {}
    public func validate() throws {
        guard spec != nil || helpHTML != nil else { throw ValidationError("settings diff requires --spec and/or --help-html.") }
    }
    public func run() throws {
        try validate()
        func read(_ path: String?, limit: Int) throws -> Data? {
            guard let path else { return nil }
            let absolute = URL(fileURLWithPath: path).standardizedFileURL.path
            guard let data = try SecureLocalFile.readBoundedRegularFileIfPresent(at: absolute, maximumBytes: limit,
                requiresPrivateOwnership: false, subject: "Public settings candidate") else {
                throw OpsError(code: .usageError, message: "Settings candidate file is missing.")
            }
            return data
        }
        let catalog = try OfficialAPICatalog.bundled()
        var result = try catalog.settingsCatalog().diff(against: catalog.settingsCandidate(
            specificationData: read(spec, limit: 16 * 1024 * 1024), helpHTML: read(helpHTML, limit: 4 * 1024 * 1024)))
        result["candidateProvenance"] = "local_input_not_authenticated_as_Apple"
        if check && result["coverageReviewRequired"] == true {
            result["credentialAccess"] = false; result["networkRequests"] = .bool(OfficialAPIOverrides.downloaded)
            throw OpsError(code: .interactionRequired, message: "Official sources changed; settings coverage requires review.", details: result)
        }
        emitSettings("diff", result)
    }
}
