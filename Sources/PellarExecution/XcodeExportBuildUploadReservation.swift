import PellarCore
import Foundation

/// Xcode 26 creates an empty ASC Build Upload while performing a local
/// `app-store-connect` export. This sealed sidecar lets the later, separately
/// authorized upload reuse that exact reservation instead of guessing from a
/// list response or creating a conflicting second resource.
enum XcodeExportBuildUploadReservation {
    struct Record: Codable, Equatable {
        enum State: String, Codable { case pending, completed }

        let schemaVersion: String
        let state: State
        let buildUploadID: String?
        let planHash: String
        let marketingVersion: String
        let build: String
        let exportAttemptID: String
        let artifactSHA256: String?
    }

    static let schemaVersion = "pellar/3.0.0"

    /// The sidecar is named by plan hash: two plans may share one export
    /// directory, and an unscoped name would let one plan's export answer
    /// another's `readIfPresent`.
    static func fileName(planHash: String) -> String {
        let scope = planHash.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return "XcodeExportBuildUploadReservation-\(scope).json"
    }

    static func capture(
        commandEvidence: [String: JSONValue],
        artifactPath: String,
        plan: ReleasePlan,
        attemptID: String,
        distributionSnapshot: XcodeExportDistributionEvidence.Snapshot? = nil
    ) throws -> Record {
        guard UUID(uuidString: attemptID) != nil else {
            throw ReleasePlanValidationError(issues: [
                "Xcode export attempt ID must be a UUID"
            ])
        }
        guard try isPending(artifactPath: artifactPath, plan: plan, attemptID: attemptID) else {
            throw ReleasePlanValidationError(issues: [
                "Xcode export completion does not match the pending durable export attempt"
            ])
        }
        let snapshot = try distributionSnapshot ?? XcodeExportDistributionEvidence.read(
            commandEvidence: commandEvidence, plan: plan, attemptID: attemptID)
        guard snapshot.manifest.planHash == plan.planHash, snapshot.manifest.exportAttemptID == attemptID.lowercased() else {
            throw ReleasePlanValidationError(issues: ["Distribution snapshot belongs to another plan or export attempt"])
        }
        if commandEvidence[XcodeExportDistributionEvidence.manifestKey] != nil
            || commandEvidence[XcodeExportDistributionEvidence.digestKey] != nil {
            try snapshot.validateRecorded(commandEvidence)
        }
        let buildUploadID = try reservationID(snapshot: snapshot, commandEvidence: commandEvidence)
        let artifactSHA256 = try ArtifactHashing.sha256(
            of: URL(fileURLWithPath: artifactPath).standardized
        )
        if let recordedSHA256 = commandEvidence["xcode_export_artifact_sha256"] {
            guard recordedSHA256 == .string(artifactSHA256) else {
                throw ReleasePlanValidationError(issues: [
                    "IPA bytes changed after the successful Xcode export command"
                ])
            }
        }
        let record = Record(
            schemaVersion: schemaVersion,
            state: .completed,
            buildUploadID: buildUploadID,
            planHash: plan.planHash,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            exportAttemptID: attemptID.lowercased(),
            artifactSHA256: artifactSHA256
        )
        try write(record, artifactPath: artifactPath, plan: plan)
        return record
    }

    /// Parse the same original bytes without publishing anything. Completed
    /// sidecars must agree with this conclusion, including explicit absence.
    static func reservationID(snapshot: XcodeExportDistributionEvidence.Snapshot,
        commandEvidence: [String: JSONValue]) throws -> String? {
        guard let contents = try snapshot.text("ContentDelivery.log") else {
            try validateLocalOnlyExport(snapshot: snapshot, commandEvidence: commandEvidence)
            return nil
        }
        // The timestamp/level prefix is deliberately unconstrained. After the
        // marker, validate the entire token from a terminated physical line;
        // matching only its legal prefix would reinterpret malformed IDs.
        let marker = "Received buildUploads ID"
        let lines = contents.components(separatedBy: "\n")
        var ids: Set<String> = []
        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            guard let range = line.range(of: marker) else { continue }
            let suffix = line[range.upperBound...]
            guard index < lines.count - 1, suffix.first == ":" else {
                throw ReleasePlanValidationError(issues: ["Xcode export returned an incomplete Build Upload ID record"])
            }
            let token = String(suffix.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard isCanonicalID(token) else {
                throw ReleasePlanValidationError(issues: ["Xcode export returned a malformed Build Upload ID"])
            }
            ids.insert(token)
        }
        guard ids.count == 1 else {
            throw ReleasePlanValidationError(issues: ["Xcode export returned ambiguous or malformed Build Upload IDs"])
        }
        return ids.first
    }

