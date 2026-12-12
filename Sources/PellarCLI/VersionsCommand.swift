import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

struct SourceVersionCheck {
    static func proposal(identity: XcodeIdentity, nextBuild: String, marketingVersion: String? = nil) -> [String: JSONValue] {
        let version = marketingVersion ?? identity.marketingVersion
        let issues = targetMismatches(identity, version: version)
        let buildIssues = buildVersionIssues(identity)
        let marketingReady = version == identity.marketingVersion && issues.isEmpty
        let ready = marketingReady && buildIssues.isEmpty
        let nextAction: String
        if ready {
            nextAction = "Prepare the archive from this clean commit using the selected build."
        } else if !marketingReady && !buildIssues.isEmpty {
            nextAction = "Align the source marketing version across shipped targets and set CFBundleVersion to $(CURRENT_PROJECT_VERSION) in Info.plist, commit the change, then prepare again."
        } else if !buildIssues.isEmpty {
            nextAction = "Set CFBundleVersion to $(CURRENT_PROJECT_VERSION) in each reported target's Info.plist, commit the change, then prepare again."
        } else {
            nextAction = "Align the source marketing version across shipped targets, commit the change, then prepare again."
        }
        return ["status": .string(ready ? "ready" : "source_update_required"),
                "sourceMarketingVersion": .string(identity.marketingVersion),
                "sourceBuild": identity.buildNumber.map(JSONValue.string) ?? .null,
                "marketingVersion": .string(version),
                "build": .string(nextBuild),
                "mismatchedTargets": .array(issues),
                "buildVersionIssues": .array(buildIssues),
                "marketingVersionChanged": .bool(version != identity.marketingVersion),
                "sourceUpdateRequired": .bool(!ready),
                "nextAction": .string(nextAction),
                "sourceWrites": false, "remoteWrites": false]
    }
    static func targetMismatches(_ identity: XcodeIdentity, version: String) -> [JSONValue] {
        identity.embeddedTargets.compactMap { target in
            guard target.marketingVersion != version else { return nil }
            return .object(["target": .string(target.target),
                            "bundleIdentifier": target.bundleIdentifier.map(JSONValue.string) ?? .null,
                            "marketingVersion": target.marketingVersion.map(JSONValue.string) ?? .null,
                            "build": target.buildNumber.map(JSONValue.string) ?? .null])
        }
    }
    static func buildVersionIssues(_ identity: XcodeIdentity) -> [JSONValue] {
        var issues: [JSONValue] = []
        if let issue = identity.buildVersionIssue {
            issues.append(.object(["target": .string(identity.productName),
                                   "bundleIdentifier": .string(identity.bundleIdentifier),
                                   "issue": .string(issue)]))
        }
        for target in identity.embeddedTargets {
            if let issue = target.buildVersionIssue {
                issues.append(.object(["target": .string(target.target),
                                       "bundleIdentifier": target.bundleIdentifier.map(JSONValue.string) ?? .null,
                                       "issue": .string(issue)]))
            }
        }
        return issues
    }
    static func hasPendingArchive(plan: ReleasePlan, journal: ReleaseJournal?) -> Bool {
        guard !plan.isPromotion, plan.remoteBuild == nil, let archive = plan.steps.first(where: { $0.kind == .archive }) else { return false }
        return journal?.events.contains { $0.kind == .stepSucceeded && $0.stepID == archive.id } != true
    }
    static func requireArchiveSource(_ identity: XcodeIdentity, version: String) throws {
        let issues = targetMismatches(identity, version: version)
        let buildIssues = buildVersionIssues(identity)
        let marketingMatches = identity.marketingVersion == version && issues.isEmpty
        guard marketingMatches, buildIssues.isEmpty else {
            let message: String
            if !marketingMatches && !buildIssues.isEmpty {
                message = "Align the source marketing version across shipped targets and set CFBundleVersion to $(CURRENT_PROJECT_VERSION) in Info.plist before archiving."
            } else if !buildIssues.isEmpty {
                message = "Set CFBundleVersion to $(CURRENT_PROJECT_VERSION) in Info.plist before archiving so Archive applies the sealed build number."
            } else {
                message = "Align the source marketing version across shipped targets before archiving."
            }
            throw OpsError(code: .configurationError, message: message,
                           details: ["sourceMarketingVersion": .string(identity.marketingVersion),
                                     "marketingVersion": .string(version),
                                     "mismatchedTargets": .array(issues),
                                     "buildVersionIssues": .array(buildIssues)])
        }
    }
}

public struct VersionsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "versions",
        abstract: "Plan the archive build number and any marketing version update.",
        subcommands: [VersionsPlanCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct VersionsPlanCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "plan", abstract: "Read source settings and select the next archive build from the ASC marketing-version train.")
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
        let build = try PlanScaffoldSupport.nextBuildNumber(fromRemoteVersions: builds.map(Optional.some))
        var data = SourceVersionCheck.proposal(identity: identity, nextBuild: build, marketingVersion: version)
        data["projectID"] = .string(project); data["sourceCommit"] = .string(commit)
        let nextAction = if case .string(let value)? = data["nextAction"] { value } else { "" }
        ASCCommandSupport.emit(subcommand: "versions plan", data: data,
            human: ["source: \(identity.marketingVersion) (\(identity.buildNumber ?? "unknown"))",
                    "release: \(version) (\(build))", nextAction])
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
