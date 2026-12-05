import PellarASC
@testable import PellarCLI
import PellarCore
import PellarExecution
import Foundation
import Testing

@Suite("Release tag safety boundaries")
struct ReleaseTagSafetyTests {
    static let commit = String(repeating: "a", count: 40)
    static let base = String(repeating: "b", count: 40)
    static let hash = String(repeating: "c", count: 64)
    static let runA = "11111111-1111-4111-8111-111111111111"
    static let runB = "22222222-2222-4222-8222-222222222222"
    static var policy: ReleaseTagPolicy {
        .init(submittedForReview: .init(name: "v{marketingVersion}-rc.{n}", message: ["{tagName}", "plan hash {planHash}", "run {runID}"]),
              released: .init(name: "v{marketingVersion}", message: ["{tagName}"]))
    }
    static func subject(_ milestone: ReleaseAgentTask.Milestone = .submittedForReview,
                        permission: ReleaseFollowUpPolicy.Permission = .act) -> ReleaseTagSubject {
        ReleaseTagPolicyTests.subject(milestone, version: "99.0", build: "1", commit: commit, planHash: hash, runID: runB, permission: permission)
    }
    static func tag(_ name: String, _ message: String) -> ReleaseTagRepositoryFacts.LocalTag {
        .init(name: name, objectID: String(repeating: "d", count: 40), target: commit, message: message)
    }
    static func remote(_ tag: ReleaseTagRepositoryFacts.LocalTag) -> ReleaseTagRepositoryFacts.RemoteTag {
        .init(name: tag.name, objectID: tag.objectID, target: tag.target)
    }
    static func facts(_ local: [ReleaseTagRepositoryFacts.LocalTag], _ remote: [ReleaseTagRepositoryFacts.RemoteTag], onBase: Bool = true, stale: Bool = false) -> ReleaseTagRepositoryFacts {
        .init(localTags: local, remoteTags: remote, commitPresent: true, localBaseHead: base,
              remoteBaseHead: stale ? String(repeating: "e", count: 40) : base, commitOnBase: onBase)
    }

