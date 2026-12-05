import Foundation
import Testing

private final class XcodePermissionBundleAnchor {}

@Suite("Native process metadata permission coverage", .serialized)
struct XcodeBuildPathPermissionTests {
    private struct Result {
        let status: Int32
        let output: Data
        let error: Data
    }

    private func run(_ executable: String, _ arguments: [String], in directory: URL,
                     environment: [String: String]) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        let output = Pipe(), error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        let errors = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return .init(status: process.terminationStatus, output: bytes, error: errors)
    }

    @Test("denied external metadata is unknown while the same live process is a proven conflict without restriction")
    func deniedMetadataCannotPass() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-permission-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Fixture.xcodeproj"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var environment = ["PATH": "/usr/bin:/bin", "HOME": home.path, "CFFIXED_USER_HOME": home.path,
                           "PELLAR_CONFIG": home.appendingPathComponent("config.json").path,
                           "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"]
        if let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { environment["DEVELOPER_DIR"] = developer }

        let source = root.appendingPathComponent("fixture.c")
        // A native process preserves argv/cwd inspection without compiling an app.
        try "#include <unistd.h>\nint main(void) { char c; while (read(0, &c, 1) > 0) {} return 0; }\n"
            .write(to: source, atomically: true, encoding: .utf8)
        let executable = root.appendingPathComponent("xcodebuild")
        let compile = try run("/usr/bin/xcrun", ["clang", source.path, "-o", executable.path], in: root, environment: environment)
        try #require(compile.status == 0, "Native fixture compilation failed: \(String(decoding: compile.error, as: UTF8.self))")
        for arguments in [["init", "-q"], ["remote", "add", "origin", "https://github.com/example-owner/permission-fixture.git"],
                          ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "Fixture"]] {
            let result = try run("/usr/bin/git", ["-c", "core.hooksPath=/dev/null"] + arguments, in: root, environment: environment)
            try #require(result.status == 0)
        }
        let registry = root.appendingPathComponent("registry")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let descriptor: [String: Any] = [
            "schemaVersion": "pellar/1.0.0", "id": "permission-fixture", "repository": ["host": "github.com", "path": "example-owner/permission-fixture"],
            "xcode": ["kind": "project", "path": "Fixture.xcodeproj", "scheme": "Fixture", "configuration": "Release",
                      "buildOverrides": ["derivedDataPath": "build/Work", "clonedSourcePackagesDirPath": "build/Packages", "packageCachePath": "build/Cache"]],
            "expectedBundleIdentifier": "com.example.Fixture", "expectedTeamID": "EXAMPLE123",
            "sourcePolicy": "AGENTS.md", "releaseEnabled": false]
        try JSONSerialization.data(withJSONObject: descriptor).write(to: registry.appendingPathComponent("permission-fixture.json"))

        let child = Process(), input = Pipe()
        child.executableURL = executable
        child.currentDirectoryURL = root
        child.environment = environment
        child.arguments = ["-project", root.appendingPathComponent("Fixture.xcodeproj").path,
                           "-derivedDataPath", root.appendingPathComponent("build/Work").path,
                           "-clonedSourcePackagesDirPath", root.appendingPathComponent("build/Packages").path,
                           "-packageCachePath", root.appendingPathComponent("build/Cache").path]
        child.standardInput = input
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }

        let cli = Bundle(for: XcodePermissionBundleAnchor.self).bundleURL.deletingLastPathComponent().appendingPathComponent("pellar")
        try #require(FileManager.default.isExecutableFile(atPath: cli.path))
        let arguments = ["projects", "check-build-paths", "permission-fixture", "--checkout", root.path,
                         "--registry-directory", registry.path, "--json", "--non-interactive"]
        let normal = try run(cli.path, arguments, in: root, environment: environment)
        let normalJSON = try #require(JSONSerialization.jsonObject(with: normal.output) as? [String: Any])
        let failure = try #require(normalJSON["error"] as? [String: Any])
        let details = try #require(failure["details"] as? [String: Any])
        let conflicts = try #require(details["conflicts"] as? [[String: Any]])
        #expect(normal.status == 78)
        #expect(details["status"] as? String == "blocked")
        #expect(conflicts.contains { ($0["pid"] as? NSNumber)?.int32Value == child.processIdentifier })
        try #require(child.isRunning)

        let profile = "(version 1)(allow default)(deny process-info-pidinfo)(allow process-info-pidinfo (target self))"
        let restricted = try run("/usr/bin/sandbox-exec", ["-p", profile, cli.path] + arguments, in: root, environment: environment)
        #expect(restricted.status == 0, "\(String(decoding: restricted.error, as: UTF8.self))")
        let restrictedJSON = try #require(JSONSerialization.jsonObject(with: restricted.output) as? [String: Any])
        let data = try #require(restrictedJSON["data"] as? [String: Any])
        #expect(data["status"] as? String == "unknown")
        #expect(!(try #require(data["coverageGaps"] as? [String])).isEmpty)
        #expect(child.isRunning)
    }
}
