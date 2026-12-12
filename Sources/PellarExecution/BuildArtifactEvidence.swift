import Darwin
import PellarCore
import Foundation

public struct ReleaseBuildArtifactEvidence: Equatable, Sendable {
    public let executionPath: ReleaseArtifactExecutionPath
    public let archivePath: String
    public let archiveSHA256: String
    public let ipaPath: String?
    public let ipaSHA256: String?
    public let dSYMPath: String
    public let dSYMSHA256: String
    public let exportOptionsPath: String
    public let exportOptionsSHA256: String
    public let sourceCommit: String
    public let bundleIdentifier: String
    public let marketingVersion: String
    public let build: String
    public let planHash: String
    public let xcodeExportBuildUploadID: String?
    public let xcodeExportAttemptID: String?
    public let xcodeExportArtifactSHA256: String?

    public init(
        executionPath: ReleaseArtifactExecutionPath,
        archivePath: String,
        archiveSHA256: String,
        ipaPath: String?,
        ipaSHA256: String?,
        dSYMPath: String,
        dSYMSHA256: String,
        exportOptionsPath: String,
        exportOptionsSHA256: String,
        sourceCommit: String,
        bundleIdentifier: String,
        marketingVersion: String,
        build: String,
        planHash: String,
        xcodeExportBuildUploadID: String? = nil,
        xcodeExportAttemptID: String? = nil,
        xcodeExportArtifactSHA256: String? = nil
    ) {
        self.executionPath = executionPath
        self.archivePath = archivePath
        self.archiveSHA256 = archiveSHA256
        self.ipaPath = ipaPath
        self.ipaSHA256 = ipaSHA256
        self.dSYMPath = dSYMPath
        self.dSYMSHA256 = dSYMSHA256
        self.exportOptionsPath = exportOptionsPath
        self.exportOptionsSHA256 = exportOptionsSHA256
        self.sourceCommit = sourceCommit
        self.bundleIdentifier = bundleIdentifier
        self.marketingVersion = marketingVersion
        self.build = build
        self.planHash = planHash
        self.xcodeExportBuildUploadID = xcodeExportBuildUploadID
        self.xcodeExportAttemptID = xcodeExportAttemptID
        self.xcodeExportArtifactSHA256 = xcodeExportArtifactSHA256
    }

    public var evidence: [String: JSONValue] {
        var value: [String: JSONValue] = [
            "execution_path": .string(executionPath.rawValue),
            "archive_path": .string(archivePath),
            "archive_sha256": .string(archiveSHA256),
            "artifact_path": ipaPath.map(JSONValue.string) ?? .null,
            "artifact_sha256": ipaSHA256.map(JSONValue.string) ?? .null,
            "dsym_path": .string(dSYMPath),
            "dsym_sha256": .string(dSYMSHA256),
            "export_options_path": .string(exportOptionsPath),
            "export_options_sha256": .string(exportOptionsSHA256),
            "source_commit": .string(sourceCommit),
            "bundle_id": .string(bundleIdentifier),
            "marketing_version": .string(marketingVersion),
            "build": .string(build),
            "plan_hash": .string(planHash),
        ]
        if let xcodeExportBuildUploadID {
            value["xcode_export_build_upload_id"] = .string(xcodeExportBuildUploadID)
        }
        if let xcodeExportAttemptID {
            value["xcode_export_attempt_id"] = .string(xcodeExportAttemptID)
        }
        if let xcodeExportArtifactSHA256 {
            value["xcode_export_artifact_sha256"] = .string(xcodeExportArtifactSHA256)
        }
        return value
    }

    /// Archive evidence must remain stable when a later export creates the IPA.
    public var archiveEvidence: [String: JSONValue] {
        var value = evidence
        value.removeValue(forKey: "artifact_path")
        value.removeValue(forKey: "artifact_sha256")
        value.removeValue(forKey: "xcode_export_build_upload_id")
        value.removeValue(forKey: "xcode_export_attempt_id")
        value.removeValue(forKey: "xcode_export_artifact_sha256")
        return value
    }

