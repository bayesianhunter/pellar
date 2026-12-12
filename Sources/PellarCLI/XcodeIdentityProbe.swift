import PellarCore
import PellarExecution
import Foundation

/// The four Xcode identifiers a release plan binds, as one value because they
/// must come from a single read of one configuration.
struct XcodeIdentity: Equatable {
    let productName: String
    let teamID: String
    let marketingVersion: String
    let bundleIdentifier: String
    var buildNumber: String? = nil
    var buildVersionIssue: String? = nil
    struct EmbeddedTargetVersion: Equatable {
        let target: String
        let bundleIdentifier: String?
        let marketingVersion: String?
        let buildNumber: String?
        var buildVersionIssue: String? = nil
    }
    var embeddedTargets: [EmbeddedTargetVersion] = []

    enum Source: String {
        case stated
        case probed
        case mixed
    }
}

/// Reads the identity from the same workspace, scheme and configuration the
/// release later archives with.
struct XcodeBuildIdentityProbe {
    let runner: any CommandRunning
    let projectDirectory: String

    /// The workspace the release will archive, which `run reconcile/resume` may
    /// override; probing another one binds identifiers this release never builds.
    let container: XcodeContainer
    let scheme: String
    let configuration: String
    let buildOverrides: XcodeBuildOverrides?
    let buildProcesses: @Sendable () -> XcodeBuildProcessSnapshot

    init(
        runner: any CommandRunning, projectDirectory: String, container: XcodeContainer,
        scheme: String, configuration: String, buildOverrides: XcodeBuildOverrides? = nil,
        buildProcesses: @escaping @Sendable () -> XcodeBuildProcessSnapshot = { .running() }
    ) {
        self.runner = runner
        self.projectDirectory = projectDirectory
        self.container = container
        self.scheme = scheme
        self.configuration = configuration
        self.buildOverrides = buildOverrides
        self.buildProcesses = buildProcesses
    }

    /// Resolving the package graph reaches the network, so the probe is bounded.
    var timeoutSeconds: Int = 5 * 60

    func identity() async throws -> XcodeIdentity {
        try await inspect().identity
    }

    func inspect() async throws -> (identity: XcodeIdentity, buildPaths: XcodeBuildPathCheck) {
        let spec: CommandSpec
        let buildPaths: XcodeBuildPathCheck
        let selectedArguments: [String]
        do {
            let arguments = container.arguments + (try (buildOverrides ?? XcodeBuildOverrides()).arguments(in: projectDirectory))
            buildPaths = XcodeBuildPathCheck.inspect(arguments: arguments, workingDirectory: projectDirectory,
                snapshot: buildProcesses())
            try buildPaths.requireNoConflict()
            selectedArguments = arguments + ["-scheme", scheme, "-configuration", configuration]
            spec = try CommandSpec(
                executable: .absolutePath("/usr/bin/xcodebuild"),
                arguments: selectedArguments + ["-showBuildSettings", "-json"],
                environment: XcodeBuildAdapterConfiguration.xcodeEnvironment(),
                workingDirectory: projectDirectory,
                timeoutSeconds: timeoutSeconds
            )
        } catch let error as OpsError {
            throw error
        } catch {
            throw Self.failure("xcodebuild cannot be run in \(projectDirectory).")
        }

        let result = await runner.run(spec)
        if result.terminationReason == .cancelled { throw CancellationError() }
        guard result.succeeded else {
            if let blocker = discoveryBlocker(for: result, probe: spec, selectedArguments: selectedArguments) { throw blocker }
            // Excludes the command's output: build settings carry whatever an
            // `.xcconfig` holds, and this message may be pasted into a report.
            var detail = "termination=\(result.terminationReason.rawValue)"
            if let exitCode = result.exitCode { detail += ", exit=\(exitCode)" }
            if let signal = result.signal { detail += ", signal=\(signal)" }
            throw Self.failure("xcodebuild -showBuildSettings failed (\(detail)).")
        }
        return (try Self.identity(fromShowBuildSettingsJSON: result.standardOutput), buildPaths)
    }

