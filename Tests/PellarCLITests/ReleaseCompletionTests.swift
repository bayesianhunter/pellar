import Foundation
import Testing
@testable import PellarCore
import PellarExecution
@testable import PellarCLI

@Suite("Milestone release completion")
struct ReleaseCompletionTests {
    static func task(permission: ReleaseFollowUpPolicy.Permission = .act,
                     repository: RepositoryIdentity = try! RepositoryIdentity(host: "github.com", path: "example/sample")) -> ReleaseAgentTask {
        .init(kind: "release_milestone", milestone: .released, channel: "app-store", project: "sample", repository: repository, rules: nil,
              app: .init(id: "123", bundleIdentifier: "com.example.sample"), marketingVersion: "99.0", build: "1",
              sourceCommit: ReleaseTagSafetyTests.commit, planHash: ReleaseTagSafetyTests.hash, runID: ReleaseTagSafetyTests.runB,
              promotion: nil, occurredAt: "2026-01-01T00:00:00Z", appleTimestamp: nil, appleTimestampSource: "not_exposed_by_asc",
              releaseAuthority: "pellar_release_grant", followUp: .init(permission: permission, reason: "project_policy", tagPolicy: true), stepID: "release", eventSequence: 1)
    }
    @Test("a GitLab repository cannot generate GitHub Release commands")
    func nonGitHubReleaseIsBlocked() throws {
        let task = Self.task(repository: try RepositoryIdentity(host: "gitlab.example.com", path: "group/mobile/app"))
        let result = GitHubReleasePlanner.plan(task: task, policy: .init(githubRelease: .publish), tag: try Self.tag(), releases: [])
        #expect(result.status == "blocked" && result.commands.isEmpty)
        let disabled = GitHubReleasePlanner.plan(task: task, policy: .init(githubRelease: .disabled), tag: try Self.tag(), releases: [])
        #expect(disabled.status == "not_applicable" && disabled.commands.isEmpty)
    }
    static func tag(done: Bool = true) throws -> ReleaseTagMilestonePlan {
        let local = ReleaseTagSafetyTests.tag("v99.0", "v99.0")
        return try #require(ReleaseTagPlanner.plan(subjects: [ReleaseTagSafetyTests.subject(.released)],
            policy: ReleaseTagSafetyTests.policy,
            facts: ReleaseTagSafetyTests.facts(done ? [local] : [], done ? [ReleaseTagSafetyTests.remote(local)] : [])).first)
    }
    static func release(draft: Bool = true, digest: String? = nil, asset: Bool = false) throws -> GitHubReleaseFacts {
        let assets: [[String: Any]] = asset ? [["name": "sample.zip", "size": 3, "state": "uploaded", "digest": digest as Any? ?? NSNull()]] : []
        return try JSONDecoder().decode(GitHubReleaseFacts.self, from: JSONSerialization.data(withJSONObject:
            ["tag_name": "v99.0", "draft": draft, "prerelease": false, "html_url": "https://github.com/example/sample/releases/tag/v99.0", "assets": assets]))
    }

    @Test("an owner's approval makes a report-only outside release taggable for that run only")
    func ownerApprovalUnlocksTagCommands() throws {
        let base = Self.task(permission: .reportOnly)
        let outside = base.replacingFollowUp(.init(permission: .reportOnly, reason: "released_outside_pellar", tagPolicy: true))
        func tagPlan(_ task: ReleaseAgentTask) throws -> ReleaseTagMilestonePlan {
            try #require(ReleaseTagPlanner.plan(
                subjects: [ReleaseTagSafetyTests.subject(task.milestone, permission: task.followUp.permission)],
                policy: ReleaseTagSafetyTests.policy, facts: ReleaseTagSafetyTests.facts([], [])).first)
        }
        #expect(try tagPlan(outside).status == .reportOnly && tagPlan(outside).commands.isEmpty)
        let approved = try #require(ReleaseAgentTasks.approvedByOwner([outside], milestones: [.released]).first)
        #expect(approved.followUp.permission == .act && approved.followUp.reason == "owner_approved")
        #expect(try tagPlan(approved).status == .ready && !tagPlan(approved).commands.isEmpty)
        #expect(ReleaseAgentTasks.approvedByOwner([outside], milestones: [.submittedForReview]) == [outside])
    }

    @Test("a release tag never cites a review-candidate tag that is only reported")
    func reportOnlyCandidateIsNotCited() throws {
        let policy = ReleaseTagPolicy(
            submittedForReview: .init(name: "v{marketingVersion}-rc.{n}", message: ["{tagName}", "run {runID}"]),
            released: .init(name: "v{marketingVersion}", message: ["{tagName}", "", "same source as {rcTagName}"]))
        func released(_ permission: ReleaseFollowUpPolicy.Permission) throws -> String? {
            let plans = ReleaseTagPlanner.plan(
                subjects: [ReleaseTagSafetyTests.subject(.submittedForReview, permission: permission),
                           ReleaseTagSafetyTests.subject(.released, permission: .act)],
                policy: policy, facts: ReleaseTagSafetyTests.facts([], []))
            return try #require(plans.last).message
        }
        #expect(try released(.act)?.contains("same source as v99.0-rc") == true)
        #expect(try released(.reportOnly)?.contains("same source as") == false)
    }

    @Test("unconfigured, disabled and unobserved are distinct; no writes are offered")
    func policyAndObservation() throws {
        let tag = try Self.tag(), task = Self.task()
        let missing = GitHubReleasePlanner.plan(task: task, policy: nil, tag: tag, releases: [])
        #expect(missing.status == "needs_decision" && missing.needsDecision && missing.commands.isEmpty)
        let disabled = GitHubReleasePlanner.plan(task: task, policy: .init(githubRelease: .disabled), tag: tag, releases: nil)
        #expect(disabled.status == "not_applicable" && !disabled.needsDecision)
        let unknown = GitHubReleasePlanner.plan(task: task, policy: .init(githubRelease: .publish), tag: tag, releases: nil)
        #expect(unknown.status == "unknown" && unknown.commands.isEmpty && !unknown.needsDecision)
        let wait = GitHubReleasePlanner.plan(task: task, policy: .init(githubRelease: .publish), tag: try Self.tag(done: false), releases: [])
        #expect(wait.status == "waiting_for_tag" && wait.commands.isEmpty)
    }

    @Test("publication converges through draft, assets and publish, then no-ops")
    func phasesConverge() throws {
        let tag = try Self.tag(), task = Self.task(), hash = String(repeating: "a", count: 64)
        let asset = GitHubReleasePlanner.LocalAsset(path: "/tmp/sample.zip", name: "sample.zip", size: 3, sha256: hash)
        let policy = ReleaseCompletionPolicy(githubRelease: .publish, assets: ["dist/sample.zip"])
        let created = GitHubReleasePlanner.plan(task: task, policy: policy, tag: tag, releases: [], assets: [asset])
        #expect(created.status == "ready" && !created.needsDecision)
        #expect(created.commands.count == 1 && created.commands[0].contains("--verify-tag") && created.commands[0].contains("--draft"))
        let upload = GitHubReleasePlanner.plan(task: task, policy: policy, tag: tag, releases: [try Self.release()], assets: [asset])
        #expect(upload.commands == [["gh", "release", "upload", "v99.0", "--repo", "github.com/example/sample", "--", "/tmp/sample.zip"]])
        #expect(!upload.commands[0].contains("--clobber"))
        let publish = GitHubReleasePlanner.plan(task: task, policy: policy, tag: tag,
            releases: [try Self.release(digest: "sha256:" + hash, asset: true)], assets: [asset])
        #expect(publish.commands.count == 1 && publish.commands[0].contains("--draft=false"))
        let done = GitHubReleasePlanner.plan(task: task, policy: policy, tag: tag,
            releases: [try Self.release(draft: false, digest: "sha256:" + hash, asset: true)], assets: [asset])
        #expect(done.status == "done" && done.commands.isEmpty && !done.needsDecision)
    }

    @Test("draft policy stops at a verified draft and report-only never emits writes")
    func draftAndPermission() throws {
        let draft = GitHubReleasePlanner.plan(task: Self.task(), policy: .init(githubRelease: .draft), tag: try Self.tag(), releases: [try Self.release()])
        #expect(draft.status == "done" && draft.commands.isEmpty)
        let restricted = GitHubReleasePlanner.plan(task: Self.task(permission: .reportOnly), policy: .init(githubRelease: .publish), tag: try Self.tag(), releases: [])
        #expect(restricted.status == "report_only" && restricted.needsDecision && restricted.commands.isEmpty)
    }

    @Test("missing material, conflicting assets and missing checksum evidence block publication")
    func conflictsBlock() throws {
        let policy = ReleaseCompletionPolicy(githubRelease: .publish, assets: ["dist/sample.zip"])
        let asset = GitHubReleasePlanner.LocalAsset(path: "/tmp/sample.zip", name: "sample.zip", size: 3, sha256: String(repeating: "a", count: 64))
        for release in [try Self.release(asset: true), try Self.release(draft: false)] {
            let item = GitHubReleasePlanner.plan(task: Self.task(), policy: policy, tag: try Self.tag(), releases: [release], assets: [asset])
            #expect(item.status == "blocked" && item.needsDecision && item.commands.isEmpty)
        }
        let absent = GitHubReleasePlanner.plan(task: Self.task(), policy: policy, tag: try Self.tag(), releases: [])
        #expect(absent.status == "blocked" && absent.commands.isEmpty)
    }

    @Test("completion material stays within the checkout, including symlink parents")
    func materialSafety() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let checkout = root.appendingPathComponent("checkout"), outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("abc".utf8).write(to: outside.appendingPathComponent("sample.zip"))
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("link"), withDestinationURL: outside)
        #expect(throws: OpsError.self) { _ = try ReleaseCompletionCheck.file("link/sample.zip", checkout: checkout.path, version: "1", build: "1") }
        for path in ["../outside/sample.zip", "/tmp/sample.zip", "a//b", "a#label", "a/{unknown}", "-file"] {
            #expect(!ReleaseCompletionPolicy(githubRelease: .publish, assets: [path]).issues.isEmpty)
        }
    }

    @Test("generated command shell forms preserve free text arguments")
    func shellSafety() throws {
        let item = GitHubReleasePlanner.plan(task: Self.task(), policy: .init(githubRelease: .draft, notesFile: "notes.txt"),
            tag: try Self.tag(), releases: [], notesPath: "/tmp/notes it's $(echo bad).txt", notesText: "Notes")
        #expect(item.shellCommands[0].contains("'\\''"))
        #expect(item.commands[0].last == "/tmp/notes it's $(echo bad).txt")
    }
}