    @Test("an explicit ASC_CONFIG_PATH does not read an unused lower-priority profile")
    func explicitConfigSkipsUnusedProfile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-credential-priority-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("local.json").path
        let missing = root.appendingPathComponent("missing.json").path
        let selected = root.appendingPathComponent("explicit.json").path
        let value = LocalConfiguration(profiles: ["default": .ascConfig(path: missing)], defaultProfile: "default", capabilityProfiles: [:], projects: ["app": .init(checkout: nil, profile: "default", keychainLocators: [])], registryDirectories: [])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: value.jsonValue), to: config)
        try JSONSerialization.data(withJSONObject: ["schemaVersion":"1.0.0","identity": ["kind": "team", "issuerID": "explicit-issuer", "keyID": "EXPLICIT01"], "privateKeyPath":root.appendingPathComponent("unused.p8").path]).write(to: URL(fileURLWithPath: selected))
        #expect(try ASCLocalProfile.load(name: "explicit", configPath: selected).identity.keyID == "EXPLICIT01")
        try ASCOverrides.$environment.withValue(["HOME": root.path, "PELLAR_CONFIG": config, "ASC_CONFIG_PATH": selected]) {
            let flags = try ASCCredentialOptions.parse([]).flags(project: "app")
            #expect(flags.localProfile == nil)
        }
    }

    @Test("a tag assigned to another run cannot use the legacy hash fallback")
    func explicitRunPreventsHashFallback() throws {
        let t = Self.tag("v99.0-rc.1", "plan hash \(Self.hash)\nrun \(Self.runA)")
        let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject()], policy: Self.policy, facts: Self.facts([t],[Self.remote(t)])).first)
        #expect(p.status == .ready && p.tagName == "v99.0-rc.2" && p.matchedBy == nil)
    }

    @Test("a maxed-out prerelease counter blocks without proposing a tag")
    func counterExhaustionBlocks() throws {
        let existing = Self.tag("v99.0-rc.\(Int.max)", "run \(Self.runA)")
        let plan = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject()], policy: Self.policy,
            facts: Self.facts([existing], [Self.remote(existing)])).first)
        #expect(plan.status == .blocked)
        #expect(plan.findings.map(\.code) == ["tag_counter_exhausted"])
        #expect(plan.commands.isEmpty)
    }

    @Test("a local unpushed tag must prove base ancestry")
    func offBaseExistingTagBlocksPush() throws {
        let t = Self.tag("v99.0", "v99.0")
        let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(.released)], policy: Self.policy, facts: Self.facts([t],[],onBase:false)).first)
        #expect(p.status == .blocked && p.commands.isEmpty)
        #expect(p.findings.map(\.code) == ["commit_not_on_base"])
    }

    @Test("a remote-only final tag requires fetching before allocating another candidate")
    func remoteOnlyFinalPreventsRC2() throws {
        let old = Self.tag("v99.0-rc.1", "legacy plan hash \(String(repeating: "f",count:64))")
        let final = Self.tag("v99.0", "v99.0")
        let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject()], policy: Self.policy, facts: Self.facts([old],[Self.remote(old),Self.remote(final)])).first)
        #expect(p.status == .needsFetch && p.tagName == nil)
        #expect(p.commands.count == 1 && p.commands[0].prefix(2) == ["git", "fetch"])
    }

    @Test("report-only never offers fetch commands for stale refs")
    func reportOnlySuppressesFetch() throws {
        let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(.released,permission:.reportOnly)], policy: Self.policy, facts: Self.facts([],[],stale:true)).first)
        #expect(p.status == .reportOnly && p.commands.isEmpty)
        #expect(p.findings.map(\.code) == ["base_ref_stale"])
    }

    @Test("a marker-free template still emits an idempotent candidate")
    func markerFreePolicyIsIdempotent() throws {
        let policy = ReleaseTagPolicy(submittedForReview: .init(name: "v{marketingVersion}-rc.{n}", message:["{tagName}"]), released:nil)
        #expect(policy.issues.isEmpty)
        let first = try #require(ReleaseTagPlanner.plan(subjects:[Self.subject()],policy:policy,facts:Self.facts([],[])).first)
        let t = Self.tag(try #require(first.tagName), try #require(first.message))
        let second = try #require(ReleaseTagPlanner.plan(subjects:[Self.subject()],policy:policy,facts:Self.facts([t],[Self.remote(t)])).first)
        #expect(first.message == "v99.0-rc.1\nrun \(Self.runB)")
        #expect(first.tagName == "v99.0-rc.1" && second.status == .done && second.tagName == first.tagName)
    }
}

private actor ReadOnlyTagGitSpy: CommandRunning {
    private(set) var argv: [[String]] = []
    func run(_ spec: CommandSpec) async -> CommandResult {
        let args = Array(spec.arguments.dropFirst(3))
        argv.append(args)
        let output: String
        switch args.first {
        case "remote": output = "git@github.com:example/app.git\n"
        case "rev-parse": output = ReleaseTagSafetyTests.base + "\n"
        case "ls-remote": output = ReleaseTagSafetyTests.base + "\trefs/heads/main\n"
        default: output = ""
        }
        return CommandResult(standardOutput: output, exitCode: 0, durationMilliseconds: 1, terminationReason: .exited)
    }
}