    /// Xcode 27 can omit ContentDelivery entirely for a completed local-only
    /// export. Absence alone is never proof: require the actual options and the
    /// completed IPA pipeline, with the ASC-information step explicitly skipped.
    private static func validateLocalOnlyExport(
        snapshot: XcodeExportDistributionEvidence.Snapshot,
        commandEvidence: [String: JSONValue]
    ) throws {
        let names = [
            "IDEDistribution.standard.log", "IDEDistributionPipeline.log",
            "IDEDistribution.verbose.log", "IDEDistribution.critical.log",
            "DVTITunesSoftwareService.log", "IDEDistributionProvisioning.log",
        ]
        let logs = try Dictionary(uniqueKeysWithValues: names.map { name in
            (name, try snapshot.requireText(name))
        })
        let allLogs = try snapshot.manifest.files.filter { $0.name.hasSuffix(".log") }.map { try snapshot.requireText($0.name) }
        let standard = logs["IDEDistribution.standard.log"] ?? ""
        let optionsJSON = matches(pattern: #"Starting export with options: (\{[^\n]+\})"#, in: standard)
        let options = optionsJSON.count == 1
            ? try JSONSerialization.jsonObject(with: Data(optionsJSON[0].utf8)) as? [String: Any]
            : nil
        let pipeline = logs["IDEDistributionPipeline.log"] ?? ""
        let markers = [
            "Processing step: IDEDistributionCreateIPAStep",
            "/usr/bin/ditto exited with 0",
            "Skipping step: IDEDistributionAppStoreInformationStep because it said so",
        ]
        var remaining = pipeline[...]
        for marker in markers {
            guard let range = remaining.range(of: marker) else {
                throw ReleasePlanValidationError(issues: ["Xcode local export pipeline is incomplete"])
            }
            remaining = remaining[range.upperBound...]
        }
        guard commandEvidence["command_exit_code"] == .int(0),
              commandEvidence["command_termination_reason"] == .string("exited"),
              case .string(let stdout)? = commandEvidence["command_stdout"],
              stdout.contains("** EXPORT SUCCEEDED **"),
              options?["destination"] as? String == "export",
              options?["method"] as? String == "app-store-connect",
              options?["generateAppStoreInformation"] as? Bool == false,
              logs["DVTITunesSoftwareService.log"]?.isEmpty == true,
              logs["IDEDistribution.critical.log"]?.isEmpty == true,
              !allLogs.contains(where: {
                  $0.contains("buildUploads") || $0.contains("ContentDelivery")
                      || $0.contains("IDEDistributionUploadStep")
              }) else {
            throw ReleasePlanValidationError(issues: [
                "Missing ContentDelivery.log has no definitive local-only export evidence"
            ])
        }
    }

    static func readIfPresent(artifactPath: String, plan: ReleasePlan) throws -> Record? {
        guard let record = try readRecordIfPresent(
            artifactPath: artifactPath, plan: plan
        ) else { return nil }
        guard record.state == .completed, let artifactSHA256 = record.artifactSHA256 else {
            throw ReleasePlanValidationError(issues: [
                "Xcode export outcome is still pending for its durable attempt"
            ])
        }
        let currentArtifactSHA256 = try ArtifactHashing.sha256(
            of: URL(fileURLWithPath: artifactPath).standardized
        )
        guard record.buildUploadID.map(isCanonicalID) != false,
              isCanonicalSHA256(artifactSHA256),
              artifactSHA256 == currentArtifactSHA256 else {
            throw ReleasePlanValidationError(issues: [
                "Xcode export Build Upload reservation sidecar does not match the immutable plan, export attempt, and IPA bytes"
            ])
        }
        return record
    }

    static func isPending(artifactPath: String, plan: ReleasePlan, attemptID: String) throws -> Bool {
        let record = try readRecordIfPresent(artifactPath: artifactPath, plan: plan)
        return record?.state == .pending && record?.exportAttemptID == attemptID.lowercased()
            && record?.buildUploadID == nil && record?.artifactSHA256 == nil
    }

    /// Atomically replace any earlier proof with an attempt-bound pending
    /// outcome before spawning Xcode. A crash or unreadable completion can
    /// therefore never inherit stale proof or seal an older IPA.
    static func prepareForExport(
        artifactPath: String,
        plan: ReleasePlan,
        attemptID: String
    ) throws {
        guard UUID(uuidString: attemptID) != nil else {
            throw ReleasePlanValidationError(issues: [
                "Xcode export attempt ID must be a UUID"
            ])
        }
        try write(
            Record(
                schemaVersion: schemaVersion,
                state: .pending,
                buildUploadID: nil,
                planHash: plan.planHash,
                marketingVersion: plan.release.marketingVersion,
                build: plan.release.build,
                exportAttemptID: attemptID.lowercased(),
                artifactSHA256: nil
            ),
            artifactPath: artifactPath,
            plan: plan
        )
    }

    private static func readRecordIfPresent(
        artifactPath: String,
        plan: ReleasePlan
    ) throws -> Record? {
        let url = sidecarURL(artifactPath: artifactPath, plan: plan)
        guard let contents = try readBoundedRegularFileIfPresent(
            url, maximumBytes: 16 * 1_024, requiresPrivateOwnership: true
        ) else { return nil }
        let record = try JSONDecoder().decode(Record.self, from: Data(contents.utf8))
        guard record.schemaVersion == schemaVersion,
              record.planHash == plan.planHash,
              record.marketingVersion == plan.release.marketingVersion,
              record.build == plan.release.build,
              UUID(uuidString: record.exportAttemptID) != nil else {
            throw ReleasePlanValidationError(issues: [
                "Xcode export outcome does not match the immutable plan and durable attempt"
            ])
        }
        return record
    }

    static func isCanonicalID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128
            && value.allSatisfy { character in
                character.isASCII && (character.isLetter || character.isNumber || character == "-")
            }
    }

