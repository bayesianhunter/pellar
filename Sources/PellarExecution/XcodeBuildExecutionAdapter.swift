import Darwin
import PellarCore
import Foundation

/// One and only one Xcode entry. Project and workspace are alternative
/// inputs; never probe a different entry than the one later archived.
public struct XcodeContainer: Equatable, Sendable {
    public enum Kind: String, Sendable { case project, workspace }
    public let kind: Kind
    public let path: String
    public var arguments: [String] { [kind == .project ? "-project" : "-workspace", path] }
    public init(kind: Kind, path: String) { self.kind = kind; self.path = path }
}

public struct XcodeBuildAdapterConfiguration: Equatable, Sendable {
    public let projectDirectory: String
    public let xcodeContainer: XcodeContainer
    public let executionPath: ReleaseArtifactExecutionPath
    public let environment: [String: String]
    public let archiveTimeoutSeconds: Int
    public let exportTimeoutSeconds: Int
    public let outputLimitBytes: Int
    public let buildOverrides: XcodeBuildOverrides?

    public init(
        projectDirectory: String,
        workspacePath: String? = nil,
        projectPath: String? = nil,
        executionPath: ReleaseArtifactExecutionPath,
        environment: [String: String] = XcodeBuildAdapterConfiguration.xcodeEnvironment(),
        archiveTimeoutSeconds: Int = 60 * 60,
        exportTimeoutSeconds: Int = 30 * 60,
        outputLimitBytes: Int = 8 * 1_024 * 1_024,
        buildOverrides: XcodeBuildOverrides? = nil
    ) throws {
        let project = URL(fileURLWithPath: projectDirectory).standardized.path
        guard projectDirectory.hasPrefix("/"), project == projectDirectory else {
            throw CommandBoundaryError(issues: [
                "Xcode project directory must be an absolute normalized path"
            ])
        }
        let container = try XcodeBuildAdapterConfiguration.resolveContainer(
            projectDirectory: projectDirectory,
            explicitWorkspacePath: workspacePath,
            explicitProjectPath: projectPath
        )
        guard archiveTimeoutSeconds > 0, exportTimeoutSeconds > 0, outputLimitBytes > 0 else {
            throw CommandBoundaryError(issues: ["Xcode command timeouts and output limit must be positive"])
        }
        _ = try CommandSpec(
            executable: .absolutePath("/usr/bin/xcodebuild"),
            environment: environment,
            workingDirectory: projectDirectory,
            outputLimitBytes: outputLimitBytes,
            timeoutSeconds: archiveTimeoutSeconds
        )
        self.projectDirectory = projectDirectory
        self.xcodeContainer = container
        self.executionPath = executionPath
        self.environment = environment
        self.archiveTimeoutSeconds = archiveTimeoutSeconds
        self.exportTimeoutSeconds = exportTimeoutSeconds
        self.outputLimitBytes = outputLimitBytes
        self.buildOverrides = buildOverrides
    }

    /// Generic resolver shared by the scaffold identity probe and archive adapter.
    /// Explicit -project/-workspace selection takes priority. Automatic selection
    /// is allowed only when the repository contains one unambiguous container.
    public static func resolveContainer(
        projectDirectory: String,
        explicitWorkspacePath: String? = nil,
        explicitProjectPath: String? = nil,
        fileManager: FileManager = .default
    ) throws -> XcodeContainer {
        guard explicitWorkspacePath == nil || explicitProjectPath == nil else {
            throw CommandBoundaryError(issues: ["Pass exactly one of --project-path or --workspace."])
        }
        func validate(_ path: String, kind: XcodeContainer.Kind) throws -> XcodeContainer {
            guard path.hasPrefix("/"), URL(fileURLWithPath: path).standardized.path == path,
                  URL(fileURLWithPath: path).pathExtension == (kind == .project ? "xcodeproj" : "xcworkspace") else {
                throw CommandBoundaryError(issues: ["Xcode container must be an absolute normalized .xcodeproj or .xcworkspace path."])
            }
            return XcodeContainer(kind: kind, path: path)
        }
        if let explicitProjectPath { return try validate(explicitProjectPath, kind: .project) }
        if let explicitWorkspacePath { return try validate(explicitWorkspacePath, kind: .workspace) }
        let directory = URL(fileURLWithPath: projectDirectory)
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw CommandBoundaryError(issues: ["Cannot inspect Xcode project directory."])
        }
        let candidates: [URL] = try children.filter { url in
            guard ["xcodeproj", "xcworkspace"].contains(url.pathExtension) else { return false }
            let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return info.isDirectory == true && info.isSymbolicLink != true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let workspaces = candidates.filter { $0.pathExtension == "xcworkspace" }
        let projects = candidates.filter { $0.pathExtension == "xcodeproj" }
        if workspaces.count == 1, let only = workspaces.first {
            return XcodeContainer(kind: .workspace, path: only.standardized.path)
        }
        if workspaces.isEmpty, projects.count == 1, let only = projects.first {
            return XcodeContainer(kind: .project, path: only.standardized.path)
        }
        let names = candidates.map(\.lastPathComponent)
        throw CommandBoundaryError(issues: [
            names.isEmpty
                ? "No top-level Xcode project or workspace was found; pass --project-path or --workspace."
                : "Ambiguous Xcode containers (\(names.joined(separator: ", "))); pass --project-path or --workspace."
        ])
    }