@Suite("Archive build selection")
struct SourceVersionTests {
    static func identity(build: String?) -> XcodeIdentity {
        .init(productName: "Sample", teamID: "TEAM123456", marketingVersion: "1.2.0", bundleIdentifier: "com.example.sample", buildNumber: build)
    }
    @Test("new archives use the ASC build independent of the checked-in build", arguments: ["1", "12", "14"])
    func repeatedTestFlight(build: String) {
        let plan = SourceVersionCheck.proposal(identity: Self.identity(build: build), nextBuild: "12")
        #expect(plan["marketingVersion"] == "1.2.0" && plan["build"] == "12")
        #expect(plan["sourceBuild"] == .string(build) && plan["sourceUpdateRequired"] == false)
    }

    @Test("an explicit marketing version change still requires a source update")
    func explicitVersion() throws {
        let data = SourceVersionCheck.proposal(identity: Self.identity(build: "12"), nextBuild: "1", marketingVersion: "1.3.0")
        #expect(data["marketingVersionChanged"] == true && data["sourceUpdateRequired"] == true && data["build"] == "1")
        #expect(throws: OpsError.self) { _ = try PlanScaffoldSupport.nextBuildNumber(fromRemoteVersions: [String(Int.max)]) }
    }
}

private actor CompletionReadSpy: CommandRunning {
    let output: String
    let success: Bool
    private(set) var commands: [CommandSpec] = []
    init(_ output: String, success: Bool = true) { self.output = output; self.success = success }
    func run(_ spec: CommandSpec) async -> CommandResult {
        commands.append(spec)
        if output.utf8.count > spec.outputLimitBytes || output.split(separator: "\n").contains(where: { $0.utf8.count > spec.lineLimitBytes }) {
            return .init(durationMilliseconds: 1, terminationReason: .outputLimitExceeded)
        }
        return .init(standardOutput: output, exitCode: success ? 0 : 1, durationMilliseconds: 1, terminationReason: .exited)
    }
}