    private func discoveryBlocker(for result: CommandResult, probe: CommandSpec, selectedArguments: [String]) -> OpsError? {
        let timedOut = result.terminationReason == .timedOut
        let output = (result.standardError + "\n" + result.standardOutput).lowercased()
        let reportsDownloadFailure = output.contains("downloaderror") || output.contains("failed downloading")
        let reportsPackageFailure = reportsDownloadFailure || output.contains("could not resolve package dependencies")
        let workspace = URL(fileURLWithPath: container.path)
        let packageSettings = container.kind == .project ? workspace.appendingPathComponent("project.xcworkspace") : workspace
        let lock = packageSettings.appendingPathComponent("xcshareddata/swiftpm/Package.resolved")
        let pinned = FileManager.default.fileExists(atPath: lock.path)
        let packageWork = reportsPackageFailure || (timedOut && (pinned || output.contains("resolve package graph")))
        guard timedOut || reportsPackageFailure else { return nil }

        let reason: String
        if reportsDownloadFailure {
            reason = "Xcode failed to download a SwiftPM dependency."
        } else if reportsPackageFailure {
            reason = "Xcode could not resolve SwiftPM dependencies."
        } else if packageWork {
            reason = "Xcode timed out while reading build settings. SwiftPM dependencies may still be resolving or downloading."
        } else {
            reason = "Xcode timed out while reading build settings."
        }
        var details: [String: JSONValue] = [
            "xcodeProbeFailed": .bool(true), "xcodeProbeReason": .string(reason),
            "xcodeDiscoveryBlocked": .bool(true), "termination": .string(result.terminationReason.rawValue),
        ]
        if packageWork {
            var command = [probe.executable.value] + selectedArguments + ["-resolvePackageDependencies"]
            if pinned { command += ["-onlyUsePackageVersionsFromResolvedFile", "-disableAutomaticPackageResolution"] }
            details["xcodePackageRecovery"] = .object([
                "command": .array(command.map(JSONValue.string)),
                "workingDirectory": .string(probe.workingDirectory),
                "environment": .object(probe.environment.filter { ["HOME", "CFFIXED_USER_HOME", "DEVELOPER_DIR"].contains($0.key) }
                    .mapValues(JSONValue.string)),
            ])
        }
        let next = packageWork
            ? "Resolve dependencies once using the Xcode command in xcodePackageRecovery, then retry."
            : "Check the Xcode process and build settings, then retry."
        return OpsError(code: .configurationError, message: "\(reason) \(next)", details: details)
    }

    static func identity(fromShowBuildSettingsJSON json: String) throws -> XcodeIdentity {
        guard let data = json.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let entries = parsed as? [[String: Any]]
        else {
            throw failure("xcodebuild -showBuildSettings -json did not return a JSON array.")
        }

        let errors = entries.compactMap { $0["error"] }.filter { !($0 is NSNull) }
        if !errors.isEmpty {
            let permission = errors.contains { String(describing: $0).contains("Code=513") }
            let reason = permission
                ? "Xcode could not write its build settings or caches. Check write access for the user running Xcode, then retry."
                : "Xcode reported an error while loading build settings. Resolve the project error in Xcode and retry."
            throw OpsError(code: .configurationError, message: reason,
                details: ["xcodeProbeFailed": true, "xcodeDiscoveryBlocked": true, "xcodeProbeReason": .string(reason)])
        }
        // A scheme can build several products; a release uploads only the app.
        let applications = entries
            .compactMap { $0["buildSettings"] as? [String: Any] }
            .filter { $0["WRAPPER_EXTENSION"] as? String == "app" }
        guard let settings = applications.first, applications.count == 1 else {
            throw failure(
                applications.isEmpty
                    ? "xcodebuild reported no application target for this scheme."
                    : """
                        xcodebuild reported \(applications.count) application targets for this \
                        scheme, so which one the release binds is ambiguous.
                        """
            )
        }

        func value(_ key: String) throws -> String {
            guard let raw = settings[key] as? String,
                  !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw failure(key == "DEVELOPMENT_TEAM"
                    ? "xcodebuild did not report DEVELOPMENT_TEAM for this scheme; choose the Team under the app target's Signing & Capabilities in Xcode."
                    : "xcodebuild did not report \(key) for this scheme.")
            }
            return raw
        }

