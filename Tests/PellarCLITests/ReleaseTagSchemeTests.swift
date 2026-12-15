@testable import PellarCLI
@testable import PellarCore
import Foundation
import Testing

@Suite("Release tag schemes")
struct ReleaseTagSchemeTests {
    typealias Safety = ReleaseTagSafetyTests

    static func subject(_ milestone: ReleaseAgentTask.Milestone, build: String = "7", runID: String = Safety.runB,
                        occurredAt: String = "2026-01-20T23:44:10.687Z") -> ReleaseTagSubject {
        ReleaseTagPolicyTests.subject(milestone, version: "99.0", build: build, commit: Safety.commit,
                                      planHash: Safety.hash, runID: runID, occurredAt: occurredAt)
    }

    @Test("recent shipped versions decide the detected scheme and spelling")
    func detection() {
        let history = ["v1.6.0-beta.1", "v1.6.0-beta.10", "v1.6.0-rc.1", "v1.6.0-rc.2", "v1.6.0",
                       "v1.7.0-rc.1", "v1.7.0", "v1.9.2-rc.1", "v1.9.2", "v1.9.3-rc.1", "v1.9.3", "v1.10.0-beta.1", "unrelated"]
        let found = ReleaseTagSchemeDetector.detect(tagNames: history)
        #expect(found.scheme == .releaseCandidate && found.naming == .standard)
        #expect(found.evidence.map(\.marketingVersion) == ["1.9.3", "1.9.2", "1.7.0"])
        #expect(ReleaseTagSchemeDetector.detect(tagNames: ["1.0.0", "1.1.0"]).scheme == .finalOnly)
        #expect(ReleaseTagSchemeDetector.detect(tagNames: ["1.0.0", "1.1.0"]).naming.prefix == "")
        let chain = ReleaseTagSchemeDetector.detect(tagNames: ["v2.0.0-beta1", "v2.0.0-rc1", "v2.0.0"])
        #expect(chain.scheme == .prereleaseChain && chain.naming == .init(prefix: "v", counterSeparator: ""))
        #expect(ReleaseTagSchemeDetector.detect(tagNames: ["builds/3.0.0/12", "v3.0.0-rc.1", "v3.0.0"]).scheme == .everyBuild)
        let empty = ReleaseTagSchemeDetector.detect(tagNames: ["nightly", "latest"])
        #expect(empty.scheme == nil && empty.evidence.isEmpty && empty.naming == .standard)
    }

    @Test("presets are valid, classified by their declared events and follow the detected spelling")
    func presets() {
        for scheme in ReleaseTagPolicy.Scheme.presets {
            let policy = ReleaseTagPolicy.preset(scheme)
            #expect(policy.issues.isEmpty && policy.scheme == scheme)
            let bare = ReleaseTagPolicy.preset(scheme, naming: .init(prefix: "", counterSeparator: ""))
            #expect(bare.issues.isEmpty && bare.released?.name == "{marketingVersion}")
        }
        #expect(ReleaseTagPolicy.defaultPolicy == .preset(.releaseCandidate))
        #expect(ReleaseTagPolicy(buildProcessed: ReleaseTagPolicy.preset(.everyBuild).buildProcessed, submittedForReview: nil, released: nil).scheme == .custom)
    }