extension ReleaseCompletionTests {
    @Test("GitHub observation is GET-only and failed or malformed reads never imply absence")
    func githubReadBoundaries() async throws {
        for (output, success, empty) in [("", true, true), ("", false, false), ("{}", true, false)] {
            let runner = CompletionReadSpy(output, success: success)
            let facts = await ReleaseCompletionCheck(runner: runner, checkout: "/tmp").releases(repository: try! RepositoryIdentity(host: "github.com", path: "example/sample"), tagName: "v99.0")
            #expect((facts == []) == empty)
            let spec = try #require(await runner.commands.first)
            #expect(spec.arguments.contains("GET") && spec.arguments.contains("--paginate") && spec.arguments.contains("--jq") && !spec.arguments.contains("--slurp"))
            #expect(!spec.arguments.contains("release") && !spec.arguments.contains("POST"))
        }
    }

    @Test("draft notes synchronize before publishing while public notes require a decision")
    func notesAreVerified() throws {
        let policy = ReleaseCompletionPolicy(githubRelease: .publish, notesFile: "notes.md")
        let draft = GitHubReleasePlanner.plan(task: Self.task(), policy: policy, tag: try Self.tag(),
            releases: [try Self.release()], notesPath: "/tmp/notes.md", notesText: "Expected notes")
        #expect(draft.status == "ready" && draft.commands[0].contains("--notes-file"))
        #expect(!draft.commands[0].contains("--draft=false"))
        let published = GitHubReleasePlanner.plan(task: Self.task(), policy: policy, tag: try Self.tag(),
            releases: [try Self.release(draft: false)], notesPath: "/tmp/notes.md", notesText: "Expected notes")
        #expect(published.status == "blocked" && published.commands.isEmpty)
    }
}

