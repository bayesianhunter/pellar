import Foundation
import PellarASC
import PellarCore
import PellarExecution

struct ReleasePreflightReport {
    enum Status: String { case pass, blocked, unknown }
    struct Check {
        let id: String
        let status: Status
        let summary: String
        let nextAction: String?
        let evidence: [String: JSONValue]
        var json: JSONValue {
            .object(["id": .string(id), "status": .string(status.rawValue), "summary": .string(summary),
                     "nextAction": nextAction.map(JSONValue.string) ?? .null, "evidence": .object(evidence)])
        }
    }

    let project: String
    let channel: String
    let probeXcode: Bool
    let online: Bool
    var checks: [Check] = []
    var plannedStepKinds: [String] = []
    var failureCode: OpsErrorCode?
    var status: Status {
        checks.contains { $0.status == .blocked } ? .blocked : checks.contains { $0.status == .unknown } ? .unknown : .pass
    }
    var json: [String: JSONValue] {
        ["stage": "preflight", "projectID": .string(project), "channel": .string(channel),
         "status": .string(status.rawValue), "checks": .array(checks.map(\.json)),
         "counts": .object(Dictionary(uniqueKeysWithValues: [Status.pass, .blocked, .unknown].map { state in
             (state.rawValue, .int(checks.filter { $0.status == state }.count))
         })),
         "plannedStepKinds": .array(plannedStepKinds.map(JSONValue.string)),
         "xcodeProbeRequested": .bool(probeXcode), "appleReadRequested": .bool(online),
         "remoteWrites": false, "createsRun": false, "authorizationGranted": false,
         "readsKeychainSecrets": false,
         "scope": "Selected preflight checks only; Xcode probing may resolve packages and write local build caches.",
         "notValidated": .array(["signing_archive_export", "upload_processing_review", "mutation_permissions", "live_submission_readiness"].map(JSONValue.string))]
    }

    mutating func add(_ id: String, _ status: Status, _ summary: String,
                      next: String? = nil, evidence: [String: JSONValue] = [:]) {
        checks.append(.init(id: id, status: status, summary: summary, nextAction: next, evidence: evidence))
    }

    mutating func record(_ id: String, error: Error, summary: String, next: String) {
        let failure = error is URLError
            ? OpsError(code: .transportError, message: "Network observation unavailable.")
            : CommandFailure.map(error, action: "check release preflight", style: .plan)
        let unobserved = [.transportError, .rateLimited, .internalError].contains(failure.code)
            || failure.details?["evidenceIncomplete"] == .bool(true)
            || failure.details?["gitProbeFailed"] == .bool(true)
            || failure.details?["xcodeProbeFailed"] == .bool(true)
        var evidence: [String: JSONValue] = ["errorCode": .string(failure.code.rawValue)]
        if case .int(let status)? = failure.details?["httpStatus"], (100...599).contains(status) {
            evidence["httpStatus"] = .int(status)
        }
        add(id, unobserved ? .unknown : .blocked, summary, next: next, evidence: evidence)
        if !unobserved && failureCode == nil { failureCode = failure.code }
    }

    func emit() throws {
        if status == .blocked {
            throw OpsError(code: failureCode ?? .configurationError,
                message: "Release preflight found blocking checks. No release action was executed.", details: json)
        }
        ASCCommandSupport.emit(subcommand: "release", data: json,
            human: ["Release preflight: \(status.rawValue)"] + checks.map {
                "[\($0.status.rawValue)] \($0.id): \($0.summary)" + ($0.nextAction.map { " Next: " + $0 } ?? "")
            })
    }
}

struct ReleasePreflight {
    typealias OnlineRead = @Sendable (ReleaseProjectDescriptor) async throws -> String
    let runner: any CommandRunning
    var buildProcesses: @Sendable () -> XcodeBuildProcessSnapshot = { .running() }
    var onlineRead: OnlineRead?
    var credentialArguments: [String] = []