    private static func isCanonicalSHA256(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased() && value.allSatisfy(\.isHexDigit)
    }

    private static func matches(pattern: String, in value: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(value.startIndex..., in: value)
        return regex.matches(in: value, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: value) else { return nil }
            return String(value[range])
        }
    }

    private static func sidecarURL(artifactPath: String, plan: ReleasePlan) -> URL {
        URL(fileURLWithPath: artifactPath).deletingLastPathComponent()
            .appendingPathComponent(fileName(planHash: plan.planHash)).standardized
    }

    private static func write(_ record: Record, artifactPath: String, plan: ReleasePlan) throws {
        let url = sidecarURL(artifactPath: artifactPath, plan: plan)
        let data = try JSONEncoder().encode(record)
        do {
            // Created 0600 in place and published by rename; see SecureLocalFile.
            try SecureLocalFile.writePrivate(data, to: url.path)
        } catch let error as SecureLocalFile.Error {
            throw ReleasePlanValidationError(issues: [
                "Could not protect the Xcode export Build Upload reservation sidecar: \(error.message)"
            ])
        }
    }
    /// Opens once with O_NOFOLLOW, validates and reads that same descriptor.
    /// This avoids validating one inode with lstat and then reopening a
    /// replacement through Foundation.
    private static func readBoundedRegularFileIfPresent(
        _ url: URL,
        maximumBytes: Int,
        requiresPrivateOwnership: Bool = false
    ) throws -> String? {
        let data: Data?
        do {
            data = try SecureLocalFile.readBoundedRegularFileIfPresent(
                at: url.path,
                maximumBytes: maximumBytes,
                requiresPrivateOwnership: requiresPrivateOwnership,
                subject: requiresPrivateOwnership
                    ? "Xcode export Build Upload reservation sidecar"
                    : "Xcode distribution evidence"
            )
        } catch let error as SecureLocalFile.Error {
            throw ReleasePlanValidationError(issues: [error.message])
        }
        guard let data else { return nil }
        guard let value = String(data: data, encoding: .utf8) else {
            throw ReleasePlanValidationError(issues: [
                "Xcode distribution evidence must be UTF-8"
            ])
        }
        return value
    }
}
