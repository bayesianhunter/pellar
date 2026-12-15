import Foundation
import Testing
import PellarASC
import PellarCore
@testable import PellarCLI

@Suite("Persistent completion setup")
struct CompletionSetupTests {
    @Test("setup inspects without writing, saves once and preserves unrelated project policy")
    func savedChoiceIsReused() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let registry = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = registry.appendingPathComponent("sample.json")
        let original = Data(#"{"schemaVersion":"pellar/1.0.0","id":"sample","repository":{"host":"github.com","path":"example/sample"},"xcode":{"kind":"project","path":"Sample.xcodeproj","scheme":"Sample","configuration":"Release"},"expectedBundleIdentifier":"com.example.sample","expectedTeamID":"TEAM123456","sourcePolicy":"AGENTS.md","releaseEnabled":false,"followUp":{"rulesSection":"Release follow-ups","releasedOutsidePellar":"report_only"},"note":"keep this"}"#.utf8)
        try original.write(to: path)
        func invoke(_ args: [String]) async -> (Int32, String) {
            let output = OutputLines()
            let code = await ASCOverrides.$environment.withValue(["HOME": root.path, "PELLAR_CONFIG": root.appendingPathComponent("config.json").path]) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: ["projects", "configure", "--section", "completion", "--goal", "testflight", "--project", "sample", "--registry-directory", registry.path, "--json", "--non-interactive"] + args,
                    channels: .init(out: output.append, err: { _ in }))
            }
            return (code, output.text)
        }
        let (firstCode, first) = await invoke([])
        #expect(firstCode == 0 && first.contains("needs_answer"))
        #expect(try Data(contentsOf: path) == original)
        #expect(first.contains("tag_scheme") && first.contains("release_candidate"))
        let (saveCode, _) = await invoke(["--write", "--answer", "github_release=publish", "--answer", "permission=act",
                                          "--answer", "tag_scheme=final_only", "--asset", "dist/sample-{marketingVersion}.zip"])
        #expect(saveCode == 0)
        let bytes = try Data(contentsOf: path)
        let project = try ReleaseProjectRegistry.load(id: "sample", from: registry.path)
        #expect(project.completion == .init(githubRelease: .publish, assets: ["dist/sample-{marketingVersion}.zip"]))
        #expect(project.followUp?.released == .act && project.followUp?.submittedForReview == .act)
        #expect(project.followUp?.releasedOutsidePellar == .reportOnly)
        #expect(project.tags?.scheme == .finalOnly && project.tags?.adoptedAt.isEmpty == true && project.tagPolicySource == "project")
        #expect(project.followUp?.rulesSection == "Release follow-ups" && project.note == "keep this" && !project.releaseEnabled)
        let (againCode, again) = await invoke([])
        #expect(againCode == 0 && !again.contains("needs_answer"))
        #expect(try Data(contentsOf: path) == bytes)
        let (invalidCode, _) = await invoke(["--write", "--answer", "github_release=publish", "--answer", "permission=act", "--asset", "../outside.zip"])
        #expect(invalidCode != 0)
        #expect(try Data(contentsOf: path) == bytes)
        // One answer covers every milestone the owner makes in App Store Connect.
        let (outsideCode, _) = await invoke(["--write", "--answer", "github_release=publish", "--answer", "permission=act",
                                             "--answer", "outside_pellar=act", "--asset", "dist/sample-{marketingVersion}.zip"])
        #expect(outsideCode == 0)
        let outside = try ReleaseProjectRegistry.load(id: "sample", from: registry.path)
        #expect(outside.followUp?.releasedOutsidePellar == .act && outside.followUp?.submittedOutsidePellar == .act)
    }
}
