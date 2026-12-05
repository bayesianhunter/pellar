import Foundation

public struct CommandBoundaryError: Error, Equatable, Sendable, LocalizedError {
    public let issues: [String]

    public init(issues: [String]) { self.issues = issues }

    public var errorDescription: String? { issues.joined(separator: "; ") }
}

/// `Subprocess` values stay out of this type, plans and journal evidence.
public struct CommandSpec: Equatable, Sendable {
    public enum Executable: Equatable, Sendable {
        case absolutePath(String)
        case allowedPathName(String)

        public var value: String {
            switch self {
            case .absolutePath(let value), .allowedPathName(let value): value
            }
        }
    }

    /// The only tools that may be found through PATH.
    public static let allowedPathNames: Set<String> = [
        "git", "gh", "plutil", "xcodebuild", "xcrun",
    ]

    /// The runner never inherits the ambient environment.
    public static let allowedEnvironmentKeys: Set<String> = [
        "CI", "DEVELOPER_DIR", "HOME", "LANG", "LC_ALL", "TMPDIR",
    ]

    private static let forbiddenShellNames: Set<String> = [
        "bash", "csh", "dash", "env", "fish", "ksh", "sh", "tcsh", "zsh",
    ]

    public let executable: Executable
    public let arguments: [String]
    public let environment: [String: String]
    public let workingDirectory: String
    public let logDirectory: String?
    public let logStem: String?
    public let outputLimitBytes: Int
    public let lineLimitBytes: Int
    public let timeoutSeconds: Int
    public let teardownGraceSeconds: Int

    public init(
        executable: Executable,
        arguments: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: String,
        logDirectory: String? = nil,
        logStem: String? = nil,
        outputLimitBytes: Int = 2 * 1_024 * 1_024,
        lineLimitBytes: Int = 64 * 1_024,
        timeoutSeconds: Int = 30 * 60,
        teardownGraceSeconds: Int = 5
    ) throws {
        var issues: [String] = []
        let executableValue = executable.value
        let basename = URL(fileURLWithPath: executableValue).lastPathComponent
        if Self.forbiddenShellNames.contains(basename) {
            issues.append("shell executables are forbidden; commands must use argv directly")
        }
        switch executable {
        case .absolutePath(let path):
            if !path.hasPrefix("/") {
                issues.append("absolute executable path must start with /")
            } else if URL(fileURLWithPath: path).standardized.path != path {
                issues.append("absolute executable path must be normalized")
            }
        case .allowedPathName(let name):
            if !Self.allowedPathNames.contains(name) {
                issues.append("PATH executable name is not allowlisted: \(name)")
            }
        }
        if arguments.contains(where: { $0.utf8.contains(0) }) {
            issues.append("argv may not contain NUL bytes")
        }
        let disallowedEnvironment = Set(environment.keys).subtracting(Self.allowedEnvironmentKeys)
        let xcodeHome = environment["CFFIXED_USER_HOME"]
        let permitsXcodeHome = executable == .absolutePath("/usr/bin/xcodebuild")
        let unexpected = permitsXcodeHome ? disallowedEnvironment.subtracting(["CFFIXED_USER_HOME"]) : disallowedEnvironment
        if !unexpected.isEmpty {
            issues.append(
                "environment keys are not allowlisted: \(unexpected.sorted())"
            )
        }
        if permitsXcodeHome, let xcodeHome,
           !xcodeHome.hasPrefix("/") || URL(fileURLWithPath: xcodeHome).standardized.path != xcodeHome
               || environment["HOME"] != xcodeHome {
            issues.append("Xcode CFFIXED_USER_HOME must be an absolute normalized path matching HOME")
        }
        if environment.values.contains(where: { $0.utf8.contains(0) }) {
            issues.append("environment values may not contain NUL bytes")
        }
        if !workingDirectory.hasPrefix("/") {
            issues.append("working directory must be absolute")
        } else if URL(fileURLWithPath: workingDirectory).standardized.path != workingDirectory {
            issues.append("working directory must be normalized")
        }
        if (logDirectory == nil) != (logStem == nil) {
            issues.append("logDirectory and logStem must be supplied together")
        }
        if let logDirectory {
            if !logDirectory.hasPrefix("/")
                || URL(fileURLWithPath: logDirectory).standardized.path != logDirectory
            {
                issues.append("log directory must be absolute and normalized")
            }
        }
        if let logStem,
            logStem.isEmpty || logStem.contains("/") || logStem.contains("..")
                || logStem.utf8.contains(0)
        {
            issues.append("log stem must be one safe path component")
        }
        if outputLimitBytes <= 0 { issues.append("outputLimitBytes must be positive") }
        if lineLimitBytes <= 0 || lineLimitBytes > outputLimitBytes {
            issues.append("lineLimitBytes must be positive and no larger than outputLimitBytes")
        }
        if timeoutSeconds <= 0 { issues.append("timeoutSeconds must be positive") }
        if teardownGraceSeconds < 0 {
            issues.append("teardownGraceSeconds must be non-negative")
        }
        guard issues.isEmpty else { throw CommandBoundaryError(issues: issues) }

        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.logDirectory = logDirectory
        self.logStem = logStem
        self.outputLimitBytes = outputLimitBytes
        self.lineLimitBytes = lineLimitBytes
        self.timeoutSeconds = timeoutSeconds
        self.teardownGraceSeconds = teardownGraceSeconds
    }

