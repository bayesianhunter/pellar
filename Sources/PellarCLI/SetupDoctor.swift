import Foundation
import PellarASC
import PellarCore
import PellarExecution

struct SetupDoctorReport {
    let goal: SetupProgress.Goal
    let retryCommand: [String]
    var identity: [String: SetupProgress.Identity] = [:]
    var checks: [SetupProgress.Check] = []
    var failure: OpsError?
    var repairCommand: [String]?
    /// Replaces the generic retry after Apple rejected the selected profile; `answerCommand` takes the issuer answer.
    var rejection: (CredentialRejection, answerCommand: [String])?
    private var failureIsBlocked = false

    init(goal: SetupProgress.Goal, retryCommand: [String]) {
        self.goal = goal
        self.retryCommand = retryCommand
    }

    var notValidated: [String] {
        if goal == .appleAds { return AdsOnboarding.unverified }
        return ["xcode_build_settings", "signing_permissions", "archive_export", "upload", "submit", "release",
         "mutation_permissions", "apple_roles", "keychain_values", "sentry_upload_access"]
            + (goal == .reports ? ["analytics_report_request_creation"] : [])
    }

    mutating func identify(_ name: String, _ value: String, provenance: SetupProgress.Identity.Provenance = .configured,
                           source: String) {
        identity[name] = .init(value: value, provenance: provenance, source: source)
    }

    mutating func add(_ id: String, _ status: SetupProgress.Check.Status, _ summary: String,
                      evidence: [String: JSONValue] = [:]) {
        checks.append(.init(id: id, status: status, summary: summary, evidence: evidence))
    }

    mutating func record(_ id: String, error: Error, repair: [String]? = nil) {
        let error = error as? OpsError ?? (error is URLError
            ? OpsError(code: .transportError, message: "Network observation was unavailable.")
            : OpsError(code: .internalError, message: "Doctor could not obtain the required evidence."))
        let unknown = [.transportError, .rateLimited, .internalError].contains(error.code)
            || error.details?["evidenceIncomplete"] == .bool(true)
            || error.details?["gitProbeFailed"] == .bool(true)
            || error.details?["xcodeProbeFailed"] == .bool(true)
        var evidence: [String: JSONValue] = ["errorCode": .string(error.code.rawValue)]
        if case .int(let status)? = error.details?["httpStatus"] { evidence["httpStatus"] = .int(status) }
        add(id, unknown ? .unknown : .blocked, error.message, evidence: evidence)
        if failure == nil || (!unknown && !failureIsBlocked) {
            failure = error
            repairCommand = repair
            failureIsBlocked = !unknown
        }
    }

    func progress() throws -> SetupProgress {
        switch rejection {
        case (.issuer(let question), let command)?:
            return try .init(goal: goal, stage: .credentials, status: .needsAnswer, nextAction: .answer(questions: [question], command: command),
                             identity: identity, checks: checks, notValidated: notValidated)
        case (.blocked(let reason, let rerun), _)?:
            return try .init(goal: goal, stage: .credentials, status: .blocked, nextAction: .blocked(reason: reason, command: rerun ? retryCommand : nil),
                             identity: identity, checks: checks, notValidated: notValidated)
        case nil:
            return try .verification(goal: goal, identity: identity, checks: checks, notValidated: notValidated,
                                     retryCommand: repairCommand ?? retryCommand)
        }
    }

    func emit() throws {
        let setup = try progress()
        if let failure {
            // Recovery hints belong to the single setup action.
            var details = failure.details ?? [:]
            for key in ["checks", "unverified", "status", "nextCommand", "nextAction", "permissionScope"] {
                details.removeValue(forKey: key)
            }
            details["setup"] = setup.json
            throw OpsError(code: failure.code, message: failure.message, details: details)
        }
        ASCCommandSupport.emit(subcommand: "doctor", data: ["setup": setup.json], human: InitSetupFlow.human(setup))
    }
}