    public var artifactFingerprint: ReleaseArtifactFingerprint? {
        guard let ipaPath, let ipaSHA256 else { return nil }
        return ReleaseArtifactFingerprint(
            path: ipaPath,
            sha256: ipaSHA256,
            sourceCommit: sourceCommit,
            bundleIdentifier: bundleIdentifier,
            marketingVersion: marketingVersion,
            build: build,
            planHash: planHash
        )
    }

    public func validate(against plan: ReleasePlan, requiresIPA: Bool) throws {
        var issues: [String] = []
        if archivePath != plan.archive.path { issues.append("archive path does not match plan") }
        if exportOptionsPath != plan.export.optionsPath {
            issues.append("export options path does not match plan")
        }
        if let planned = plan.export.generatedOptionsSHA256, exportOptionsSHA256 != planned {
            issues.append("export options SHA-256 does not match plan")
        }
        if sourceCommit != plan.source.commit { issues.append("source commit does not match plan") }
        if bundleIdentifier != plan.app.bundleIdentifier {
            issues.append("archive bundle identifier does not match plan")
        }
        if marketingVersion != plan.release.marketingVersion {
            issues.append("archive marketing version does not match plan")
        }
        if build != plan.release.build { issues.append("archive build does not match plan") }
        if planHash != plan.planHash { issues.append("build evidence plan hash does not match plan") }
        if let xcodeExportBuildUploadID,
           !XcodeExportBuildUploadReservation.isCanonicalID(xcodeExportBuildUploadID) {
            issues.append("xcode export Build Upload ID is not canonical")
        }
        if (xcodeExportAttemptID == nil) != (xcodeExportArtifactSHA256 == nil) {
            issues.append("xcode export attempt ID and artifact SHA-256 must be present together")
        }
        if xcodeExportBuildUploadID != nil, xcodeExportAttemptID == nil {
            issues.append("xcode export reservation ID requires attempt-bound artifact evidence")
        }
        if let xcodeExportAttemptID, UUID(uuidString: xcodeExportAttemptID) == nil {
            issues.append("xcode export attempt ID must be a UUID")
        }
        if let xcodeExportArtifactSHA256,
           !Self.isCanonicalSHA256(xcodeExportArtifactSHA256) {
            issues.append("xcode export artifact SHA-256 must be canonical")
        }
        if let ipaSHA256, let xcodeExportArtifactSHA256,
           ipaSHA256 != xcodeExportArtifactSHA256 {
            issues.append("xcode export reservation does not bind the current IPA SHA-256")
        }
        for (name, value) in [
            ("archive_sha256", archiveSHA256),
            ("dsym_sha256", dSYMSHA256),
            ("export_options_sha256", exportOptionsSHA256),
        ] {
            if !Self.isCanonicalSHA256(value) {
                issues.append("\(name) must be canonical lowercase SHA-256")
            }
        }
        if requiresIPA {
            guard let fingerprint = artifactFingerprint else {
                issues.append("IPA path and SHA-256 are required")
                throw ReleasePlanValidationError(issues: issues)
            }
            do { try fingerprint.validate(against: plan) } catch {
                issues.append(error.localizedDescription)
            }
        } else if ipaPath != nil || ipaSHA256 != nil {
            if ipaPath == nil || ipaSHA256 == nil {
                issues.append("IPA path and SHA-256 must either both be present or both be absent")
            }
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }

    private static func isCanonicalSHA256(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased() && value.allSatisfy(\.isHexDigit)
    }
}
public protocol ReleaseBuildArtifactInspecting: Sendable {
    func inspect(
        plan: ReleasePlan,
        executionPath: ReleaseArtifactExecutionPath,
        requiresIPA: Bool
    ) async throws -> ReleaseBuildArtifactEvidence
    func sealCleanBuildProvenance(
        plan: ReleasePlan,
        attemptID: String
    ) async throws
}

public extension ReleaseBuildArtifactInspecting {
    func sealCleanBuildProvenance(plan: ReleasePlan, attemptID: String) async throws {}
}

/// Reads Xcode's archive Info.plist and hashes every release input/output.
/// The archive is the trusted identity source for both clean builds and
/// explicit prebuilt adoption; an IPA without its archive fails closed.
public struct XcodeReleaseBuildArtifactInspector: ReleaseBuildArtifactInspecting, Sendable {
    struct ProvenanceWriteFailure: Error {
        let archiveSHA256: String
    }

