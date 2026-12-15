import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Darwin
import Foundation

/// Expectations, not authority to publish: checkout and App Store Connect
/// identity are observed again on every invocation.
struct ReleaseProjectDescriptor: Decodable, Equatable, Sendable {
    struct Xcode: Decodable, Equatable, Sendable {
        let kind: XcodeContainer.Kind
        let path: String
        let scheme: String
        let configuration: String
        let buildOverrides: XcodeBuildOverrides?

        enum CodingKeys: String, CodingKey { case kind, path, scheme, configuration, buildOverrides }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let rawKind = try values.decode(String.self, forKey: .kind)
            guard let parsedKind = XcodeContainer.Kind(rawValue: rawKind) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind, in: values, debugDescription: "Xcode kind must be project or workspace")
            }
            kind = parsedKind
            path = try values.decode(String.self, forKey: .path)
            scheme = try values.decode(String.self, forKey: .scheme)
            configuration = try values.decode(String.self, forKey: .configuration)
            buildOverrides = try values.decodeIfPresent(XcodeBuildOverrides.self, forKey: .buildOverrides)
        }
    }

    let schemaVersion: String
    let id: String
    let repository: RepositoryIdentity
    let xcode: Xcode
    let expectedBundleIdentifier: String
    let expectedTeamID: String
    let sourcePolicy: String
    let releaseEnabled: Bool
    let note: String?
    /// When present, every plan gates upload on the provider holding the
    /// archive's debug UUIDs.
    let crashSymbols: ReleasePlan.CrashSymbolsRequirement?
    let crashSymbolsSetup: CrashSymbolsSetup.Pending?
    let hasCrashSymbolsChoice: Bool
    /// When present, prepare verifies it instead of searching apps by bundle ID.
    let ascAppID: String?
    let testFlight: TestFlightDefaults?
    let followUp: ReleaseFollowUpPolicy?
    let tags: ReleaseTagPolicy?
    let completion: ReleaseCompletionPolicy?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, id, repository, xcode, expectedBundleIdentifier, expectedTeamID
        case sourcePolicy, releaseEnabled, note, crashSymbols, crashSymbolsSetup, ascAppID, testFlight, followUp, tags, completion
    }

    init(from decoder: Decoder) throws {
        try Self.requireKnownFields(try decoder.singleValueContainer().decode(JSONValue.self))
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(String.self, forKey: .schemaVersion)
        id = try values.decode(String.self, forKey: .id)
        repository = try values.decode(RepositoryIdentity.self, forKey: .repository)
        xcode = try values.decode(Xcode.self, forKey: .xcode)
        expectedBundleIdentifier = try values.decode(String.self, forKey: .expectedBundleIdentifier)
        expectedTeamID = try values.decode(String.self, forKey: .expectedTeamID)
        sourcePolicy = try values.decode(String.self, forKey: .sourcePolicy)
        releaseEnabled = try values.decode(Bool.self, forKey: .releaseEnabled)
        note = try values.decodeIfPresent(String.self, forKey: .note)
        crashSymbols = try values.decodeIfPresent(ReleasePlan.CrashSymbolsRequirement.self, forKey: .crashSymbols)
        crashSymbolsSetup = try values.decodeIfPresent(CrashSymbolsSetup.Pending.self, forKey: .crashSymbolsSetup)
        hasCrashSymbolsChoice = values.contains(.crashSymbols)
        ascAppID = try values.decodeIfPresent(String.self, forKey: .ascAppID)
        testFlight = try values.decodeIfPresent(TestFlightDefaults.self, forKey: .testFlight)
        followUp = try values.decodeIfPresent(ReleaseFollowUpPolicy.self, forKey: .followUp)
        tags = try values.decodeIfPresent(ReleaseTagPolicy.self, forKey: .tags)
        completion = try values.decodeIfPresent(ReleaseCompletionPolicy.self, forKey: .completion)
    }

    // The same descriptor is used to read, edit and decide ownership during uninstall.
    // Codable ignores unknown keys, including user data inside an otherwise valid policy.
    private static func requireKnownFields(_ value: JSONValue) throws {
        @discardableResult
        func fields(_ value: JSONValue?, _ allowed: Set<String>) throws -> [String: JSONValue] {
            guard case .object(let object) = value else { return [:] }
            guard Set(object.keys).isSubset(of: allowed) else {
                throw OpsError(code: .configurationError, message: "Project configuration has unsupported fields; no automatic migration was performed.")
            }
            return object
        }
        let project = try fields(value, Set(CodingKeys.allCases.map(\.rawValue)))
        let xcode = try fields(project["xcode"], ["kind", "path", "scheme", "configuration", "buildOverrides"])
        let overrides = try fields(xcode["buildOverrides"], ["derivedDataPath", "clonedSourcePackagesDirPath", "packageCachePath", "configurationFile"])
        try fields(overrides["configurationFile"], ["path", "sha256"])
        try fields(project["crashSymbols"], ["provider", "organization", "project", "regionURL"])
        try fields(project["testFlight"], ["defaultGroups"])
        try fields(project["completion"], ["githubRelease", "githubPrerelease", "notesFile", "assets"])
        let milestones = Set(ReleaseAgentTask.Milestone.allCases.map(\.policyKey))
        try fields(project["followUp"], milestones.union(["rulesSection", "releasedOutsidePellar", "submittedOutsidePellar"]))
        let tags = try fields(project["tags"], milestones.union(["remote", "baseBranch", "releaseBranches", "timeZone",
            "releaseNotesLocale", "adoptedAt", "previousNames"]))
        for milestone in milestones { try fields(tags[milestone], ["name", "message"]) }
    }

    func configureCommand(_ section: String, goal: SetupProgress.Goal, context: [String]) -> [String] {
        InitSetupFlow.projectCommand(goal: goal, section: section, context: ["--project", id] + context)
    }

    func requireCrashSymbolsReady(goal: SetupProgress.Goal, context: [String] = []) throws {
        guard hasCrashSymbolsChoice, crashSymbolsSetup == nil else {
            let command = configureCommand("crash-symbols", goal: goal, context: context)
            throw OpsError(code: .configurationError,
                message: "Crash-symbol setup is incomplete for \(id). Run \(InitSetupFlow.argv(command)); finish Sentry setup or explicitly choose none before preparing or resuming a release.",
                details: ["nextCommand": .array(command.map(JSONValue.string))])
        }
    }

    func requireCompletionReady(goal: SetupProgress.Goal, context: [String] = []) throws {
        let command = configureCommand("completion", goal: goal, context: context)
        guard let completion else {
            let setup = try SetupProgress(goal: goal, stage: .completion, status: .ready,
                nextAction: .run(command: command), notValidated: ["upload", "submit", "release"])
            throw OpsError(code: .interactionRequired,
                message: "Choose the project's completion policy once before preparing a release.",
                details: ["setup": setup.json])
        }
        let issues = completion.issues(repository: repository)
        if !issues.isEmpty {
            throw OpsError(code: .configurationError, message: issues.joined(separator: "; "),
                details: ["nextCommand": .array(command.map(JSONValue.string))])
        }
    }

    var effectiveTagPolicy: ReleaseTagPolicy { tags ?? .defaultPolicy }
    var tagPolicySource: String { tags == nil ? "default" : "project" }

    struct TestFlightDefaults: Decodable, Equatable, Sendable {
        let defaultGroups: [String]
    }

    var binding: ReleaseProjectBinding {
        ReleaseProjectBinding(
            project: id, repository: repository, rulesFile: sourcePolicy,
            followUp: followUp, tagPolicyDeclared: true, completion: completion,
            tagMilestones: Set(effectiveTagPolicy.declaredMilestones))
    }

    func validated() throws -> Self {
        func reject(_ message: String) -> OpsError {
            OpsError(code: .configurationError, message: "Invalid project descriptor \(id): \(message)")
        }
        guard schemaVersion == PellarSchemaVersion.v1, !id.isEmpty,
              id.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }),
              (try? repository.validated()) != nil
        else { throw reject("invalid schema version, project ID or repository") }
        let kindExtension = xcode.kind == .project ? "xcodeproj" : "xcworkspace"
        let pathSegments = xcode.path.split(separator: "/", omittingEmptySubsequences: false)
        guard !xcode.path.hasPrefix("/"),
              pathSegments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              (xcode.path as NSString).pathExtension == kindExtension,
              !xcode.path.hasPrefix("."),
              !xcode.scheme.isEmpty, !xcode.configuration.isEmpty,
              !expectedBundleIdentifier.isEmpty, expectedBundleIdentifier.contains("."),
              sourcePolicy == "AGENTS.md",
              expectedTeamID.count == 10 && expectedTeamID.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) })
        else { throw reject("invalid Xcode path/scheme, bundle ID or policy") }
        if let issues = crashSymbols?.issues, !issues.isEmpty {
            throw reject(issues.joined(separator: "; "))
        }
        if let pending = crashSymbolsSetup, crashSymbols != nil || !pending.issues.isEmpty {
            throw reject("pending crash-symbol setup conflicts with active or invalid provider settings")
        }
        if let ascAppID, ascAppID.isEmpty || !ascAppID.allSatisfy({ $0.isASCII && $0.isNumber }) {
            throw reject("ascAppID must be the numeric App Store Connect app ID")
        }
        if let groups = testFlight?.defaultGroups,
           groups.isEmpty || Set(groups).count != groups.count || groups.contains(where: \.isEmpty) {
            throw reject("testFlight.defaultGroups must list distinct exact group IDs")
        }
        if let section = followUp?.rulesSection, section.isEmpty {
            throw reject("followUp.rulesSection must not be empty")
        }
        if let issues = tags?.issues, !issues.isEmpty {
            throw reject(issues.joined(separator: "; "))
        }
        if let issues = completion?.issues, !issues.isEmpty { throw reject(issues.joined(separator: "; ")) }
        if let completion, completion.githubRelease != .disabled, effectiveTagPolicy.released == nil {
            throw reject("GitHub Release completion requires a final released tag template")
        }
        if let completion, completion.githubPrerelease != .disabled,
           effectiveTagPolicy.submittedForReview == nil && effectiveTagPolicy.testflightDistributed == nil {
            throw reject("GitHub pre-release completion requires a release-candidate or TestFlight tag template")
        }
        return self
    }

    func container(in checkout: String) throws -> XcodeContainer {
        _ = try validated()
        let actual = URL(fileURLWithPath: checkout).appendingPathComponent(xcode.path).standardized
        let path = actual.path
        guard Self.isWithinCheckout(actual, checkout: URL(fileURLWithPath: checkout)) else {
            throw OpsError(code: .configurationError, message: "Xcode container escapes checkout.")
        }
        let values = try actual.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw OpsError(code: .configurationError, message: "Expected Xcode container missing or symlink: \(path)")
        }
        return XcodeContainer(kind: xcode.kind, path: path)
    }

    static func isWithinCheckout(_ url: URL, checkout: URL) -> Bool {
        let root = checkout.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let target = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return target.count > root.count && target.starts(with: root)
    }
}

