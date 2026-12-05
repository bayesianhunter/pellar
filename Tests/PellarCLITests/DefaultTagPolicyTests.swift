@testable import PellarCLI
import PellarCore
import Foundation
import Testing

@Suite("Default release tag policy")
struct DefaultTagPolicyTests {
    private func descriptor(tags: ReleaseTagPolicy? = nil) throws -> ReleaseProjectDescriptor {
        var object: [String: Any] = ["schemaVersion": "pellar/1.0.0", "id": "app", "repository": ["host": "github.com", "path": "org/app"],
            "xcode": ["kind": "project", "path": "App.xcodeproj", "scheme": "App", "configuration": "Release"],
            "expectedBundleIdentifier": "com.example.app", "expectedTeamID": "ABCDE12345",
            "sourcePolicy": "AGENTS.md", "releaseEnabled": false]
        if let tags { object["tags"] = try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: tags)) }
        return try JSONDecoder().decode(ReleaseProjectDescriptor.self,
            from: JSONSerialization.data(withJSONObject: object)).validated()
    }

    @Test("the written declaration exactly matches the compiled fallback")
    func declarationMatches() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("docs").appendingPathComponent("tag-policy.md"), encoding: .utf8)
        let json = try #require(text.components(separatedBy: "```json\n").dropFirst().first?.components(separatedBy: "```").first)
        let written = try JSONDecoder().decode(ReleaseTagPolicy.self, from: Data(json.utf8))
        #expect(written == .defaultPolicy && written.issues.isEmpty)
        let project = try descriptor()
        #expect(project.tags == nil && project.effectiveTagPolicy == written && project.tagPolicySource == "default")
    }

    @Test("every written scheme declaration matches its compiled preset, default first")
    func schemeDeclarationsMatch() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("docs").appendingPathComponent("tag-policy.md"), encoding: .utf8)
        let blocks = text.components(separatedBy: "```json\n").dropFirst().compactMap { $0.components(separatedBy: "```").first }
        let written = try blocks.map { try JSONDecoder().decode(ReleaseTagPolicy.self, from: Data($0.utf8)) }
        #expect(written == ReleaseTagPolicy.Scheme.presets.map { ReleaseTagPolicy.preset($0) })
        for scheme in ReleaseTagPolicy.Scheme.presets { #expect(text.contains("`\(scheme.rawValue)`")) }
        #expect(ProjectConfiguration.schemeSummaries.map(\.0) == ReleaseTagPolicy.Scheme.presets)
    }

    @Test("explicit partial declarations replace the default; invalid declarations never fall back")
    func overridesReplaceRatherThanMerge() throws {
        let custom = ReleaseTagPolicy(remote: "upstream", baseBranch: "stable", submittedForReview: nil,
            released: .init(name: "release/{marketingVersion}", message: ["{tagName}"]))
        let project = try descriptor(tags: custom)
        #expect(project.effectiveTagPolicy == custom && project.effectiveTagPolicy.submittedForReview == nil)
        #expect(project.tagPolicySource == "project")
        #expect(throws: OpsError.self) {
            _ = try descriptor(tags: .init(submittedForReview: nil, released: nil))
        }
    }

    @Test("fallback is available to agentTasks without granting execution permission")
    func fallbackDoesNotGrantPermission() throws {
        let project = try descriptor()
        #expect(project.binding.tagPolicyDeclared && project.binding.followUp == nil)
        let plans = ReleaseTagPlanner.plan(subjects: [
            ReleaseTagSafetyTests.subject(permission: .reportOnly),
            ReleaseTagSafetyTests.subject(.released, permission: .reportOnly)],
            policy: project.effectiveTagPolicy, facts: ReleaseTagSafetyTests.facts([], []))
        #expect(plans.map(\.status) == [.reportOnly, .reportOnly])
        #expect(plans.map(\.tagName) == ["v99.0-rc.1", "v99.0"])
        #expect(plans.allSatisfy { $0.commands.isEmpty })
        #expect(plans[0].message?.contains("run \(ReleaseTagSafetyTests.runB)") == true)
    }
}