extension ReleaseTagSafetyTests {
    @Test("hash-only candidates do not identify a Pellar run")
    func hashOnlyDoesNotMatch() throws {
        let t = Self.tag("v99.0-rc.1", "plan hash \(Self.hash)")
        let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject()], policy: Self.policy,
                                                 facts: Self.facts([t], [Self.remote(t)])).first)
        #expect(p.status != .done && p.matchedBy != "plan_hash")
    }

    @Test("a conditionally dropped identity line is restored for new candidates")
    func droppedMarkerIsRestored() throws {
        let policy = ReleaseTagPolicy(submittedForReview: .init(name: "v{marketingVersion}-rc.{n}",
            message: ["{tagName}", "run {runID} {predecessorRunID}"]), released: nil)
        let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject()], policy: policy,
                                                 facts: Self.facts([], [])).first)
        #expect(p.message == "v99.0-rc.1\nrun \(Self.runB)")
    }

    @Test("existing local tags require fresh base facts, with commands only under act permission",
           arguments: [ReleaseFollowUpPolicy.Permission.act, .reportOnly])
    func existingTagRequiresFreshBase(permission: ReleaseFollowUpPolicy.Permission) throws {
        let tag = Self.tag("v99.0", "v99.0")
        let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(.released, permission: permission)],
            policy: Self.policy, facts: Self.facts([tag], [], stale: true)).first)
        #expect(p.status == (permission == .act ? .needsFetch : .reportOnly))
        #expect(p.findings.map(\.code) == ["base_ref_stale"])
        #expect(permission == .act ? p.commands.count == 1 : p.commands.isEmpty)
    }

    @Test("remote final-tag conflicts block and report-only never offers its fetch", arguments: [true, false])
    func remoteFinalBoundary(sameTarget: Bool) throws {
        let remote = ReleaseTagRepositoryFacts.RemoteTag(name: "v99.0", objectID: Self.base,
            target: sameTarget ? Self.commit : Self.base)
        let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(permission: .reportOnly)],
            policy: Self.policy, facts: Self.facts([], [remote])).first)
        #expect(p.status == (sameTarget ? .reportOnly : .blocked))
        #expect(p.commands.isEmpty && p.tagName == nil)
    }

    @Test("a local final tag cannot complete a candidate unless the remote object agrees")
    func localFinalRequiresRemoteVerification() throws {
        let final = Self.tag("v99.0", "v99.0")
        for remote in [[], [Self.remote(final)], [.init(name: final.name, objectID: Self.base, target: final.target)]] {
            let p = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject()], policy: Self.policy,
                facts: Self.facts([final], remote)).first)
            #expect(p.status == (remote == [Self.remote(final)] ? .done : .blocked))
            #expect(p.commands.isEmpty)
        }
    }

    @Test("complete flags or environment skip unused profiles; partial credentials still need them")
    func completeCredentialsSkipUnusedProfile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-priority-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("config.json").path
        let configuration = LocalConfiguration(profiles: ["default": .ascConfig(path: root.appendingPathComponent("missing.json").path)],
            defaultProfile: nil, capabilityProfiles: [:], projects: ["app": .init(checkout: nil, profile: "default", keychainLocators: [])],
            registryDirectories: [])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: configuration.jsonValue), to: path)
        let env = ["HOME": root.path, "PELLAR_CONFIG": path]
        try ASCOverrides.$environment.withValue(env) {
            let options = try ASCCredentialOptions.parse(["--issuer-id", "issuer", "--key-id", "KEY",
                                                        "--private-key", root.appendingPathComponent("unused.p8").path])
            let flags = try options.flags(project: "app")
            #expect(flags.localProfile == nil)
            #expect(throws: OpsError.self) { _ = try ASCCredentialOptions.parse(["--issuer-id", "issuer"]).flags(project: "app") }
        }
        try ASCOverrides.$environment.withValue(env.merging(["ASC_ISSUER_ID": "issuer", "ASC_KEY_ID": "KEY",
            "ASC_PRIVATE_KEY_PATH": root.appendingPathComponent("unused.p8").path]) { _, right in right }) {
            let flags = try ASCCredentialOptions.parse([]).flags(project: "app")
            #expect(flags.localProfile == nil)
        }
    }

    @Test("the facts reader dispatches only the documented read-only git commands")
    func readerOnlyRunsReadCommands() async throws {
        let spy = ReadOnlyTagGitSpy()
        let reader = GitTagFactsReader(runner: spy, directory: "/private/tmp")
        _ = try await reader.remoteURL("origin")
        let facts = try await reader.read(policy: Self.policy, globs: ["v99.0-rc.*","v99.0"],sourceCommit: Self.commit)
        let commands = await spy.argv
        #expect(commands.count == 6 && facts.commitOnBase == true)
        #expect(commands.allSatisfy { ["remote","for-each-ref","cat-file","rev-parse","merge-base","ls-remote"].contains($0.first ?? "") })
        #expect(commands.allSatisfy { !$0.contains("fetch") && !$0.contains("tag") && !$0.contains("push") })
    }
}