enum ReleaseProjectRegistry {
    static let environmentKey = "PELLAR_REGISTRY_DIR"

    /// The first directory that holds a project ID wins.
    static func directories(_ explicit: String?) throws -> [String] {
        let result = try searchDirectories(explicit)
        guard !result.isEmpty else {
            throw OpsError(code: .configurationError,
                message: "No project registry directory. Set PELLAR_REGISTRY_DIR, pass --registry-directory, or add registryDirectories to the local configuration. Run `pellar guide --topic setup` for the steps.")
        }
        return result
    }

    /// An explicit directory alone, else machine-local `registryDirectories`, then `PELLAR_REGISTRY_DIR`.
    /// Empty when none is configured, which is a first use, not an error.
    static func searchDirectories(_ explicit: String?, configured: [String]? = nil,
                                  environment: [String: String] = ASCOverrides.effectiveEnvironment) throws -> [String] {
        func checked(_ value: String) throws -> String {
            guard value.hasPrefix("/"), URL(fileURLWithPath: value).standardized.path == value else {
                throw OpsError(code: .configurationError,
                    message: "Project registry directories must be absolute normalized paths.")
            }
            return value
        }
        if let explicit { return [try checked(explicit)] }
        var result = try configured ?? LocalConfiguration.loadIfPresent(environment: environment)?.configuration.registryDirectories ?? []
        if let organization = environment[environmentKey], !organization.isEmpty {
            result.append(try checked(organization))
        }
        return result
    }