extension SourceVersionTests {
    @Test("source marketing version gates a pending archive, not an already archived legacy run")
    func legacyArchivedRunCanResume() throws {
        let plan = try ReviewLoginSetupTests.plan(demoAccount: false)
        let archive = try #require(plan.steps.first { $0.kind == .archive })
        let started = try ReleaseJournalEvent.make(sequence: 0, runID: ReleaseTagSafetyTests.runB,
            planHash: plan.planHash, occurredAt: Date(), kind: .runStarted)
        let pending = try ReleaseJournal(events: [started])
        #expect(SourceVersionCheck.hasPendingArchive(plan: plan, journal: pending))
        let observed = try ReleaseJournalEvent.make(sequence: 1, runID: started.runID, planHash: plan.planHash,
            occurredAt: Date(), kind: .stepObserved, stepID: archive.id, previousEventHash: started.eventHash)
        #expect(SourceVersionCheck.hasPendingArchive(plan: plan, journal: try ReleaseJournal(events: [started, observed])))
        let succeeded = try ReleaseJournalEvent.make(sequence: 1, runID: started.runID, planHash: plan.planHash,
            occurredAt: Date(), kind: .stepSucceeded, stepID: archive.id, previousEventHash: started.eventHash)
        #expect(!SourceVersionCheck.hasPendingArchive(plan: plan, journal: try ReleaseJournal(events: [started, succeeded])))
    }
}


extension ReleaseCompletionTests {
    @Test("long release notes remain observable without returning unrelated release bodies")
    func longReleaseNotesAreObservable() async throws {
        let body = String(repeating: "line of release notes\n", count: 8_000)
        let object: [String: Any] = ["tag_name": "v99.0", "draft": true, "prerelease": false,
            "html_url": "https://github.com/example/sample/releases/tag/v99.0", "assets": [], "body": body]
        let output = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        #expect(output.utf8.count > 65_536)
        let runner = CompletionReadSpy(output)
        let releases = await ReleaseCompletionCheck(runner: runner, checkout: "/tmp")
            .releases(repository: try! RepositoryIdentity(host: "github.com", path: "example/sample"), tagName: "v99.0")
        #expect(releases?.first?.body == body)
        let spec = try #require(await runner.commands.first)
        let filter = try #require(spec.arguments.last)
        #expect(filter.contains("select(.tag_name == \"v99.0\")"))
        #expect(spec.lineLimitBytes >= 6 * 1_048_576 && spec.outputLimitBytes >= spec.lineLimitBytes)
    }
}