    @Test("templates must own their names, counters and build numbers")
    func validation() {
        let rc = ReleaseTagPolicy.defaultPolicy.submittedForReview!
        #expect(!ReleaseTagPolicy(testflightDistributed: rc, submittedForReview: rc, released: nil).issues.isEmpty)
        #expect(!ReleaseTagPolicy(buildProcessed: .init(name: "builds/{marketingVersion}", message: ["x"]), submittedForReview: nil, released: nil).issues.isEmpty)
        #expect(!ReleaseTagPolicy(testflightDistributed: .init(name: "v{marketingVersion}-beta", message: ["x"]), submittedForReview: nil, released: nil).issues.isEmpty)
        #expect(ReleaseTagPolicy(buildProcessed: .init(name: "v{marketingVersion}+{build}", message: ["x"]), submittedForReview: nil,
                                 released: .init(name: "v{marketingVersion}", message: ["x"])).issues.isEmpty)
        #expect(!ReleaseTagPolicy(releaseBranches: ["release/**"], submittedForReview: nil, released: rc).issues.isEmpty)
        #expect(!ReleaseTagPolicy(releaseBranches: ["main"], submittedForReview: nil, released: ReleaseTagPolicy.defaultPolicy.released).issues.isEmpty)
        #expect(ReleaseTagPolicy(releaseBranches: ["release/*", "hotfix-1"], submittedForReview: nil, released: ReleaseTagPolicy.defaultPolicy.released).issues.isEmpty)
        #expect(!ReleaseTagPolicy(adoptedAt: ["released": "yesterday"], submittedForReview: nil, released: ReleaseTagPolicy.defaultPolicy.released).issues.isEmpty)
        #expect(!ReleaseTagPolicy(adoptedAt: ["buildProcessed": "2026-01-01T00:00:00Z"], submittedForReview: nil,
                                  released: ReleaseTagPolicy.defaultPolicy.released).issues.isEmpty)
        // A build number in a final tag stays a literal, never a wildcard over other templates.
        #expect(ReleaseTagPolicy(submittedForReview: rc, released: .init(name: "v{marketingVersion}-{build}", message: ["x"])).issues.isEmpty)
        #expect(!ReleaseTagPolicy(submittedForReview: .init(name: "v{marketingVersion}-{n}", message: ["x"]),
                                  released: .init(name: "v{marketingVersion}-{build}", message: ["x"])).issues.isEmpty)
        #expect(!ReleaseTagPolicy(testflightDistributed: .init(name: "v{marketingVersion}-{n}2", message: ["x"]),
                                  submittedForReview: .init(name: "v{marketingVersion}-7{n}", message: ["x"]),
                                  released: nil).issues.isEmpty)
        #expect(!ReleaseTagPolicy(submittedForReview: .init(name: "v{marketingVersion}.{n}", message: ["x"]),
                                  released: ReleaseTagPolicy.defaultPolicy.released).issues.isEmpty)
    }

    @Test("adopting another scheme keeps shared templates and drops undeclared ones")
    func adoption() throws {
        let custom = try ReleaseTagPolicyTests.syntheticPolicy()
        let chain = custom.adopting(.prereleaseChain, naming: .standard, at: "2026-02-01T00:00:00Z")
        #expect(chain.submittedForReview == custom.submittedForReview && chain.released == custom.released)
        #expect(chain.testflightDistributed == ReleaseTagPolicy.preset(.prereleaseChain).testflightDistributed)
        #expect(chain.timeZone == "Asia/Shanghai" && chain.releaseNotesLocale == "zh-Hans")
        #expect(chain.adoptedAt == ["testflightDistributed": "2026-02-01T00:00:00Z"])
        let final = custom.adopting(.finalOnly, naming: .standard, at: "2026-02-01T00:00:00Z")
        #expect(final.submittedForReview == nil && final.released == custom.released && final.scheme == .finalOnly && final.adoptedAt.isEmpty)
        let build = chain.adopting(.everyBuild, naming: .standard, at: "2026-03-01T00:00:00Z")
        #expect(build.adoptedAt == ["buildProcessed": "2026-03-01T00:00:00Z"])
        let back = final.adopting(.releaseCandidate, naming: .standard, at: "2026-04-01T00:00:00Z")
        #expect(back.adoptedAt == ["submittedForReview": "2026-04-01T00:00:00Z"])
    }

    @Test("build and TestFlight tags target the sealed commit and reuse their run")
    func newMilestones() {
        let policy = ReleaseTagPolicy.preset(.everyBuild)
        let build = ReleaseTagPlanner.plan(subjects: [Self.subject(.buildProcessed)], policy: policy, facts: Safety.facts([], []))
        #expect(build.map(\.status) == [.ready] && build.first?.tagName == "builds/99.0/7")
        #expect(build.first?.commands.first?.suffix(2) == ["builds/99.0/7", Safety.commit])
        let existing = Safety.tag("builds/99.0/7", "builds/99.0/7")
        #expect(ReleaseTagPlanner.plan(subjects: [Self.subject(.buildProcessed)], policy: policy,
                                       facts: Safety.facts([existing], [Safety.remote(existing)])).first?.status == .done)

        let chain = ReleaseTagPolicy.preset(.prereleaseChain)
        let other = Safety.tag("v99.0-beta.1", "v99.0-beta.1\nrun \(Safety.runA)")
        let beta = ReleaseTagPlanner.plan(subjects: [Self.subject(.testflightDistributed)], policy: chain,
                                          facts: Safety.facts([other], [Safety.remote(other)]))
        #expect(beta.first?.tagName == "v99.0-beta.2" && beta.first?.message?.contains("run \(Safety.runB)") == true)
        let mine = Safety.tag("v99.0-beta.2", "v99.0-beta.2\nrun \(Safety.runB)")
        let again = ReleaseTagPlanner.plan(subjects: [Self.subject(.testflightDistributed)], policy: chain,
                                           facts: Safety.facts([other, mine], [Safety.remote(other), Safety.remote(mine)]))
        #expect(again.first?.status == .done && again.first?.matchedBy == "run_id")
        let shipped = Safety.tag("v99.0", "v99.0")
        let late = ReleaseTagPlanner.plan(subjects: [Self.subject(.testflightDistributed)], policy: chain,
                                          facts: Safety.facts([shipped], [Safety.remote(shipped)]))
        #expect(late.first?.status == .done && late.first?.matchedBy == "final_tag_exists")
        let ordered = ReleaseTagPlanner.plan(subjects: [Self.subject(.released), Self.subject(.submittedForReview), Self.subject(.testflightDistributed)],
                                             policy: chain, facts: Safety.facts([], []))
        #expect(ordered.map(\.milestone) == [.testflightDistributed, .submittedForReview, .released])
    }

    @Test("a scheme change never back-fills the milestones it added and never disowns the ones it kept")
    func noBackfill() throws {
        let policy = ReleaseTagPolicy.defaultPolicy.adopting(.prereleaseChain, naming: .standard, at: "2026-03-01T00:00:00Z")
        let early = "2026-02-28T23:59:59Z"
        let plans = ReleaseTagPlanner.plan(subjects: [
            Self.subject(.testflightDistributed, occurredAt: early),
            Self.subject(.submittedForReview, occurredAt: early),
        ], policy: policy, facts: Safety.facts([], []))
        #expect(plans.map(\.status) == [.notDeclared, .ready])
        #expect(plans.first?.findings.map(\.code) == ["observed_before_scheme_adoption"] && plans.first?.commands.isEmpty == true)

        // An rc pushed before the change still completes its run and names it in the final tag.
        let rc = Safety.tag("v99.0-rc.1", "v99.0-rc.1\nrun \(Safety.runB)")
        let kept = ReleaseTagPlanner.plan(subjects: [Self.subject(.submittedForReview, occurredAt: early), Self.subject(.released)],
                                          policy: policy, facts: Safety.facts([rc], [Safety.remote(rc)]))
        #expect(kept.map(\.status) == [.done, .ready] && kept.first?.matchedBy == "run_id")

        // A released milestone the project only started tagging later gets no GitHub Release work.
        let finalLater = ReleaseTagPolicy(adoptedAt: ["released": "2026-03-01T00:00:00Z"], submittedForReview: nil,
                                          released: ReleaseTagPolicy.defaultPolicy.released)
        let skipped = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(.released, occurredAt: early)],
                                                          policy: finalLater, facts: Safety.facts([], [])).first)
        #expect(GitHubReleasePlanner.plan(task: ReleaseCompletionTests.task(), policy: .init(githubRelease: .publish),
                                          tag: skipped, releases: []).status == "not_applicable")
    }

    @Test("release branches allow off-base commits only from fresh remote heads")
    func releaseBranches() {
        let head = String(repeating: "f", count: 40)
        let policy = ReleaseTagPolicy(releaseBranches: ["release/*"], submittedForReview: nil, released: ReleaseTagPolicy.defaultPolicy.released)
        func facts(_ branch: ReleaseTagRepositoryFacts.Branch?) -> ReleaseTagRepositoryFacts {
            .init(localTags: [], remoteTags: [], commitPresent: true, localBaseHead: Safety.base, remoteBaseHead: Safety.base,
                  commitOnBase: false, releaseBranches: branch.map { [$0] } ?? [])
        }
        let subjects = [Self.subject(.released)]
        let fresh = ReleaseTagPlanner.plan(subjects: subjects, policy: policy,
            facts: facts(.init(name: "release/99.0", localHead: head, remoteHead: head, containsCommit: true)))
        #expect(fresh.first?.status == .ready)
        let stale = ReleaseTagPlanner.plan(subjects: subjects, policy: policy,
            facts: facts(.init(name: "release/99.0", localHead: nil, remoteHead: head, containsCommit: nil)))
        #expect(stale.first?.status == .needsFetch && stale.first?.findings.map(\.code) == ["release_branch_stale"])
        #expect(stale.first?.commands == [["git", "fetch", "--tags", "origin", "refs/heads/main:refs/remotes/origin/main",
                                           "refs/heads/release/*:refs/remotes/origin/release/*"]])
        let outside = ReleaseTagPlanner.plan(subjects: subjects, policy: policy, facts: facts(nil))
        #expect(outside.first?.status == .blocked && outside.first?.findings.first?.detail.contains("origin/release/*") == true)
        #expect(GitTagFactsReader.matches("release/1.2/hotfix", pattern: "release/*"))
        #expect(!GitTagFactsReader.matches("prerelease/1", pattern: "release/*") && GitTagFactsReader.matches("main", pattern: "main"))
    }

    @Test("projects without release branches keep the original fetch command")
    func unchangedFetch() {
        let plans = ReleaseTagPlanner.plan(subjects: [Safety.subject()], policy: Safety.policy, facts: Safety.facts([], [], stale: true))
        #expect(plans.first?.commands == [["git", "fetch", "--tags", "origin", "refs/heads/main:refs/remotes/origin/main"]])
    }

    @Test("an exact release branch is fetched only while the remote lists it")
    func deletedExactBranch() {
        let policy = ReleaseTagPolicy(releaseBranches: ["hotfix/9.9", "release/*"], submittedForReview: nil,
                                      released: ReleaseTagPolicy.defaultPolicy.released)
        let gone = ReleaseTagPlanner.plan(subjects: [Self.subject(.released)], policy: policy, facts: Safety.facts([], [], stale: true))
        #expect(gone.first?.commands == [["git", "fetch", "--tags", "origin", "refs/heads/main:refs/remotes/origin/main",
                                          "refs/heads/release/*:refs/remotes/origin/release/*"]])
    }

    @Test("counter tags get GitHub pre-releases only by policy; build tags never do")
    func prereleases() throws {
        let base = ReleaseCompletionTests.task()
        func task(_ milestone: ReleaseAgentTask.Milestone, permission: ReleaseFollowUpPolicy.Permission = .act) -> ReleaseAgentTask {
            .init(kind: base.kind, milestone: milestone, channel: base.channel, project: base.project, repository: base.repository,
                  rules: nil, app: base.app, marketingVersion: "99.0", build: "1", sourceCommit: Safety.commit, planHash: Safety.hash,
                  runID: Safety.runB, promotion: nil, occurredAt: base.occurredAt, appleTimestamp: nil, appleTimestampSource: "not_recorded",
                  releaseAuthority: nil, followUp: .init(permission: permission, reason: "project_policy", tagPolicy: true),
                  stepID: "submit", eventSequence: 1)
        }
        let local = Safety.tag("v99.0-rc.1", "v99.0-rc.1\nrun \(Safety.runB)")
        let rc = try #require(ReleaseTagPlanner.plan(subjects: [Safety.subject()], policy: Safety.policy,
                                                     facts: Safety.facts([local], [Safety.remote(local)])).first)
        let publish = ReleaseCompletionPolicy(githubRelease: .disabled, githubPrerelease: .publish)
        let finalOnly = ReleaseCompletionPolicy(githubRelease: .publish)
        let rcRelease = GitHubReleasePlanner.plan(task: task(.submittedForReview), policy: finalOnly, tag: rc, releases: [])
        #expect(rc.status == .done && rcRelease.status == "not_applicable" && rcRelease.commands.isEmpty)
        let finalTag = try ReleaseCompletionTests.tag()
        let draftFinal = GitHubReleasePlanner.plan(task: base, policy: finalOnly, tag: finalTag, releases: [])
        #expect(draftFinal.commands == [["gh", "release", "create", "v99.0", "--repo", "github.com/example/sample",
                                         "--verify-tag", "--draft", "--title", "v99.0", "--generate-notes"]])
        let publishFinal = GitHubReleasePlanner.plan(task: base, policy: finalOnly, tag: finalTag,
            releases: [try ReleaseCompletionTests.release()])
        #expect(publishFinal.commands == [["gh", "release", "edit", "v99.0", "--repo", "github.com/example/sample", "--draft=false"]])
        let verified = GitHubReleasePlanner.plan(task: base, policy: finalOnly, tag: finalTag,
            releases: [try ReleaseCompletionTests.release(draft: false)])
        #expect(verified.status == "done" && verified.commands.isEmpty)
        let create = GitHubReleasePlanner.plan(task: task(.submittedForReview), policy: publish, tag: rc, releases: [])
        #expect(create.status == "ready" && create.commands.first?.contains("--prerelease") == true)
        func release(prerelease: Bool, draft: Bool) throws -> GitHubReleaseFacts {
            try JSONDecoder().decode(GitHubReleaseFacts.self, from: JSONSerialization.data(withJSONObject:
                ["tag_name": "v99.0-rc.1", "draft": draft, "prerelease": prerelease, "html_url": "https://github.com/example/sample/releases/tag/v99.0-rc.1", "assets": []]))
        }
        let draft = GitHubReleasePlanner.plan(task: task(.submittedForReview), policy: publish, tag: rc, releases: [try release(prerelease: true, draft: true)])
        #expect(draft.commands == [["gh", "release", "edit", "v99.0-rc.1", "--repo", "github.com/example/sample", "--draft=false"]])
        #expect(GitHubReleasePlanner.plan(task: task(.submittedForReview), policy: publish, tag: rc,
                                          releases: [try release(prerelease: true, draft: false)]).status == "done")
        #expect(GitHubReleasePlanner.plan(task: task(.submittedForReview), policy: publish, tag: rc,
                                          releases: [try release(prerelease: false, draft: false)]).status == "blocked")
        #expect(GitHubReleasePlanner.plan(task: task(.submittedForReview, permission: .reportOnly), policy: publish, tag: rc, releases: []).commands.isEmpty)
        #expect(GitHubReleasePlanner.plan(task: task(.buildProcessed), policy: publish, tag: rc, releases: []).status == "not_applicable")
        let final = Safety.tag("v99.0", "v99.0")
        let unrelated = Safety.tag("v99.0-rc.2", "run \(Safety.runA)")
        for localTags in [[final], [final, unrelated]] {
            let fallback = try #require(ReleaseTagPlanner.plan(subjects: [Safety.subject()], policy: Safety.policy,
                facts: Safety.facts(localTags, [Safety.remote(final)])).first)
            #expect(fallback.status == .done)
            #expect(fallback.verifiedTagName == nil)
            let completion = GitHubReleasePlanner.plan(task: task(.submittedForReview), policy: publish, tag: fallback, releases: [])
            #expect(completion.status == "not_applicable" && completion.commands.isEmpty)
        }
        let gitlab = try RepositoryIdentity(host: "gitlab.example.com", path: "a/b")
        #expect(publish.issues.isEmpty && !publish.issues(repository: gitlab).isEmpty)
    }

    @Test("an unchosen default with another convention gets one suggestion; any saved choice ends it")
    func suggestion() throws {
        func project(tags: ReleaseTagPolicy?) throws -> ReleaseProjectDescriptor {
            var object: [String: Any] = ["schemaVersion": "pellar/1.0.0", "id": "app", "repository": ["host": "github.com", "path": "org/app"],
                "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "App", "configuration": "Release"],
                "expectedBundleIdentifier": "com.example.app", "expectedTeamID": "ABCDE12345", "sourcePolicy": "AGENTS.md", "releaseEnabled": false]
            if let tags { object["tags"] = try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: tags)) }
            return try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: JSONSerialization.data(withJSONObject: object)).validated()
        }
        let finalOnly = ReleaseTagSchemeDetector.detect(tagNames: ["1.0.0", "1.1.0"])
        let standard = ReleaseTagSchemeDetector.detect(tagNames: ["v1.0.0-rc.1", "v1.0.0"])
        let compact = ReleaseTagSchemeDetector.detect(tagNames: ["v1.0.0-rc1", "v1.0.0"])
        #expect(ProjectConfiguration.suggestion(project: try project(tags: nil), detection: finalOnly)?
            .contains("tag_scheme=final_only --answer tag_prefix=none --answer tag_counter_separator=dot") == true)
        #expect(ProjectConfiguration.suggestion(project: try project(tags: nil), detection: compact)?
            .contains("tag_scheme=release_candidate --answer tag_prefix=v --answer tag_counter_separator=none") == true)
        #expect(ProjectConfiguration.suggestion(project: try project(tags: nil), detection: standard) == nil)
        #expect(ProjectConfiguration.suggestion(project: try project(tags: .defaultPolicy), detection: finalOnly) == nil)
        let declared = try project(tags: .preset(.everyBuild))
        #expect(declared.binding.tagMilestones == [.buildProcessed, .submittedForReview, .released])
        let unchosen = try project(tags: nil)
        #expect(unchosen.binding.tagMilestones == [.submittedForReview, .released])
    }

    @Test("a changed spelling verifies existing remote tags and only creates new tags in the new spelling")
    func realNamingChange() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let commit = try fixture.commit("Already tagged release")
        let latest = try fixture.commit("New release")
        try fixture.tag("v99.0-rc.1", commit, message: "run \(Safety.runB)")
        try fixture.tag("v99.0", commit, message: "Released 99.0")
        try fixture.push()
        for name in ["v99.0-rc.1", "v99.0"] {
            try fixture.git(["update-ref", "-d", "refs/tags/\(name)"])
        }
        let policy = ReleaseTagPolicy.defaultPolicy.adopting(.releaseCandidate,
            naming: .init(prefix: "", counterSeparator: ""), at: "2026-02-01T00:00:00Z", useNamingForExisting: true)
        let subjects = [ReleaseAgentTask.Milestone.submittedForReview, .released].map {
            ReleaseTagPolicyTests.subject($0, version: "99.0", build: "7", commit: commit,
                                          planHash: Safety.hash, runID: Safety.runB)
        }
        let fetch = try await fixture.plan(policy, subjects)
        #expect(fetch.map(\.status) == [.needsFetch, .needsFetch])
        try fixture.execute(try #require(fetch.first).commands)
        let verified = try await fixture.plan(policy, subjects)
        #expect(verified.map(\.status) == [.done, .done])
        #expect(verified.map(\.verifiedTagName) == ["v99.0-rc.1", "v99.0"])
        #expect(verified.allSatisfy { $0.commands.isEmpty })

        let next = ReleaseTagPolicyTests.subject(.submittedForReview, version: "99.1", build: "8",
                                                  commit: latest, planHash: Safety.hash, runID: Safety.runA)
        let proposed = try #require(try await fixture.plan(policy, [next]).first)
        #expect(proposed.tagName == "99.1-rc1")
        try fixture.execute(proposed.commands)
        let replay = try #require(try await fixture.plan(policy, [next]).first)
        #expect(replay.verifiedTagName == "99.1-rc1" && replay.commands.isEmpty)
        #expect(try fixture.git(["rev-parse", "refs/tags/99.1-rc1^{commit}"], in: fixture.remote) == latest)
    }

    @Test("a remote tag with the active spelling is inspected before pushing a local old spelling")
    func activeSpellingTakesPrecedence() throws {
        let policy = ReleaseTagPolicy.defaultPolicy.adopting(.releaseCandidate,
            naming: .init(prefix: "", counterSeparator: ""), at: "2026-02-01T00:00:00Z", useNamingForExisting: true)
        let oldName = Safety.tag("v99.0", "Released 99.0")
        let activeName = ReleaseTagRepositoryFacts.LocalTag(name: "99.0", objectID: String(repeating: "e", count: 40),
            target: String(repeating: "f", count: 40), message: "Another release")
        let facts = Safety.facts([oldName], [Safety.remote(activeName)])
        let planned = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(.released)], policy: policy, facts: facts).first)
        #expect(planned.status == .needsFetch)
        #expect(planned.commands.count == 1 && planned.commands.first?.prefix(2) == ["git", "fetch"])
        let fetched = Safety.facts([oldName, activeName], [Safety.remote(activeName)])
        let checked = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(.released)], policy: policy, facts: fetched).first)
        #expect(checked.status == .blocked && checked.commands.isEmpty)
    }

    @Test("a remote counter tag for the same run supersedes a local unpushed old spelling")
    func reusesVerifiedCounterSpelling() throws {
        let policy = ReleaseTagPolicy.defaultPolicy.adopting(.releaseCandidate,
            naming: .init(prefix: "", counterSeparator: ""), at: "2026-02-01T00:00:00Z", useNamingForExisting: true)
        let oldName = Safety.tag("v99.0-rc.1", "run \(Safety.runB)")
        let activeName = Safety.tag("99.0-rc1", "run \(Safety.runB)")
        let facts = Safety.facts([oldName], [Safety.remote(activeName)])
        let planned = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(.submittedForReview)], policy: policy, facts: facts).first)
        #expect(planned.status == .needsFetch)
        let fetched = Safety.facts([oldName, activeName], [Safety.remote(activeName)])
        let checked = try #require(ReleaseTagPlanner.plan(subjects: [Self.subject(.submittedForReview)], policy: policy, facts: fetched).first)
        #expect(checked.verifiedTagName == "99.0-rc1" && checked.commands.isEmpty)
    }

    @Test("a final tag policy without counter templates cannot request GitHub pre-releases")
    func prereleaseNeedsCounter() throws {
        let object: [String: Any] = ["schemaVersion": "pellar/1.0.0", "id": "app", "repository": ["host": "github.com", "path": "org/app"],
            "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "App", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.app", "expectedTeamID": "ABCDE12345", "sourcePolicy": "AGENTS.md", "releaseEnabled": false,
            "tags": try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: ReleaseTagPolicy.preset(.finalOnly))),
            "completion": ["githubRelease": "draft", "githubPrerelease": "draft", "assets": []]]
        #expect(throws: OpsError.self) {
            _ = try JSONDecoder().decode(ReleaseProjectDescriptor.self, from: JSONSerialization.data(withJSONObject: object)).validated()
        }
    }

    @Test("follow-up permissions for build and TestFlight tags stay out of saved files until granted")
    func followUpEncoding() throws {
        let quiet = String(decoding: try CanonicalJSON.data(for: ReleaseFollowUpPolicy(released: .act)), as: UTF8.self)
        #expect(!quiet.contains("buildProcessed") && !quiet.contains("testflightDistributed"))
        let granted = ReleaseFollowUpPolicy(testflightDistributed: .act)
        let decoded = try JSONDecoder().decode(ReleaseFollowUpPolicy.self, from: CanonicalJSON.data(for: granted))
        #expect(decoded == granted && decoded.permission(for: .testflightDistributed) == .act && decoded.permission(for: .buildProcessed) == .reportOnly)
    }

    @Test("a real repository tags a commit that lives only on a release branch after one fetch")
    func realReleaseBranch() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        _ = try fixture.commit("main")
        try fixture.push()
        try fixture.git(["checkout", "-q", "-b", "release/90.2"])
        let hotfix = try fixture.commit("hotfix")
        try fixture.git(["push", "--quiet", "origin", "release/90.2"])
        try fixture.git(["checkout", "-q", "main"])
        try fixture.git(["update-ref", "-d", "refs/remotes/origin/release/90.2"])
        let policy = ReleaseTagPolicy(releaseBranches: ["release/*"], submittedForReview: nil, released: ReleaseTagPolicy.defaultPolicy.released)
        let subject = ReleaseTagPolicyTests.subject(.released, version: "90.2.1", build: "4", commit: hotfix,
                                                    planHash: Safety.hash, runID: Safety.runB)
        let stale = try #require(try await fixture.plan(policy, [subject]).first)
        #expect(stale.status == .needsFetch && stale.findings.map(\.code) == ["release_branch_stale"])
        try fixture.execute(stale.commands)
        let ready = try #require(try await fixture.plan(policy, [subject]).first)
        #expect(ready.status == .ready && ready.tagName == "v90.2.1" && ready.target == hotfix)
        try fixture.execute(ready.commands)
        #expect(try await fixture.plan(policy, [subject]).first?.status == .done)
        let mainOnly = ReleaseTagPolicy(submittedForReview: nil, released: ReleaseTagPolicy.defaultPolicy.released)
        let other = ReleaseTagPolicyTests.subject(.released, version: "90.2.2", build: "5", commit: hotfix,
                                                  planHash: Safety.hash, runID: Safety.runA)
        #expect(try await fixture.plan(mainOnly, [other]).first?.findings.map(\.code) == ["commit_not_on_base"])
    }

    @Test("a real repository records build and TestFlight tags without disturbing release tags")
    func realBuildAndBetaTags() async throws {
        let fixture = try TagFixture()
        defer { fixture.cleanup() }
        let commit = try fixture.commit("release 90.3.0")
        try fixture.push()
        let build = ReleaseTagPolicyTests.subject(.buildProcessed, version: "90.3.0", build: "6", commit: commit,
                                                  planHash: Safety.hash, runID: Safety.runB)
        let everyBuild = ReleaseTagPolicy.preset(.everyBuild)
        let proposed = try #require(try await fixture.plan(everyBuild, [build]).first)
        #expect(proposed.status == .ready && proposed.tagName == "builds/90.3.0/6")
        try fixture.executeShell(proposed.shellCommands)
        #expect(try await fixture.plan(everyBuild, [build]).first?.status == .done)

        let chain = ReleaseTagPolicy.preset(.prereleaseChain)
        let beta = ReleaseTagPolicyTests.subject(.testflightDistributed, version: "90.3.0", build: "6", commit: commit,
                                                 planHash: Safety.hash, runID: Safety.runB)
        let first = try #require(try await fixture.plan(chain, [beta]).first)
        #expect(first.tagName == "v90.3.0-beta.1")
        try fixture.execute(first.commands)
        let next = ReleaseTagPolicyTests.subject(.testflightDistributed, version: "90.3.0", build: "7", commit: commit,
                                                 planHash: Safety.hash, runID: Safety.runA)
        let second = try #require(try await fixture.plan(chain, [next]).first)
        #expect(second.tagName == "v90.3.0-beta.2")
        let tags = try fixture.git(["tag", "--list"]).split(separator: "\n")
        #expect(Set(tags) == ["builds/90.3.0/6", "v90.3.0-beta.1"])
    }
}
