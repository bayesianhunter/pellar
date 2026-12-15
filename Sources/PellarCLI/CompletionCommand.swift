import ArgumentParser
import CryptoKit
import Foundation
import PellarCore
import PellarExecution

public struct CompletionCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "completion",
        abstract: "Check milestone tags and GitHub Releases against the saved project policy.",
        subcommands: [CompletionPlanCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

struct ReleaseCompletionCheck {
    let runner: any CommandRunning
    let checkout: String

    func releases(repository: RepositoryIdentity, tagName: String) async -> [GitHubReleaseFacts]? {
        guard let githubRepository = repository.githubRepository else { return nil }
        do {
            let installed = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first { FileManager.default.isExecutableFile(atPath: $0) }
            let tagLiteral = String(decoding: try CanonicalJSON.data(for: JSONValue.string(tagName)), as: UTF8.self)
            let result = await runner.run(try CommandSpec(
                executable: installed.map(CommandSpec.Executable.absolutePath) ?? .allowedPathName("gh"),
                arguments: ["api", "--hostname", repository.host, "--method", "GET", "repos/\(githubRepository)/releases?per_page=100", "--paginate", "--jq", ".[] | select(.tag_name == \(tagLiteral)) | {tag_name, draft, prerelease, html_url, body, assets: [.assets[] | {name, size, state, digest}]}"],
                environment: XcodeBuildAdapterConfiguration.defaultEnvironment(), workingDirectory: checkout,
                outputLimitBytes: 8 * 1_024 * 1_024, lineLimitBytes: 8 * 1_024 * 1_024, timeoutSeconds: 120))
            guard result.succeeded else { return nil }
            return try result.standardOutput.split(whereSeparator: { $0.isNewline }).map {
                try JSONDecoder().decode(GitHubReleaseFacts.self, from: Data($0.utf8))
            }
        } catch { return nil }
    }

    static func file(_ template: String, checkout: String, version: String, build: String) throws -> String {
        let relative = template.replacingOccurrences(of: "{marketingVersion}", with: version).replacingOccurrences(of: "{build}", with: build)
        let policy = ReleaseCompletionPolicy(githubRelease: .draft, assets: [relative])
        guard policy.issues.isEmpty else { throw OpsError(code: .configurationError, message: "Unsafe completion material path.") }
        let root = URL(fileURLWithPath: checkout).resolvingSymlinksInPath().path
        let url = URL(fileURLWithPath: checkout).appendingPathComponent(relative)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              url.resolvingSymlinksInPath().path.hasPrefix(root + "/") else {
            throw OpsError(code: .configurationError, message: "Completion material must be a regular checkout file: \(relative).")
        }
        return url.path
    }

    static func asset(_ path: String) throws -> GitHubReleasePlanner.LocalAsset {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var hash = SHA256(), size = 0
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk); size += chunk.count }
        return .init(path: path, name: URL(fileURLWithPath: path).lastPathComponent, size: size,
                     sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    func check(plan: ReleasePlan, journal: ReleaseJournal, project: ReleaseProjectDescriptor,
               ownerApproved: Set<ReleaseAgentTask.Milestone> = []) async throws -> [ReleaseCompletionItem] {
        guard plan.source.repository == project.repository else {
            throw OpsError(code: .integrityError, message: "Sealed source repository differs from the selected project.")
        }
        let reader = GitTagFactsReader(runner: runner, directory: checkout)
        let policy = project.effectiveTagPolicy
        let fetchRepository = try await RepositoryObservation.read(runner: runner, directory: checkout, remote: policy.remote)
        let pushRepository = try await RepositoryObservation.read(runner: runner, directory: checkout, remote: policy.remote, forPush: true)
        guard fetchRepository == project.repository && pushRepository == project.repository else {
            try ReleaseProjectRegistry.requireRebindable(project)
            throw OpsError(code: .integrityError, message: "Tag remote does not match the registered repository.")
        }
        let tasks = ReleaseAgentTasks.approvedByOwner(
            ReleaseAgentTasks.derive(plan: plan, journal: journal, binding: project.binding), milestones: ownerApproved)
        guard !tasks.isEmpty else { return [] }
        let facts = try await reader.read(policy: policy,
            globs: ReleaseTagPlanner.tagGlobs(policy: policy, marketingVersion: plan.release.marketingVersion, build: plan.release.build),
            sourceCommit: plan.artifact.sourceCommit)
        let tags = ReleaseTagPlanner.plan(subjects: tasks.map { .init(task: $0, plan: plan, policy: policy) }, policy: policy, facts: facts)
        var items = tags.map { tag in
            ReleaseCompletionItem(kind: "tag", milestone: tag.milestone.rawValue, status: tag.status.rawValue,
                summary: "\(tag.tagName ?? "undeclared") → \(tag.target)" + tag.findings.map { "; " + $0.detail }.joined(), commands: tag.commands)
        }
        if let completion = project.completion, completion.githubPrerelease != .disabled {
            for task in tasks where [.testflightDistributed, .submittedForReview].contains(task.milestone) {
                guard let tag = tags.first(where: { $0.milestone == task.milestone }) else { continue }
                let remote: [GitHubReleaseFacts]? = if let name = tag.verifiedTagName, project.repository.githubRepository != nil {
                    await releases(repository: project.repository, tagName: name)
                } else { nil }
                items.append(GitHubReleasePlanner.plan(task: task, policy: completion, tag: tag, releases: remote))
            }
        }
        guard let task = tasks.first(where: { $0.milestone == .released }), let tag = tags.first(where: { $0.milestone == .released }) else { return items }
        var assets: [GitHubReleasePlanner.LocalAsset] = [], notes: String?, notesText: String?, problem: String?
        if let completion = project.completion, completion.githubRelease != .disabled,
           project.repository.githubRepository != nil, tag.status == .done {
            do {
                assets = try completion.assets.map { template in
                    try Self.asset(Self.file(template, checkout: checkout, version: task.marketingVersion, build: task.build))
                }
                notes = try completion.notesFile.map { try Self.file($0, checkout: checkout, version: task.marketingVersion, build: task.build) }
                if let notes {
                    let data = try SecureLocalFile.readBoundedRegularFile(at: notes, maximumBytes: 1_048_576, subject: "release notes")
                    guard let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw OpsError(code: .configurationError, message: "Release notes must be nonempty UTF-8.")
                    }
                    notesText = text
                }
            } catch { problem = "Declared release material is missing, unsafe or unreadable; prepare it before continuing." }
        }
        let remote: [GitHubReleaseFacts]? = if let completion = project.completion, completion.githubRelease != .disabled,
            let name = tag.verifiedTagName, project.repository.githubRepository != nil {
            await releases(repository: project.repository, tagName: name)
        } else { nil }
        items.append(GitHubReleasePlanner.plan(task: task, policy: project.completion, tag: tag, releases: remote,
                                              assets: assets, notesPath: notes, materialProblem: problem, notesText: notesText))
        return items
    }
}