    /// Readers never treat a selected directory that is missing as an empty registry, because it could hide a
    /// project or its release hold. Only init and projects configure create a new explicit directory.
    static func directoryExists(_ directory: String) throws -> Bool {
        var metadata = stat()
        guard stat(directory, &metadata) == 0 else {
            guard errno == ENOENT else {
                throw OpsError(code: .configurationError, message: "Cannot inspect project registry directory \(directory).",
                    details: ["directory": .string(directory)])
            }
            return false
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR else {
            throw OpsError(code: .configurationError, message: "Project registry \(directory) is not a directory.",
                details: ["directory": .string(directory)])
        }
        return true
    }

    private static func requireDirectory(_ directory: String) throws {
        guard try directoryExists(directory) else {
            throw OpsError(code: .configurationError,
                message: "Project registry directory \(directory) does not exist. Create it, or remove it from --registry-directory, registryDirectories or PELLAR_REGISTRY_DIR.",
                details: ["directory": .string(directory)])
        }
    }

    static func list(in directory: String) throws -> [ReleaseProjectDescriptor] {
        try requireDirectory(directory)
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasSuffix(".json") }.sorted()
        } catch {
            throw OpsError(code: .configurationError, message: "Cannot read project registry at \(directory): \(error.localizedDescription)",
                details: ["directory": .string(directory)])
        }
        return try entries.map { name in
            let id = String(name.dropLast(5))
            guard isValidProjectID(id) else {
                throw OpsError(code: .configurationError, message: "Invalid project descriptor filename.",
                    details: ["directory": .string(directory), "filename": .string(name)])
            }
            return try load(id: id, from: directory)
        }
    }

    /// An earlier directory shadows a later one with the same ID.
    static func list(in directories: [String]) throws -> [ReleaseProjectDescriptor] {
        var seen = Set<String>()
        var result: [ReleaseProjectDescriptor] = []
        for directory in directories {
            result += try list(in: directory).filter { seen.insert($0.id).inserted }
        }
        return result.sorted { $0.id < $1.id }
    }

    /// The first directory holding `id`, or nil when none does.
    static func locate(id: String, in directories: [String]) throws -> String? {
        guard isValidProjectID(id) else { throw OpsError(code: .usageError, message: "Invalid --project ID.") }
        for directory in directories {
            try requireDirectory(directory)
            let path = directory + "/" + id + ".json"
            var metadata = stat()
            if lstat(path, &metadata) == 0 { return directory }
            guard errno == ENOENT else {
                throw OpsError(code: .configurationError, message: "Cannot inspect the configured project entry.", details: ["path": .string(path)])
            }
        }
        return nil
    }

    static func load(id: String, from directories: [String]) throws -> ReleaseProjectDescriptor {
        try resolve(id: id, from: directories).project
    }

    static func resolve(id: String, from directories: [String]) throws -> (project: ReleaseProjectDescriptor, directory: String) {
        guard let directory = try locate(id: id, in: directories) else {
            throw OpsError(code: .configurationError, message: "Project \(id) is not registered in \(directories.joined(separator: ", ")).",
                details: ["registryDirectories": .array(directories.map(JSONValue.string))])
        }
        return (try load(id: id, from: directory), directory)
    }

    /// Nil when none or several projects match, or no registry is configured; an unreadable registry throws.
    static func project(bundleIdentifier: String) throws -> ReleaseProjectDescriptor? {
        let matches = try list(in: searchDirectories(nil)).filter { $0.expectedBundleIdentifier == bundleIdentifier }
        return matches.count == 1 ? matches[0] : nil
    }

    /// No configured registry means no hold; an unreadable registry fails closed.
    static func releaseHold(bundleIdentifier: String) throws -> ReleaseProjectDescriptor? {
        try list(in: searchDirectories(nil)).first {
            $0.expectedBundleIdentifier == bundleIdentifier
                && (!$0.releaseEnabled || !$0.hasCrashSymbolsChoice || $0.crashSymbolsSetup != nil)
        }
    }

    static func requireNoReleaseHold(plan: ReleasePlan) throws {
        if let held = try releaseHold(bundleIdentifier: plan.app.bundleIdentifier) {
            if held.releaseEnabled {
                let goal: SetupProgress.Goal = plan.appStore.submission == .submit ? .appStore : .testflight
                try held.requireCrashSymbolsReady(goal: goal)
            }
            throw OpsError(code: .configurationError,
                message: "Release execution is disabled for \(held.id): its registry entry sets releaseEnabled=false. Lift the hold in the reviewed registry before resuming.")
        }
    }

    /// Where `init` and `projects configure` put a new project when no registry is chosen: beside the machine configuration.
    static let defaultDirectoryName = "projects"

    static func isValidProjectID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
    }

    static func load(id: String, from directory: String) throws -> ReleaseProjectDescriptor {
        let path = URL(fileURLWithPath: directory).appendingPathComponent(id + ".json").path
        return try readDescriptor(id: id, at: path)
    }

    static func readDescriptor(id: String, at path: String) throws -> ReleaseProjectDescriptor {
        guard isValidProjectID(id) else {
            throw OpsError(code: .usageError, message: "Invalid --project ID.")
        }
        let bytes: Data
        do {
            bytes = try SecureLocalFile.readBoundedRegularFile(
                at: path, maximumBytes: 64 * 1_024, subject: "registered release project")
        } catch {
            throw OpsError(code: .configurationError, message: "Cannot load registered project \(id).")
        }
        do {
            let descriptor = try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: bytes)
            guard descriptor.id == id else {
                throw OpsError(code: .configurationError, message: "Project filename and ID do not match.")
            }
            return try descriptor.validated()
        } catch let error as OpsError { throw error }
        catch {
            throw OpsError(code: .configurationError,
                message: "Invalid registered project \(id): \(error.localizedDescription)")
        }
    }

    /// Called after a mismatch: names an SSH-alias-shaped stored host and how to rebind it.
    static func requireRebindable(_ project: ReleaseProjectDescriptor, descriptorPath: String? = nil) throws {
        try project.repository.requireNotSSHAlias(record: "registered project \(project.id)",
            rebind: "set `repository.host` to that host in its registry descriptor \(descriptorPath ?? project.id + ".json")")
    }

    static func matchesRemote(_ origin: String, expectedRepository: RepositoryIdentity) -> Bool {
        matchesRemotes([origin], expectedRepository: expectedRepository)
    }

    static func matchesRemotes(_ origins: [String], expectedRepository: RepositoryIdentity) -> Bool {
        (try? RepositoryIdentity.fromGitRemotes(origins)) == expectedRepository
    }

    static func checkoutPath(_ explicit: String?, project: ReleaseProjectDescriptor) throws -> String {
        let path: String
        if let explicit { path = explicit }
        else if let configured = try LocalConfiguration.loadIfPresent()?.configuration.projects[project.id]?.checkout {
            path = configured
        }
        else if let parent = ASCOverrides.effectiveEnvironment["PELLAR_CHECKOUTS_ROOT"] {
            path = URL(fileURLWithPath: parent)
                .appendingPathComponent(project.repository.repositoryName).path
        } else {
            throw OpsError(code: .configurationError,
                message: "Set --checkout to the registered app worktree, the project's checkout in the local configuration, or PELLAR_CHECKOUTS_ROOT.")
        }
        guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path,
              FileManager.default.fileExists(atPath: path) else {
            throw OpsError(code: .configurationError, message: "Checkout must be an existing absolute normalized directory.")
        }
        return path
    }

    static func verifyCheckout(
        project: ReleaseProjectDescriptor, checkout: String, runner: any CommandRunning,
        requireClean: Bool = true
    ) async throws -> String {
        let git = GitFacts(runner: runner, directory: checkout)
        let root = try await git.repositoryRoot()
        guard URL(fileURLWithPath: root).resolvingSymlinksInPath().path == URL(fileURLWithPath: checkout).resolvingSymlinksInPath().path else {
            throw OpsError(code: .configurationError, message: "Checkout must point at the git worktree root, not a parent or nested folder.")
        }
        guard try await RepositoryObservation.read(runner: runner, directory: checkout) == project.repository else {
            try requireRebindable(project)
            throw OpsError(code: .configurationError,
                message: "Git origin does not match registered repository \(project.repository.display); refusing cross-app release.")
        }
        return try await (requireClean ? git.cleanHeadCommit() : git.headCommit())
    }

    static func json(_ project: ReleaseProjectDescriptor) throws -> JSONValue {
        func encoded<T: Encodable>(_ value: T) throws -> JSONValue {
            try CanonicalJSON.value(from: CanonicalJSON.data(for: value))
        }
        var xcode: [String: JSONValue] = [
            "kind": .string(project.xcode.kind.rawValue), "path": .string(project.xcode.path),
            "scheme": .string(project.xcode.scheme), "configuration": .string(project.xcode.configuration),
        ]
        if let overrides = project.xcode.buildOverrides { xcode["buildOverrides"] = try encoded(overrides) }
        var object: [String: JSONValue] = [
            "schemaVersion": .string(project.schemaVersion), "id": .string(project.id),
            "repository": project.repository.json, "xcode": .object(xcode),
            "expectedBundleIdentifier": .string(project.expectedBundleIdentifier),
            "expectedTeamID": .string(project.expectedTeamID), "sourcePolicy": .string(project.sourcePolicy),
            "releaseEnabled": .bool(project.releaseEnabled),
        ]
        if let note = project.note { object["note"] = .string(note) }
        if project.hasCrashSymbolsChoice { object["crashSymbols"] = try project.crashSymbols.map(encoded) ?? .null }
        if let pending = project.crashSymbolsSetup { object["crashSymbolsSetup"] = pending.json }
        if let app = project.ascAppID { object["ascAppID"] = .string(app) }
        if let testFlight = project.testFlight {
            object["testFlight"] = .object(["defaultGroups": .array(testFlight.defaultGroups.map(JSONValue.string))])
        }
        if let followUp = project.followUp { object["followUp"] = try encoded(followUp) }
        if let tags = project.tags { object["tags"] = try encoded(tags) }
        if let completion = project.completion { object["completion"] = try encoded(completion) }
        return .object(object)
    }

    static func tagScheme(_ project: ReleaseProjectDescriptor) -> JSONValue {
        .object([
            "scheme": .string(project.effectiveTagPolicy.scheme.rawValue),
            "source": .string(project.tagPolicySource),
            "milestones": .array(project.effectiveTagPolicy.declaredMilestones.map { .string($0.rawValue) }),
        ])
    }

}

