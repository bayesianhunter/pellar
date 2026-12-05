import Foundation
import Testing

/// Real-FD smoke tests: every in-process test routes
/// output through injected channels, so these run the built executables as
/// subprocesses and assert the actual stdout/stderr file descriptors.
/// Anchor class so `Bundle(for:)` resolves the .xctest bundle this test code
/// lives in; the built executables sit next to it in the products directory.
private final class BundleFinder {}

@Suite("Subprocess stdout/stderr separation", .serialized)
struct SubprocessSmokeTests {
    private static var productsDirectory: URL {
        Bundle(for: BundleFinder.self).bundleURL.deletingLastPathComponent()
    }

    private struct SubprocessResult {
        var exitCode: Int32
        var stdout: String
        var stderr: String
    }

    private func runExecutable(
        _ name: String,
        _ arguments: [String],
        environment: [String: String]
    ) throws -> SubprocessResult {
        let executable = Self.productsDirectory.appendingPathComponent(name)
        try #require(
            FileManager.default.fileExists(atPath: executable.path),
            "built executable not found at \(executable.path)"
        )
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return SubprocessResult(
            exitCode: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }

    @Test("version --json: envelope on real stdout, real stderr empty, exit 0")
    func versionSeparation() throws {
        let result = try runExecutable(
            "pellar",
            ["version", "--json"],
            environment: ["PATH": "/usr/bin:/bin"]
        )
        #expect(result.exitCode == 0)
        #expect(result.stderr.isEmpty)
        let lines = result.stdout.split(whereSeparator: \.isNewline)
        #expect(lines.count == 1)
        #expect(result.stdout.contains(#""ok":true"#))
        #expect(result.stdout.contains(#""command":"pellar version""#))
    }

    @Test("doctor --json with no credentials: envelope on stdout, mirror on stderr, exit 78")
    func doctorFailureSeparation() throws {
        // Minimal environment: no ASC_* variables and no HOME, so credential
        // resolution must fail deterministically regardless of this machine.
        let result = try runExecutable(
            "pellar",
            ["reports", "doctor", "--json"],
            environment: ["PATH": "/usr/bin:/bin"]
        )
        #expect(result.exitCode == 78)
        let lines = result.stdout.split(whereSeparator: \.isNewline)
        #expect(lines.count == 1)
        #expect(result.stdout.contains(#""code":"configuration_error""#))
        #expect(result.stderr.contains("configuration_error"))
        #expect(!result.stderr.contains("{\""))
    }

    /// A trap would kill the in-process test runner, so only a subprocess can prove its absence.
    @Test("--limit Int.max exits 64 with an envelope instead of trapping")
    func extremeLimitDoesNotTrap() throws {
        let result = try runExecutable(
            "pellar",
            ["builds", "list", "--limit", "9223372036854775807", "--json"],
            environment: ["PATH": "/usr/bin:/bin"]
        )
        // 133 = 128 + SIGTRAP(5), the pre-fix crash signature.
        #expect(result.exitCode != 133)
        #expect(result.exitCode == 64)
        let lines = result.stdout.split(whereSeparator: \.isNewline)
        #expect(lines.count == 1)
        #expect(result.stdout.contains(#""code":"usage_error""#))
        #expect(result.stdout.contains(#""ok":false"#))
    }

    @Test("a limit inside the documented cap still reaches normal execution")
    func limitWithinCapRuns() throws {
        // No credentials in this environment, so it must fail at the
        // credential stage (78) — proving --limit passed validation rather
        // than being rejected as usage.
        let result = try runExecutable(
            "pellar",
            ["builds", "list", "--limit", "1000", "--json"],
            environment: ["PATH": "/usr/bin:/bin"]
        )
        #expect(result.exitCode == 78)
        #expect(result.stdout.contains(#""code":"configuration_error""#))
    }

    @Test("catalog rejects a flag from another development command")
    func catalogRejectsUpstreamFlag() throws {
        let result = try runExecutable(
            "pellar-dev",
            ["catalog", "--check", "--prepare"],
            environment: ["PATH": "/usr/bin:/bin"]
        )
        #expect(result.exitCode == 1)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.contains("--prepare"))
    }

    @Test("human-mode failure: stdout stays completely empty on the real FD")
    func humanFailureKeepsStdoutEmpty() throws {
        let result = try runExecutable(
            "pellar",
            ["frobnicate"],
            environment: ["PATH": "/usr/bin:/bin"]
        )
        #expect(result.exitCode == 64)
        #expect(result.stdout.isEmpty)
        #expect(!result.stderr.isEmpty)
    }
}
