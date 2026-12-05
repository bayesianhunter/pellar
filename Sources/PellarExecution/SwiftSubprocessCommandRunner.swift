import PellarCore
import CryptoKit
import Darwin
import Foundation
import Subprocess

public struct SwiftSubprocessCommandRunner: CommandRunning, Sendable {
    private let redactor: CommandOutputRedactor
    private let pinnedArchiveRedactor: CommandOutputRedactor

    public init(redactor: CommandOutputRedactor = .passthrough, pinnedArchiveValues: [String] = []) {
        self.redactor = redactor
        let settings = SecretVault()
        for value in pinnedArchiveValues { settings.registerSensitive(value) }
        pinnedArchiveRedactor = CommandOutputRedactor { line in
            // Xcode prints evaluated values, including expansions absent from the source xcconfig.
            if let assignment = line.prefixMatch(of: #/^[ \t]+(?:export[ \t]+)?[\w.-]+(?:\[[^\]]*\])*[ \t]*\\?=[ \t]*/#) {
                return redactor.redact(String(assignment.output)) + "[REDACTED]" + (line.hasSuffix("\n") ? "\n" : "")
            }
            return redactor.redact(settings.redact(line, preservingJSON: false))
        }
    }

    public func run(_ spec: CommandSpec) async -> CommandResult {
        let start = Date()
        let cancellation = CancellationFlag()

        return await withTaskCancellationHandler {
            await withTaskGroup(of: RaceResult.self, returning: CommandResult.self) { group in
                group.addTask {
                    .command(await execute(spec, redactor: redactor, startedAt: start))
                }
                group.addTask {
                    do {
                        try await Task.sleep(for: .seconds(spec.timeoutSeconds))
                        return .timeout
                    } catch {
                        return .timerCancelled
                    }
                }

                guard let first = await group.next() else {
                    return CommandResult(
                        standardError: "Command runner ended without a result.",
                        durationMilliseconds: Self.elapsedMilliseconds(since: start),
                        terminationReason: .spawnFailed
                    )
                }
                group.cancelAll()

                if cancellation.isCancelled {
                    while await group.next() != nil {}
                    return CommandResult(
                        durationMilliseconds: Self.elapsedMilliseconds(since: start),
                        terminationReason: .cancelled
                    )
                }

                switch first {
                case .command(let result):
                    return result
                case .timeout:
                    // Wait for swift-subprocess to TERM, then KILL, the process group.
                    while await group.next() != nil {}
                    return CommandResult(
                        durationMilliseconds: Self.elapsedMilliseconds(since: start),
                        terminationReason: .timedOut
                    )
                case .timerCancelled:
                    while let next = await group.next() {
                        if case .command(let result) = next { return result }
                    }
                    return CommandResult(
                        durationMilliseconds: Self.elapsedMilliseconds(since: start),
                        terminationReason: .cancelled
                    )
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    package func configuration(for spec: CommandSpec) -> Configuration {
        var platform = PlatformOptions()
        platform.createSession = true
        platform.teardownSequence = [
            .gracefulShutDown(
                toProcessGroup: true,
                allowedDurationToNextStep: .seconds(spec.teardownGraceSeconds)
            )
        ]
        let executable: Executable = switch spec.executable {
        case .absolutePath(let path): .path(.init(path))
        case .allowedPathName(let name): .name(name)
        }
        var environment = Dictionary(uniqueKeysWithValues: spec.environment.map {
            (Environment.Key(rawValue: $0.key)!, $0.value)
        })
        // Callers cannot supply PATH: tools such as xcodebuild must not spawn
        // workspace-local shims.
        environment["PATH"] = "/usr/bin:/bin"
        return Configuration(
            executable: executable,
            arguments: Arguments(spec.arguments),
            environment: .custom(environment),
            workingDirectory: .init(spec.workingDirectory),
            platformOptions: platform
        )
    }

    private func execute(
        _ spec: CommandSpec,
        redactor: CommandOutputRedactor,
        startedAt: Date
    ) async -> CommandResult {
        do {
            if let directory = spec.logDirectory, let stem = spec.logStem {
                let usesPinnedSettings = spec.arguments.last == "archive" && spec.arguments.contains("-xcconfig")
                return try await executeLogged(
                    spec, directory: directory, stem: stem,
                    redactor: usesPinnedSettings ? pinnedArchiveRedactor : redactor, startedAt: startedAt
                )
            }
            let result = try await Subprocess.run(
                configuration(for: spec),
                input: .none,
                output: .string(limit: spec.outputLimitBytes),
                error: .string(limit: spec.outputLimitBytes)
            )
            let rawStdout = result.standardOutput
            let rawStderr = result.standardError
            let stdout = redactor.redact(rawStdout)
            let stderr = redactor.redact(rawStderr)
            let (combinedBytes, overflowed) = rawStdout.utf8.count.addingReportingOverflow(
                rawStderr.utf8.count
            )
            if overflowed || combinedBytes > spec.outputLimitBytes
                || Self.hasOversizedLine(rawStdout, limit: spec.lineLimitBytes)
                || Self.hasOversizedLine(rawStderr, limit: spec.lineLimitBytes)
            {
                return CommandResult(
                    standardOutput: Self.bounded(stdout, bytes: spec.lineLimitBytes),
                    standardError: Self.bounded(stderr, bytes: spec.lineLimitBytes),
                    durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                    terminationReason: .outputLimitExceeded
                )
            }
            switch result.terminationStatus {
            case .exited(let code):
                return CommandResult(
                    standardOutput: stdout,
                    standardError: stderr,
                    exitCode: Int32(code),
                    durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                    terminationReason: .exited
                )
            case .signaled(let signal):
                return CommandResult(
                    standardOutput: stdout,
                    standardError: stderr,
                    signal: Int32(signal),
                    durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                    terminationReason: .signaled
                )
            }
        } catch is CancellationError {
            return CommandResult(
                durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                terminationReason: .cancelled
            )
        } catch let error as SubprocessError where error.code == .outputLimitExceeded {
            return CommandResult(
                standardError: "Subprocess output exceeded the configured byte or line limit.",
                durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                terminationReason: .outputLimitExceeded
            )
        } catch {
            return CommandResult(
                standardError: redactor.redact(error.localizedDescription),
                durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                terminationReason: .spawnFailed
            )
        }
    }

    private func executeLogged(
        _ spec: CommandSpec,
        directory: String,
        stem: String,
        redactor: CommandOutputRedactor,
        startedAt: Date
    ) async throws -> CommandResult {
        do {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: directory),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return CommandResult(
                standardError: "Could not prepare command-log directory: \(redactor.redact(error.localizedDescription))",
                durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                terminationReason: .notStarted
            )
        }
        let stdoutPath = URL(fileURLWithPath: directory)
            .appendingPathComponent("\(stem).stdout.log").path
        let stderrPath = URL(fileURLWithPath: directory)
            .appendingPathComponent("\(stem).stderr.log").path
        let result = try await Subprocess.run(
            configuration(for: spec),
            input: .none,
            output: .sequence,
            error: .sequence
        ) { execution in
            async let stdout = Self.capture(
                execution.standardOutput, at: stdoutPath,
                tailLimit: spec.lineLimitBytes, redactor: redactor
            )
            async let stderr = Self.capture(
                execution.standardError, at: stderrPath,
                tailLimit: spec.lineLimitBytes, redactor: redactor
            )
            return try await (stdout, stderr)
        }
        let (stdout, stderr) = result.closureResult
        switch result.terminationStatus {
        case .exited(let code):
            return CommandResult(
                standardOutput: stdout.tail,
                standardError: stderr.tail,
                exitCode: Int32(code),
                durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                terminationReason: .exited,
                standardOutputLog: stdout.log,
                standardErrorLog: stderr.log
            )
        case .signaled(let signal):
            return CommandResult(
                standardOutput: stdout.tail,
                standardError: stderr.tail,
                signal: Int32(signal),
                durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                terminationReason: .signaled,
                standardOutputLog: stdout.log,
                standardErrorLog: stderr.log
            )
        }
    }

    private struct StreamCapture: Sendable {
        let tail: String
        let log: CommandResult.Log
    }

    private static func capture(
        _ sequence: SubprocessOutputSequence,
        at path: String,
        tailLimit: Int,
        redactor: CommandOutputRedactor
    ) async throws -> StreamCapture {
        let descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw CommandBoundaryError(issues: ["could not create command log at \(path)"])
        }
        defer { close(descriptor) }

        var hasher = SHA256()
        var byteCount = 0
        var tail = Data()
        var pending = Data()
        func persist(_ raw: Data) throws {
            let redacted = Data(redactor.redact(String(decoding: raw, as: UTF8.self)).utf8)
            try writeAll(redacted, to: descriptor, path: path)
            hasher.update(data: redacted)
            byteCount += redacted.count
            tail.append(redacted)
            if tail.count > tailLimit {
                tail.removeFirst(tail.count - tailLimit)
            }
        }
        for try await buffer in sequence {
            pending.append(buffer.withUnsafeBytes { Data($0) })
            // Redact whole lines, not pipe buffers, so a secret split across
            // buffers cannot evade matching.
            while let newline = pending.firstIndex(of: 0x0A) {
                let end = pending.index(after: newline)
                try persist(Data(pending[..<end]))
                pending.removeSubrange(..<end)
            }
        }
        if !pending.isEmpty { try persist(pending) }
        guard fsync(descriptor) == 0 else {
            throw CommandBoundaryError(issues: ["could not sync command log at \(path)"])
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return StreamCapture(
            tail: String(decoding: tail, as: UTF8.self),
            log: .init(path: path, sha256: digest, byteCount: byteCount)
        )
    }

    private static func writeAll(_ data: Data, to descriptor: Int32, path: String) throws {
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(
                    descriptor, bytes.baseAddress!.advanced(by: written), bytes.count - written
                )
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw CommandBoundaryError(issues: ["could not write command log at \(path)"])
                }
                written += count
            }
        }
    }

    private enum RaceResult: Sendable {
        case command(CommandResult)
        case timeout
        case timerCancelled
    }

    private static func elapsedMilliseconds(since start: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(start) * 1_000))
    }

    private static func hasOversizedLine(_ value: String, limit: Int) -> Bool {
        value.split(omittingEmptySubsequences: false, whereSeparator: \Character.isNewline)
            .contains { $0.utf8.count > limit }
    }

    private static func bounded(_ value: String, bytes: Int) -> String {
        guard value.utf8.count > bytes else { return value }
        let prefix = value.utf8.prefix(bytes)
        return String(decoding: prefix, as: UTF8.self) + "\n[OUTPUT TRUNCATED]"
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func cancel() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
