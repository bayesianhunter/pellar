import ArgumentParser
import PellarASC
import PellarCore

/// Emission helpers read the invocation's task-local output context.
public enum SharedEmit {
    public static func version() {
        let context = OpsContext.current
        let command = "\(context.toolName) version"
        if context.mode.json {
            let envelope = Envelope.success(
                command: command,
                data: [
                    "tool": .string(context.toolName),
                    "version": .string(ContractInfo.version),
                    "capabilities": .object(
                        context.capabilities.mapValues { .string($0.rawValue) }
                    ),
                ]
            )
            context.channels.out(EnvelopeEncoding.encode(envelope))
        } else {
            context.channels.out("\(context.toolName) \(ContractInfo.version)")
        }
    }
}

public struct VersionCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "version",
        abstract: "Print the Pellar version and capabilities."
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}

    public func run() throws {
        SharedEmit.version()
    }
}

public struct DoctorCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check App Store Connect credentials, JWT signing, and API reachability."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("project"), help: "Registered project whose identity and goal-specific setup are checked.")
    public var project: String?

    @Option(name: .customLong("registry-directory"), help: "Absolute registry directory containing the selected project.")
    public var registryDirectory: String?

    @Option(name: .customLong("app"), help: "Exact App Store Connect app ID; checked against the project bundle when a project is selected.")
    public var app: String?

    @Option(name: .customLong("goal"), help: "Setup goal: configure, testflight, app-store, reports, or apple-ads.")
    public var goal: String = "configure"

    @Flag(name: .customLong("no-probe"), help: "Do not read private keys, contact Apple, query Keychain or start checkout commands; unperformed checks stay unknown.")
    public var noProbe = false

    public init() {}

    public func run() async throws {
        guard let selectedGoal = SetupProgress.Goal(rawValue: goal) else {
            throw OpsError(code: .usageError, message: "--goal must be configure, testflight, app-store, reports, or apple-ads.")
        }
        if selectedGoal == .appleAds {
            guard project == nil, registryDirectory == nil, app == nil, credentials.keyKind == nil,
                  credentials.issuerId == nil, credentials.keyId == nil, credentials.privateKey == nil else {
                throw OpsError(code: .usageError, message: "Apple Ads verification only accepts --profile and --no-probe.")
            }
            try await AdsOnboarding.doctor(profile: credentials.profile, noProbe: noProbe)
            return
        }
        guard !selectedGoal.isRelease || project != nil else {
            throw OpsError(code: .usageError, message: "Release verification requires --project.")
        }
        guard registryDirectory == nil || project != nil else {
            throw OpsError(code: .usageError, message: "--registry-directory requires --project.")
        }
        try credentials.validateSetupSelectors()
        let report = await SetupDoctor(goal: selectedGoal, project: project, app: app,
                                       credentials: credentials, noProbe: noProbe, registryDirectory: registryDirectory).inspect()
        try report.emit()
    }
}

/// Adds `analytics_access` because `connectivity` passes for keys that cannot read analytics.
/// Without `--app` that check reports `skipped`, never `pass`.
public struct ReportsDoctorCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract:
            "Check credentials, JWT signing, API reachability, and Analytics Reports access."
    )

    @OptionGroup public var global: GlobalOptions
    @Option(name: .long, help: "Project whose configured capability routes apply.") public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(
        name: .customLong("app"),
        help: "App Store Connect app ID to probe for Analytics Reports access. Omit and analytics_access reports skipped, not pass."
    )
    public var app: String?

    public init() {}

    public func run() async throws {
        try await DoctorEmit.run(
            flags: try credentials.flags(project: project, capability: .analyticsReports),
            scope: .analyticsReports(appID: app), subcommand: "reports doctor"
        )
    }
}

enum DoctorEmit {
    static func run(flags: ASCCredentialFlags, scope: ASCDoctorScope, subcommand: String = "doctor") async throws {
        try emit(await ASCDoctor.run(flags: flags, scope: scope), subcommand: subcommand)
    }

    static func emit(_ report: DoctorReport, subcommand: String = "doctor") throws {
        let analytics = report.checks.first { $0.id == "analytics_access" }
        let permissions = analytics.map { CredentialPresentation.analyticsPermissions(readStatus:
            $0.status == .pass ? "verified" : ($0.status == .fail && report.failure?.code == .authorizationError) ? "denied" : "unverified") }
        if let failure = report.failure {
            // Keeps the precise classification; the check log rides along in `details.checks`.
            var details = failure.details ?? [:]
            details["checks"] = Self.checksJSON(report.checks)
            if let permissions { details["permissionScope"] = permissions }
            throw OpsError(
                code: failure.code,
                message: failure.message,
                details: details
            )
        }
        // `status` stays the frozen "pass"; `unverified` names skipped checks so a green status
        // is not read as everything proven.
        let unverified = report.checks.filter { $0.status == .skipped }.map(\.id)
        var data: [String: JSONValue] = ["status": "pass", "checks": Self.checksJSON(report.checks),
            "unverified": .array(unverified.map(JSONValue.string))]
        if let permissions { data["permissionScope"] = permissions }
        ASCCommandSupport.emit(
            subcommand: subcommand,
            data: data,
            human: report.checks.map { check in
                "\(check.status == .pass ? "ok" : check.status.rawValue)  \(check.id)"
                    + (check.detail.map { " — \($0)" } ?? "")
            }
                + (unverified.isEmpty
                    ? []
                    : ["unverified: \(unverified.joined(separator: ", "))"])
                + (analytics == nil ? [] : [CredentialPresentation.analyticsBoundary])
        )
    }

    static func checksJSON(_ checks: [DoctorCheck]) -> JSONValue {
        .array(
            checks.map { check in
                .object([
                    "id": .string(check.id),
                    "status": .string(check.status.rawValue),
                    "detail": check.detail.map(JSONValue.string) ?? .null,
                ])
            }
        )
    }
}
