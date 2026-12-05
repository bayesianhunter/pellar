import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("Pinned registered Xcode build configuration")
struct XcodeBuildOverridesTests {
    @Test("the isolated Foundation home is bound to HOME for Xcode only")
    func isolatedXcodeHome() throws {
        let parent = ["HOME": "/daily", "CFFIXED_USER_HOME": "/isolated", "ASC_KEY": "synthetic"]
        let environment = XcodeBuildAdapterConfiguration.xcodeEnvironment(from: parent)
        #expect(environment == ["HOME": "/isolated", "CFFIXED_USER_HOME": "/isolated"])
        let command = try CommandSpec(executable: .absolutePath("/usr/bin/xcodebuild"),
            environment: environment, workingDirectory: "/repo")
        #expect(command.environment == environment)
        #expect(throws: CommandBoundaryError.self) {
            try CommandSpec(executable: .absolutePath("/usr/bin/git"), environment: environment, workingDirectory: "/repo")
        }
        #expect(throws: CommandBoundaryError.self) {
            try CommandSpec(executable: .absolutePath("/usr/bin/xcodebuild"),
                environment: ["HOME": "/daily", "CFFIXED_USER_HOME": "/isolated"], workingDirectory: "/repo")
        }
    }

    private func fixture(_ text: String = "DIAGNOSTICS_ENABLED = YES\nSENTRY_DSN = https:/$()/example.test/1\n") throws -> (URL, XcodeBuildOverrides) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xcode-overrides-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Release.xcconfig")
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return (root, .init(derivedDataPath: "build/ArchiveDerivedData",
            clonedSourcePackagesDirPath: "build/ArchivePackages", packageCachePath: "build/Shared Cache", configurationFile: .init(
            path: "Release.xcconfig", sha256: try ArtifactHashing.sha256(of: file))))
    }

    @Test("unconfigured archives isolate checkout work and reuse the native download cache")
    func automaticBuildPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-defaults-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("first"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("second"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first").resolvingSymlinksInPath()
        let second = root.appendingPathComponent("second").resolvingSymlinksInPath()
        func paths(_ directory: URL) throws -> [String] {
            let configuration = try XcodeBuildAdapterConfiguration(projectDirectory: directory.path,
                projectPath: directory.appendingPathComponent("App.xcodeproj").path,
                executionPath: .cleanBuild, environment: [:])
            let adapter = XcodeBuildExecutionAdapter(runner: ScriptedCommandRunner([]), configuration: configuration,
                buildProcesses: { .init(processes: []) })
            let command = try adapter.archiveCommand(plan: BuildPipelineTestSupport.plan(root: directory))
            #expect(Array(command.arguments.dropFirst(2).prefix(6)) == (try XcodeBuildOverrides().arguments(in: directory.path)))
            return ["-derivedDataPath", "-clonedSourcePackagesDirPath", "-packageCachePath"].map { flag in
                command.arguments.firstIndex(of: flag).map { command.arguments[$0 + 1] } ?? ""
            }
        }
        let a = try paths(first), b = try paths(second)
        #expect(a.allSatisfy { !$0.isEmpty })
        #expect(a[0] != b[0] && a[1] != b[1])
        #expect(a[1] == a[0] + "/SourcePackages")
        #expect(!a[0].hasPrefix(first.path + "/"))
        #expect(a[2] == b[2])
        #expect(a[2] == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/org.swift.swiftpm").path)
        #expect(try paths(first) == a)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        #expect(try paths(alias) == a)
        #expect(try FileManager.default.contentsOfDirectory(atPath: first.path).isEmpty)
    }

    @Test("partial overrides preserve explicit paths and fill the remaining defaults")
    func partialBuildPaths() throws {
        let arguments = try XcodeBuildOverrides(derivedDataPath: "build/Custom").arguments(in: "/repo")
        #expect(arguments.prefix(2) == ["-derivedDataPath", "/repo/build/Custom"])
        #expect(arguments.contains("-clonedSourcePackagesDirPath"))
        #expect(arguments.contains("/repo/build/Custom/SourcePackages"))
        #expect(arguments.contains("-packageCachePath"))
    }

    @Test("passes only paths to Xcode and rechecks pinned content before archive")
    func archiveArgumentsAndDrift() throws {
        let (root, overrides) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = try XcodeBuildAdapterConfiguration(
            projectDirectory: root.path,
            projectPath: root.appendingPathComponent("App.xcodeproj").path,
            executionPath: .cleanBuild, environment: [:], buildOverrides: overrides)
        let adapter = XcodeBuildExecutionAdapter(runner: ScriptedCommandRunner([]), configuration: configuration)
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let command = try adapter.archiveCommand(plan: plan)
        #expect(command.arguments.contains("-derivedDataPath"))
        #expect(command.arguments.contains("-clonedSourcePackagesDirPath"))
        #expect(command.arguments.contains(root.appendingPathComponent("build/ArchivePackages").path))
        #expect(command.arguments.contains("-packageCachePath"))
        #expect(command.arguments.contains(root.appendingPathComponent("build/Shared Cache").path))
        #expect(command.arguments.contains(root.appendingPathComponent("build/ArchiveDerivedData").path))
        #expect(command.arguments.contains("-xcconfig"))
        #expect(command.arguments.contains(root.appendingPathComponent("Release.xcconfig").path))
        #expect(!command.arguments.contains(where: { $0.contains("example.test") }))
        let values = try overrides.sensitiveValues(in: root.path)
        #expect(values.contains("https://example.test/1"))
        try Data("DIAGNOSTICS_ENABLED = NO\n".utf8).write(to: root.appendingPathComponent("Release.xcconfig"))
        #expect(throws: (any Error).self) { try adapter.archiveCommand(plan: plan) }
    }

    @Test("rejects escaping paths", arguments: ["../other", "/absolute", "build/../other", "build//cache"])
    func pathBoundary(_ path: String) throws {
        let (root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: (any Error).self) {
            try XcodeBuildOverrides(derivedDataPath: path).arguments(in: root.path)
        }
        #expect(throws: (any Error).self) {
            try XcodeBuildOverrides(clonedSourcePackagesDirPath: path).arguments(in: root.path)
        }
        #expect(throws: (any Error).self) {
            try XcodeBuildOverrides(packageCachePath: path).arguments(in: root.path)
        }
    }

    @Test("rejects unpinned includes and readable-by-others files")
    func includesAndPermissions() throws {
        let (root, overrides) = try fixture("#include \"Other.xcconfig\"\n")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: (any Error).self) { try overrides.arguments(in: root.path) }
        let (other, readable) = try fixture()
        defer { try? FileManager.default.removeItem(at: other) }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: other.appendingPathComponent("Release.xcconfig").path)
        #expect(throws: (any Error).self) { try readable.arguments(in: other.path) }
    }

    @Test("a symlink cannot redirect the cache outside the checkout")
    func symlinkBoundary() throws {
        let (root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("outside").path, withDestinationPath: "/private/tmp")
        #expect(throws: (any Error).self) {
            try XcodeBuildOverrides(derivedDataPath: "outside/cache").arguments(in: root.path)
        }
        #expect(throws: (any Error).self) {
            try XcodeBuildOverrides(clonedSourcePackagesDirPath: "outside/cache").arguments(in: root.path)
        }
        #expect(throws: (any Error).self) {
            try XcodeBuildOverrides(packageCachePath: "outside/cache").arguments(in: root.path)
        }
    }

    @Test("old overrides decode and receive the unconfigured package defaults")
    func omittedPackageDirectory() throws {
        let overrides = try JSONDecoder().decode(XcodeBuildOverrides.self,
            from: Data(#"{"derivedDataPath":"build/DerivedData"}"#.utf8))
        #expect(overrides.clonedSourcePackagesDirPath == nil)
        #expect(overrides.packageCachePath == nil)
        let arguments = try overrides.arguments(in: "/repo")
        #expect(arguments.prefix(4) == ["-derivedDataPath", "/repo/build/DerivedData", "-clonedSourcePackagesDirPath", "/repo/build/DerivedData/SourcePackages"])
        #expect(arguments.contains("-packageCachePath"))
    }

    @Test("a portable user cache path reuses downloads across worktrees")
    func userCacheDirectory() throws {
        let overrides = XcodeBuildOverrides(packageCachePath: "~/Library/Caches/org.swift.swiftpm")
        let arguments = try overrides.arguments(in: "/repo")
        #expect(Array(arguments.suffix(2)) == ["-packageCachePath", FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/org.swift.swiftpm").path])
        let other = try overrides.arguments(in: "/other")
        #expect(other.suffix(2) == arguments.suffix(2))
        #expect(other.prefix(4) != arguments.prefix(4))
        for path in ["~/Library/Caches/../outside", "~/Library/Caches/", "~/Other/cache"] {
            #expect(throws: (any Error).self) {
                try XcodeBuildOverrides(packageCachePath: path).arguments(in: "/repo")
            }
        }
    }

    @Test("archive command rejects an active build before dispatch")
    func archiveRejectsBusyPaths() throws {
        let (root, overrides) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = try XcodeBuildAdapterConfiguration(projectDirectory: root.path,
            projectPath: root.appendingPathComponent("App.xcodeproj").path,
            executionPath: .cleanBuild, environment: [:], buildOverrides: overrides)
        let peer = XcodeBuildProcess(pid: 123,
            arguments: ["-derivedDataPath", "build/ArchiveDerivedData"], workingDirectory: root.path)
        let adapter = XcodeBuildExecutionAdapter(runner: ScriptedCommandRunner([]), configuration: configuration,
            buildProcesses: { .init(processes: [peer]) })
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let error = #expect(throws: OpsError.self) { try adapter.archiveCommand(plan: plan) }
        #expect(error?.code == .configurationError)
        #expect(error?.details?["status"] == .string("blocked"))
    }

    @Test("an archive conflict closes the invocation as provably undispatched")
    func archiveConflictIsNotAnAmbiguousWrite() async throws {
        let (root, overrides) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let runner = ScriptedCommandRunner([
            .init(standardOutput: plan.source.commit + "\n", exitCode: 0, durationMilliseconds: 0, terminationReason: .exited),
            .init(exitCode: 0, durationMilliseconds: 0, terminationReason: .exited)])
        let configuration = try XcodeBuildAdapterConfiguration(projectDirectory: root.path,
            projectPath: root.appendingPathComponent("App.xcodeproj").path,
            executionPath: .cleanBuild, environment: [:], buildOverrides: overrides)
        let peer = XcodeBuildProcess(pid: 124, arguments: ["-derivedDataPath", "build/ArchiveDerivedData"], workingDirectory: root.path)
        let adapter = XcodeBuildExecutionAdapter(runner: runner, configuration: configuration,
            buildProcesses: { .init(processes: [peer]) })
        let step = try #require(plan.steps.first { $0.kind == .archive })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: "fixture-attempt", artifactFingerprint: nil)
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.evidence["command_dispatched"] == .bool(false))
        #expect(await runner.commands().allSatisfy { $0.arguments.first != "-project" })
    }
}
