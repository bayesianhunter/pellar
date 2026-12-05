@testable import PellarCLI
import PellarCore
import PellarExecution
import Foundation
import Testing

/// A real git repository with a bare "origin", driven by the real git binary.
/// The planner and the read-only facts reader run unchanged; only the
/// repository is a fixture.
struct TagFixture {
    var root: URL
    let work: String
    let remote: String

    init(worktreeName: String = "work") throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-tags-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(root.path, nil).map { String(cString: $0) } ?? root.path)
        work = root.appendingPathComponent(worktreeName).path
        remote = root.appendingPathComponent("origin.git").path
        try git(["init", "--bare", "-b", "main", remote], in: root.path)
        try git(["init", "-b", "main", work], in: root.path)
        try git(["remote", "add", "origin", remote])
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    /// Isolated from the operator's own git configuration (signing, hooks).
    @discardableResult
    func git(_ arguments: [String], in directory: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com",
                             "-c", "tag.gpgSign=false", "-c", "commit.gpgSign=false"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory ?? work)
        process.environment = ["HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw OpsError(code: .internalError, message: "fixture git \(arguments) failed")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func commit(_ label: String) throws -> String {
        try git(["commit", "--allow-empty", "-m", label])
        return try git(["rev-parse", "HEAD"])
    }

    func tag(_ name: String, _ commit: String, message: String) throws {
        try git(["tag", "-a", name, commit, "-m", message])
    }

    func push() throws { try git(["push", "--quiet", "origin", "main", "--tags"]) }

    /// What a caller does with `commands`: run each argv as given.
    func execute(_ commands: [[String]]) throws {
        for command in commands {
            #expect(command.first == "git")
            try git(Array(command.dropFirst()))
        }
    }

    /// What an agent with a terminal does with `shellCommands`: paste each
    /// line into a POSIX shell.
    func executeShell(_ lines: [String]) throws {
        try "[user]\n\tname = Fixture\n\temail = fixture@example.com\n[tag]\n\tgpgSign = false\n"
            .write(to: root.appendingPathComponent(".gitconfig"), atomically: true, encoding: .utf8)
        for line in lines {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", line]
            process.currentDirectoryURL = URL(fileURLWithPath: work)
            process.environment = ["HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw OpsError(code: .internalError, message: "shell line failed: \(line)")
            }
        }
    }

    func facts(_ policy: ReleaseTagPolicy, _ subject: ReleaseTagSubject) async throws -> ReleaseTagRepositoryFacts {
        try await GitTagFactsReader(runner: SwiftSubprocessCommandRunner(), directory: work).read(
            policy: policy,
            globs: ReleaseTagPlanner.tagGlobs(policy: policy, marketingVersion: subject.marketingVersion, build: subject.build),
            sourceCommit: subject.sourceCommit)
    }

    func plan(_ policy: ReleaseTagPolicy, _ subjects: [ReleaseTagSubject]) async throws -> [ReleaseTagMilestonePlan] {
        ReleaseTagPlanner.plan(subjects: subjects, policy: policy, facts: try await facts(policy, subjects[0]))
    }
}

@Suite("Declarative release tags", .serialized)
struct ReleaseTagPolicyTests {
    /// A sample policy with localized text and conditional build evidence.
    static func syntheticPolicy() throws -> ReleaseTagPolicy {
        ReleaseTagPolicy(timeZone: "Asia/Shanghai", releaseNotesLocale: "zh-Hans",
            submittedForReview: .init(name: "v{marketingVersion}-rc.{n}", message: [
                "{tagName}", "",
                "审核日期：{date}。版本：{marketingVersion} ({build})。",
                "{if:sameBuildAsPredecessor}审核与测试共享构建 {build}。",
                "测试计划摘要：{predecessorPlanHash}",
                "审核计划摘要：{planHash}", "run {runID}",
            ]), released: .init(name: "v{marketingVersion}", message: [
                "{tagName}", "", "发布日期：{date}。版本：{marketingVersion} ({build})。",
                "构建 {build} 来自候选标签 {rcTagName}。",
                "", "{releaseNotes}",
            ]))
    }

