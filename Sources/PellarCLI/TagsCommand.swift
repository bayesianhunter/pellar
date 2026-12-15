import ArgumentParser
import PellarCore
import PellarExecution
import Foundation

/// Runs only read-only git commands; it never fetches, tags or pushes.
struct GitTagFactsReader {
    let runner: any CommandRunning
    let directory: String

    private func git(_ arguments: [String], timeout: Int = 60) async throws -> CommandResult {
        await runner.run(try CommandSpec(
            executable: .allowedPathName("git"),
            arguments: CommandSpec.readOnlyGitArguments(arguments),
            environment: XcodeBuildAdapterConfiguration.defaultEnvironment(),
            workingDirectory: directory,
            timeoutSeconds: timeout))
    }

    func remoteURL(_ remote: String) async throws -> String {
        let result = try await git(["remote", "get-url", remote])
        guard result.exitCode == 0 else {
            throw OpsError(code: .configurationError, message: "Checkout has no git remote \(remote).")
        }
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func read(policy: ReleaseTagPolicy, globs: [String], sourceCommit: String) async throws -> ReleaseTagRepositoryFacts {
        let refs = globs.map { "refs/tags/\($0)" }
        let listing = try await git(
            ["for-each-ref", "--format=%(refname:strip=2)%00%(objectname)%00%(*objectname)%00%(contents)%1e"] + refs)
        guard listing.exitCode == 0 else {
            throw OpsError(code: .configurationError, message: "git for-each-ref failed in \(directory).")
        }
        let localTags = listing.standardOutput.split(separator: "\u{1e}").compactMap { record -> ReleaseTagRepositoryFacts.LocalTag? in
            let fields = record.drop(while: \.isNewline).split(separator: "\0", maxSplits: 3, omittingEmptySubsequences: false)
            guard fields.count == 4, !fields[0].isEmpty else { return nil }
            let object = String(fields[1])
            return .init(name: String(fields[0]), objectID: object,
                         target: fields[2].isEmpty ? object : String(fields[2]), message: String(fields[3]))
        }

        let present = try await git(["cat-file", "-e", "\(sourceCommit)^{commit}"]).exitCode == 0
        let baseRef = "refs/remotes/\(policy.remote)/\(policy.baseBranch)"
        let base = try await git(["rev-parse", "--verify", "--quiet", "\(baseRef)^{commit}"])
        let localBaseHead = base.exitCode == 0
            ? base.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        var onBase: Bool?
        if present, localBaseHead != nil {
            switch try await git(["merge-base", "--is-ancestor", sourceCommit, baseRef]).exitCode {
            case 0: onBase = true
            case 1: onBase = false
            default: onBase = nil
            }
        }

        // Prefix patterns so annotated tags' peeled `^{}` lines come back too.
        let remote = try await git(
            ["ls-remote", policy.remote, "refs/heads/\(policy.baseBranch)"]
                + policy.releaseBranches.map { "refs/heads/\($0)" }
                + refs.map { $0.hasSuffix("*") ? $0 : $0 + "*" },
            timeout: 120)
        var remoteTags: [ReleaseTagRepositoryFacts.RemoteTag]?
        var remoteBaseHead: String?
        var releaseHeads: [String: String] = [:]
        if remote.exitCode == 0 {
            var objects: [String: String] = [:]
            var peeled: [String: String] = [:]
            for line in remote.standardOutput.split(separator: "\n") {
                let parts = line.split(separator: "\t")
                guard parts.count == 2 else { continue }
                let (sha, ref) = (String(parts[0]), String(parts[1]))
                if ref == "refs/heads/\(policy.baseBranch)" { remoteBaseHead = sha; continue }
                if ref.hasPrefix("refs/heads/") {
                    let name = String(ref.dropFirst("refs/heads/".count))
                    if policy.releaseBranches.contains(where: { Self.matches(name, pattern: $0) }) { releaseHeads[name] = sha }
                    continue
                }
                guard ref.hasPrefix("refs/tags/") else { continue }
                let name = String(ref.dropFirst("refs/tags/".count))
                if name.hasSuffix("^{}") { peeled[String(name.dropLast(3))] = sha } else { objects[name] = sha }
            }
            remoteTags = objects.keys.sorted().map { name in
                .init(name: name, objectID: objects[name]!, target: peeled[name] ?? objects[name]!)
            }
        }
        var branches: [ReleaseTagRepositoryFacts.Branch] = []
        for name in releaseHeads.keys.sorted() {
            let ref = "refs/remotes/\(policy.remote)/\(name)"
            let local = try await git(["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"])
            let head = local.exitCode == 0 ? local.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            var contains: Bool?
            if present, head != nil {
                switch try await git(["merge-base", "--is-ancestor", sourceCommit, ref]).exitCode {
                case 0: contains = true
                case 1: contains = false
                default: contains = nil
                }
            }
            branches.append(.init(name: name, localHead: head, remoteHead: releaseHeads[name]!, containsCommit: contains))
        }
        return .init(localTags: localTags, remoteTags: remoteTags, commitPresent: present,
                     localBaseHead: localBaseHead, remoteBaseHead: remoteBaseHead, commitOnBase: onBase,
                     releaseBranches: branches)
    }

    /// A pattern's single `*` matches any run of characters, as in a git refspec.
    static func matches(_ name: String, pattern: String) -> Bool {
        guard let star = pattern.firstIndex(of: "*") else { return name == pattern }
        let prefix = pattern[..<star], suffix = pattern[pattern.index(after: star)...]
        return name.count >= prefix.count + suffix.count && name.hasPrefix(prefix) && name.hasSuffix(suffix)
    }

    func tagNames() async throws -> [String] {
        let listing = try await git(["for-each-ref", "--format=%(refname:strip=2)", "refs/tags"])
        guard listing.exitCode == 0 else {
            throw OpsError(code: .configurationError, message: "git for-each-ref failed in \(directory).")
        }
        return listing.standardOutput.split(whereSeparator: \.isNewline).map(String.init)
    }
}

public struct TagsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "tags",
        abstract: "Compute a project's declared or default release tags; read-only git, never tags or pushes.",
        subcommands: [TagsPlanCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct TagsPlanCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "plan",
        abstract: "Compute tag name, target, message and the exact git commands for a run's reached milestones.",
        discussion: """
          Pellar only reads git (remote get-url, for-each-ref, cat-file, rev-parse, \
          merge-base --is-ancestor, ls-remote). The caller runs the returned shellCommands verbatim (or commands as \
          argv without a shell, never re-quoted), subject to the project's \
          followUp permission and its own harness permissions. Already-done milestones \
          return no commands.
          """)

    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.")
    var planPath: String
    @Option(name: .customLong("journal"), help: "Append-only journal JSONL path.")
    var journalPath: String
    @Option(name: .customLong("checkout"), help: "Absolute path to the app repository checkout (default: the project's checkout in the local configuration).")
    var checkout: String?
    @Option(name: .customLong("project"), help: "Registered project ID (default: resolved by the plan's bundle ID).")
    var project: String?
    @Option(name: .customLong("registry-directory"), help: "Absolute project-registry directory.")
    var registryDirectory: String?
    @Option(name: .customLong("owner-approved"), help: "A milestone of this run whose follow-up the owner approved in this conversation, for example a release they made in App Store Connect. Repeatable; nothing is stored.")
    var ownerApproved: [MilestoneOption] = []