public struct CompletionPlanCommand: AsyncParsableCommand {
    @TaskLocal static var commandRunner: (any CommandRunning)?

    public static let configuration = CommandConfiguration(commandName: "plan",
        abstract: "Observe release completion and return only the next permitted commands; never execute follow-up writes.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.") var planPath: String
    @Option(name: .customLong("journal"), help: "Append-only release journal path.") var journalPath: String
    @Option(name: .customLong("project"), help: "Registered project ID; otherwise resolve by bundle ID.") var project: String?
    @Option(name: .customLong("checkout"), help: "Absolute app checkout; defaults to the local project configuration.") var checkout: String?
    @Option(name: .customLong("registry-directory"), help: "Absolute project-registry directory.") var registryDirectory: String?
    @Option(name: .customLong("owner-approved"), help: "A milestone of this run whose follow-up the owner approved in this conversation, for example a release they made in App Store Connect. Repeatable; nothing is stored.") var ownerApproved: [MilestoneOption] = []
    public init() {}
    public func run() async throws {
        let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
        let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: journalPath)).load(boundTo: plan)
        let directories = try ReleaseProjectRegistry.directories(registryDirectory)
        let target: ReleaseProjectDescriptor
        if let project { target = try ReleaseProjectRegistry.load(id: project, from: directories) }
        else {
            let matches = try ReleaseProjectRegistry.list(in: directories).filter { $0.expectedBundleIdentifier == plan.app.bundleIdentifier }
            guard matches.count == 1 else { throw OpsError(code: .configurationError, message: "Resolve the exact registered project using --project.") }
            target = matches[0]
        }
        guard target.expectedBundleIdentifier == plan.app.bundleIdentifier else { throw OpsError(code: .integrityError, message: "Plan belongs to another project.") }
        let path = try ReleaseProjectRegistry.checkoutPath(checkout, project: target)
        let runner = Self.commandRunner ?? SwiftSubprocessCommandRunner()
        _ = try await ReleaseProjectRegistry.verifyCheckout(project: target, checkout: path, runner: runner, requireClean: false)
        let items = try await ReleaseCompletionCheck(runner: runner, checkout: path)
            .check(plan: plan, journal: journal, project: target, ownerApproved: Set(ownerApproved.map(\.milestone)))
        let suggestion = ProjectConfiguration.suggestion(project: target,
            detection: (try? await GitTagFactsReader(runner: runner, directory: path).tagNames()).map { ReleaseTagSchemeDetector.detect(tagNames: $0) })
        ASCCommandSupport.emit(subcommand: "completion plan", data: [
            "checkout": .string(path), "projectID": .string(target.id), "runID": .string(journal.runID), "planHash": .string(plan.planHash),
            "items": try JSONDecoder().decode(JSONValue.self, from: CanonicalJSON.data(for: items)),
            "needsDecision": .bool(items.contains(where: \.needsDecision)),
            "complete": .bool(!items.isEmpty && items.allSatisfy { ["done", "not_applicable", "not_declared"].contains($0.status) }),
            "remoteWrites": false,
            "ownerApproved": .array(ownerApproved.map { .string($0.rawValue) }),
            "tagScheme": .string(target.effectiveTagPolicy.scheme.rawValue),
            "tagSchemeSuggestion": suggestion.map(JSONValue.string) ?? .null,
        ], human: items.isEmpty ? ["No release milestone reached."] : items.map { "\($0.kind): \($0.status) — \($0.summary)" })
    }
}