extension SourceVersionTests {
    @Test("embedded marketing versions must match while archive build settings override source builds")
    func embeddedTargetVersionsMustMatch() throws {
        func probe(extensionBuild: String?, extensionVersion: String? = "1.2.0") throws -> XcodeIdentity {
            var extensionSettings: [String: String] = ["WRAPPER_EXTENSION": "appex", "PRODUCT_BUNDLE_IDENTIFIER": "com.example.sample.widget"]
            extensionSettings["CURRENT_PROJECT_VERSION"] = extensionBuild
            extensionSettings["MARKETING_VERSION"] = extensionVersion
            let entries: [[String: Any]] = [
                ["target": "Sample", "buildSettings": ["WRAPPER_EXTENSION": "app", "PRODUCT_NAME": "Sample",
                    "DEVELOPMENT_TEAM": "TEAM123456", "MARKETING_VERSION": "1.2.0", "CURRENT_PROJECT_VERSION": "14",
                    "PRODUCT_BUNDLE_IDENTIFIER": "com.example.sample"]],
                ["target": "Widget", "buildSettings": extensionSettings],
                ["target": "Dependency", "buildSettings": ["WRAPPER_EXTENSION": "framework", "CURRENT_PROJECT_VERSION": "1"]],
            ]
            return try XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: String(decoding:
                JSONSerialization.data(withJSONObject: entries), as: UTF8.self))
        }
        for (build, version) in [("13", "1.2.0"), (nil, "1.2.0"), ("14", nil), ("14", "1.1.0")] as [(String?, String?)] {
            let identity = try probe(extensionBuild: build, extensionVersion: version)
            let proposal = SourceVersionCheck.proposal(identity: identity, nextBuild: "12")
            let matches = version == "1.2.0"
            #expect(proposal["sourceUpdateRequired"] == .bool(!matches))
            #expect(proposal["build"] == "12")
            guard case .array(let targets)? = proposal["mismatchedTargets"] else { Issue.record("Expected target evidence"); continue }
            #expect(targets.count == (matches ? 0 : 1))
            if matches {
                try SourceVersionCheck.requireArchiveSource(identity, version: "1.2.0")
            } else {
                #expect(throws: OpsError.self) { try SourceVersionCheck.requireArchiveSource(identity, version: "1.2.0") }
            }
        }
    }

    @Test("prepare reports a source match only for the exact marketing version and build")
    func sourceVersionReport() {
        let release = ReleasePlan.ReleaseIdentity(marketingVersion: "1.2.0", build: "8")
        for (version, build, matches) in [("1.2.0", "8", true), ("1.2.0", "1", false),
                                           ("1.1.0", "8", false), ("1.2.0", nil, false)] {
            let identity = XcodeIdentity(productName: "Sample", teamID: "TEAM123456", marketingVersion: version,
                                         bundleIdentifier: "com.example.sample", buildNumber: build)
            #expect(ReleaseIntentCommand.sourceVersion(identity, release: release) == .object([
                "marketingVersion": .string(version), "build": build.map(JSONValue.string) ?? .null,
                "matchesRelease": .bool(matches),
            ]))
        }
    }

    @Test("archive preparation defers build-setting references and rejects fixed build numbers")
    func infoPlistBuildVersionReferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plist-build-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func probe(appPlist: [String: Any]?, extPlist: [String: Any]? = nil, generatePlist: String = "NO",
                   preprocess: String = "NO") throws -> XcodeIdentity {
            var appSettings: [String: Any] = ["WRAPPER_EXTENSION": "app", "PRODUCT_NAME": "Sample",
                "DEVELOPMENT_TEAM": "TEAM123456", "MARKETING_VERSION": "1.2.0", "CURRENT_PROJECT_VERSION": "1",
                "INFOPLIST_PREPROCESS": preprocess, "APP_BUILD": "1", "PRODUCT_BUNDLE_IDENTIFIER": "com.example.sample",
                "SRCROOT": root.path, "GENERATE_INFOPLIST_FILE": generatePlist]
            if let appPlist {
                try PropertyListSerialization.data(fromPropertyList: appPlist, format: .xml, options: 0)
                    .write(to: root.appendingPathComponent("App-Info.plist"))
                appSettings["INFOPLIST_FILE"] = "App-Info.plist"
            }
            var entries: [[String: Any]] = [["target": "Sample", "buildSettings": appSettings]]
            if let extPlist {
                try PropertyListSerialization.data(fromPropertyList: extPlist, format: .xml, options: 0)
                    .write(to: root.appendingPathComponent("Widget-Info.plist"))
                entries.append(["target": "Widget", "buildSettings": ["WRAPPER_EXTENSION": "appex",
                    "PRODUCT_BUNDLE_IDENTIFIER": "com.example.sample.widget", "MARKETING_VERSION": "1.2.0",
                    "CURRENT_PROJECT_VERSION": "1", "APP_BUILD": "1", "SRCROOT": root.path, "INFOPLIST_FILE": "Widget-Info.plist",
                    "GENERATE_INFOPLIST_FILE": generatePlist, "INFOPLIST_PREPROCESS": preprocess]])
            }
            return try XcodeBuildIdentityProbe.identity(fromShowBuildSettingsJSON: String(decoding:
                JSONSerialization.data(withJSONObject: entries), as: UTF8.self))
        }

        for valid in [
            try probe(appPlist: ["CFBundleVersion": "$(CURRENT_PROJECT_VERSION)"]),
            try probe(appPlist: ["CFBundleVersion": "${CURRENT_PROJECT_VERSION}"]),
            try probe(appPlist: ["CFBundleVersion": "$(APP_BUILD)"], extPlist: ["CFBundleVersion": "${APP_BUILD}"]),
            try probe(appPlist: ["CFBundleVersion": "APP_BUILD"], extPlist: ["CFBundleVersion": "WIDGET_BUILD"], preprocess: "YES"),
            try probe(appPlist: ["CFBundleVersion": "APP_BUILD"], preprocess: "true"),
            try probe(appPlist: ["CFBundleVersion": "APP_BUILD"], preprocess: "1"),
            try probe(appPlist: [:], generatePlist: "YES"),
            try probe(appPlist: nil, generatePlist: "YES"),
        ] {
            let proposal = SourceVersionCheck.proposal(identity: valid, nextBuild: "8")
            #expect(proposal["sourceBuild"] == "1" && proposal["build"] == "8")
            #expect(proposal["sourceUpdateRequired"] == false)
            #expect(proposal["buildVersionIssues"] == .array([]))
            try SourceVersionCheck.requireArchiveSource(valid, version: "1.2.0")
        }

        for invalid in [
            try probe(appPlist: ["CFBundleVersion": "APP_BUILD"], preprocess: "NO"),
            try probe(appPlist: ["CFBundleVersion": "1"]),
            try probe(appPlist: [:], generatePlist: "NO"),
            try probe(appPlist: ["CFBundleVersion": "$(CURRENT_PROJECT_VERSION)"], extPlist: ["CFBundleVersion": "1"]),
        ] {
            let proposal = SourceVersionCheck.proposal(identity: invalid, nextBuild: "8")
            #expect(proposal["status"] == "source_update_required")
            #expect(proposal["sourceUpdateRequired"] == true)
            guard case .array(let issues)? = proposal["buildVersionIssues"] else { Issue.record("Expected buildVersionIssues"); continue }
            #expect(issues.count == 1)
            let error = #expect(throws: OpsError.self) { try SourceVersionCheck.requireArchiveSource(invalid, version: "1.2.0") }
            #expect(error?.message.contains("$(CURRENT_PROJECT_VERSION)") == true)
        }
    }
}