    public init() {}

    public func run() async throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
            let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: journalPath)).load(boundTo: plan)
            let directories = try ReleaseProjectRegistry.directories(registryDirectory)
            let target: ReleaseProjectDescriptor
            if let project {
                target = try ReleaseProjectRegistry.load(id: project, from: directories)
            } else {
                let matches = try ReleaseProjectRegistry.list(in: directories)
                    .filter { $0.expectedBundleIdentifier == plan.app.bundleIdentifier }
                guard matches.count == 1 else {
                    throw OpsError(code: .configurationError,
                        message: "\(matches.count) registered projects match bundle \(plan.app.bundleIdentifier); pass --project.")
                }
                target = matches[0]
            }
            guard target.expectedBundleIdentifier == plan.app.bundleIdentifier, target.repository == plan.source.repository else {
                throw OpsError(code: .integrityError, message: "The plan does not belong to project \(target.id).")
            }
            let policy = target.effectiveTagPolicy
            let worktree = try ReleaseProjectRegistry.checkoutPath(checkout, project: target)
            let runner = SwiftSubprocessCommandRunner()
            _ = try await ReleaseProjectRegistry.verifyCheckout(
                project: target, checkout: worktree, runner: runner, requireClean: false)
            let reader = GitTagFactsReader(runner: runner, directory: worktree)
            let fetchRepository = try await RepositoryObservation.read(runner: runner, directory: worktree, remote: policy.remote)
            let pushRepository = try await RepositoryObservation.read(runner: runner, directory: worktree, remote: policy.remote, forPush: true)
            guard fetchRepository == target.repository && pushRepository == target.repository
            else {
                throw OpsError(code: .configurationError,
                    message: "Remote \(policy.remote) is not \(target.repository.display); refusing to compute tags against it.")
            }
            let tasks = ReleaseAgentTasks.approvedByOwner(
                ReleaseAgentTasks.derive(plan: plan, journal: journal, binding: target.binding),
                milestones: Set(ownerApproved.map(\.milestone)))
            let facts = try await reader.read(
                policy: policy,
                globs: ReleaseTagPlanner.tagGlobs(
                    policy: policy, marketingVersion: plan.release.marketingVersion, build: plan.release.build),
                sourceCommit: plan.artifact.sourceCommit)
            let milestones = ReleaseTagPlanner.plan(
                subjects: tasks.map { ReleaseTagSubject(task: $0, plan: plan, policy: policy) },
                policy: policy, facts: facts)
            let suggestion = ProjectConfiguration.suggestion(project: target,
                detection: (try? await reader.tagNames()).map { ReleaseTagSchemeDetector.detect(tagNames: $0) })
            ASCCommandSupport.emit(subcommand: "tags plan", data: [
                "project": .string(target.id),
                "repository": target.repository.json,
                "runID": .string(journal.runID),
                "planHash": .string(journal.planHash),
                "remote": .string(policy.remote),
                "baseBranch": .string(policy.baseBranch),
                "releaseBranches": .array(policy.releaseBranches.map(JSONValue.string)),
                "tagPolicySource": .string(target.tagPolicySource),
                "tagScheme": .string(policy.scheme.rawValue),
                "tagSchemeSuggestion": suggestion.map(JSONValue.string) ?? .null,
                "milestones": try JSONDecoder().decode(JSONValue.self, from: CanonicalJSON.data(for: milestones)),
                "remoteWrites": .bool(false),
                "ownerApproved": .array(ownerApproved.map { .string($0.rawValue) }),
            ], human: milestones.isEmpty ? ["no milestone reached; nothing to tag"] : milestones.map {
                "\($0.milestone.rawValue): \($0.status.rawValue) \($0.tagName ?? "-") → \($0.target)"
                    + ($0.findings.isEmpty ? "" : " [" + $0.findings.map(\.code).joined(separator: ", ") + "]")
            })
        } catch { throw CommandFailure.map(error, action: "compute release tags", style: .run) }
    }
}
