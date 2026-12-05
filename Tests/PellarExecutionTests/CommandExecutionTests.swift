import PellarCore
import PellarExecution
import Foundation
import Testing

@Suite("command execution boundary")
struct CommandExecutionTests {
    private let workingDirectory = FileManager.default.temporaryDirectory.standardized.path

    @Test("boundary forbids shells, ambient environment, and uncontrolled PATH lookup")
    func boundaryValidation() {
        #expect(throws: CommandBoundaryError.self) {
            _ = try CommandSpec(
                executable: .absolutePath("/bin/sh"),
                arguments: ["-c", "echo unsafe"],
                workingDirectory: workingDirectory
            )
        }
        #expect(throws: CommandBoundaryError.self) {
            _ = try CommandSpec(
                executable: .allowedPathName("curl"),
                workingDirectory: workingDirectory
            )
        }
        #expect(throws: CommandBoundaryError.self) {
            _ = try CommandSpec(
                executable: .absolutePath("/usr/bin/printf"),
                environment: ["ASC_PRIVATE_KEY": "must-not-pass"],
                workingDirectory: workingDirectory
            )
        }
        #expect(throws: CommandBoundaryError.self) {
            _ = try CommandSpec(
                executable: .allowedPathName("xcodebuild"),
                environment: ["PATH": "/tmp/attacker-controlled"],
                workingDirectory: workingDirectory
            )
        }
    }

    @Test("real runner captures independent stdout and stderr and exit status")
    func realRunnerSuccessAndNonzero() async throws {
        let runner = SwiftSubprocessCommandRunner()
        let success = try CommandSpec(
            executable: .absolutePath("/usr/bin/printf"),
            arguments: ["hello"],
            workingDirectory: workingDirectory
        )
        let successResult = await runner.run(success)
        #expect(successResult.succeeded)
        #expect(successResult.standardOutput == "hello")
        #expect(successResult.standardError.isEmpty)

        let bothStreams = try CommandSpec(
            executable: .absolutePath("/usr/bin/perl"),
            arguments: ["-e", #"print STDOUT "out"; print STDERR "err";"#],
            workingDirectory: workingDirectory
        )
        let bothResult = await runner.run(bothStreams)
        #expect(bothResult.succeeded)
        #expect(bothResult.standardOutput == "out")
        #expect(bothResult.standardError == "err")

        let failure = try CommandSpec(
            executable: .absolutePath("/usr/bin/false"),
            workingDirectory: workingDirectory
        )
        let failureResult = await runner.run(failure)
        #expect(failureResult.terminationReason == .exited)
        #expect(failureResult.exitCode == 1)
        #expect(!failureResult.succeeded)
    }

    @Test("absolute tools receive a fixed system PATH for child helpers")
    func fixedSystemPath() async throws {
        let runner = SwiftSubprocessCommandRunner()
        let spec = try CommandSpec(
            executable: .absolutePath("/usr/bin/perl"),
            arguments: ["-e", #"print $ENV{"PATH"};"#],
            workingDirectory: workingDirectory
        )

        let result = await runner.run(spec)
        #expect(result.succeeded)
        #expect(result.standardOutput == "/usr/bin:/bin")
    }

    @Test("real runner enforces total and per-line output limits")
    func outputLimits() async throws {
        let runner = SwiftSubprocessCommandRunner()
        let totalOverflow = try CommandSpec(
            executable: .absolutePath("/usr/bin/printf"),
            arguments: ["%s", String(repeating: "output line\n", count: 64)],
            workingDirectory: workingDirectory,
            outputLimitBytes: 256,
            lineLimitBytes: 64,
            timeoutSeconds: 30
        )
        let totalResult = await runner.run(totalOverflow)
        #expect(totalResult.terminationReason == .outputLimitExceeded,
                "Actual runner result: \(totalResult.evidence)")

        let longLine = try CommandSpec(
            executable: .absolutePath("/usr/bin/printf"),
            arguments: [String(repeating: "x", count: 128)],
            workingDirectory: workingDirectory,
            outputLimitBytes: 256,
            lineLimitBytes: 64
        )
        #expect(await runner.run(longLine).terminationReason == .outputLimitExceeded)

        let combinedOverflow = try CommandSpec(
            executable: .absolutePath("/usr/bin/perl"),
            arguments: ["-e", #"print STDOUT "x" x 160; print STDERR "y" x 160;"#],
            workingDirectory: workingDirectory,
            outputLimitBytes: 300,
            lineLimitBytes: 200
        )
        #expect(await runner.run(combinedOverflow).terminationReason == .outputLimitExceeded)
    }

    @Test("logged commands drain output larger than the in-memory limit without killing the process")
    func loggedLongOutput() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = SwiftSubprocessCommandRunner()
        let spec = try CommandSpec(
            executable: .absolutePath("/usr/bin/perl"),
            arguments: [
                "-e",
                #"for (1..9216) { print STDOUT (("x" x 1024) . "\n") } print STDERR "done\n";"#,
            ],
            workingDirectory: workingDirectory,
            logDirectory: root.path,
            logStem: "long-output",
            outputLimitBytes: 256,
            lineLimitBytes: 64,
            timeoutSeconds: 10
        )
        let result = await runner.run(spec)
        #expect(result.succeeded)
        #expect(result.terminationReason == .exited)
        #expect(result.standardOutput.utf8.count == 64)
        #expect(result.standardError.contains("done"))
        let stdout = try #require(result.standardOutputLog)
        #expect(stdout.byteCount > 8 * 1_024 * 1_024)
        #expect(try ArtifactHashing.sha256(of: URL(fileURLWithPath: stdout.path)) == stdout.sha256)
        let permissions = try FileManager.default.attributesOfItem(atPath: stdout.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
    }

    @Test("real runner timeout cancels an isolated process group")
    func timeout() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pidFile = root.appendingPathComponent("child.pid").path
        // Only killing the whole process group ends the grandchild; check its fate, not wall time.
        let runner = SwiftSubprocessCommandRunner()
        let spec = try CommandSpec(
            executable: .absolutePath("/usr/bin/perl"),
            arguments: ["-e", #"my $p = fork(); if ($p == 0) { exec "/bin/sleep", "300" } open(my $f, ">", $ARGV[0]); print $f $p; close($f); waitpid($p, 0);"#, pidFile],
            workingDirectory: workingDirectory,
            timeoutSeconds: 3,
            teardownGraceSeconds: 0
        )
        let result = await runner.run(spec)
        #expect(result.terminationReason == .timedOut)
        #expect(result.durationMilliseconds < 300_000)
        let text = try String(contentsOfFile: pidFile, encoding: .utf8)
        let child = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        // Reaping by launchd is asynchronous; wait for the outcome itself.
        var alive = true
        for _ in 0..<600 where alive {
            alive = kill(child, 0) == 0 || errno != ESRCH
            if alive { try await Task.sleep(for: .milliseconds(50)) }
        }
        if alive { kill(child, SIGKILL) }
        #expect(!alive, "the grandchild outlived the timed-out process group")
    }

    @Test("caller cancellation is distinct from timeout")
    func cancellation() async throws {
        let runner = SwiftSubprocessCommandRunner()
        let spec = try CommandSpec(
            executable: .absolutePath("/bin/sleep"),
            arguments: ["5"],
            workingDirectory: workingDirectory,
            timeoutSeconds: 10,
            teardownGraceSeconds: 0
        )
        let task = Task { await runner.run(spec) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        #expect(await task.value.terminationReason == .cancelled)
    }

    @Test("redaction happens before command output becomes evidence")
    func redaction() async throws {
        let vault = SecretVault()
        let secret = "super-secret-token"
        vault.register(secret)
        let runner = SwiftSubprocessCommandRunner(
            redactor: CommandOutputRedactor { vault.redact($0) }
        )
        let spec = try CommandSpec(
            executable: .absolutePath("/usr/bin/printf"),
            arguments: [secret],
            workingDirectory: workingDirectory
        )
        let result = await runner.run(spec)
        #expect(result.standardOutput == "[REDACTED]")
        #expect(!String(describing: result.evidence).contains(secret))
    }

    @Test("persistable command identity never contains raw argv or environment values")
    func safeCommandIdentity() throws {
        let secret = "eyJheader.payload.signature"
        let spec = try CommandSpec(
            executable: .absolutePath("/usr/bin/xcrun"),
            arguments: ["provider", "--token", secret],
            environment: ["HOME": "/private/tmp/credential-provider"],
            workingDirectory: workingDirectory
        )
        let persisted = String(describing: spec.safeEvidence)
        #expect(!persisted.contains(secret))
        #expect(!persisted.contains("credential-provider"))
        #expect(persisted.contains("command_argv_count"))
    }
}
