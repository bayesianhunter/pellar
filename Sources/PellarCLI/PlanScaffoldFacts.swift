import PellarASC
import PellarCore
import PellarExecution
import Foundation

struct AppStoreScaffoldFacts {
    let bundleIdentifier: String?
    let nextBuild: String
    let trainBuilds: [String]
    let groupCandidates: [PlanScaffoldSupport.GroupCandidate]
    private let reviewDetail: ASCBetaAppReviewDetailResource

    struct ReviewAccess {
        let notes: String
        let contactFirstName: String
        let contactLastName: String
        let contactEmail: String
        let contactPhone: String
        let demoAccountRequired: Bool
        let demoAccountName: String?
    }

    static func observe(
        client: ASCClient,
        app: String,
        marketingVersion: String
    ) async throws -> AppStoreScaffoldFacts {
        let record = try await client.getApp(id: app)
        // Build numbers are unique within a marketing-version train, not across an app.
        let builds = try await SourceVersionBuilds.read(client: client, app: app, version: marketingVersion)
        let groups = try await BetaGroupSetup.readGroups(client: client, appID: app)
        return AppStoreScaffoldFacts(
            bundleIdentifier: record.attributes?.bundleId,
            nextBuild: try PlanScaffoldSupport.nextBuildNumber(
                fromRemoteVersions: builds.map(Optional.some)
            ),
            trainBuilds: builds,
            groupCandidates: groups.map {
                .init(
                    id: $0.id,
                    isInternal: $0.attributes?.isInternalGroup,
                    hasAccessToAllBuilds: $0.attributes?.hasAccessToAllBuilds
                )
            },
            reviewDetail: try await client.getBetaAppReviewDetail(appID: app)
        )
    }

    func rejectBundleIdentifierMismatch(expected: String) throws {
        guard bundleIdentifier == expected else {
            throw OpsError(
                code: .remoteStateError,
                message: """
                    Stated bundle identifier \(expected) does not match App Store Connect \
                    \(bundleIdentifier ?? "<none>").
                    """
            )
        }
    }

    /// Restates the review detail App Store Connect holds, so a scaffolded plan
    /// converges on it. The password is read only to keep it out of the plan.
    func reviewAccess(submitsBetaReview: Bool, authorsAppStoreMetadata: Bool = false) throws -> ReviewAccess? {
        guard submitsBetaReview || authorsAppStoreMetadata else { return nil }
        let attributes = reviewDetail.attributes
        if let password = attributes?.demoAccountPassword, !password.isEmpty {
            OpsContext.current.secretVault.registerSensitive(password)
            // SecretScanner checks key names and PEM/JWT shapes, not prose, and a
            // plan is hashed, journaled and reported.
            if attributes?.notes?.contains(password) == true {
                throw OpsError(
                    code: .usageError,
                    message: """
                        The App Store Connect review notes contain the demo account password. \
                        Remove it from the notes — the structured demo account fields already \
                        carry it — then scaffold again.
                        """
                )
            }
        }
        let required = attributes?.demoAccountRequired ?? false
        return ReviewAccess(
            notes: attributes?.notes ?? "",
            contactFirstName: attributes?.contactFirstName ?? "",
            contactLastName: attributes?.contactLastName ?? "",
            contactEmail: attributes?.contactEmail ?? "",
            contactPhone: attributes?.contactPhone ?? "",
            demoAccountRequired: required,
            demoAccountName: required ? attributes?.demoAccountName : nil
        )
    }
}

struct GitFacts {
    let runner: any CommandRunning
    let directory: String

    private func git(_ args: [String], failure: String) async throws -> String {
        let result = await runner.run(
            try CommandSpec(
                executable: .allowedPathName("git"),
                arguments: CommandSpec.readOnlyGitArguments(args),
                environment: XcodeBuildAdapterConfiguration.defaultEnvironment(),
                workingDirectory: directory,
                timeoutSeconds: 60
            )
        )
        guard result.exitCode == 0 else {
            throw OpsError(code: .configurationError, message: failure, details: ["gitProbeFailed": .bool(true)])
        }
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func repositoryRoot() async throws -> String {
        try await git(["rev-parse", "--show-toplevel"], failure: "cannot resolve checkout root")
    }

    func remoteOrigin() async throws -> String {
        try await git(["remote", "get-url", "origin"], failure: "checkout has no git origin")
    }

    func headCommit() async throws -> String {
        try await git(["rev-parse", "HEAD"], failure: "git rev-parse HEAD failed in \(directory).")
    }

    /// Untracked files count even when the repository hides them, matching the
    /// archive gate.
    func porcelainStatus() async throws -> String {
        try await git(
            ["status", "--porcelain", "--untracked-files=normal"],
            failure: "git status --porcelain failed in \(directory)."
        )
    }

    func cleanHeadCommit() async throws -> String {
        let head = try await headCommit()
        guard try await porcelainStatus().isEmpty else {
            throw OpsError(
                code: .configurationError,
                message: """
                    The working tree is dirty. A release plan binds an exact clean commit, so \
                    commit or stash first rather than scaffolding an unreproducible build.
                    """
            )
        }
        return head
    }

    func rejectOutputInsideRepository(_ outputDirectory: String) async throws {
        try PrivateReleaseOutputPolicy.requireOutsideGitCheckout(outputDirectory)
    }
}


/// Private drafts, grants and journals must stay out of *any* Git worktree, not
/// only the selected app's.
enum PrivateReleaseOutputPolicy {
    static func requireOutsideGitCheckout(_ outputDirectory: String) throws {
        try PlanScaffoldInputs.validateOutputDirectory(outputDirectory)
        let fm = FileManager.default
        var parent = URL(fileURLWithPath: outputDirectory).standardized
        while !fm.fileExists(atPath: parent.path) && parent.path != "/" {
            parent.deleteLastPathComponent()
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw OpsError(code: .configurationError,
                message: "Release output must have an existing directory ancestor.")
        }
        // Both: a symlink can lead into a repo, and a lexical path inside one is
        // not safe just because its symlink currently points elsewhere.
        for base in [parent.standardized, parent.resolvingSymlinksInPath().standardized] {
            var current = base
            while true {
                if fm.fileExists(atPath: current.appendingPathComponent(".git").path) {
                    throw OpsError(code: .usageError,
                        message: "Release output must be outside every Git worktree. Found Git metadata in \(current.path); choose a protected private directory outside source control.")
                }
                if current.path == "/" { break }
                current.deleteLastPathComponent()
            }
        }
    }
}
