import Foundation
import PellarCore
import PellarExecution
import Testing

@Suite("Build artifact inspection reads")
struct BuildArtifactEvidenceReadTests {
    @Test("operator plist paths may be symlinks but are bounded; the provenance sidecar may not be a symlink")
    func boundedReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("artifact-reads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let archive = URL(fileURLWithPath: plan.archive.path)
        try FileManager.default.createDirectory(at: archive.appendingPathComponent("dSYMs"), withIntermediateDirectories: true)
        let app = ["CFBundleIdentifier": plan.app.bundleIdentifier,
                   "CFBundleShortVersionString": plan.release.marketingVersion, "CFBundleVersion": plan.release.build]
        try PropertyListSerialization.data(fromPropertyList: ["ApplicationProperties": app], format: .xml, options: 0)
            .write(to: archive.appendingPathComponent("Info.plist"))
        let options = URL(fileURLWithPath: plan.export.optionsPath), linked = root.appendingPathComponent("linked.plist")
        try PropertyListSerialization.data(fromPropertyList: ["method": "app-store-connect"], format: .xml, options: 0)
            .write(to: linked)
        try FileManager.default.createSymbolicLink(at: options, withDestinationURL: linked)
        let inspector = XcodeReleaseBuildArtifactInspector(runner: ScriptedCommandRunner([]))
        try await inspector.sealCleanBuildProvenance(plan: plan, attemptID: UUID().uuidString.lowercased())
        _ = try await inspector.inspect(plan: plan, executionPath: .cleanBuild, requiresIPA: false)

        let provenance = URL(fileURLWithPath: plan.archive.path + ".pellar-provenance.json")
        let moved = root.appendingPathComponent("moved-provenance.json")
        try FileManager.default.moveItem(at: provenance, to: moved)
        try FileManager.default.createSymbolicLink(at: provenance, withDestinationURL: moved)
        await #expect(throws: SecureLocalFile.Error.self) {
            _ = try await inspector.inspect(plan: plan, executionPath: .cleanBuild, requiresIPA: false)
        }
        try FileManager.default.removeItem(at: provenance)
        try FileManager.default.moveItem(at: moved, to: provenance)

        try Data(repeating: 0x20, count: 1_024 * 1_024 + 1).write(to: linked)
        await #expect(throws: ReleasePlanValidationError.self) {
            _ = try await inspector.inspect(plan: plan, executionPath: .cleanBuild, requiresIPA: false)
        }
    }
}
