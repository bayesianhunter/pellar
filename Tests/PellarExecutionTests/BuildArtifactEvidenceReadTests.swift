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
        var properties = app
        properties["ApplicationPath"] = "Applications/PellarSample.app"
        try PropertyListSerialization.data(fromPropertyList: ["ApplicationProperties": properties], format: .xml, options: 0)
            .write(to: archive.appendingPathComponent("Info.plist"))
        let appDir = archive.appendingPathComponent("Products/Applications/PellarSample.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: app, format: .xml, options: 0)
            .write(to: appDir.appendingPathComponent("Info.plist"))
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

    @Test("archive and IPA verify the planned build in the main app, watch app and extensions",
          arguments: ["matching", "archive-main", "archive-watch", "archive-extension", "ipa-main", "ipa-watch", "ipa-extension", "ipa-missing", "ipa-oversized"])
    func verifiesEmbeddedBundleBuilds(scenario: String) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("embedded-builds-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let archive = URL(fileURLWithPath: plan.archive.path)
        try files.createDirectory(at: archive.appendingPathComponent("dSYMs"), withIntermediateDirectories: true)
        let app = ["CFBundleIdentifier": plan.app.bundleIdentifier,
                   "CFBundleShortVersionString": plan.release.marketingVersion, "CFBundleVersion": plan.release.build]
        var properties = app
        properties["ApplicationPath"] = "Applications/Sample [1].app"
        func write(_ plist: [String: Any], at url: URL) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: url)
        }
        try write(["ApplicationProperties": properties], at: archive.appendingPathComponent("Info.plist"))
        try write(["method": "app-store-connect"], at: URL(fileURLWithPath: plan.export.optionsPath))
        for (artifact, applications) in [("archive", archive.appendingPathComponent("Products/Applications")),
                                         ("ipa", root.appendingPathComponent("Payload"))] {
            for (name, path) in [("main", "Sample [1].app"), ("watch", "Sample [1].app/Watch/Companion.app"),
                                 ("extension", "Sample [1].app/Watch/Companion.app/PlugIns/Complication.appex")] {
                var identity = app
                if scenario == "\(artifact)-\(name)" { identity["CFBundleVersion"] = "1" }
                let bundle = applications.appendingPathComponent(path)
                if scenario == "ipa-oversized", artifact == "ipa", name == "extension" {
                    identity["large"] = String(repeating: "x", count: 1_024 * 1_024)
                }
                if scenario == "ipa-missing", artifact == "ipa", name == "extension" {
                    try files.createDirectory(at: bundle, withIntermediateDirectories: true)
                } else {
                    try write(identity, at: bundle.appendingPathComponent("Info.plist"))
                }
            }
            // Third-party frameworks and non-bundle files ending in .app must not trigger false mismatches.
            try write(["CFBundleVersion": "999"], at: applications.appendingPathComponent("Sample [1].app/Frameworks/ThirdParty.framework/Helper.app/Info.plist"))
            try Data("resource".utf8).write(to: applications.appendingPathComponent("Sample [1].app/data.app"))
        }
        let runner = SwiftSubprocessCommandRunner()
        let zip = await runner.run(try CommandSpec(executable: .absolutePath("/usr/bin/zip"),
            arguments: ["-qr", plan.artifact.path, "Payload"], workingDirectory: root.path))
        try #require(zip.succeeded)
        let inspector = XcodeReleaseBuildArtifactInspector(runner: runner)
        try await inspector.sealCleanBuildProvenance(plan: plan, attemptID: UUID().uuidString)
        if scenario == "matching" {
            _ = try await inspector.inspect(plan: plan, executionPath: .cleanBuild, requiresIPA: true)
        } else {
            do {
                _ = try await inspector.inspect(plan: plan, executionPath: .cleanBuild, requiresIPA: !scenario.hasPrefix("archive"))
                Issue.record("Accepted \(scenario)")
            } catch let error as ReleasePlanValidationError {
                let expected = switch scenario {
                case "ipa-missing": "missing"
                case "ipa-oversized": "size limit"
                default: "CFBundleVersion"
                }
                #expect(error.issues.contains { $0.contains(expected) })
            }
        }
    }

    @Test("archive build mismatch guidance requires matching archive contents, plan and durable attempt")
    func rejectsMissingProductsAndGuidesBuildMismatch() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("archive-mismatch-\(UUID().uuidString)")
        let checkout = root.appendingPathComponent("checkout")
        try files.createDirectory(at: checkout.appendingPathComponent("Sample.xcodeproj"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let archive = URL(fileURLWithPath: plan.archive.path)
        try files.createDirectory(at: archive.appendingPathComponent("dSYMs"), withIntermediateDirectories: true)
        let app = ["CFBundleIdentifier": plan.app.bundleIdentifier,
                   "CFBundleShortVersionString": plan.release.marketingVersion, "CFBundleVersion": plan.release.build]
        try PropertyListSerialization.data(fromPropertyList: ["ApplicationProperties": app], format: .xml, options: 0)
            .write(to: archive.appendingPathComponent("Info.plist"))
        try PropertyListSerialization.data(fromPropertyList: ["method": "app-store-connect"], format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: plan.export.optionsPath))
        let inspector = XcodeReleaseBuildArtifactInspector(runner: ScriptedCommandRunner([]))
        try await inspector.sealCleanBuildProvenance(plan: plan, attemptID: UUID().uuidString)
        await #expect(throws: ReleasePlanValidationError.self) {
            _ = try await inspector.inspect(plan: plan, executionPath: .cleanBuild, requiresIPA: false)
        }

        let appDir = archive.appendingPathComponent("Products/Applications/PellarSample.app", isDirectory: true)
        try files.createDirectory(at: appDir, withIntermediateDirectories: true)
        var fixedBuild = app
        fixedBuild["CFBundleVersion"] = "1"
        try PropertyListSerialization.data(fromPropertyList: fixedBuild, format: .xml, options: 0)
            .write(to: appDir.appendingPathComponent("Info.plist"))
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: inspector,
            configuration: try XcodeBuildAdapterConfiguration(projectDirectory: checkout.path, executionPath: .cleanBuild)
        )
        let archiveStep = try #require(plan.steps.first { $0.kind == .archive })
        let attempt = UUID().uuidString
        func checkProvenanceRecovery(_ context: ReleaseObservationContext) async throws {
            let observation = try await adapter.observe(plan: plan, step: archiveStep, artifactFingerprint: nil, context: context)
            #expect(observation.state == .unknown)
            #expect(observation.recoverySuggestion?.contains("provenance") == true)
            #expect(observation.recoverySuggestion?.contains("commit the change") == false)
        }
        try files.removeItem(atPath: plan.archive.path + ".pellar-provenance.json")
        try await checkProvenanceRecovery(.init(attemptID: attempt))
        try await inspector.sealCleanBuildProvenance(plan: plan, attemptID: attempt)
        try await checkProvenanceRecovery(.none)
        try await checkProvenanceRecovery(.init(attemptID: UUID().uuidString))
        let observation = try await adapter.observe(plan: plan, step: archiveStep, artifactFingerprint: nil,
                                                    context: .init(attemptID: attempt))
        #expect(observation.state == .unknown)
        #expect(observation.recoverySuggestion?.contains("$(CURRENT_PROJECT_VERSION)") == true)
        #expect(observation.recoverySuggestion?.contains("do not resume") == true)
        #expect(observation.recoverySuggestion?.contains("Move confirmed stale output") == false)
        try Data("changed".utf8).write(to: appDir.appendingPathComponent("binary"))
        try await checkProvenanceRecovery(.init(attemptID: attempt))
    }
}