    func inspect(project: String, channel channelOption: ReleaseChannelOption, checkout: String?, registryDirectory: String?,
                 outputDirectory: String?, appID: String?, probeXcode: Bool) async -> ReleasePreflightReport {
        let channel = channelOption.rawValue
        var report = ReleasePreflightReport(project: project, channel: channel, probeXcode: probeXcode, online: onlineRead != nil)
        let target: ReleaseProjectDescriptor
        let setupContext: [String]
        do {
            let selected = try ReleaseProjectRegistry.resolve(id: project, from: ReleaseProjectRegistry.directories(registryDirectory))
            target = selected.project
            setupContext = ["--registry-directory", selected.directory]
                + (checkout.map { ["--checkout", $0] } ?? []) + credentialArguments + GlobalOptions.continuationArguments
            report.add("project_registry", .pass, "Registered project descriptor is valid.")
        } catch {
            report.record("project_registry", error: error, summary: "Project registry could not be validated.",
                next: "For a new app, start with pellar guide --topic setup to register it. For an existing app, check the selected project ID and registry directory before rerunning preflight.")
            report.add("dependent_checks", .unknown, "No Xcode or Apple probe was attempted without a trusted project.")
            return report
        }
        report.add("release_policy", target.releaseEnabled ? .pass : .blocked,
            target.releaseEnabled ? "Registry permits authorized execution." : "Registry has a release hold.",
            next: target.releaseEnabled ? nil : "Have the owner resolve the reviewed registry hold; preflight does not lift it.")
        do {
            try target.requireCrashSymbolsReady(goal: channelOption.setupGoal, context: setupContext)
            report.add("crash_symbols_setup", .pass, "Registry provider choice is complete; a selected run retains its own sealed requirements.")
        } catch {
            report.record("crash_symbols_setup", error: error, summary: "Crash-symbol setup is incomplete.", next: InitSetupFlow.argv(target.configureCommand("crash-symbols", goal: channelOption.setupGoal, context: setupContext)))
        }

        do {
            try target.requireCompletionReady(goal: channelOption.setupGoal, context: setupContext)
            report.add("completion_policy", .pass, "Saved tag and GitHub Release choices will be reused at milestones.")
        } catch {
            report.record("completion_policy", error: error, summary: "One-time release completion choice is missing.", next: InitSetupFlow.argv(target.configureCommand("completion", goal: channelOption.setupGoal, context: setupContext)))
        }

        var plan: ReleasePlan?
        var journal: ReleaseJournal?
        if let outputDirectory {
            do {
                try PlanScaffoldInputs.validateOutputDirectory(outputDirectory)
                let value = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: outputDirectory).appendingPathComponent(ReleaseRecordArchive.planFileName))
                try ReleaseIntentCommand.bind(plan: value, target: target, channel: channel, sourceCommit: nil)
                if let id = appID ?? target.ascAppID, id != value.app.id {
                    throw OpsError(code: .integrityError, message: "Plan app differs from the selected app.")
                }
                plan = value
                report.plannedStepKinds = value.steps.map { $0.kind.rawValue }
                report.add("sealed_plan", .pass, "Schema, canonical hash and project/channel binding are valid.", evidence: ["planHash": .string(value.planHash)])
                journal = inspectJournal(plan: value, output: outputDirectory, report: &report)
                inspectInputs(plan: value, report: &report)
            } catch {
                report.record("sealed_plan", error: error, summary: "Existing plan could not be validated.", next: "Use plan validate or restore the original release records; never edit or fabricate a sealed plan.")
            }
        } else {
            report.add("sealed_plan", .unknown, "No sealed run was selected; exact effects and material requirements are not known.", next: "Use release --stage prepare, then rerun preflight with --output-directory pointing to that run.")
        }

        let needsBuild = ReleaseIntentCommand.requiresLocalXcodeIdentity(plan: plan)
        var directory: String?
        var container: XcodeContainer?
        var sourceVerified = false
        var pathsVerified = false
        if needsBuild {
            do {
                let path = try ReleaseProjectRegistry.checkoutPath(checkout, project: target)
                directory = path
                let commit = try await ReleaseProjectRegistry.verifyCheckout(project: target, checkout: path, runner: runner)
                if let plan { try ReleaseIntentCommand.bind(plan: plan, target: target, channel: channel, sourceCommit: commit) }
                if let plan, plan.source.repository != target.repository {
                    throw OpsError(code: .integrityError, message: "Sealed source repository differs from the selected project.")
                }
                sourceVerified = true
                report.add("source", .pass, "Checkout root, origin and clean source commit match.", evidence: ["repository": target.repository.json, "commit": .string(commit)])
            } catch {
                report.record("source", error: error, summary: "Checkout source could not be accepted for this release flow.", next: "Resolve source identity or uncommitted work before preparing a reproducible archive.")
            }
            if let directory {
                do {
                    let selected = try target.container(in: directory)
                    container = selected
                    let arguments = selected.arguments + (try (target.xcode.buildOverrides ?? .init()).arguments(in: directory))
                    let paths = XcodeBuildPathCheck.inspect(arguments: arguments, workingDirectory: directory, snapshot: buildProcesses())
                    report.add("xcode_paths", ReleasePreflightReport.Status(rawValue: paths.status) ?? .unknown,
                        "Xcode working paths and pinned configuration checked against the current process snapshot.",
                        next: paths.status == "pass" ? nil : "Use projects check-build-paths; resolve proven conflicts and investigate incomplete coverage.", evidence: paths.json)
                    pathsVerified = paths.status != "blocked"
                } catch {
                    report.record("xcode_paths", error: error, summary: "Xcode paths or the pinned xcconfig could not be validated.", next: "Repair the registered build override or pinned configuration; its contents are not printed.")
                }
            } else {
                report.add("xcode_paths", .unknown, "No valid checkout path is available for local path checks.")
            }
            if probeXcode, sourceVerified, pathsVerified, let directory, let container {
                var observedIdentity: XcodeIdentity?
                do {
                    let identity = try await XcodeBuildIdentityProbe(runner: runner, projectDirectory: directory,
                        container: container, scheme: target.xcode.scheme, configuration: target.xcode.configuration,
                        buildOverrides: target.xcode.buildOverrides, buildProcesses: buildProcesses).identity()
                    try ReleaseIntentCommand.validateXcodeIdentity(identity, target: target, plan: plan)
                    report.add("xcode_identity", .pass, "Observed Xcode bundle ID and signing team match the registry.",
                        evidence: ["marketingVersion": .string(identity.marketingVersion), "build": identity.buildNumber.map(JSONValue.string) ?? .null])
                    observedIdentity = identity
                } catch {
                    report.record("xcode_identity", error: error, summary: "Xcode identity was not verified.", next: "Inspect Xcode availability and the selected scheme; resolve any identity mismatch.")
                }
                if let identity = observedIdentity {
                    do {
                        if let plan {
                            if SourceVersionCheck.hasPendingArchive(plan: plan, journal: journal) {
                                try SourceVersionCheck.requireArchiveSource(identity, version: plan.release.marketingVersion)
                            }
                        } else {
                            try SourceVersionCheck.requireArchiveSource(identity, version: identity.marketingVersion)
                        }
                        report.add("source_version", .pass,
                            "Observed the source marketing version and build-version settings. New archives use the build number selected from ASC.",
                            evidence: ["sourceBuild": identity.buildNumber.map(JSONValue.string) ?? .null])
                    } catch {
                        report.record("source_version", error: error, summary: "Source version settings are not ready for archiving.",
                            next: "Align marketing versions across shipped targets and ensure Info.plist sets CFBundleVersion to $(CURRENT_PROJECT_VERSION), commit, then retry.")
                    }
                }
            } else {
                report.add("xcode_identity", .unknown, probeXcode ? "Xcode was not probed because a local prerequisite was not accepted." : "Xcode was not started in local-only mode.", next: "Use --probe-xcode to read real build settings; it may resolve packages and update build caches.")
            }
        } else {
            report.add("source", .pass, "Selected ASC build needs no new checkout source; sealed provenance is preserved.")
            report.add("xcode_paths", .pass, "No archive step uses local Xcode working directories.")
            report.add("xcode_identity", .pass, "Explicit ASC build selection needs no local build identity probe.")
        }
        let symbols: ReleasePlan.CrashSymbolsRequirement? = if let plan { plan.crashSymbols } else { target.crashSymbols }
        if needsBuild, let symbols {
            report.add("crash_symbols_access", .unknown, "Sentry token access and symbol upload were not exercised; no Keychain secret was read.",
                next: "Check the selected plan's exact Sentry destination before its authorized upload; current registry settings do not replace sealed requirements.",
                evidence: ["requirementSource": .string(plan == nil ? "registry" : "sealed_plan"),
                           "organization": .string(symbols.organization), "project": .string(symbols.project), "regionURL": .string(symbols.regionURL)])
        }
        if let plan, !plan.reviewLoginRequirements.isEmpty {
            report.add("review_credentials", .unknown, "Review login requirements exist; Keychain values were not read.", next: "Use the prepared plan's setup-review-logins workflow; never send passwords in chat.")
        }
        if let onlineRead {
            do {
                let id = try await onlineRead(target)
                if let plan, id != plan.app.id {
                    throw OpsError(code: .integrityError, message: "Observed app differs from sealed plan.")
                }
                report.add("apple_app_read", .pass, "Authenticated read verified the exact app and bundle identity; write permissions are not implied.", evidence: ["appID": .string(id)])
            } catch {
                report.record("apple_app_read", error: error, summary: "The exact Apple app read was not verified.", next: "Check the selected profile and read access; a transport failure is unknown, not proof of denied access.")
            }
        } else {
            report.add("apple_app_read", .unknown, "Apple and API credentials were not accessed in local-only mode.", next: "Use --online for authenticated app-identity reads; this never authorizes a mutation.")
        }
        return report
    }

    /// The failed step's own recorded cause. Without an error code or HTTP
    /// status, only the local build steps report a local code; every other
    /// step failed on observed remote state.
    static func recordedFailureCode(evidence: [String: JSONValue], kind: ReleasePlan.StepKind?) -> OpsErrorCode {
        if case .string(let raw)? = evidence["error_code"], let code = OpsErrorCode(rawValue: raw) {
            return code
        }
        guard case .int(let status)? = evidence["httpStatus"] ?? evidence["http_status"] else {
            let local: Set<ReleasePlan.StepKind> = [.archive, .export, .validateArtifact, .adoptPredecessorBuild]
            return kind.map(local.contains) == true ? .configurationError : .remoteStateError
        }
        switch status {
        case 401: return .authenticationError
        case 403: return .authorizationError
        case 429: return .rateLimited
        case 400...499: return .remoteStateError
        case 500...599: return .transportError
        default: return .configurationError
        }
    }

    private func inspectJournal(plan: ReleasePlan, output: String, report: inout ReleasePreflightReport) -> ReleaseJournal? {
        do {
            let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: output).appendingPathComponent(ReleaseRecordArchive.journalFileName)).load(boundTo: plan)
            let state = ReleaseMachineProjection.state(for: plan, journal: journal)
            // A cancelled run is resumable: its projection asks for reconcile,
            // which observes before applying. Only step_failed is terminal.
            let status: ReleasePreflightReport.Status = switch state.status {
            case .unknown, .waiting, .cancelled: .unknown
            case .failed: .blocked
            case .ready, .completed: .pass
            }
            let next: String? = switch state.status {
            case .ready, .completed: nil
            case .cancelled: "Resume the original run with release --stage resume (or run resume); it reconciles before applying and never replays an unknown write."
            case .failed: "The run recorded a terminal step failure; read its recovery guidance and prepare a new plan."
            case .unknown, .waiting: "Use status/reconcile on the original run and follow its recovery instructions; do not replay unknown writes."
            }
            report.add("run_state", status, "Recorded run is \(state.status.rawValue); this is local journal evidence, not a fresh Apple read.",
                next: next,
                evidence: ["runID": .string(state.runID), "nextAction": .string(state.nextAction.rawValue)])
            if state.status == .failed, report.failureCode == nil {
                let failed = journal.events.last { $0.kind == .stepFailed }
                report.failureCode = Self.recordedFailureCode(
                    evidence: failed?.evidence ?? [:],
                    kind: plan.steps.first { $0.id == failed?.stepID }?.kind
                )
            }
            return journal
        } catch {
            report.record("run_state", error: error, summary: "Original journal could not be validated.", next: "Use release-records restore or the documented recovery path before continuing this run.")
            return nil
        }
    }

    private func inspectInputs(plan: ReleasePlan, report: inout ReleasePreflightReport) {
        do {
            let files = plan.appStore.screenshots.flatMap(\.files)
            try AppStoreScreenshotInputs.validate(plan.appStore.screenshots)
            report.add("sealed_screenshot_inputs", .pass, "Sealed screenshot sources match their hashes; plan validation checked structured copy/review fields.", evidence: ["fileCount": .int(files.count)])
        } catch {
            report.record("sealed_screenshot_inputs", error: error, summary: "A sealed screenshot source is missing or changed.", next: "Prepare a new plan for changed material; never patch the sealed hashes.")
        }
    }
}