    public static func defaultEnvironment() -> [String: String] {
        ProcessInfo.processInfo.environment.filter { CommandSpec.allowedEnvironmentKeys.contains($0.key) }
    }

    public static func xcodeEnvironment(
        from parent: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = parent.filter { CommandSpec.allowedEnvironmentKeys.contains($0.key) }
        if let home = parent["CFFIXED_USER_HOME"] {
            environment["HOME"] = home
            environment["CFFIXED_USER_HOME"] = home
        }
        return environment
    }
}

public struct XcodeBuildExecutionAdapter: ReleaseExecutionAdapter, ReleaseLocalOutcomeRepairing, Sendable {
    public let supportedKinds: Set<ReleasePlan.StepKind> = [
        .archive, .export, .validateArtifact,
    ]

    private let runner: any CommandRunning
    private let inspector: any ReleaseBuildArtifactInspecting
    private let configuration: XcodeBuildAdapterConfiguration
    private let crashSymbolVerifier: (any CrashSymbolVerifying)?
    private let buildProcesses: @Sendable () -> XcodeBuildProcessSnapshot

    public init(
        runner: any CommandRunning,
        inspector: (any ReleaseBuildArtifactInspecting)? = nil,
        configuration: XcodeBuildAdapterConfiguration,
        crashSymbolVerifier: (any CrashSymbolVerifying)? = nil,
        buildProcesses: @escaping @Sendable () -> XcodeBuildProcessSnapshot = { .running() }
    ) {
        self.runner = runner
        self.inspector = inspector ?? XcodeReleaseBuildArtifactInspector(runner: runner)
        self.configuration = configuration
        self.crashSymbolVerifier = crashSymbolVerifier
        self.buildProcesses = buildProcesses
    }

    public func repairLocalOutcome(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, journal: ReleaseJournal) throws {
        let state = ReleaseMachineProjection.state(for: plan, journal: journal)
        guard configuration.executionPath == .cleanBuild, journal.planHash == plan.planHash,
              state.status == .unknown, state.currentStepID == step.id,
              let intent = journal.events.last(where: { $0.stepID == step.id && $0.kind == .applyStarted }),
              let attempt = intent.attemptID,
              !journal.events.contains(where: { $0.stepID == step.id && $0.sequence > intent.sequence
                  && $0.kind == .stepWaiting && $0.attemptID == attempt }),
              let completion = journal.events.last(where: { $0.stepID == step.id && $0.sequence > intent.sequence
                  && $0.evidence[ReleaseEvidenceKey.attemptID] == .string(attempt) && $0.evidence["command_exit_code"] == .int(0)
                  && $0.evidence["command_termination_reason"] == .string("exited")
                  && $0.evidence["command_executable"] == .string("xcodebuild") })
        else { return }
        if step.kind == .archive, case .string(let archiveSHA256)? = completion.evidence["xcode_archive_output_sha256"] {
            try XcodeReleaseBuildArtifactInspector.recoverCleanBuildProvenance(
                plan: plan, attemptID: attempt, archiveSHA256: archiveSHA256)
        } else if step.kind == .export {
            _ = try XcodeExportOutcomeRecovery.recover(plan: plan, journal: journal)
        }
    }

    public func proveFailedExportHadNoReservation(plan: ReleasePlan, journal: ReleaseJournal) throws -> ReleaseAttemptRecoveryProof? {
        guard configuration.executionPath == .cleanBuild, Self.artifactPresent(at: plan.artifact.path) == false else { return nil }
        return try XcodeExportOutcomeRecovery.proveFailedExportHadNoReservation(plan: plan, journal: journal)
    }

