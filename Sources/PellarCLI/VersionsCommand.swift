import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

struct SourceVersionCheck {
    static func proposal(identity: XcodeIdentity, nextBuild: String, marketingVersion: String? = nil) -> [String: JSONValue] {
        let version = marketingVersion ?? identity.marketingVersion
        let selectedBuild = version == identity.marketingVersion
            ? persistedBuild(identity.buildNumber, minimum: nextBuild) ?? nextBuild : nextBuild
        let issues = targetMismatches(identity, version: version, build: selectedBuild)
        let ready = version == identity.marketingVersion && identity.buildNumber == selectedBuild && issues.isEmpty
        return ["status": .string(ready ? "ready" : "source_update_required"),
                "sourceMarketingVersion": .string(identity.marketingVersion),
                "sourceBuild": identity.buildNumber.map(JSONValue.string) ?? .null,
                "marketingVersion": .string(version),
                "build": .string(selectedBuild),
                "mismatchedTargets": .array(issues),
                "marketingVersionChanged": .bool(version != identity.marketingVersion),
                "sourceUpdateRequired": .bool(!ready),
                "nextAction": .string(ready ? "Source version is ready; prepare a plan from this clean commit."
                    : "Update the project's version source and every shipped target to the returned marketingVersion/build, commit the change, then prepare again. Follow project rules; do not ask the owner to perform a routine build increment."),
                "sourceWrites": false, "remoteWrites": false]
    }
    static func targetMismatches(_ identity: XcodeIdentity, version: String, build: String) -> [JSONValue] {
        identity.embeddedTargets.compactMap { target in
            guard target.marketingVersion != version || target.buildNumber != build else { return nil }
            return .object(["target": .string(target.target),
                            "bundleIdentifier": target.bundleIdentifier.map(JSONValue.string) ?? .null,
                            "marketingVersion": target.marketingVersion.map(JSONValue.string) ?? .null,
                            "build": target.buildNumber.map(JSONValue.string) ?? .null])
        }
    }
    static func persistedBuild(_ value: String?, minimum: String) -> String? {
        guard let value, let build = Int(value), let next = Int(minimum), build >= next, build > 0,
              String(build) == value else { return nil }
        return value
    }
    static func require(identity: XcodeIdentity?, minimum: String) throws -> String {
        guard let identity else { throw OpsError(code: .configurationError, message: "Observe the source Xcode build number before preparing an archive.") }
        guard let value = persistedBuild(identity.buildNumber, minimum: minimum),
              targetMismatches(identity, version: identity.marketingVersion, build: value).isEmpty else {
            throw OpsError(code: .configurationError, message: "Source build number must be updated and committed before sealing a new archive plan.",
                           details: ["sourceVersion": .object(proposal(identity: identity, nextBuild: minimum)), "needsDecision": false])
        }
        return value
    }
    static func requiresSourceBuild(plan: ReleasePlan, journal: ReleaseJournal?) -> Bool {
        guard !plan.isPromotion, plan.remoteBuild == nil, let archive = plan.steps.first(where: { $0.kind == .archive }) else { return false }
        return journal?.events.contains { $0.kind == .stepSucceeded && $0.stepID == archive.id } != true
    }
    static func requireSealed(_ identity: XcodeIdentity, build: String) throws {
        let issues = targetMismatches(identity, version: identity.marketingVersion, build: build)
        guard identity.buildNumber == build, issues.isEmpty else {
            throw OpsError(code: .configurationError, message: "Source CURRENT_PROJECT_VERSION differs from the sealed build. Commit the version update and prepare a new plan; never edit the sealed plan.",
                           details: ["sourceBuild": identity.buildNumber.map(JSONValue.string) ?? .null, "sealedBuild": .string(build), "mismatchedTargets": .array(issues)])
        }
    }
}

public struct VersionsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "versions",
        abstract: "Plan source version updates before sealing a new archive; never silently bump marketing versions.",
        subcommands: [VersionsPlanCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct VersionsPlanCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "plan", abstract: "Read source settings and ASC builds, then return the version update the caller must commit.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Exact registered project ID.") var project: String
    @Option(name: .customLong("registry-directory"), help: "Absolute project-registry directory.") var registryDirectory: String?
    @Option(name: .customLong("checkout"), help: "Absolute app checkout; defaults to the local configuration.") var checkout: String?
    @Option(name: .customLong("marketing-version"), help: "Explicit new marketing version; omitted means preserve the source version.") var marketingVersion: String?
    public init() {}
    public func run() async throws {
        let target = try ReleaseProjectRegistry.load(id: project, from: ReleaseProjectRegistry.directories(registryDirectory))
        let directory = try ReleaseProjectRegistry.checkoutPath(checkout, project: target), runner = SwiftSubprocessCommandRunner()
        let commit = try await ReleaseProjectRegistry.verifyCheckout(project: target, checkout: directory, runner: runner)
        let identity = try await XcodeBuildIdentityProbe(runner: runner, projectDirectory: directory,
            container: target.container(in: directory), scheme: target.xcode.scheme, configuration: target.xcode.configuration,
            buildOverrides: target.xcode.buildOverrides).identity()
        try ReleaseIntentCommand.validateXcodeIdentity(identity, target: target)
        let version = marketingVersion ?? identity.marketingVersion
        guard version.range(of: #"^[0-9]+(\.[0-9]+){0,2}$"#, options: .regularExpression) != nil else {
            throw OpsError(code: .usageError, message: "Marketing version must contain one to three numeric components.")
        }
        let client = try ASCCommandSupport.makeClient(credentials: credentials, project: target.id)
        let app = try await ReleaseIntentCommand.resolveAppID(client: client, expectedBundle: target.expectedBundleIdentifier, explicit: target.ascAppID)
        let builds = try await SourceVersionBuilds.read(client: client, app: app, version: version)
        var data = try SourceVersionCheck.proposal(identity: identity, nextBuild: PlanScaffoldSupport.nextBuildNumber(fromRemoteVersions: builds.map(Optional.some)), marketingVersion: version)
        data["projectID"] = .string(project); data["sourceCommit"] = .string(commit)
        let selectedBuild = if case .string(let value)? = data["build"] { value } else { "unknown" }
        ASCCommandSupport.emit(subcommand: "versions plan", data: data,
            human: ["source: \(identity.marketingVersion) (\(identity.buildNumber ?? "unknown"))",
                    "release: \(version) (\(selectedBuild))", "Commit any returned source version update before preparing the release."])
    }
}

enum SourceVersionBuilds {
    static func read(client: ASCClient, app: String, version: String) async throws -> [String] {
        var cursor: String?, seen = Set<String>(), versions: [String] = []
        for _ in 0..<25 {
            let (builds, page) = try await client.listBuilds(appID: app, marketingVersion: version, limit: 200, cursor: cursor)
            let values = builds.compactMap { $0.attributes?.version }.filter { !$0.isEmpty }
            guard values.count == builds.count else { throw OpsError(code: .remoteStateError, message: "ASC build history contains missing build versions.") }
            versions += values
            guard page.hasMore else { return versions }
            guard let next = page.nextCursor, seen.insert(next).inserted else {
                throw OpsError(code: .remoteStateError, message: "ASC build history pagination is incomplete or repeated.")
            }
            cursor = next
        }
        throw OpsError(code: .remoteStateError, message: "ASC build history exceeded 25 pages; cannot allocate from a partial train.")
    }
}