    private struct Provenance: Codable, Equatable {
        let schemaVersion: String
        let planHash: String
        let sourceCommit: String
        let archiveSHA256: String
        let attemptID: String

        init(plan: ReleasePlan, archiveSHA256: String, attemptID: String) throws {
            guard UUID(uuidString: attemptID) != nil else {
                throw ReleasePlanValidationError(issues: ["archive attempt ID is not a UUID"])
            }
            self.schemaVersion = PellarSchemaVersion.v1
            self.planHash = plan.planHash
            self.sourceCommit = plan.source.commit
            self.archiveSHA256 = archiveSHA256
            self.attemptID = attemptID
        }

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(self)
        }
    }

    private let runner: any CommandRunning

    package static func verifiesUninstallSidecar(_ bytes: Data, at path: String, plan: ReleasePlan, journal: ReleaseJournal) throws -> Bool {
        if path == provenanceURL(for: URL(fileURLWithPath: plan.archive.path)).path,
           let step = plan.steps.first(where: { $0.kind == .archive }),
           let seal = journal.events.last(where: { $0.kind == .stepSucceeded && $0.stepID == step.id }),
           case .string(let archiveHash)? = seal.evidence["archive_sha256"],
           let record = try? JSONDecoder().decode(Provenance.self, from: bytes),
           journal.events.contains(where: { $0.kind == .applyStarted && $0.stepID == step.id && $0.attemptID == record.attemptID }) {
            return try Provenance(plan: plan, archiveSHA256: archiveHash, attemptID: record.attemptID).encoded() == bytes
        }
        let destination = URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent()
            .appendingPathComponent(XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash))
        guard path == destination.path, let step = plan.steps.first(where: { $0.kind == .export }),
              let seal = journal.events.last(where: { $0.kind == .stepSucceeded && $0.stepID == step.id }),
              case .string(let attempt)? = seal.evidence["xcode_export_attempt_id"],
              case .string(let hash)? = seal.evidence["xcode_export_artifact_sha256"],
              journal.events.contains(where: { $0.kind == .applyStarted && $0.stepID == step.id && $0.attemptID == attempt }) else { return false }
        let uploadID: String?
        if case .string(let id)? = seal.evidence["xcode_export_build_upload_id"] { uploadID = id } else { uploadID = nil }
        let expected = XcodeExportBuildUploadReservation.Record(schemaVersion: XcodeExportBuildUploadReservation.schemaVersion,
            state: .completed, buildUploadID: uploadID, planHash: plan.planHash, marketingVersion: plan.release.marketingVersion,
            build: plan.release.build, exportAttemptID: attempt, artifactSHA256: hash)
        return try CanonicalJSON.value(from: bytes) == CanonicalJSON.value(from: CanonicalJSON.data(for: expected))
    }

    public init(runner: any CommandRunning) { self.runner = runner }

    public func inspect(
        plan: ReleasePlan,
        executionPath: ReleaseArtifactExecutionPath,
        requiresIPA: Bool
    ) async throws -> ReleaseBuildArtifactEvidence {
        let fileManager = FileManager.default
        let archiveURL = URL(fileURLWithPath: plan.archive.path)
        let infoURL = archiveURL.appendingPathComponent("Info.plist")
        let dSYMURL = archiveURL.appendingPathComponent("dSYMs", isDirectory: true)
        let exportOptionsURL = URL(fileURLWithPath: plan.export.optionsPath)
        guard fileManager.fileExists(atPath: infoURL.path) else {
            throw ReleasePlanValidationError(issues: [
                "archive Info.plist is missing at \(infoURL.path)"
            ])
        }
        guard fileManager.fileExists(atPath: dSYMURL.path) else {
            throw ReleasePlanValidationError(issues: [
                "archive dSYMs are missing at \(dSYMURL.path)"
            ])
        }
        guard fileManager.fileExists(atPath: exportOptionsURL.path) else {
            throw ReleasePlanValidationError(issues: [
                "export options are missing at \(exportOptionsURL.path)"
            ])
        }
        let exportOptions = try XcodeLocalExportOptions(plan: plan)

        let plist = try Self.propertyList(at: infoURL, subject: "archive Info.plist")
        guard let root = plist as? [String: Any],
            let properties = root["ApplicationProperties"] as? [String: Any]
        else {
            throw ReleasePlanValidationError(issues: [
                "archive Info.plist has no ApplicationProperties dictionary"
            ])
        }
        func requiredString(_ key: String) throws -> String {
            guard let value = properties[key] as? String, !value.isEmpty else {
                throw ReleasePlanValidationError(issues: [
                    "archive Info.plist requires ApplicationProperties.\(key)"
                ])
            }
            return value
        }

        let ipaURL = URL(fileURLWithPath: plan.artifact.path)
        let ipaExists = requiresIPA && fileManager.fileExists(atPath: ipaURL.path)
        if requiresIPA && !ipaExists {
            throw ReleasePlanValidationError(issues: ["IPA is missing at \(ipaURL.path)"])
        }
        let archiveSHA256 = try ArtifactHashing.sha256Tree(of: archiveURL)
        let archiveIdentity = (
            bundleIdentifier: try requiredString("CFBundleIdentifier"),
            marketingVersion: try requiredString("CFBundleShortVersionString"),
            build: try requiredString("CFBundleVersion")
        )
        try Self.validateArchivedBundles(at: archiveURL, applicationPath: properties["ApplicationPath"], build: plan.release.build)
        if requiresIPA {
            let ipaIdentity = try await inspectIPA(at: ipaURL, workingDirectory: archiveURL.deletingLastPathComponent().path,
                                                   build: plan.release.build)
            guard ipaIdentity.bundleIdentifier == archiveIdentity.bundleIdentifier,
                ipaIdentity.marketingVersion == archiveIdentity.marketingVersion,
                ipaIdentity.build == archiveIdentity.build
            else {
                throw ReleasePlanValidationError(issues: [
                    "exported IPA identity does not match its archive identity"
                ])
            }
        }
        let provenance = try Self.readProvenance(for: archiveURL)
        guard provenance.schemaVersion == PellarSchemaVersion.v1,
            provenance.planHash == plan.planHash,
            provenance.sourceCommit == plan.source.commit,
            provenance.archiveSHA256 == archiveSHA256,
            UUID(uuidString: provenance.attemptID) != nil
        else {
            throw ReleasePlanValidationError(issues: [
                "archive has no matching tool-sealed source provenance"
            ])
        }
        let reservation = ipaExists
            ? try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path,
                plan: plan
            )
            : nil
        let evidence = ReleaseBuildArtifactEvidence(
            executionPath: executionPath,
            archivePath: archiveURL.path,
            archiveSHA256: archiveSHA256,
            ipaPath: ipaExists ? ipaURL.path : nil,
            ipaSHA256: ipaExists ? try ArtifactHashing.sha256(of: ipaURL) : nil,
            dSYMPath: dSYMURL.path,
            dSYMSHA256: try ArtifactHashing.sha256Tree(of: dSYMURL),
            exportOptionsPath: exportOptionsURL.path,
            exportOptionsSHA256: exportOptions.sha256,
            sourceCommit: plan.source.commit,
            bundleIdentifier: archiveIdentity.bundleIdentifier,
            marketingVersion: archiveIdentity.marketingVersion,
            build: archiveIdentity.build,
            planHash: plan.planHash,
            xcodeExportBuildUploadID: reservation?.buildUploadID,
            xcodeExportAttemptID: reservation?.exportAttemptID,
            xcodeExportArtifactSHA256: reservation?.artifactSHA256
        )
        try evidence.validate(against: plan, requiresIPA: requiresIPA)
        return evidence
    }

    public func sealCleanBuildProvenance(
        plan: ReleasePlan,
        attemptID: String
    ) async throws {
        let archiveURL = URL(fileURLWithPath: plan.archive.path)
        let archiveSHA256 = try ArtifactHashing.sha256Tree(of: archiveURL)
        do {
            let provenance = try Provenance(plan: plan, archiveSHA256: archiveSHA256, attemptID: attemptID)
            try SecureLocalFile.publishPrivate(
                provenance.encoded(), at: Self.provenanceURL(for: archiveURL).path, replacingExisting: true
            )
        } catch {
            throw ProvenanceWriteFailure(archiveSHA256: archiveSHA256)
        }
    }

    static func matchesArchiveAttempt(plan: ReleasePlan, attemptID: String) -> Bool {
        let archive = URL(fileURLWithPath: plan.archive.path)
        guard let provenance = try? readProvenance(for: archive), provenance.attemptID == attemptID,
              let digest = try? ArtifactHashing.sha256Tree(of: archive),
              let expected = try? Provenance(plan: plan, archiveSHA256: digest, attemptID: attemptID) else {
            return false
        }
        return provenance == expected
    }

    static func recoverCleanBuildProvenance(plan: ReleasePlan, attemptID: String, archiveSHA256: String) throws {
        let archiveURL = URL(fileURLWithPath: plan.archive.path)
        guard try ArtifactHashing.sha256Tree(of: archiveURL) == archiveSHA256 else {
            throw ReleasePlanValidationError(issues: ["Current archive differs from the recorded Xcode output"])
        }
        let expected = try Provenance(plan: plan, archiveSHA256: archiveSHA256, attemptID: attemptID)
        let path = provenanceURL(for: archiveURL).path
        let existing: Provenance?
        if let recorded = try readProvenanceIfPresent(at: path) {
            existing = recorded
        } else if try SecureLocalFile.publishPrivate(expected.encoded(), at: path, replacingExisting: false) {
            return
        } else {
            existing = try readProvenanceIfPresent(at: path)
        }
        guard existing == expected else {
            throw ReleasePlanValidationError(issues: [
                "Existing archive provenance conflicts with the recorded Xcode attempt at \(path)"
            ])
        }
    }

    private static func provenanceURL(for archiveURL: URL) -> URL {
        URL(fileURLWithPath: archiveURL.path + ".pellar-provenance.json")
    }

    private static func readProvenance(for archiveURL: URL) throws -> Provenance {
        let url = provenanceURL(for: archiveURL)
        guard let provenance = try readProvenanceIfPresent(at: url.path) else {
            throw ReleasePlanValidationError(issues: [
                "archive provenance sidecar is missing at \(url.path)"
            ])
        }
        return provenance
    }

    private static let maximumPropertyListBytes = 1_024 * 1_024

    /// The archive and export options are operator paths that xcodebuild and the evidence hashes follow.
    private static func propertyList(at url: URL, subject: String, followsSymlink: Bool = true) throws -> Any {
        let data: Data
        do {
            data = try SecureLocalFile.readBoundedRegularFile(
                at: url.path, maximumBytes: maximumPropertyListBytes, followsSymlink: followsSymlink, subject: subject
            )
        } catch let error as SecureLocalFile.Error {
            throw ReleasePlanValidationError(issues: [error.message])
        }
        return try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    }

    private static func readProvenanceIfPresent(at path: String) throws -> Provenance? {
        guard let data = try SecureLocalFile.readBoundedRegularFileIfPresent(
            at: path, maximumBytes: 16 * 1_024, subject: "Archive provenance sidecar"
        ) else { return nil }
        return try JSONDecoder().decode(Provenance.self, from: data)
    }

    private func inspectIPA(
        at ipaURL: URL,
        workingDirectory: String,
        build: String
    ) async throws -> (bundleIdentifier: String, marketingVersion: String, build: String) {
        let listing = await runner.run(try CommandSpec(
            executable: .absolutePath("/usr/bin/unzip"),
            arguments: ["-lqq", ipaURL.path],
            workingDirectory: workingDirectory,
            outputLimitBytes: 8 * 1_024 * 1_024,
            lineLimitBytes: 512 * 1_024,
            timeoutSeconds: 60
        ))
        guard listing.succeeded else {
            throw ReleasePlanValidationError(issues: ["could not enumerate exported IPA"])
        }
        var bundles = Set<String>()
        var infoEntries: [String: UInt64] = [:]
        for line in listing.standardOutput.split(separator: "\n") {
            // With -lqq, each row contains uncompressed size, date, time and the complete member name.
            let fields = line.split(maxSplits: 3, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 4, let size = UInt64(fields[0]) else {
                throw ReleasePlanValidationError(issues: ["could not read exported IPA member listing"])
            }
            let entry = String(fields[3].drop(while: { $0 == " " || $0 == "\t" }))
            let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2, parts[0] == "Payload", parts[1].hasSuffix(".app") else { continue }
            guard !parts.contains("."), !parts.contains(".."), !parts.dropLast().contains(""),
                  !entry.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ReleasePlanValidationError(issues: ["IPA contains an invalid bundle path"])
            }
            var bundleEnd = 1
            bundles.insert(parts[...bundleEnd].joined(separator: "/"))
            while bundleEnd + 2 < parts.count {
                let container = parts[bundleEnd + 1]
                let child = parts[bundleEnd + 2]
                let isExtension = (container == "PlugIns" || container == "Extensions") && child.hasSuffix(".appex")
                let isEmbeddedApp = (container == "Watch" || container == "AppClips") && child.hasSuffix(".app")
                guard isExtension || isEmbeddedApp else { break }
                bundleEnd += 2
                bundles.insert(parts[...bundleEnd].joined(separator: "/"))
            }
            if parts.last == "Info.plist", infoEntries.updateValue(size, forKey: entry) != nil {
                throw ReleasePlanValidationError(issues: ["IPA contains duplicate \(entry)"])
            }
        }
        let roots = bundles.filter { $0.split(separator: "/").count == 2 }
        guard roots.count == 1, let root = roots.first else {
            throw ReleasePlanValidationError(issues: ["IPA must contain exactly one root Payload/*.app"])
        }
        var rootPlist: [String: Any]?
        for bundle in bundles.sorted() {
            let member = bundle + "/Info.plist"
            guard let size = infoEntries[member] else {
                throw ReleasePlanValidationError(issues: ["exported IPA is missing \(member)"])
            }
            guard size <= Self.maximumPropertyListBytes else {
                throw ReleasePlanValidationError(issues: ["exported IPA \(member) exceeds the plist size limit"])
            }
            let plist = try await extractIPAPlist(at: ipaURL, member: member, workingDirectory: workingDirectory)
            try Self.validateBuild(plist, at: member, expected: build)
            if bundle == root { rootPlist = plist }
        }
        guard let bundleIdentifier = rootPlist?["CFBundleIdentifier"] as? String, !bundleIdentifier.isEmpty,
              let marketingVersion = rootPlist?["CFBundleShortVersionString"] as? String, !marketingVersion.isEmpty else {
            throw ReleasePlanValidationError(issues: ["exported IPA Info.plist is missing identity"])
        }
        return (bundleIdentifier, marketingVersion, build)
    }

    private func extractIPAPlist(at ipaURL: URL, member: String, workingDirectory: String) async throws -> [String: Any] {
        let extractionRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pellar-ipa-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: extractionRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: extractionRoot) }
        // unzip treats member names as patterns. Extract only the literal member into an empty directory.
        let pattern = member.reduce(into: "") { result, character in
            if "\\*?[]".contains(character) { result.append("\\") }
            result.append(character)
        }
        let extraction = await runner.run(try CommandSpec(
            executable: .absolutePath("/usr/bin/unzip"),
            arguments: ["-qqj", ipaURL.path, pattern, "-d", extractionRoot.path],
            workingDirectory: workingDirectory,
            outputLimitBytes: 512 * 1_024,
            lineLimitBytes: 64 * 1_024,
            timeoutSeconds: 60
        ))
        let extractedInfo = extractionRoot.appendingPathComponent("Info.plist")
        guard extraction.succeeded,
            let data = try? SecureLocalFile.readBoundedRegularFile(
                at: extractedInfo.path, maximumBytes: Self.maximumPropertyListBytes, subject: "exported IPA Info.plist"
            ),
            let plist = try PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
            ) as? [String: Any]
        else {
            throw ReleasePlanValidationError(issues: ["could not read exported IPA \(member)"])
        }
        return plist
    }

    private static func validateBuild(_ plist: [String: Any], at path: String, expected: String) throws {
        let build = plist["CFBundleVersion"] as? String
        guard build == expected else {
            throw ReleasePlanValidationError(issues: ["\(path) CFBundleVersion \(build ?? "(missing)") does not match planned build \(expected)"])
        }
    }

    private static let flatEmbeddedContainers: [(directory: String, pathExtension: String)] = [
        ("PlugIns", "appex"), ("Extensions", "appex"),
        ("Watch", "app"), ("AppClips", "app"),
    ]
    private static let macOSEmbeddedContainers: [(directory: String, pathExtension: String)] = [
        ("Contents/PlugIns", "appex"), ("Contents/Extensions", "appex"),
        ("Contents/Library/LoginItems", "app"),
    ]

    private static func requireDirectory(at url: URL, subject: String) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw ReleasePlanValidationError(issues: ["\(subject) is missing or not a directory at \(url.path)"])
        }
    }

    private static func validateArchivedBundles(at archive: URL, applicationPath: Any?, build: String) throws {
        let products = archive.appendingPathComponent("Products")
        let applications = products.appendingPathComponent("Applications")
        try requireDirectory(at: products, subject: "archive Products")
        try requireDirectory(at: applications, subject: "archive Products/Applications")
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(at: applications, includingPropertiesForKeys: nil)
        } catch {
            throw ReleasePlanValidationError(issues: ["could not enumerate archive Products/Applications"])
        }
        let roots = children.filter { $0.pathExtension == "app" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard roots.count == 1, let root = roots.first,
              applicationPath == nil || applicationPath as? String == "Applications/" + root.lastPathComponent else {
            throw ReleasePlanValidationError(issues: ["archive requires one matching Products/Applications/*.app"])
        }
        try validateArchivedBundleTree(root, build: build, depth: 0)
    }

    private static func validateArchivedBundleTree(_ bundle: URL, build: String, depth: Int) throws {
        guard depth < 8 else {
            throw ReleasePlanValidationError(issues: ["archived bundle nesting exceeds limit at \(bundle.path)"])
        }
        let values: URLResourceValues
        do {
            values = try bundle.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch {
            throw ReleasePlanValidationError(issues: ["could not inspect archived bundle at \(bundle.path)"])
        }
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw ReleasePlanValidationError(issues: ["invalid archived bundle at \(bundle.path)"])
        }
        let flatInfo = bundle.appendingPathComponent("Info.plist")
        var flatStat = stat()
        let isFlat = lstat(flatInfo.path, &flatStat) == 0
        let url = isFlat ? flatInfo : bundle.appendingPathComponent("Contents/Info.plist")
        let plistObject: Any
        do {
            plistObject = try propertyList(at: url, subject: "archived bundle \(url.path)", followsSymlink: false)
        } catch let error as ReleasePlanValidationError {
            throw error
        } catch {
            throw ReleasePlanValidationError(issues: ["invalid archived bundle plist at \(url.path)"])
        }
        guard let plist = plistObject as? [String: Any] else {
            throw ReleasePlanValidationError(issues: ["invalid archived bundle plist at \(url.path)"])
        }
        try validateBuild(plist, at: url.path, expected: build)
        let containers = isFlat ? flatEmbeddedContainers : macOSEmbeddedContainers
        for (directory, pathExtension) in containers {
            let container = bundle.appendingPathComponent(directory)
            var containerStat = stat()
            if lstat(container.path, &containerStat) != 0 {
                if errno == ENOENT { continue }
                throw ReleasePlanValidationError(issues: ["could not inspect archived bundle container at \(container.path)"])
            }
            guard (containerStat.st_mode & S_IFMT) == S_IFDIR else {
                throw ReleasePlanValidationError(issues: ["invalid archived bundle container at \(container.path)"])
            }
            let entries: [URL]
            do {
                entries = try FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)
            } catch {
                throw ReleasePlanValidationError(issues: ["could not enumerate archived bundle container at \(container.path)"])
            }
            for child in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where child.pathExtension == pathExtension {
                try validateArchivedBundleTree(child, build: build, depth: depth + 1)
            }
        }
    }
}