    public func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        .safeToRepeat
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        try await observe(
            plan: plan,
            step: step,
            artifactFingerprint: artifactFingerprint,
            context: .none
        )
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        switch step.kind {
        case .archive:
            return await observeArchive(plan: plan, attemptID: context.attemptID)
        case .export:
            return await observeExport(plan: plan, context: context)
        case .validateArtifact:
            return try await observeValidation(plan: plan, context: context)
        default:
            return .init(
                state: .unknown,
                confidence: .unknown,
                message: "Xcode adapter does not support \(step.kind.rawValue).",
                recoverySuggestion: "Register the adapter that owns this step."
            )
        }
    }

    public func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        try await apply(plan: plan, step: step, attemptID: attemptID, artifactFingerprint: artifactFingerprint, context: .none)
    }

    public func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepApplication {
        switch step.kind {
        case .archive:
            guard configuration.executionPath == .cleanBuild else {
                return .init(
                    state: .failed,
                    message: "Prebuilt adoption cannot create a missing archive.",
                    recoverySuggestion: "Provide the planned archive or create a new clean_build plan/run."
                )
            }
            if let sourceFailure = await verifySource(plan: plan) { return sourceFailure }
            guard Self.artifactPresent(at: plan.archive.path) == false else {
                return .init(state: .abortedBeforeWrite, evidence: Self.commandNotDispatched,
                    message: "The planned archive path exists or its absence could not be verified.",
                    recoverySuggestion: Self.archivePathRecovery)
            }
            let command: CommandSpec
            do {
                command = try archiveCommand(plan: plan)
                _ = try XcodeLocalExportOptions(plan: plan)
            } catch let error as OpsError where error.details?["status"] == .string("blocked") {
                return .init(state: .abortedBeforeWrite,
                    evidence: ["xcode_build_path_check": .object(error.details ?? [:]), "command_dispatched": .bool(false)],
                    message: "Archive was not dispatched because Xcode working paths conflict.",
                    recoverySuggestion: "Use independent working directories or wait for the conflicting build, then rerun projects check-build-paths and resume with current authorization.")
            } catch {
                return .init(state: .abortedBeforeWrite, evidence: Self.commandNotDispatched,
                    message: "Xcode archive preparation failed: \(Self.describe(error))",
                    recoverySuggestion: "Fix the archive prerequisites and resume this run; Xcode was not started.")
            }
            let application = await execute(
                command,
                partialArtifactPath: plan.archive.path,
                attemptID: attemptID,
                stepKind: .archive
            )
            guard application.state == .accepted else { return application }
            do {
                try await inspector.sealCleanBuildProvenance(
                    plan: plan, attemptID: attemptID
                )
                return application
            } catch let failure as XcodeReleaseBuildArtifactInspector.ProvenanceWriteFailure {
                var evidence = application.evidence
                evidence["xcode_archive_output_sha256"] = .string(failure.archiveSHA256)
                return .init(state: .unknown, evidence: evidence,
                    message: "Archive completed and was fingerprinted, but its provenance could not be written.",
                    recoverySuggestion: "Restore access to the archive provenance path and resume this run to verify and reuse the archive.")
            } catch {
                return .init(
                    state: .unknown,
                    evidence: application.evidence,
                    message: "Archive completed but source provenance could not be sealed.",
                    recoverySuggestion: "Preserve the archive and inspect the exact command logs. Reconcile if matching provenance becomes available."
                )
            }
        case .export:
            guard configuration.executionPath == .cleanBuild else {
                return .init(
                    state: .failed,
                    message: "Prebuilt adoption cannot export a missing IPA.",
                    recoverySuggestion: "Provide the planned IPA or create a new clean_build plan/run."
                )
            }
            let application: ReleaseStepApplication
            do {
                let options = try XcodeLocalExportOptions(plan: plan)
                guard let archive = plan.steps.first(where: { $0.kind == .archive }),
                      context.sealed.from(archive.id)["export_options_sha256"] == .string(options.sha256) else {
                    throw ReleasePlanValidationError(issues: ["Export options must match this run's sealed archive inputs."])
                }
                let name = URL(fileURLWithPath: plan.export.optionsPath).lastPathComponent
                application = try await options.withStagedFile(named: name) { file in
                    let command = try exportCommand(plan: plan, checkedOptions: file)
                    try XcodeExportBuildUploadReservation.prepareForExport(artifactPath: plan.artifact.path,
                        plan: plan, attemptID: attemptID)
                    return await execute(command, partialArtifactPath: plan.artifact.path,
                        attemptID: attemptID, stepKind: .export)
                }
            } catch {
                return .init(
                    state: .abortedBeforeWrite, evidence: Self.commandNotDispatched,
                    message: "Xcode export preparation failed: \(Self.describe(error))",
                    recoverySuggestion: "Fix the export prerequisites and resume this run with its sealed archive; Xcode was not started."
                )
            }
            guard application.state == .accepted else { return application }
            var evidence = application.evidence
            do {
                // Bind the bytes at successful command completion before
                // distribution-log validation can fail. The engine persists
                // this digest with either the accepted or unknown result.
                evidence["xcode_export_artifact_sha256"] = .string(try ArtifactHashing.sha256(
                    of: URL(fileURLWithPath: plan.artifact.path)
                ))
                let distribution = try XcodeExportDistributionEvidence.read(
                    commandEvidence: evidence, plan: plan, attemptID: attemptID)
                evidence.merge(try distribution.evidence) { _, snapshot in snapshot }
                let outcome = try XcodeExportBuildUploadReservation.capture(
                    commandEvidence: evidence,
                    artifactPath: plan.artifact.path,
                    plan: plan,
                    attemptID: attemptID,
                    distributionSnapshot: distribution
                )
                if let reservationID = outcome.buildUploadID {
                    evidence["xcode_export_build_upload_id"] = .string(reservationID)
                }
                evidence["xcode_export_attempt_id"] = .string(outcome.exportAttemptID)
                if let artifactSHA256 = outcome.artifactSHA256 {
                    evidence["xcode_export_artifact_sha256"] = .string(artifactSHA256)
                }
                return .init(
                    state: application.state,
                    evidence: evidence,
                    message: application.message,
                    retryAfterSeconds: application.retryAfterSeconds,
                    recoverySuggestion: application.recoverySuggestion
                )
            } catch {
                return .init(
                    state: .unknown,
                    evidence: evidence,
                    message: "Xcode export completed but its Build Upload reservation could not be sealed.",
                    recoverySuggestion: "Verify the exact command logs and IPA using run recover-export, then reconcile the original run."
                )
            }
        case .validateArtifact:
            return .init(
                state: .failed,
                message: "Local artifact validation is observe-only and cannot be created by apply."
            )
        default:
            return .init(state: .failed, message: "Unsupported Xcode adapter step.")
        }
    }

    package static let provisioningUpdatesDisclosure =
        "Xcode may contact Apple. Automatic signing can create or update provisioning profiles, App IDs and certificates. Manual signing can download provisioning profiles."

    public func archiveCommand(plan: ReleasePlan) throws -> CommandSpec {
        let arguments = configuration.xcodeContainer.arguments
            + (try (configuration.buildOverrides ?? XcodeBuildOverrides()).arguments(in: configuration.projectDirectory))
        try XcodeBuildPathCheck.inspect(arguments: arguments, workingDirectory: configuration.projectDirectory,
            snapshot: buildProcesses()).requireNoConflict()
        let symbolSettings = plan.crashSymbols.map {
            ["SENTRY_ORG=\($0.organization)", "SENTRY_PROJECT=\($0.project)", "SENTRY_URL=\($0.regionURL)"]
        } ?? []
        return try CommandSpec(
            executable: .absolutePath("/usr/bin/xcodebuild"),
            arguments: arguments + [
                "-scheme", plan.build.scheme,
                "-configuration", plan.build.configuration,
                "-archivePath", plan.archive.path,
                "-allowProvisioningUpdates",
                "CURRENT_PROJECT_VERSION=\(plan.release.build)",
            ] + symbolSettings + ["archive"],
            environment: configuration.environment,
            workingDirectory: configuration.projectDirectory,
            outputLimitBytes: configuration.outputLimitBytes,
            timeoutSeconds: configuration.archiveTimeoutSeconds
        )
    }

    private func exportCommand(plan: ReleasePlan, checkedOptions: URL) throws -> CommandSpec {
        try CommandSpec(
            executable: .absolutePath("/usr/bin/xcodebuild"),
            arguments: [
                "-exportArchive",
                "-archivePath", plan.archive.path,
                "-exportOptionsPlist", checkedOptions.path,
                "-exportPath", URL(fileURLWithPath: plan.artifact.path)
                    .deletingLastPathComponent().path,
                "-allowProvisioningUpdates",
            ],
            environment: configuration.environment,
            workingDirectory: configuration.projectDirectory,
            outputLimitBytes: configuration.outputLimitBytes,
            timeoutSeconds: configuration.exportTimeoutSeconds
        )
    }

    private func observeArchive(plan: ReleasePlan, attemptID: String?) async -> ReleaseStepObservation {
        do {
            let evidence = try await inspector.inspect(
                plan: plan,
                executionPath: configuration.executionPath,
                requiresIPA: false
            )
            try evidence.validate(against: plan, requiresIPA: false)
            return .init(
                state: .satisfied,
                confidence: .definitive,
                evidence: evidence.archiveEvidence,
                message: "Archive, dSYM, export options, source commit, and plan hash are fingerprinted."
            )
        } catch {
            if configuration.executionPath == .prebuiltAdoption {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    evidence: ["execution_path": .string(configuration.executionPath.rawValue)],
                    message: "Prebuilt archive adoption failed: \(error.localizedDescription)",
                    recoverySuggestion: "Restore the exact planned archive, dSYMs and export options, then reconcile this run."
                )
            }
            guard Self.artifactPresent(at: plan.archive.path) == false else {
                let isBuildMismatch = (error as? ReleasePlanValidationError)?.issues.contains {
                    $0 == "archive build does not match plan"
                        || ($0.contains(" CFBundleVersion ") && $0.hasSuffix("does not match planned build \(plan.release.build)"))
                } == true
                var recovery = Self.archivePathRecovery
                if isBuildMismatch, let attemptID,
                   XcodeReleaseBuildArtifactInspector.matchesArchiveAttempt(plan: plan, attemptID: attemptID) {
                    recovery = Self.archiveBuildMismatchRecovery
                }
                return .init(state: .unknown, confidence: .unknown,
                    message: "The planned archive could not be verified: \(Self.describe(error))",
                    recoverySuggestion: recovery)
            }
            do {
                _ = try XcodeLocalExportOptions(plan: plan)
            } catch {
                return .init(state: .notSatisfied, confidence: .definitive,
                    evidence: ["execution_path": .string(configuration.executionPath.rawValue)],
                    message: "A clean archive requires valid export options: \(Self.describe(error))",
                    recoverySuggestion: "Restore the planned local export options and resume this run.")
            }
            return .init(
                state: .notSatisfied,
                confidence: .definitive,
                evidence: ["execution_path": .string(configuration.executionPath.rawValue)],
                message: "A clean archive still needs to be created."
            )
        }
    }

    private func observeExport(
        plan: ReleasePlan,
        context: ReleaseObservationContext
    ) async -> ReleaseStepObservation {
        do {
            let evidence = try await inspector.inspect(
                plan: plan,
                executionPath: configuration.executionPath,
                requiresIPA: true
            )
            try evidence.validate(against: plan, requiresIPA: true)
            if configuration.executionPath == .cleanBuild, let attemptID = context.attemptID {
                guard evidence.xcodeExportAttemptID == attemptID else {
                    return .init(
                        state: .unknown,
                        confidence: .unknown,
                        evidence: evidence.evidence,
                        message: "The Xcode export reservation is not bound to the current durable export attempt.",
                        recoverySuggestion: "Reconcile the exact export attempt or start a new export; do not adopt reservation evidence from another attempt."
                    )
                }
            }
            return .init(
                state: .satisfied,
                confidence: .definitive,
                evidence: evidence.evidence,
                message: "IPA and all build inputs are fingerprinted."
            )
        } catch {
            if configuration.executionPath == .prebuiltAdoption {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    evidence: ["execution_path": .string(configuration.executionPath.rawValue)],
                    message: "Prebuilt IPA adoption failed: \(error.localizedDescription)",
                    recoverySuggestion: "Restore the exact archive, dSYMs, export options and IPA, then reconcile this run."
                )
            }
            if let attemptID = context.attemptID {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    evidence: [
                        "execution_path": .string(configuration.executionPath.rawValue),
                        "xcode_export_attempt_id": .string(attemptID),
                    ],
                    message: "The durable Xcode export attempt has no matching completed outcome.",
                    recoverySuggestion: "Inspect the exact attempt's Xcode distribution logs and remote reservation state; do not automatically rerun an export that may already have created a Build Upload."
                )
            }
            return .init(
                state: .notSatisfied,
                confidence: .definitive,
                evidence: ["execution_path": .string(configuration.executionPath.rawValue)],
                message: "The clean archive has not produced the planned IPA yet."
            )
        }
    }

    private func observeValidation(
        plan: ReleasePlan,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        let evidence: ReleaseBuildArtifactEvidence
        do {
            evidence = try await inspector.inspect(
                plan: plan,
                executionPath: configuration.executionPath,
                requiresIPA: true
            )
            try evidence.validate(against: plan, requiresIPA: true)
            guard let fingerprint = evidence.artifactFingerprint else {
                throw ReleasePlanValidationError(issues: ["validated build evidence has no IPA"])
            }
            try fingerprint.validate(against: plan)
        } catch {
            return .init(
                state: .unknown,
                confidence: .unknown,
                message: "Artifact validation failed: \(error.localizedDescription)",
                recoverySuggestion: "Restore the exact original artifacts and reconcile this run before considering new release inputs."
            )
        }
        guard let requirement = plan.crashSymbols else {
            return .init(
                state: .satisfied,
                confidence: .definitive,
                evidence: evidence.evidence,
                message: "Typed IPA fingerprint is bound to source commit and plan hash."
            )
        }
        return try await observeCrashSymbols(
            plan: plan, requirement: requirement, artifact: evidence, sealed: context.sealed.own
        )
    }

    /// Upload is reachable only once the provider holds every debug UUID the
    /// archive reports. Missing symbols wait, since uploading them repairs the
    /// run; a lookup that cannot answer is unknown, never absence.
    ///
    /// Once sealed, an inconclusive later check keeps the sealed conclusion:
    /// it is not evidence that symbols disappeared, and a definitive `missing`
    /// still regresses the step.
    private func observeCrashSymbols(
        plan: ReleasePlan,
        requirement: ReleasePlan.CrashSymbolsRequirement,
        artifact: ReleaseBuildArtifactEvidence,
        sealed: [String: JSONValue]
    ) async throws -> ReleaseStepObservation {
        let project = requirement.projectReference
        let upload = "SENTRY_URL=\(requirement.regionURL) sentry-cli debug-files upload --org \(requirement.organization) --project \(requirement.project) \(plan.archive.path)/dSYMs"
        guard let crashSymbolVerifier else {
            return .init(
                state: .unknown,
                confidence: .unknown,
                evidence: artifact.evidence,
                message: "The plan requires crash symbols at \(project) but no verifier is configured.",
                recoverySuggestion: "Run this plan through the release composition that registers the crash-symbol verifier."
            )
        }
        let verification: CrashSymbolVerification
        do {
            verification = try await crashSymbolVerifier.verify(plan: plan, requirement: requirement)
        } catch {
            // Cancellation is the engine's to record, never a reason to fall
            // back on the seal and keep going.
            if ArchiveCrashSymbolVerifier.isCancellation(error) { throw CancellationError() }
            let sealedConclusion = sealed.filter {
                ReleasePlan.CrashSymbolsRequirement.evidenceKeys.contains($0.key)
            }
            if sealedConclusion.count == ReleasePlan.CrashSymbolsRequirement.evidenceKeys.count,
               sealedConclusion["crash_symbols_provider"] == .string(requirement.provider.rawValue),
               sealedConclusion["crash_symbols_project"] == .string(project)
            {
                // Byte-identical to the seal only if the local artifact facts
                // are unchanged too; otherwise the engine reports the drift.
                return .init(
                    state: .satisfied,
                    confidence: .definitive,
                    evidence: artifact.evidence.merging(sealedConclusion) { _, sealed in sealed },
                    message: "Crash symbols at \(project) could not be re-checked (\(Self.describe(error))); the sealed conclusion stands."
                )
            }
            return .init(
                state: .unknown,
                confidence: .unknown,
                evidence: artifact.evidence,
                message: "Crash symbols at \(project) could not be checked: \(Self.describe(error))",
                recoverySuggestion: Self.crashSymbolRecovery(for: error, requirement: requirement)
            )
        }
        switch verification {
        case .complete(let debugIDs):
            var value = artifact.evidence
            value["crash_symbols_provider"] = .string(requirement.provider.rawValue)
            value["crash_symbols_project"] = .string(project)
            value["crash_symbols_debug_ids"] = .array(debugIDs.map(JSONValue.string))
            return .init(
                state: .satisfied,
                confidence: .definitive,
                evidence: value,
                message: "IPA fingerprint is bound to the plan and \(project) holds all \(debugIDs.count) debug UUIDs."
            )
        case .missing(_, let missing):
            return .init(
                state: .waiting,
                confidence: .eventuallyConsistent,
                evidence: artifact.evidence,
                message: "\(project) is missing crash symbols for \(missing.joined(separator: ", ")).",
                retryAfterSeconds: 300,
                recoverySuggestion: "Upload the archive's dSYMs (\(upload)), then rerun reconcile. Upload stays blocked until every debug UUID is present."
            )
        }
    }

    /// One piece of advice per cause; every cause stays fail-closed `unknown`.
    static func crashSymbolRecovery(
        for error: any Error,
        requirement: ReleasePlan.CrashSymbolsRequirement
    ) -> String {
        let keychain = "\(requirement.keychainService) / pellar"
        if error is URLError {
            return "The provider request failed in transport (transient); rerun reconcile later. The Keychain token is not implicated."
        }
        if error is ReleasePlanValidationError {
            return "Debug UUIDs could not be read from the archive's dSYMs; restore the planned archive and its dSYMs, then rerun reconcile."
        }
        guard let ops = error as? OpsError else {
            return "Inspect the crash-symbol provider and the local archive, then rerun reconcile."
        }
        switch ops.code {
        case .transportError:
            return "The provider request failed in transport (transient); rerun reconcile later. The Keychain token is not implicated."
        case .configurationError:
            return "Restore the Keychain token \(keychain), then rerun reconcile."
        case .authenticationError, .authorizationError:
            return "The token in Keychain \(keychain) is invalid or lacks access to \(requirement.projectReference); replace it with a token that has org:ci scope, then rerun reconcile."
        default:
            return "Sentry answered unexpectedly for \(requirement.projectReference); check provider status, then rerun reconcile."
        }
    }

    private static func describe(_ error: any Error) -> String {
        (error as? OpsError)?.message ?? error.localizedDescription
    }

    private static let commandNotDispatched: [String: JSONValue] = ["command_dispatched": .bool(false)]
    private static let archivePathRecovery =
        "Check that the archive path is accessible and inspect any existing archive and its provenance. Move confirmed stale output and its sidecar aside, preserve possible output of an unresolved attempt, then reconcile and resume."
    private static let archiveBuildMismatchRecovery =
        "The archived bundle's CFBundleVersion does not match the sealed plan build. Check how the reported target produces CFBundleVersion and ensure it follows $(CURRENT_PROJECT_VERSION) during Archive. Commit the correction and prepare a fresh release plan; do not resume this run."
    private static let sourceRecovery =
        "Restore the planned repository, commit and clean worktree, then resume the same run; Xcode was not started."

    /// Source drift is locally repairable and nothing was dispatched, so it
    /// closes the attempt instead of ending the run.
    private func verifySource(plan: ReleasePlan) async -> ReleaseStepApplication? {
        do {
            var gitEnvironment = configuration.environment
            gitEnvironment.removeValue(forKey: "CFFIXED_USER_HOME")
            let origin = await runner.run(try CommandSpec(executable: .absolutePath("/usr/bin/git"),
                arguments: CommandSpec.readOnlyGitArguments(["remote", "get-url", "--all", "origin"]),
                environment: gitEnvironment, workingDirectory: configuration.projectDirectory,
                outputLimitBytes: 64 * 1_024, lineLimitBytes: 8 * 1_024, timeoutSeconds: 30))
            guard origin.succeeded else {
                return .init(state: .abortedBeforeWrite, evidence: Self.commandNotDispatched,
                    message: "Cannot observe the Git origin of the release checkout.",
                    recoverySuggestion: Self.sourceRecovery)
            }
            let observed: RepositoryIdentity
            do {
                observed = try RepositoryIdentity.fromGitRemotes(origin.standardOutput.split(whereSeparator: \.isNewline).map(String.init))
            } catch {
                return .init(state: .abortedBeforeWrite, evidence: Self.commandNotDispatched,
                    message: "Current Git origin cannot identify the sealed repository: \(Self.describe(error))",
                    recoverySuggestion: Self.sourceRecovery)
            }
            guard observed == plan.source.repository else {
                // A plan sealed from an SSH alias can only be rebound by a new plan, so no retry of this run can succeed.
                do { try plan.source.repository.requireNotSSHAlias(record: "sealed plan", rebind: "seal a new plan from that checkout") }
                catch { return .init(state: .failed, message: Self.describe(error)) }
                return .init(state: .abortedBeforeWrite, evidence: Self.commandNotDispatched,
                    message: "Current Git origin does not match the sealed repository identity.",
                    recoverySuggestion: Self.sourceRecovery)
            }
            let revision = await runner.run(
                try CommandSpec(
                    executable: .absolutePath("/usr/bin/git"),
                    arguments: CommandSpec.readOnlyGitArguments(["rev-parse", "HEAD"]),
                    environment: gitEnvironment,
                    workingDirectory: configuration.projectDirectory,
                    outputLimitBytes: 64 * 1_024,
                    lineLimitBytes: 4 * 1_024,
                    timeoutSeconds: 30
                )
            )
            guard revision.succeeded,
                revision.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                    == plan.source.commit
            else {
                return .init(
                    state: .abortedBeforeWrite,
                    evidence: revision.evidence.merging(Self.commandNotDispatched) { _, flag in flag },
                    message: "Current source commit does not match the immutable plan; archive was not started.",
                    recoverySuggestion: "Check out commit \(plan.source.commit) in the project directory, then resume."
                )
            }
            let status = await runner.run(
                try CommandSpec(
                    executable: .absolutePath("/usr/bin/git"),
                    arguments: CommandSpec.readOnlyGitArguments(["status", "--porcelain", "--untracked-files=normal"]),
                    environment: gitEnvironment,
                    workingDirectory: configuration.projectDirectory,
                    outputLimitBytes: 2 * 1_024 * 1_024,
                    timeoutSeconds: 30
                )
            )
            guard status.succeeded, status.standardOutput.isEmpty else {
                return .init(
                    state: .abortedBeforeWrite,
                    evidence: status.evidence.merging(Self.commandNotDispatched) { _, flag in flag },
                    message: "Source worktree is dirty; archive was not started.",
                    recoverySuggestion: "Commit, stash or remove the changed and untracked files so git status is empty, then resume."
                )
            }
            return nil
        } catch {
            return .init(
                state: .abortedBeforeWrite,
                evidence: Self.commandNotDispatched,
                message: "Could not verify source before archive: \(Self.describe(error))",
                recoverySuggestion: Self.sourceRecovery
            )
        }
    }

    private static func artifactPresent(at path: String) -> Bool? {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        return errno == ENOENT ? false : nil
    }

    private static func untrustedPackagePlugin(in result: CommandResult) -> String? {
        let pattern = #/(?:(?:xcodebuild: )?error: )?(?:(?:Plugin|Plug-in|Target) )?["'“‘]([A-Za-z_][A-Za-z0-9_.-]{0,127})["'”’](?: from package ["'“‘][^"'“”‘’]+["'”’])? must be enabled before it can be used\.?/#
        for line in (result.standardError + "\n" + result.standardOutput).split(whereSeparator: \.isNewline) {
            if let match = line.trimmingCharacters(in: .whitespaces).wholeMatch(of: pattern) {
                return String(match.1)
            }
        }
        return nil
    }

    private func execute(
        _ command: CommandSpec,
        partialArtifactPath: String,
        attemptID: String,
        stepKind: ReleasePlan.StepKind
    ) async -> ReleaseStepApplication {
        let logDirectory = URL(fileURLWithPath: partialArtifactPath)
            .deletingLastPathComponent()
            .appendingPathComponent("command-logs", isDirectory: true).path
        let loggedCommand: CommandSpec
        do {
            loggedCommand = try command.recordingLogs(
                in: logDirectory,
                stem: "\(attemptID)-\(URL(fileURLWithPath: command.executable.value).lastPathComponent)"
            )
        } catch {
            return .init(
                state: .abortedBeforeWrite, evidence: Self.commandNotDispatched,
                message: "Could not create a safe command-log specification: \(error.localizedDescription)",
                recoverySuggestion: "Fix the command-log path and resume the same run; Xcode was not started."
            )
        }
        let result = await runner.run(loggedCommand)
        var evidence = result.evidence
        evidence[ReleaseEvidenceKey.attemptID] = .string(attemptID)
        evidence.merge(command.safeEvidence) { _, safe in safe }
        if result.terminationReason == .notStarted {
            evidence.merge(Self.commandNotDispatched) { _, flag in flag }
            return .init(
                state: .abortedBeforeWrite, evidence: evidence,
                message: "Xcode was not started because local command preparation failed.",
                recoverySuggestion: "Fix the command-log path and resume the same run."
            )
        }
        if result.succeeded {
            return .init(state: .accepted, evidence: evidence, message: "Xcode command completed.")
        }
        let partial = Self.artifactPresent(at: partialArtifactPath)
        if let partial { evidence["partial_artifact"] = .bool(partial) }
        if stepKind == .archive, result.terminationReason == .exited,
            let exitCode = result.exitCode, exitCode != 0, partial == false
        {
            var message = "Xcode command exited nonzero without producing the planned artifact."
            var recovery = "Inspect the redacted command logs and repair the archive failure."
            if let plugin = Self.untrustedPackagePlugin(in: result) {
                evidence["xcode_untrusted_package_plugin"] = .string(plugin)
                message = "Xcode requires trust for the Swift package build plugin \(plugin)."
                recovery = "Review the plugin and its source in Xcode. If you trust it, enable it for this project on this Mac."
            }
            return .init(state: .failedLocally, evidence: evidence, message: message, recoverySuggestion: recovery)
        }
        if stepKind == .export {
            return .init(state: .unknown, evidence: evidence,
                message: "Xcode export did not report a completed outcome; it may have created a Build Upload.",
                recoverySuggestion: "Keep the sealed archive and inspect the exact export logs, IPA and remote reservation state. If Xcode rejected a missing archive or export-options file before distribution, restore the sealed inputs and resume. Otherwise reconcile the original attempt before further export or upload.")
        }
        return .init(
            state: .unknown,
            evidence: evidence,
            message: "Xcode command ended ambiguously or left a partial artifact.",
            recoverySuggestion: "Inspect and fingerprint the artifact before deciding whether to resume; never upload partial bytes."
        )
    }
}