struct SetupDoctor {
    /// One file reached through either spelling, such as a symlink or `..` segment.
    static func sameFile(_ first: String, _ second: String) -> Bool {
        var a = stat(), b = stat()
        guard stat(first, &a) == 0, stat(second, &b) == 0 else {
            return (first as NSString).standardizingPath == (second as NSString).standardizingPath
        }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    let goal: SetupProgress.Goal
    let project: String?
    let app: String?
    let credentials: ASCCredentialOptions
    let noProbe: Bool
    var registryDirectory: String? = nil
    var runner: any CommandRunning = SwiftSubprocessCommandRunner()

    var command: [String] {
        var argv = ["pellar", "doctor", "--goal", goal.rawValue]
        if let project { argv += ["--project", project] }
        if let app { argv += ["--app", app] }
        if let registryDirectory { argv += ["--registry-directory", registryDirectory] }
        argv += ManagedArtifacts.credentialArguments(credentials)
        if noProbe { argv.append("--no-probe") }
        return argv + GlobalOptions.continuationArguments
    }

    func inspect() async -> SetupDoctorReport {
        var report = SetupDoctorReport(goal: goal, retryCommand: command)
        var local: LocalConfiguration?
        do {
            local = try LocalConfiguration.loadIfPresent()?.configuration
            if local != nil { report.add("local_config", .pass, "Machine-local configuration is valid.") }
        } catch { report.record("local_config", error: error) }

        var target: ReleaseProjectDescriptor?
        if let project {
            do {
                let selected = try ReleaseProjectRegistry.resolve(id: project, from: ReleaseProjectRegistry.directories(registryDirectory))
                target = selected.project
                report.add("project_policy", .pass, "Selected project descriptor is valid.")
                let context = ManagedArtifacts.contextArguments(credentials: credentials, registryDirectory: selected.directory) + GlobalOptions.continuationArguments
                await ProjectDoctor.inspect(selected.project, goal: goal, local: local, noProbe: noProbe,
                                            configureContext: context, runner: runner, report: &report)
            } catch { report.record("project_policy", error: error) }
        }
        if let app { report.identify("appID", app, source: "--app") }

        let flags: ASCCredentialFlags
        var selectedProfile: ASCLocalProfile?
        var selectedKeyPath: String?
        do {
            var capability: KeyCapability?
            if goal == .reports {
                capability = .analyticsReports
                if let exact = KeyCapability(rawValue: "apps_analyticsReportRequests_getToManyRelated"),
                   local?.projects[project ?? ""]?.capabilityProfiles[exact] != nil || local?.capabilityProfiles[exact] != nil {
                    capability = exact
                }
            }
            flags = try credentials.flags(project: project, capability: capability)
            let identity = try ASCCredentialsResolver.identity(flags: flags)
            report.identify("keyKind", identity.kind.rawValue, source: "selected credential identifiers")
            if case .team(let issuer, _) = identity { report.identify("issuerID", issuer, source: "selected credential identifiers") }
            report.identify("keyID", identity.keyID, source: "selected credential identifiers")
            selectedKeyPath = try? ASCCredentialsResolver.privateKeyPath(flags: flags)
            if let profile = flags.localProfile, profile.identity == identity,
               let path = selectedKeyPath, Self.sameFile(path, (profile.privateKeyPath as NSString).expandingTildeInPath) {
                report.identify("profile", profile.name, source: "selected local credential profile")
                selectedProfile = profile
            }
            report.add("credential_identity", .pass, "Selected typed key identity resolves without reading private key material.")
        } catch {
            // With no key or issuer, rerunning doctor cannot help; setup continues in init with the named key.
            let missing = (error as? OpsError)?.details?["missing"] != nil
            let named = credentials.privateKey.map { ($0 as NSString).expandingTildeInPath }.flatMap { path in
                (try? LocalConfiguration.requireAbsoluteNormalized(path, "--key")) != nil
                    && KeyDiscovery.identify(path: path, standard: false) != nil ? path : nil
            }
            report.record("credential_identity", error: error, repair: missing
                ? InitSetupFlow.command(goal: goal, project: project, checkout: nil, app: goal == .reports ? app : nil,
                    profile: credentials.profile, registryDirectory: registryDirectory, noProbe: noProbe, keys: named.map { [$0] } ?? [])
                : nil)
            report.add("connectivity", .unknown, "Apple reads require a resolved credential identity.")
            return report
        }

        let selectedApp = app ?? target?.ascAppID
        if let selectedApp, selectedApp.isEmpty || !selectedApp.allSatisfy({ $0.isASCII && $0.isNumber }) {
            report.record("app_identity", error: OpsError(code: .configurationError,
                message: "Doctor requires a numeric target app ID before probing."))
            return report
        }
        if goal == .reports, selectedApp == nil {
            report.record("reports_app", error: OpsError(code: .configurationError,
                message: "Reports verification needs --app or the selected project's configured ASC app ID."))
            report.add("analytics_access", .unknown, "An exact app is required before any reports read can be probed.")
            return report
        }
        if let app, let registered = target?.ascAppID, app != registered {
            report.record("asc_app", error: OpsError(code: .configurationError,
                message: "--app differs from the selected project's configured ASC app ID."))
            return report
        }
        if project != nil, target == nil {
            report.add("asc_app", .unknown, "Exact app identity cannot be bound without the selected project descriptor.")
            return report
        }
        if noProbe {
            report.add("credentials", .unknown, "Private-key loading and JWT signing were not probed under --no-probe.")
            report.add("connectivity", .unknown, "Apple reads were not performed under --no-probe.")
            if target != nil || selectedApp != nil { report.add("asc_app", .unknown, "Exact app identity was not read under --no-probe.") }
            if goal == .reports { report.add("analytics_access", .unknown, "Analytics read access was not probed under --no-probe.") }
            return report
        }

        let scope: ASCDoctorScope = goal == .reports ? .analyticsReports(appID: selectedApp) : .releaseReads
        let asc = await ASCDoctor.run(flags: flags, scope: scope, connectivityAppID: selectedApp,
                                     expectedBundleIdentifier: selectedApp == nil ? nil : target?.expectedBundleIdentifier)
        // Doctor only reports; init records Apple's verdict when it reads again.
        if asc.failure?.code == .authenticationError, let profile = selectedProfile, let local {
            report.rejection = (CredentialRejection(profile: profile.name, identity: profile.identity,
                                                    stored: local.profiles[profile.name], configuration: local),
                                InitSetupFlow.command(goal: goal, project: project, checkout: nil, app: goal == .reports ? app : nil,
                                                      profile: credentials.profile, registryDirectory: registryDirectory, noProbe: false))
        }
        let credentialFailure: OpsError?
        if asc.failure?.code == .authenticationError, selectedProfile == nil, let path = selectedKeyPath {
            credentialFailure = OpsError(code: .authenticationError,
                message: "App Store Connect rejected the selected key file at \(path) (HTTP 401). Check that the key ID, key kind and team issuer match this file, then retry.",
                details: asc.failure?.details)
        } else {
            credentialFailure = asc.failure
        }
        for check in asc.checks {
            if check.status == .fail, let failure = credentialFailure {
                report.record(check.id, error: failure)
            } else {
                report.add(check.id, check.status == .pass ? .pass : .unknown,
                           check.detail ?? "A prerequisite prevented this check.")
            }
        }
        if let observed = asc.observedApp, let bundle = observed.attributes?.bundleId {
            report.identify("appID", observed.id, provenance: .observed, source: "authenticated exact app read")
            report.identify("bundleID", bundle, provenance: .observed, source: "authenticated exact app bundle verification")
            report.add("asc_app", .pass, "The selected identity can read the exact app; mutation permissions remain unverified.", evidence: ["appID": .string(observed.id)])
        }
        guard asc.failure == nil else {
            if asc.observedApp == nil, target != nil || selectedApp != nil {
                report.add("asc_app", .unknown, "Exact app identity requires successful Apple credential checks.")
            }
            return report
        }
        guard asc.observedApp == nil, let target else { return report }
        do {
            // Reuse the already selected signer; a read failure must not trigger identity switching.
            let client = try ASCCommandSupport.makeClient(flags: flags)
            let id = try await ReleaseIntentCommand.resolveAppID(client: client,
                expectedBundle: target.expectedBundleIdentifier, explicit: nil)
            report.identify("bundleID", target.expectedBundleIdentifier, provenance: .observed, source: "authenticated unique app bundle lookup")
            report.identify("appID", id, provenance: .observed, source: "authenticated exact app read")
            report.add("asc_app", .pass, "The selected identity can read the exact app; mutation permissions remain unverified.", evidence: ["appID": .string(id)])
        } catch { report.record("asc_app", error: error) }
        return report
    }
}