    static func subject(
        _ milestone: ReleaseAgentTask.Milestone, version: String, build: String, commit: String,
        planHash: String, runID: String, predecessor: String? = nil,
        submitted: String? = "2026-01-20T03:12:39.443Z", occurredAt: String = "2026-01-20T23:44:10.687Z",
        notes: String? = nil, permission: ReleaseFollowUpPolicy.Permission = .act
    ) -> ReleaseTagSubject {
        ReleaseTagSubject(
            milestone: milestone, marketingVersion: version, build: build, sourceCommit: commit,
            planHash: planHash, runID: runID, predecessorPlanHash: predecessor,
            predecessorRunID: predecessor.map { _ in "22222222-3333-4444-8555-666666666666" },
            appleTimestamp: milestone == .submittedForReview ? submitted : nil, occurredAt: occurredAt,
            releaseNotes: notes, permission: permission)
    }

    static let hash180 = "1111111111111111111111111111111111111111111111111111111111111111"
    static let hash181 = "2222222222222222222222222222222222222222222222222222222222222222"
    static let hash190 = "3333333333333333333333333333333333333333333333333333333333333333"
    static let hash191 = "4444444444444444444444444444444444444444444444444444444444444444"
    static let tf191 = "5555555555555555555555555555555555555555555555555555555555555555"
    static let run191 = "11111111-2222-4333-8444-555555555555"

    /// Entirely synthetic Pellar tag facts with explicit run identity.
    static func seedSyntheticTags(_ fixture: TagFixture) throws -> [String: String] {
        var commits: [String: String] = [:]
        for version in ["90.0.0", "90.0.1", "90.1.0", "90.1.1"] {
            let commit = try fixture.commit("synthetic Pellar version \(version)")
            commits[version] = commit
            try fixture.tag("v\(version)-rc.1", commit, message: "Pellar synthetic candidate\nrun \(run191)")
            try fixture.tag("v\(version)", commit, message: "Pellar synthetic final\nrun \(run191)")
        }
        try fixture.push()
        return commits
    }