    public func recordingLogs(in directory: String, stem: String) throws -> CommandSpec {
        try CommandSpec(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            logDirectory: directory,
            logStem: stem,
            outputLimitBytes: outputLimitBytes,
            lineLimitBytes: lineLimitBytes,
            timeoutSeconds: timeoutSeconds,
            teardownGraceSeconds: teardownGraceSeconds
        )
    }

    /// Environment values are intentionally absent.
    public var diagnosticSummary: String {
        let environmentKeys = environment.keys.sorted().joined(separator: ",")
        return "executable=\(executable.value) argv_count=\(arguments.count) env_keys=\(environmentKeys) cwd=\(workingDirectory)"
    }

    /// Raw argv and environment values are never evidence: either may carry transient credentials.
    public var safeEvidence: [String: JSONValue] {
        [
            "command_executable": .string(
                URL(fileURLWithPath: executable.value).lastPathComponent
            ),
            "command_argv_count": .int(arguments.count),
            "command_environment_keys": .array(
                environment.keys.sorted().map(JSONValue.string)
            ),
        ]
    }
}

extension CommandSpec {
    /// A checkout's own config could otherwise run `core.fsmonitor`, and
    /// optional locks would write to a repository Pellar only observes.
    public static func readOnlyGitArguments(_ arguments: [String]) -> [String] {
        ["-c", "core.fsmonitor=false", "--no-optional-locks"] + arguments
    }
}

public protocol CommandRunning: Sendable {
    func run(_ spec: CommandSpec) async -> CommandResult
}

public struct CommandOutputRedactor: Sendable {
    private let transform: @Sendable (String) -> String

    public init(_ transform: @escaping @Sendable (String) -> String) {
        self.transform = transform
    }

    public func redact(_ value: String) -> String { transform(value) }

    public static let passthrough = CommandOutputRedactor { $0 }
}

public struct CommandResult: Equatable, Sendable {
    public struct Log: Equatable, Sendable {
        public let path: String
        public let sha256: String
        public let byteCount: Int

        public init(path: String, sha256: String, byteCount: Int) {
            self.path = path
            self.sha256 = sha256
            self.byteCount = byteCount
        }
    }
    public enum TerminationReason: String, Codable, CaseIterable, Sendable {
        case exited
        case signaled
        case timedOut = "timed_out"
        case cancelled
        case outputLimitExceeded = "output_limit_exceeded"
        case notStarted = "not_started"
        case spawnFailed = "spawn_failed"
    }

    public let standardOutput: String
    public let standardError: String
    public let exitCode: Int32?
    public let signal: Int32?
    public let durationMilliseconds: Int
    public let terminationReason: TerminationReason
    public let standardOutputLog: Log?
    public let standardErrorLog: Log?

    public init(
        standardOutput: String = "",
        standardError: String = "",
        exitCode: Int32? = nil,
        signal: Int32? = nil,
        durationMilliseconds: Int,
        terminationReason: TerminationReason,
        standardOutputLog: Log? = nil,
        standardErrorLog: Log? = nil
    ) {
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.exitCode = exitCode
        self.signal = signal
        self.durationMilliseconds = max(0, durationMilliseconds)
        self.terminationReason = terminationReason
        self.standardOutputLog = standardOutputLog
        self.standardErrorLog = standardErrorLog
    }

    public var succeeded: Bool {
        terminationReason == .exited && exitCode == 0
    }

    public var evidence: [String: JSONValue] {
        var value: [String: JSONValue] = [
            "command_duration_ms": .int(durationMilliseconds),
            "command_stderr": .string(standardError),
            "command_stdout": .string(standardOutput),
            "command_termination_reason": .string(terminationReason.rawValue),
        ]
        if let exitCode { value["command_exit_code"] = .int(Int(exitCode)) }
        if let signal { value["command_signal"] = .int(Int(signal)) }
        if let standardOutputLog {
            value["command_stdout_log_path"] = .string(standardOutputLog.path)
            value["command_stdout_log_sha256"] = .string(standardOutputLog.sha256)
            value["command_stdout_log_bytes"] = .int(standardOutputLog.byteCount)
        }
        if let standardErrorLog {
            value["command_stderr_log_path"] = .string(standardErrorLog.path)
            value["command_stderr_log_sha256"] = .string(standardErrorLog.sha256)
            value["command_stderr_log_bytes"] = .int(standardErrorLog.byteCount)
        }
        return value
    }
}
