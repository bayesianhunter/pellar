import PellarCore
import CryptoKit
import Foundation

/// Repairs only local export proof. It never runs Xcode, calls ASC, alters the
/// plan/journal, or chooses a remote reservation from a list response.
public enum XcodeExportOutcomeRecovery {
    static func proveFailedExportHadNoReservation(plan: ReleasePlan, journal: ReleaseJournal) throws -> ReleaseAttemptRecoveryProof? {
        let state = ReleaseMachineProjection.state(for: plan, journal: journal)
        guard let stepID = state.currentStepID, plan.steps.contains(where: { $0.id == stepID && $0.kind == .export }),
              let intent = journal.events.last(where: { $0.stepID == stepID && $0.kind == .applyStarted }),
              let attempt = intent.attemptID,
              journal.events.filter({ $0.kind == .applyStarted && $0.attemptID == attempt }).count == 1,
              let completion = journal.events.last(where: {
                  $0.stepID == stepID && $0.sequence > intent.sequence && $0.kind == .stepUnknown
                      && $0.evidence[ReleaseEvidenceKey.attemptID] == .string(attempt)
              }),
              completion.evidence["partial_artifact"] == .bool(false),
              completion.evidence["command_executable"] == .string("xcodebuild"),
              completion.evidence["command_termination_reason"] == .string("exited"),
              case .int(let exitCode)? = completion.evidence["command_exit_code"], [65, 70].contains(exitCode),
              let logs = try? verifiedCommandLogs(completion.evidence),
              case .string(let stdout)? = logs["command_stdout"],
              ["** EXPORT FAILED **\n\n", "** EXPORT FAILED **\n"].contains(stdout),
              case .string(let stderr)? = logs["command_stderr"],
              let reason = earlyInputRejection(stderr: stderr, exitCode: exitCode, plan: plan),
              try XcodeExportBuildUploadReservation.isPending(artifactPath: plan.artifact.path, plan: plan, attemptID: attempt)
        else { return nil }
        try verifySealedArchive(plan: plan, state: state)
        return .init(attemptID: attempt, evidence: [
            "export_no_reservation_proof": .string(reason),
            "export_failed_attempt_id": .string(attempt),
            "command_exit_code": .int(exitCode),
        ])
    }