extension ReleaseTagSafetyTests {
    @Test("a synthetic Pellar template preserves its explicit run marker and release message")
    func declaredTemplateBytesRemainStable() throws {
        let policy = try ReleaseTagPolicyTests.syntheticPolicy()
        let subject = ReleaseTagPolicyTests.subject(.submittedForReview, version: "90.1.1", build: "7",
            commit: Self.commit, planHash: ReleaseTagPolicyTests.hash191, runID: ReleaseTagPolicyTests.run191,
            predecessor: ReleaseTagPolicyTests.tf191)
        let plans = ReleaseTagPlanner.plan(subjects: [subject,
            ReleaseTagPolicyTests.subject(.released, version: "90.1.1", build: "7", commit: Self.commit,
                planHash: ReleaseTagPolicyTests.hash191, runID: ReleaseTagPolicyTests.run191)],
            policy: policy, facts: Self.facts([], []))
        #expect(plans[0].message == """
            v90.1.1-rc.1

            审核日期：2026-01-20。版本：90.1.1 (7)。
            审核与测试共享构建 7。
            测试计划摘要：\(ReleaseTagPolicyTests.tf191)
            审核计划摘要：\(ReleaseTagPolicyTests.hash191)
            run \(ReleaseTagPolicyTests.run191)
            """)
        #expect(plans[1].message?.hasPrefix("""
            v90.1.1

            发布日期：2026-01-21。版本：90.1.1 (7)。
            构建 7 来自候选标签 v90.1.1-rc.1。
            """) == true)
    }
}

extension ReleaseTagSafetyTests {
    @Test("candidate templates reject another run marker instead of appending a second identity",
           arguments: [false, true], [ReleaseFollowUpPolicy.Permission.act, .reportOnly])
    func conflictingTemplateMarkersAreRejected(includesOwnMarker: Bool, permission: ReleaseFollowUpPolicy.Permission) throws {
        var message = ["{tagName}", "run \(Self.runA)"]
        if includesOwnMarker { message.append("run {runID}") }
        let policy = ReleaseTagPolicy(submittedForReview: .init(name: "v{marketingVersion}-rc.{n}", message: message), released: nil)
        #expect(policy.issues.isEmpty)
        let result = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(permission: permission)],
            policy: policy, facts: Self.facts([], [])).first)
        #expect(result.status == .blocked && result.commands.isEmpty)
        #expect(result.findings.map(\.code) == ["conflicting_run_markers"])
    }

    @Test("an existing candidate with multiple run identities cannot complete either run",
           arguments: [Self.runA, Self.runB], [ReleaseFollowUpPolicy.Permission.act, .reportOnly])
    func ambiguousExistingTagIsRejected(runID: String, permission: ReleaseFollowUpPolicy.Permission) throws {
        let ambiguous = Self.tag("v99.0-rc.2", "plan hash \(Self.hash)\nrun \(Self.runA)\nrun \(Self.runB)")
        // Even a second unambiguous match must not hide the conflicting claim.
        let earlier = Self.tag("v99.0-rc.1", "run \(runID)")
        let subject = ReleaseTagPolicyTests.subject(.submittedForReview, version: "99.0", build: "1",
            commit: Self.commit, planHash: runID == Self.runA ? String(repeating: "e", count: 64) : Self.hash,
            runID: runID, permission: permission)
        let result = try #require(ReleaseTagPlanner.plan(subjects: [subject], policy: Self.policy,
            facts: Self.facts([earlier, ambiguous], [Self.remote(earlier), Self.remote(ambiguous)])).first)
        #expect(result.status == .blocked && result.commands.isEmpty && result.matchedBy == nil)
        #expect(result.tagName == ambiguous.name && result.findings.map(\.code) == ["conflicting_run_markers"])
    }

    @Test("duplicate case-insensitive markers for the same run remain unambiguous")
    func repeatedOwnMarkerStillMatches() throws {
        let runID = "abcdefab-cdef-4abc-8def-abcdefabcdef"
        let tag = Self.tag("v99.0-rc.1", "run \(runID)\nrun \(runID.uppercased())")
        let subject = ReleaseTagPolicyTests.subject(.submittedForReview, version: "99.0", build: "1",
            commit: Self.commit, planHash: Self.hash, runID: runID)
        let result = try #require(ReleaseTagPlanner.plan(subjects: [subject], policy: Self.policy,
            facts: Self.facts([tag], [Self.remote(tag)])).first)
        #expect(result.status == .done && result.matchedBy == "run_id" && result.commands.isEmpty)
    }
}