public struct ProjectsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "projects",
        abstract: "Discover registered apps; no Xcode or App Store Connect write.",
        subcommands: [ProjectsListCommand.self, ProjectsShowCommand.self, ProjectsCheckBuildPathsCommand.self, ProjectsConfigureCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct ProjectsListCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List registered app release targets.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("registry-directory"), help: "Absolute organization project-registry directory.")
    public var registryDirectory: String?
    public init() {}
    public func run() throws {
        let items = try ReleaseProjectRegistry.list(in: ReleaseProjectRegistry.searchDirectories(registryDirectory))
        var data: [String: JSONValue] = ["items": .array(try items.map(ReleaseProjectRegistry.json)),
            "tagSchemes": .object(Dictionary(uniqueKeysWithValues: items.map { ($0.id, ReleaseProjectRegistry.tagScheme($0)) }))]
        if items.isEmpty {
            let hint = "No projects registered. Choose a project ID and run pellar init --goal configure --project <id> --checkout <absolute-app-path> --no-probe."
            data["hint"] = .string(hint)
            ASCCommandSupport.emit(subcommand: "projects list", data: data, human: [hint])
            return
        }
        ASCCommandSupport.emit(subcommand: "projects list", data: data, human: items.map { "\($0.id)  \($0.repository.display)  \($0.xcode.kind.rawValue)  releaseEnabled=\($0.releaseEnabled)  tags=\($0.effectiveTagPolicy.scheme.rawValue)(\($0.tagPolicySource))" })
    }
}

public struct ProjectsShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Inspect one registered app.")
    @OptionGroup public var global: GlobalOptions
    @Argument(help: "Registered project ID.") public var id: String
    @Option(name: .customLong("registry-directory"), help: "Absolute organization project-registry directory.")
    public var registryDirectory: String?
    public init() {}
    public func run() throws {
        let project = try ReleaseProjectRegistry.load(
            id: id, from: ReleaseProjectRegistry.directories(registryDirectory))
        ASCCommandSupport.emit(subcommand: "projects show",
            data: ["project": try ReleaseProjectRegistry.json(project), "tagScheme": ReleaseProjectRegistry.tagScheme(project)],
            human: ["\(project.id): \(project.repository.display), \(project.xcode.kind.rawValue) \(project.xcode.path)"])
    }
}