    private static func earlyInputRejection(stderr: String, exitCode: Int, plan: ReleasePlan) -> String? {
        let exportOptions = URL(fileURLWithPath: plan.export.optionsPath).lastPathComponent
        let archive = URL(fileURLWithPath: plan.archive.path)
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init).filter {
            $0.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+ xcodebuild\[\d+:\d+\] (?: DVTFilePathFSEvents: Failed to start fs event stream\.|\[MT\] DVTDeveloperPaths: Failed to get length of DARWIN_USER_CACHE_DIR from confstr\(3\), error = Error Domain=NSPOSIXErrorDomain Code=5 "Input/output error"\. Using NSCachesDirectory instead\.)$"#, options: .regularExpression) == nil
        }
        guard lines.count == 1, let diagnostic = lines.first else { return nil }
        if exitCode == 70,
           diagnostic == "error: Couldn't load -exportOptionsPlist The file “\(exportOptions)” couldn’t be opened because there is no such file." {
            return "xcode_export_options_missing"
        }
        if exitCode == 65, [archive.path, archive.resolvingSymlinksInPath().path].contains(where: {
            diagnostic == "error: error: archive not found at path '\($0)'"
        }) {
            return "xcode_export_archive_missing"
        }
        return nil
    }

    public static func recover(plan: ReleasePlan, journal: ReleaseJournal) throws -> [String: JSONValue] {
        let state = ReleaseMachineProjection.state(for: plan, journal: journal)
        guard let step = plan.steps.first(where: { $0.kind == .export }),
              state.status == .unknown, state.currentStepID == step.id,
              let intent = journal.events.last(where: {
                  $0.stepID == step.id && $0.kind == .applyStarted
              }), let attemptID = intent.attemptID,
              !journal.events.contains(where: {
                  $0.stepID == step.id && $0.sequence > intent.sequence
                      && ([.stepSucceeded, .stepFailed].contains($0.kind)
                          || ($0.kind == .stepWaiting && $0.attemptID == attemptID))
              }),
              let completion = journal.events.last(where: {
                  $0.stepID == step.id && $0.sequence > intent.sequence
                      && $0.evidence[ReleaseEvidenceKey.attemptID] == .string(attemptID)
                      && $0.evidence["command_exit_code"] == .int(0)
                      && $0.evidence["command_executable"] == .string("xcodebuild")
                      && $0.evidence["command_termination_reason"] == .string("exited")
              }) else {
            throw ReleasePlanValidationError(issues: [
                "Export recovery requires this run's unresolved, successfully exited Xcode export attempt"
            ])
        }
        let evidence = try verifiedCommandLogs(completion.evidence)
        guard case .string(let stdout)? = evidence["command_stdout"],
              stdout.split(separator: "\n").contains(where: {
                  $0.hasPrefix("Exported ") && $0.hasSuffix(" to: \(URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent().path)")
              }), stdout.split(separator: "\n").contains("** EXPORT SUCCEEDED **")
        else {
            throw ReleasePlanValidationError(issues: ["Export completion does not name the planned export directory"])
        }
        try verifySealedArchive(plan: plan, state: state)
        guard case .string(let stderr)? = evidence["command_stderr"] else {
            throw ReleasePlanValidationError(issues: ["Verified Xcode stderr snapshot is missing"])
        }
        let distribution = try XcodeExportDistributionEvidence.read(stderr: stderr, plan: plan, attemptID: attemptID)
        try distribution.validateRecorded(evidence)
        let recordedReservation = try XcodeExportBuildUploadReservation.reservationID(snapshot: distribution, commandEvidence: evidence)
        // A repeated recovery can observe its own complete sidecar, but may not
        // substitute another attempt or reset the pending marker.
        let outcome: XcodeExportBuildUploadReservation.Record
        if let completed = try? XcodeExportBuildUploadReservation.readIfPresent(
            artifactPath: plan.artifact.path, plan: plan
        ) {
            guard completed.exportAttemptID == attemptID, completed.buildUploadID == recordedReservation else {
                throw ReleasePlanValidationError(issues: ["Completed export differs from the original attempt or distribution outcome"])
            }
            if let recordedSHA256 = evidence["xcode_export_artifact_sha256"] {
                guard recordedSHA256 == completed.artifactSHA256.map(JSONValue.string) else {
                    throw ReleasePlanValidationError(issues: ["Completed export does not match the command's recorded IPA bytes"])
                }
            }
            outcome = completed
        } else {
            guard case .string? = evidence["xcode_export_artifact_sha256"] else {
                throw ReleasePlanValidationError(issues: [
                    "Pending export has no command-completion IPA digest; current bytes cannot establish the original export output"
                ])
            }
            outcome = try XcodeExportBuildUploadReservation.capture(
                commandEvidence: evidence, artifactPath: plan.artifact.path,
                plan: plan, attemptID: attemptID, distributionSnapshot: distribution
            )
        }
        return [
            "planHash": .string(plan.planHash), "runID": .string(journal.runID),
            "exportAttemptID": .string(outcome.exportAttemptID),
            "artifactSHA256": outcome.artifactSHA256.map(JSONValue.string) ?? .null,
            "buildUploadID": outcome.buildUploadID.map(JSONValue.string) ?? .null,
            "nextAction": .string("reconcile_with_original_tool"),
        ]
    }

    private static func verifiedCommandLogs(_ commandEvidence: [String: JSONValue]) throws -> [String: JSONValue] {
        var evidence = commandEvidence
        for stream in ["stdout", "stderr"] {
            let prefix = "command_\(stream)"
            guard case .string(let path)? = evidence["\(prefix)_log_path"],
                  case .string(let digest)? = evidence["\(prefix)_log_sha256"],
                  let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(
                      at: path, maximumBytes: 64 * 1_024 * 1_024,
                      requiresPrivateOwnership: true, subject: "Recorded Xcode export log"
                  ), SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest,
                  evidence["\(prefix)_log_bytes"] == .int(bytes.count),
                  let contents = String(data: bytes, encoding: .utf8) else {
                throw ReleasePlanValidationError(issues: ["Recorded Xcode export log is missing or changed"])
            }
            evidence[prefix] = .string(contents)
        }
        return evidence
    }

    private static func verifySealedArchive(plan: ReleasePlan, state: ReleaseMachineState) throws {
        let archiveURL = URL(fileURLWithPath: plan.archive.path)
        guard let archive = plan.steps.first(where: { $0.kind == .archive }),
              let sealed = state.evidence[archive.id],
              sealed["archive_sha256"] == .string(try ArtifactHashing.sha256Tree(of: archiveURL)),
              sealed["dsym_sha256"] == .string(try ArtifactHashing.sha256Tree(of: archiveURL.appendingPathComponent("dSYMs"))),
              sealed["export_options_sha256"] == .string(try XcodeLocalExportOptions(plan: plan).sha256) else {
            throw ReleasePlanValidationError(issues: ["Sealed archive or export inputs have changed"])
        }
    }
}