        let embeddedTargets = entries.compactMap { entry -> XcodeIdentity.EmbeddedTargetVersion? in
            guard let settings = entry["buildSettings"] as? [String: Any],
                  settings["WRAPPER_EXTENSION"] as? String == "appex" else { return nil }
            return .init(target: entry["target"] as? String ?? settings["TARGET_NAME"] as? String
                            ?? settings["PRODUCT_NAME"] as? String ?? "unidentified extension",
                         bundleIdentifier: settings["PRODUCT_BUNDLE_IDENTIFIER"] as? String,
                         marketingVersion: marketingVersion(settings),
                         buildNumber: settings["CURRENT_PROJECT_VERSION"] as? String,
                         buildVersionIssue: buildVersionIssue(settings))
        }
        let resolution = marketingVersionResolution(settings)
        guard let version = resolution.version else {
            throw failure("xcodebuild did not report MARKETING_VERSION for this scheme, and " + resolution.missing)
        }
        return XcodeIdentity(
            productName: try value("PRODUCT_NAME"),
            teamID: try value("DEVELOPMENT_TEAM"),
            marketingVersion: version,
            bundleIdentifier: try value("PRODUCT_BUNDLE_IDENTIFIER"),
            buildNumber: settings["CURRENT_PROJECT_VERSION"] as? String,
            buildVersionIssue: buildVersionIssue(settings),
            embeddedTargets: embeddedTargets
        )
    }

    /// Projects without `MARKETING_VERSION` keep the version only in Info.plist,
    /// whose value may reference one build setting, as Xcode's templates do.
    static func marketingVersion(_ settings: [String: Any]) -> String? {
        marketingVersionResolution(settings).version
    }

    // Xcode reports expanded settings, so an indirect reference can only be
    // verified against the sealed build in the finished bundle.
    static func buildVersionIssue(_ settings: [String: Any]) -> String? {
        func nonBlank(_ value: Any?) -> String? {
            guard let raw = value as? String, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return raw
        }
        // Preprocessing can supply keys and expand bare macros before Xcode writes the bundle plist.
        if let preprocess = settings["INFOPLIST_PREPROCESS"] as? String,
           ["YES", "TRUE", "1"].contains(preprocess.uppercased()) { return nil }
        guard let plist = infoPlist(for: settings) else { return nil }
        guard let raw = plist["CFBundleVersion"] else {
            return (settings["GENERATE_INFOPLIST_FILE"] as? String)?.uppercased() == "NO"
                ? "Info.plist has no CFBundleVersion"
                : nil
        }
        guard let declared = nonBlank(raw) else {
            return "Info.plist CFBundleVersion is empty or non-string"
        }
        let trimmed = declared.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(/\$\([^)]+\)|\$\{[^}]+\}/) else {
            return "Info.plist CFBundleVersion is \"\(trimmed)\" and does not reference a build setting"
        }
        return nil
    }

    private static func infoPlist(for settings: [String: Any]) -> [String: Any]? {
        func nonBlank(_ value: Any?) -> String? {
            guard let raw = value as? String, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return raw
        }
        guard let file = nonBlank(settings["INFOPLIST_FILE"]),
              let root = file.hasPrefix("/") ? "/" : nonBlank(settings["SRCROOT"]) ?? nonBlank(settings["PROJECT_DIR"]),
              let data = FileManager.default.contents(atPath: URL(fileURLWithPath: file, relativeTo: URL(fileURLWithPath: root)).standardized.path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist
    }

    /// `missing` completes the sentence that explains why no version was found.
    private static func marketingVersionResolution(_ settings: [String: Any]) -> (version: String?, missing: String) {
        func nonBlank(_ value: Any?) -> String? {
            guard let raw = value as? String, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return raw
        }
        let absent = "its Info.plist has no CFBundleShortVersionString."
        if let version = nonBlank(settings["MARKETING_VERSION"]) { return (version, "") }
        guard let plist = infoPlist(for: settings),
              let declared = nonBlank(plist["CFBundleShortVersionString"]) else { return (nil, absent) }
        let version = (try? #/\$[({]([A-Za-z0-9_]+)[)}]/#.wholeMatch(in: declared))
            .map { nonBlank(settings[String($0.output.1)]) ?? declared } ?? declared
        guard version.contains("$") else { return (version, "") }
        return (nil, "its Info.plist CFBundleShortVersionString \"\(declared)\" contains a build-setting reference that could not be resolved.")
    }

    /// Names where to fix the project; only `plan scaffold` takes the values as flags.
    private static func failure(_ reason: String) -> OpsError {
        OpsError(
            code: .configurationError,
            message: """
                \(reason) Check the app target's build settings for this scheme and configuration with \
                `xcodebuild -showBuildSettings` and fix them in Xcode or its xcconfig. Only `plan scaffold` \
                also accepts explicit --product-name, --team-id, --marketing-version and --bundle-identifier values.
                """,
            details: ["xcodeProbeFailed": .bool(true), "xcodeProbeReason": .string(reason)]
        )
    }
}