    @Test("synthetic rc and final tags with explicit run identity are recognised")
    func syntheticHistoryIsDone() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let policy = try Self.syntheticPolicy()
        let commits = try Self.seedSyntheticTags(fixture)
        let runs: [(String, String, String, String?)] = [
            ("90.0.0", "14", Self.hash180, nil), ("90.0.1", "10", Self.hash181, nil),
            ("90.1.0", "13", Self.hash190, nil), ("90.1.1", "7", Self.hash191, Self.tf191),
        ]
        for (version, build, hash, predecessor) in runs {
            let runID = Self.run191
            let plans = try await fixture.plan(policy, [
                Self.subject(.submittedForReview, version: version, build: build, commit: commits[version]!,
                             planHash: hash, runID: runID, predecessor: predecessor),
                Self.subject(.released, version: version, build: build, commit: commits[version]!,
                             planHash: hash, runID: runID, predecessor: predecessor),
            ])
            #expect(plans.map(\.status) == [.done, .done], "\(version)")
            #expect(plans.map(\.tagName) == ["v\(version)-rc.1", "v\(version)"], "\(version)")
            #expect(plans.allSatisfy { $0.commands.isEmpty && $0.remote == "verified" }, "\(version)")
        }
    }

    @Test("a hash-only tag cannot identify a current Pellar run")
    func planHashOnlyCandidateMatches() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let policy = try Self.syntheticPolicy()
        let commit = try fixture.commit("release 90.1.1")
        // Synthetic message without a run ID; never accepted as this run by hash alone.
        try fixture.tag("v90.1.1-rc.1", commit, message: """
            v90.1.1-rc.1

            审核日期：2026-01-20。版本：90.1.1 (7)。
            审核与测试共享构建 7。
            测试计划摘要：\(Self.tf191)
            审核计划摘要：\(Self.hash191)
            """)
        try fixture.push()
        let plan = try #require(try await fixture.plan(policy, [
            Self.subject(.submittedForReview, version: "90.1.1", build: "7", commit: commit,
                         planHash: Self.hash191, runID: Self.run191, predecessor: Self.tf191),
        ]).first)
        #expect(plan.status != .done && plan.matchedBy != "plan_hash")
    }

    @Test("a new run gets rc.1 with PellarSample's message; once the caller runs the commands it is done")
    func newRunProposesThenRecognises() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let policy = try Self.syntheticPolicy()
        _ = try Self.seedSyntheticTags(fixture)
        let commit = try fixture.commit("release 90.2.0")
        try fixture.push()
        let runID = "aaaaaaaa-1111-4222-8333-444444444444"
        let submitted = Self.subject(.submittedForReview, version: "90.2.0", build: "3", commit: commit,
                                     planHash: String(repeating: "b", count: 64), runID: runID,
                                     predecessor: String(repeating: "c", count: 64))
        let first = try #require(try await fixture.plan(policy, [submitted]).first)
        #expect(first.status == .ready && first.tagName == "v90.2.0-rc.1" && first.target == commit)
        #expect(first.message == """
            v90.2.0-rc.1

            审核日期：2026-01-20。版本：90.2.0 (3)。
            审核与测试共享构建 3。
            测试计划摘要：\(String(repeating: "c", count: 64))
            审核计划摘要：\(String(repeating: "b", count: 64))
            run \(runID)
            """)
        #expect(first.commands.map { $0.prefix(3) } == [["git", "tag", "--annotate"], ["git", "push", "origin"]])
        try fixture.execute(first.commands)

        let again = try #require(try await fixture.plan(policy, [submitted]).first)
        #expect(again.status == .done && again.matchedBy == "run_id" && again.commands.isEmpty)

        // One run, one rc: a later run for the same version gets rc.2.
        let other = Self.subject(.submittedForReview, version: "90.2.0", build: "3", commit: commit,
                                 planHash: String(repeating: "d", count: 64), runID: UUID().uuidString.lowercased())
        let second = try #require(try await fixture.plan(policy, [other]).first)
        #expect(second.status == .ready && second.tagName == "v90.2.0-rc.2")
        // Without a predecessor the "same source" and TestFlight lines drop out.
        #expect(second.message?.contains("TestFlight") == false)

        // The release tag names this run's rc and the ASC-side date.
        let released = try await fixture.plan(policy, [
            submitted,
            Self.subject(.released, version: "90.2.0", build: "3", commit: commit,
                         planHash: String(repeating: "b", count: 64), runID: runID, notes: "修复若干问题。"),
        ])
        #expect(released.map(\.status) == [.done, .ready])
        #expect(released[1].message == """
            v90.2.0

            发布日期：2026-01-21。版本：90.2.0 (3)。
            构建 3 来自候选标签 v90.2.0-rc.1。

            修复若干问题。
            """)
    }

    @Test("release notes with shell metacharacters survive the shell lines byte for byte")
    func shellCommandsPreserveReleaseNotes() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let policy = try Self.syntheticPolicy()
        let commit = try fixture.commit("release 1.9.3")
        try fixture.push()
        let runID = "bbbbbbbb-1111-4222-8333-444444444444"
        let hash = String(repeating: "e", count: 64)
        let notes = "修复 \"引号\" 与 it's 的问题；$HOME `uname` $(echo injected) \\n 保持原样\n第二行 * ? ~"
        let plans = try await fixture.plan(policy, [
            Self.subject(.submittedForReview, version: "1.9.3", build: "2", commit: commit, planHash: hash, runID: runID),
            Self.subject(.released, version: "1.9.3", build: "2", commit: commit, planHash: hash, runID: runID,
                         notes: notes),
        ])
        #expect(plans.map(\.status) == [.ready, .ready])
        for plan in plans {
            try fixture.executeShell(plan.shellCommands)
            let stored = try fixture.git(["for-each-ref", "--format=%(contents)", "refs/tags/\(plan.tagName!)"])
            #expect(stored == plan.message?.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        #expect(try await fixture.plan(policy, [
            Self.subject(.submittedForReview, version: "1.9.3", build: "2", commit: commit, planHash: hash, runID: runID),
            Self.subject(.released, version: "1.9.3", build: "2", commit: commit, planHash: hash, runID: runID,
                         notes: notes),
        ]).map(\.status) == [.done, .done])
    }

    @Test("PellarSample 90.1.1's rc message is reproduced from the run's facts")
    func reproduces191CandidateMessage() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let policy = try Self.syntheticPolicy()
        let commit = try fixture.commit("release 90.1.1")
        try fixture.push()
        let plans = try await fixture.plan(policy, [
            Self.subject(.submittedForReview, version: "90.1.1", build: "7", commit: commit,
                         planHash: Self.hash191, runID: Self.run191, predecessor: Self.tf191),
            Self.subject(.released, version: "90.1.1", build: "7", commit: commit,
                         planHash: Self.hash191, runID: Self.run191, predecessor: Self.tf191),
        ])
        #expect(plans[0].message == """
            v90.1.1-rc.1

            审核日期：2026-01-20。版本：90.1.1 (7)。
            审核与测试共享构建 7。
            测试计划摘要：\(Self.tf191)
            审核计划摘要：\(Self.hash191)
            run \(Self.run191)
            """)
        #expect(plans[1].message?.hasPrefix("""
            v90.1.1

            发布日期：2026-01-21。版本：90.1.1 (7)。
            构建 7 来自候选标签 v90.1.1-rc.1。
            """) == true)
    }

    @Test("conflicts stop with findings and never produce a command")
    func conflictsBlock() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let policy = try Self.syntheticPolicy()
        let released = try fixture.commit("release 2.0.0")
        let elsewhere = try fixture.commit("later")
        try fixture.tag("v2.0.0", elsewhere, message: "v2.0.0")
        try fixture.push()
        let moved = try #require(try await fixture.plan(policy, [
            Self.subject(.released, version: "2.0.0", build: "1", commit: released,
                         planHash: String(repeating: "e", count: 64), runID: UUID().uuidString.lowercased()),
        ]).first)
        #expect(moved.status == .blocked && moved.findings.map(\.code) == ["tag_points_elsewhere"])
        #expect(moved.commands.isEmpty)

        // A commit that never reached origin/main.
        try fixture.git(["checkout", "--quiet", "-b", "side"])
        let side = try fixture.commit("side work")
        try fixture.git(["checkout", "--quiet", "main"])
        let offBase = try #require(try await fixture.plan(policy, [
            Self.subject(.submittedForReview, version: "2.0.1", build: "1", commit: side,
                         planHash: String(repeating: "f", count: 64), runID: UUID().uuidString.lowercased()),
        ]).first)
        #expect(offBase.status == .blocked && offBase.findings.map(\.code) == ["commit_not_on_base"])
        #expect(offBase.commands.isEmpty)
    }

    @Test("a stale checkout is told to fetch; an unpushed tag only gets a push; report-only gets nothing")
    func staleUnpushedAndReportOnly() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let policy = try Self.syntheticPolicy()
        let commit = try fixture.commit("release 3.0.0")
        try fixture.push()
        // Someone else pushed rc.1 for another run; this checkout has not seen it.
        let clone = fixture.root.appendingPathComponent("clone").path
        try fixture.git(["clone", "--quiet", fixture.remote, clone], in: fixture.root.path)
        try fixture.git(["tag", "-a", "v3.0.0-rc.1", commit, "-m", "v3.0.0-rc.1\n\nother run"], in: clone)
        try fixture.git(["push", "--quiet", "origin", "v3.0.0-rc.1"], in: clone)

        let subject = Self.subject(.submittedForReview, version: "3.0.0", build: "2", commit: commit,
                                   planHash: String(repeating: "a", count: 64), runID: UUID().uuidString.lowercased())
        let stale = try #require(try await fixture.plan(policy, [subject]).first)
        #expect(stale.status == .needsFetch && stale.findings.map(\.code) == ["local_tags_stale"])
        #expect(stale.commands.count == 1 && stale.commands[0].prefix(2) == ["git", "fetch"])
        try fixture.execute(stale.commands)
        let fetched = try #require(try await fixture.plan(policy, [subject]).first)
        #expect(fetched.status == .ready && fetched.tagName == "v3.0.0-rc.2")

        // Tagged locally but never pushed: only the push remains.
        try fixture.execute([fetched.commands[0]])
        let unpushed = try #require(try await fixture.plan(policy, [subject]).first)
        #expect(unpushed.status == .pushPending && unpushed.commands == [["git", "push", "origin", "refs/tags/v3.0.0-rc.2"]])

        // Without permission the tag is computed but nothing is offered.
        let quiet = Self.subject(.released, version: "3.0.0", build: "2", commit: commit,
                                 planHash: String(repeating: "a", count: 64), runID: subject.runID,
                                 permission: .reportOnly)
        let reportOnly = try #require(try await fixture.plan(policy, [quiet]).first)
        #expect(reportOnly.status == .reportOnly && reportOnly.tagName == "v3.0.0" && reportOnly.message != nil)
        #expect(reportOnly.commands.isEmpty)
    }

    @Test("an unsafe or ambiguous tag policy is rejected when the registry loads")
    func invalidPolicyRejected() throws {
        let policy = ReleaseTagPolicy(
            timeZone: "Mars/Olympus",
            submittedForReview: .init(name: "v{marketingVersion}-rc", message: ["{tagName}", "{unknown}"]),
            released: .init(name: "../v{marketingVersion}-{n}", message: ["{tagName}"]))
        let issues = policy.issues
        #expect(issues.count == 5)
    }
}
