import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("Xcode export outcome recovery")
struct XcodeExportOutcomeRecoveryTests {
    private let attempt = "916e99f8-6419-40f6-be2d-cabda784eec1"

    private func fixture(recordArtifactDigest: Bool = true, recordDistribution: Bool = true,
        contentDelivery: String? = nil, failure: String? = nil, destination: String? = nil) throws -> (URL, ReleasePlan, ReleaseJournalStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("export-recovery-\(UUID().uuidString)")
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let dsym = URL(fileURLWithPath: plan.archive.path).appendingPathComponent("dSYMs")
        try FileManager.default.createDirectory(at: dsym, withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: dsym.appendingPathComponent("binary"))
        var plist = ["method": "app-store-connect"]
        plist["destination"] = destination
        let options = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try options.write(to: URL(fileURLWithPath: plan.export.optionsPath))
        if failure == nil || failure == "partial" {
            try Data("ipa".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        }
        let app = ["CFBundleIdentifier": plan.app.bundleIdentifier,
                   "CFBundleShortVersionString": plan.release.marketingVersion, "CFBundleVersion": plan.release.build]
        var properties = app
        properties["ApplicationPath"] = "Applications/PellarSample.app"
        let archiveInfo = try PropertyListSerialization.data(fromPropertyList: ["ApplicationProperties": properties], format: .xml, options: 0)
        try archiveInfo.write(to: URL(fileURLWithPath: plan.archive.path).appendingPathComponent("Info.plist"))
        let appDir = URL(fileURLWithPath: plan.archive.path).appendingPathComponent("Products/Applications/PellarSample.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: app, format: .xml, options: 0)
            .write(to: appDir.appendingPathComponent("Info.plist"))
        let content: [String: String] = [
            "IDEDistribution.standard.log": #"Starting export with options: {"destination":"export","method":"app-store-connect","generateAppStoreInformation":false}"#,
            "IDEDistributionPipeline.log": "Processing step: IDEDistributionCreateIPAStep\n/usr/bin/ditto exited with 0\nSkipping step: IDEDistributionAppStoreInformationStep because it said so\n",
            "IDEDistribution.verbose.log": "local export\n",
            "IDEDistribution.critical.log": "",
            "DVTITunesSoftwareService.log": "",
            "IDEDistributionProvisioning.log": "",
        ]
        for (name, contents) in content { try Data(contents.utf8).write(to: logs.appendingPathComponent(name)) }
        if let contentDelivery { try Data(contentDelivery.utf8).write(to: logs.appendingPathComponent("ContentDelivery.log")) }
        let stdout = failure == nil ? "Exported PellarSample to: \(root.path)\n** EXPORT SUCCEEDED **\n" : "** EXPORT FAILED **\n\n"
        let optionsRejected = "error: Couldn't load -exportOptionsPlist The file “InputExportOptions.plist” couldn’t be opened because there is no such file.\n\n"
        let stderr: String
        switch failure {
        case nil: stderr = "Created bundle at path \"\(logs.path)\".\n"
        case "archive": stderr = "error: error: archive not found at path '\(plan.archive.path)'\n\n"
        case "remote": stderr = "Received buildUploads ID: a-reservation\n" + optionsRejected
        default:
            stderr = "2026-01-02 03:04:05.678 xcodebuild[123:456]  DVTFilePathFSEvents: Failed to start fs event stream.\n"
                + optionsRejected
        }
        var evidence: [String: JSONValue] = [
            "attempt_id": .string(attempt), "command_executable": .string("xcodebuild"),
            "command_exit_code": .int(failure == nil ? 0 : (failure == "archive" ? 65 : 70)),
            "command_termination_reason": .string(failure == "timeout" ? "timed_out" : "exited"),
            "command_stdout": .string(stdout), "command_stderr": .string(stderr),
        ]
        if let failure {
            evidence["partial_artifact"] = .bool(failure == "partial")
        } else if recordArtifactDigest {
            evidence["xcode_export_artifact_sha256"] = .string(try ArtifactHashing.sha256(of: URL(fileURLWithPath: plan.artifact.path)))
        }
        for (name, contents) in [("stdout", stdout), ("stderr", stderr)] {
            let path = root.appendingPathComponent("\(attempt)-xcodebuild.\(name).log")
            try SecureLocalFile.writePrivate(Data(contents.utf8), to: path.path)
            evidence["command_\(name)_log_path"] = .string(path.path)
            evidence["command_\(name)_log_bytes"] = .int(contents.utf8.count)
            evidence["command_\(name)_log_sha256"] = .string(try ArtifactHashing.sha256(of: path))
        }
        if recordDistribution && failure == nil {
            evidence.merge(try XcodeExportDistributionEvidence.read(commandEvidence: evidence,
                plan: plan, attemptID: attempt).evidence) { _, original in original }
        }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try store.start(plan: plan, runID: "b6305378-1d49-4b83-98d1-e7bc54b8ce06", at: Date())
        var archive = BuildPipelineTestSupport.buildEvidence(plan: plan, includesIPA: false).archiveEvidence
        archive["archive_sha256"] = .string(try ArtifactHashing.sha256Tree(of: URL(fileURLWithPath: plan.archive.path)))
        archive["dsym_sha256"] = .string(try ArtifactHashing.sha256Tree(of: dsym))
        archive["export_options_sha256"] = .string(try ArtifactHashing.sha256(of: URL(fileURLWithPath: plan.export.optionsPath)))
        try store.append(.init(kind: .stepSucceeded, stepID: "archive", evidence: archive), boundTo: plan, at: Date())
        try store.append(.init(kind: .applyStarted, stepID: "export", attemptID: attempt, evidence: ["_ops_signing_identity": .null, "replaySafety": .string("safe_to_repeat")]), boundTo: plan, at: Date())
        try store.append(.init(kind: .stepUnknown, stepID: "export", evidence: evidence, recoverySuggestion: "Inspect the exact export logs."), boundTo: plan, at: Date())
        try XcodeExportBuildUploadReservation.prepareForExport(artifactPath: plan.artifact.path, plan: plan, attemptID: attempt)
        return (root, plan, store, logs)
    }

    @Test("recovery rejects a manual plan whose sealed options request upload", arguments: [false, true])
    func rejectsNonlocalSealedExport(failed: Bool) throws {
        let (root, plan, store, _) = try fixture(failure: failed ? "options" : nil, destination: "upload")
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try store.load(boundTo: plan)
        if failed {
            #expect(throws: ReleasePlanValidationError.self) {
                try XcodeExportOutcomeRecovery.proveFailedExportHadNoReservation(plan: plan, journal: journal)
            }
        } else {
            #expect(throws: ReleasePlanValidationError.self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: journal) }
        }
        #expect(try XcodeExportBuildUploadReservation.isPending(artifactPath: plan.artifact.path, plan: plan, attemptID: attempt))
    }

    @Test("resume retries a proved early export failure with the sealed archive and a fresh authorized attempt",
        arguments: ["options", "archive", "no-grant", "reconciled-missing-input"])
    func resumesProvedFailedExport(_ scenario: String) async throws {
        let (root, plan, store, _) = try fixture(failure: scenario)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = ScriptedCommandRunner([.init(exitCode: 70, durationMilliseconds: 1, terminationReason: .exited)])
        let inspector = XcodeReleaseBuildArtifactInspector(runner: runner)
        try await inspector.sealCleanBuildProvenance(plan: plan, attemptID: UUID().uuidString.lowercased())
        let adapter = XcodeBuildExecutionAdapter(runner: runner, inspector: inspector,
            configuration: try .init(projectDirectory: root.path, projectPath: root.appendingPathComponent("Sample.xcodeproj").path,
                executionPath: .cleanBuild))
        let original = try store.load(boundTo: plan)
        let now = Date()
        let grant = try ReleaseAuthorizationBundle.validated(artifact: .init(
            planHash: plan.planHash, runID: original.runID, authorizations: scenario == "no-grant" ? [] : [
                .init(authorizationID: "export-grant", action: .export, stepIDs: ["export"],
                    confirmationText: "Export this run's existing sealed archive?",
                    authorizedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-60)),
                    expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(600)), binding: .init())
            ]), plan: plan, journalEvents: original.events, now: { now })
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([adapter]), applyAuthorizer: grant)
        if scenario == "reconciled-missing-input" {
            let options = URL(fileURLWithPath: plan.export.optionsPath)
            let originalOptions = try Data(contentsOf: options)
            try FileManager.default.removeItem(at: options)
            #expect(try await engine.reconcile().currentStepID == "archive")
            try originalOptions.write(to: options)
        }

        let state = try await engine.resume()
        #expect(state.runID == original.runID)
        #expect(state.evidence["archive"] == original.events.first { $0.kind == .stepSucceeded }?.evidence)
        let events = try store.load(boundTo: plan).events
        let closure = try #require(events.first { $0.kind == .stepWaiting && $0.attemptID == attempt })
        #expect(closure.evidence["export_no_reservation_proof"] ==
            .string(scenario == "archive" ? "xcode_export_archive_missing" : "xcode_export_options_missing"))
        let applies = events.filter { $0.kind == .applyStarted }
        let commands = await runner.commands()
        if scenario == "no-grant" {
            #expect(state.nextAction == .requireUserAction)
            #expect(applies.count == 1)
            #expect(commands.isEmpty)
        } else {
            #expect(applies.count == 2, "Last journal event: \(events.last?.message ?? "")")
            #expect(applies.last?.attemptID != attempt)
            #expect(applies.last?.evidence["authorization_id"] == .string("export-grant"))
            let export = try #require(commands.first)
            #expect(commands.count == 1)
            #expect(export.arguments.starts(with: ["-exportArchive", "-archivePath", plan.archive.path]))
        }
    }

    @Test("failed export proof rejects ambiguity, changed logs or inputs, and another pending attempt",
        arguments: ["remote", "partial", "late-ipa", "timeout", "changed-log", "changed-inputs", "other-attempt"])
    func failedExportProofFailsClosed(_ scenario: String) async throws {
        let (root, plan, store, _) = try fixture(failure: scenario)
        defer { try? FileManager.default.removeItem(at: root) }
        switch scenario {
        case "changed-log":
            try Data("changed".utf8).write(to: root.appendingPathComponent("\(attempt)-xcodebuild.stderr.log"))
        case "changed-inputs":
            try Data("changed".utf8).write(to: URL(fileURLWithPath: plan.export.optionsPath))
        case "late-ipa":
            try Data("unexpected IPA".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        case "other-attempt":
            try XcodeExportBuildUploadReservation.prepareForExport(artifactPath: plan.artifact.path,
                plan: plan, attemptID: UUID().uuidString.lowercased())
        default: break
        }
        let runner = ScriptedCommandRunner([])
        let inspector = XcodeReleaseBuildArtifactInspector(runner: runner)
        try await inspector.sealCleanBuildProvenance(plan: plan, attemptID: UUID().uuidString.lowercased())
        let adapter = XcodeBuildExecutionAdapter(runner: runner, inspector: inspector,
            configuration: try .init(projectDirectory: root.path, projectPath: root.appendingPathComponent("Sample.xcodeproj").path,
                executionPath: .cleanBuild))
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([adapter]))
        #expect(try await engine.resume().status == .unknown)
        let events = try store.load(boundTo: plan).events
        #expect(!events.contains { $0.kind == .stepWaiting && $0.attemptID == attempt })
        #expect(events.filter { $0.kind == .applyStarted }.count == 1)
        #expect(await runner.commands().allSatisfy { !$0.arguments.contains("-exportArchive") })
    }

    @Test("successful Xcode 27 local export recovers the same attempt without journal changes")
    func recoversLocalOnlyExport() throws {
        let (root, plan, store, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try Data(contentsOf: store.url)
        let result = try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan))
        #expect(result["buildUploadID"] == .null)
        #expect(result["exportAttemptID"] == .string(attempt))
        #expect(try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan)?.artifactSHA256 != nil)
        #expect(try Data(contentsOf: store.url) == before)
        #expect(try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) == result)
    }

    @Test("normal resume repairs only an export with its original command digest", arguments: [true, false])
    func resumeExportReceipt(hasDigest: Bool) async throws {
        let (root, plan, store, _) = try fixture(recordArtifactDigest: hasDigest)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Fixture.xcodeproj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let runner = ScriptedCommandRunner([])
        let adapter = XcodeBuildExecutionAdapter(runner: runner, inspector: FailingBuildInspector(message: "fixture"),
            configuration: try .init(projectDirectory: root.path, projectPath: project.path, executionPath: .cleanBuild))
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([adapter]))
        _ = try await engine.resume()
        let receipt = try? XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan)
        #expect(receipt?.exportAttemptID == (hasDigest ? attempt : nil))
        #expect(await runner.commands().isEmpty)
    }

    @Test("actual ContentDelivery reservation survives recovery")
    func recoversExactReservation() throws {
        let (root, plan, store, _) = try fixture(contentDelivery: "Received buildUploads ID: exact-reservation\n")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan))["buildUploadID"] == .string("exact-reservation"))
    }

    @Test("existing ContentDelivery without a complete unique reservation cannot seal capture", arguments: ExportReservationLogFixture.invalid)
    func rejectsIncompleteContentDeliveryCapture(_ delivery: ExportReservationLogFixture) throws {
        let (root, plan, store, _) = try fixture(contentDelivery: delivery.contents)
        defer { try? FileManager.default.removeItem(at: root) }
        let sidecar = root.appendingPathComponent(XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash))
        let before = try Data(contentsOf: sidecar)
        let evidence = try #require(store.load(boundTo: plan).events.last).evidence
        #expect(throws: ReleasePlanValidationError.self) {
            try XcodeExportBuildUploadReservation.capture(commandEvidence: evidence,
                artifactPath: plan.artifact.path, plan: plan, attemptID: attempt)
        }
        #expect(try Data(contentsOf: sidecar) == before)
        #expect(throws: ReleasePlanValidationError.self) {
            try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan)
        }
    }

    @Test("incomplete ContentDelivery rejects pending and completed recovery without changing evidence", arguments: ExportReservationLogFixture.invalid, [false, true])
    func rejectsIncompleteContentDeliveryRecovery(_ delivery: ExportReservationLogFixture, completed: Bool) throws {
        let (root, plan, store, _) = try fixture(contentDelivery: delivery.contents)
        defer { try? FileManager.default.removeItem(at: root) }
        let sidecar = root.appendingPathComponent(XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash))
        if completed {
            // Reproduce previously sealed legal prefixes as well as false
            // no-reservation outcomes, while keeping plan/attempt/IPA fixed.
            let previouslyParsedID: String?
            switch delivery {
            case .underscore: previouslyParsedID = "bad"
            case .punctuation, .trailingText, .splitToken, .validAndMalformed, .validAndEmpty, .validAndMissingColon, .unterminated:
                previouslyParsedID = "exact-reservation"
            default: previouslyParsedID = nil
            }
            let record = XcodeExportBuildUploadReservation.Record(schemaVersion: XcodeExportBuildUploadReservation.schemaVersion,
                state: .completed, buildUploadID: previouslyParsedID, planHash: plan.planHash,
                marketingVersion: plan.release.marketingVersion, build: plan.release.build,
                exportAttemptID: attempt, artifactSHA256: try ArtifactHashing.sha256(of: URL(fileURLWithPath: plan.artifact.path)))
            try SecureLocalFile.writePrivate(JSONEncoder().encode(record), to: sidecar.path)
        }
        let originalJournal = try Data(contentsOf: store.url), originalSidecar = try Data(contentsOf: sidecar)
        #expect(throws: ReleasePlanValidationError.self) {
            try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan))
        }
        #expect(try Data(contentsOf: store.url) == originalJournal)
        #expect(try Data(contentsOf: sidecar) == originalSidecar)
    }

    @Test("prefixed and duplicate identical complete IDs preserve exact capture and repeated recovery", arguments: [ExportReservationLogFixture.valid, .duplicate])
    func acceptsCompleteContentDelivery(_ delivery: ExportReservationLogFixture) throws {
        let (root, plan, store, _) = try fixture(contentDelivery: delivery.contents)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalJournal = try Data(contentsOf: store.url)
        let evidence = try #require(store.load(boundTo: plan).events.last).evidence
        #expect(try XcodeExportBuildUploadReservation.capture(commandEvidence: evidence,
            artifactPath: plan.artifact.path, plan: plan, attemptID: attempt).buildUploadID == "exact-reservation")
        let result = try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan))
        #expect(result["buildUploadID"] == .string("exact-reservation"))
        #expect(try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) == result)
        #expect(try Data(contentsOf: store.url) == originalJournal)
    }

    @Test("missing, truncated, or remote distribution evidence cannot seal no-reservation", arguments: ["missing", "truncated", "remote", "upload-destination", "service"])
    func rejectsIncompleteLocalProof(_ fault: String) throws {
        let (root, plan, store, logs) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        switch fault {
        case "missing": try FileManager.default.removeItem(at: logs.appendingPathComponent("IDEDistribution.standard.log"))
        case "truncated": try Data("Processing step: IDEDistributionCreateIPAStep\n".utf8).write(to: logs.appendingPathComponent("IDEDistributionPipeline.log"))
        case "remote": try Data("Received buildUploads ID: unexpected\n".utf8).write(to: logs.appendingPathComponent("IDEDistribution.verbose.log"))
        case "upload-destination": try Data(#"Starting export with options: {"destination":"upload","method":"app-store-connect","generateAppStoreInformation":false}"#.utf8).write(to: logs.appendingPathComponent("IDEDistribution.standard.log"))
        default: try Data("remote service contacted".utf8).write(to: logs.appendingPathComponent("DVTITunesSoftwareService.log"))
        }
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
        #expect(throws: (any Error).self) { try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan) }
    }

    @Test("changed recorded logs, sealed inputs, IPA, or pending attempt reject recovery", arguments: ["command-log", "archive", "options", "ipa", "attempt", "resolved-attempt"])
    func rejectsChangedBindings(_ fault: String) throws {
        let (root, plan, store, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        switch fault {
        case "command-log": try Data("changed".utf8).write(to: root.appendingPathComponent("\(attempt)-xcodebuild.stderr.log"))
        case "archive": try Data("changed".utf8).write(to: URL(fileURLWithPath: plan.archive.path).appendingPathComponent("changed"))
        case "options": try Data("changed".utf8).write(to: URL(fileURLWithPath: plan.export.optionsPath))
        case "ipa": try Data("different IPA with the same release identity".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        case "resolved-attempt":
            try store.append(.init(kind: .stepSucceeded, stepID: "export",
                evidence: BuildPipelineTestSupport.buildEvidence(plan: plan, includesIPA: true).evidence), boundTo: plan, at: Date())
            try store.append(.init(kind: .stepUnknown, stepID: "export",
                recoverySuggestion: "A sealed export later drifted."), boundTo: plan, at: Date())
        default: try XcodeExportBuildUploadReservation.prepareForExport(artifactPath: plan.artifact.path, plan: plan, attemptID: UUID().uuidString.lowercased())
        }
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
    }

    @Test("legacy pending export without a recorded IPA digest cannot seal current bytes")
    func rejectsUnboundLegacyIPA() throws {
        let (root, plan, store, _) = try fixture(recordArtifactDigest: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try Data(contentsOf: store.url)
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
        #expect(try Data(contentsOf: store.url) == before)
        #expect(throws: (any Error).self) { try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan) }
    }

    @Test("a completed legacy sidecar remains valid for the same unresolved attempt")
    func acceptsSealedLegacyIPA() throws {
        let (root, plan, store, _) = try fixture(recordArtifactDigest: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let completion = try #require(store.load(boundTo: plan).events.last)
        let sealed = try XcodeExportBuildUploadReservation.capture(commandEvidence: completion.evidence,
            artifactPath: plan.artifact.path, plan: plan, attemptID: attempt)
        let result = try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan))
        #expect(result["artifactSHA256"] == sealed.artifactSHA256.map(JSONValue.string))
    }

    @Test("a completed sidecar cannot override the recorded command-completion digest")
    func rejectsChangedCompletedProof() throws {
        let (root, plan, store, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var completion = try #require(store.load(boundTo: plan).events.last).evidence
        completion.removeValue(forKey: "xcode_export_artifact_sha256")
        try Data("replacement ipa".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        _ = try XcodeExportBuildUploadReservation.capture(commandEvidence: completion,
            artifactPath: plan.artifact.path, plan: plan, attemptID: attempt)
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
    }

    @Test("every original distribution file is immutable across pending and completed recovery", arguments: [
        "IDEDistribution.standard.log", "IDEDistributionPipeline.log", "IDEDistribution.verbose.log",
        "IDEDistribution.critical.log", "DVTITunesSoftwareService.log", "IDEDistributionProvisioning.log",
    ], [false, true])
    func rejectsDistributionDrift(_ name: String, completed: Bool) throws {
        let (root, plan, store, logs) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        if completed { _ = try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
        let before = try Data(contentsOf: store.url)
        let file = logs.appendingPathComponent(name)
        var bytes = try Data(contentsOf: file); bytes.append(Data("\nbenign later note\n".utf8)); try bytes.write(to: file)
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
        #expect(try Data(contentsOf: store.url) == before)
    }

    @Test("ContentDelivery presence and all distribution filenames are bound to original completion", arguments: ["add-content", "delete-content", "extra-log", "extra-directory", "symlink"])
    func rejectsDistributionPresenceDrift(_ fault: String) throws {
        let (root, plan, store, logs) = try fixture(contentDelivery: fault == "delete-content" ? "Received buildUploads ID: original-reservation\n" : nil)
        defer { try? FileManager.default.removeItem(at: root) }
        switch fault {
        case "add-content": try Data("Received buildUploads ID: later-reservation\n".utf8).write(to: logs.appendingPathComponent("ContentDelivery.log"))
        case "delete-content": try FileManager.default.removeItem(at: logs.appendingPathComponent("ContentDelivery.log"))
        case "extra-directory": try FileManager.default.createDirectory(at: logs.appendingPathComponent("nested"), withIntermediateDirectories: false)
        case "symlink":
            try FileManager.default.removeItem(at: logs.appendingPathComponent("IDEDistribution.verbose.log"))
            try FileManager.default.createSymbolicLink(at: logs.appendingPathComponent("IDEDistribution.verbose.log"),
                withDestinationURL: logs.appendingPathComponent("IDEDistributionPipeline.log"))
        default: try Data("later upload evidence\n".utf8).write(to: logs.appendingPathComponent("extra.log"))
        }
        let before = try Data(contentsOf: store.url)
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
        #expect(try Data(contentsOf: store.url) == before)
        #expect(throws: (any Error).self) { try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan) }
    }

    @Test("legacy distribution evidence cannot be manufactured for pending or completed sidecars", arguments: [false, true])
    func rejectsLegacyDistribution(completed: Bool) throws {
        let (root, plan, store, _) = try fixture(recordDistribution: false)
        defer { try? FileManager.default.removeItem(at: root) }
        if completed {
            _ = try XcodeExportBuildUploadReservation.capture(commandEvidence: try #require(store.load(boundTo: plan).events.last).evidence,
                artifactPath: plan.artifact.path, plan: plan, attemptID: attempt)
        }
        let before = try Data(contentsOf: store.url)
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
        #expect(try Data(contentsOf: store.url) == before)
    }

    @Test("replaced stderr cannot select a different distribution bundle")
    func rejectsDifferentBundleStderr() throws {
        let (root, plan, store, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("other.xcdistributionlogs")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try Data("Received buildUploads ID: foreign-reservation\n".utf8).write(to: other.appendingPathComponent("ContentDelivery.log"))
        try SecureLocalFile.writePrivate(Data("Created bundle at path \"\(other.path)\".\n".utf8),
            to: root.appendingPathComponent("\(attempt)-xcodebuild.stderr.log").path)
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
    }

    @Test("capture consumes the already verified immutable snapshot after stderr and bundle paths change")
    func captureDoesNotReopenVerifiedEvidence() throws {
        let (root, plan, store, logs) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let evidence = try #require(store.load(boundTo: plan).events.last).evidence
        let verifiedStderr = try XcodeExportDistributionEvidence.stderrSnapshot(evidence)
        let snapshot = try XcodeExportDistributionEvidence.read(stderr: verifiedStderr, plan: plan, attemptID: attempt)
        try snapshot.validateRecorded(evidence)
        try SecureLocalFile.writePrivate(Data("Created bundle at path \"/private/tmp/foreign.xcdistributionlogs\".\n".utf8),
            to: root.appendingPathComponent("\(attempt)-xcodebuild.stderr.log").path)
        try Data("Received buildUploads ID: foreign-reservation\n".utf8).write(to: logs.appendingPathComponent("ContentDelivery.log"))
        let captured = try XcodeExportBuildUploadReservation.capture(commandEvidence: evidence,
            artifactPath: plan.artifact.path, plan: plan, attemptID: attempt, distributionSnapshot: snapshot)
        #expect(captured.buildUploadID == nil)
    }

    @Test("a completed sidecar cannot replace the original manifest's reservation conclusion", arguments: [false, true])
    func rejectsChangedCompletedReservation(originalReservation: Bool) throws {
        let (root, plan, store, _) = try fixture(contentDelivery: originalReservation ? "Received buildUploads ID: original-reservation\n" : nil)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan))
        let sidecar = root.appendingPathComponent(XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash))
        var data = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        data["buildUploadID"] = "other-valid-reservation"
        try SecureLocalFile.writePrivate(JSONSerialization.data(withJSONObject: data), to: sidecar.path)
        #expect(try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan)?.buildUploadID == "other-valid-reservation")
        #expect(throws: (any Error).self) { try XcodeExportOutcomeRecovery.recover(plan: plan, journal: store.load(boundTo: plan)) }
    }

    @Test("distribution snapshots reject oversized, redirected or ambiguous bundles before sealing", arguments: [
        "oversize-file", "oversize-bundle", "too-many-files", "bundle-symlink", "ambiguous-bundle",
    ])
    func enforcesSnapshotReadBoundary(_ fault: String) throws {
        let (root, plan, store, logs) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var evidence = try #require(store.load(boundTo: plan).events.last).evidence
        func sparseFile(_ name: String, bytes: UInt64) throws {
            let path = logs.appendingPathComponent(name)
            #expect(FileManager.default.createFile(atPath: path.path, contents: nil))
            let file = try FileHandle(forWritingTo: path)
            defer { try? file.close() }
            try file.truncate(atOffset: bytes)
        }
        switch fault {
        case "oversize-file": try sparseFile("large.log", bytes: 8 * 1_024 * 1_024 + 1)
        case "oversize-bundle":
            for index in 0..<9 { try sparseFile("large-\(index).log", bytes: 8 * 1_024 * 1_024) }
        case "too-many-files":
            for index in 0..<65 { try sparseFile("extra-\(index).log", bytes: 0) }
        case "bundle-symlink":
            let moved = root.appendingPathComponent("actual.xcdistributionlogs")
            try FileManager.default.moveItem(at: logs, to: moved)
            try FileManager.default.createSymbolicLink(at: logs, withDestinationURL: moved)
        default:
            evidence.removeValue(forKey: "command_stderr_log_path")
            evidence["command_stderr"] = .string("Created bundle at path \"\(logs.path)\".\nCreated bundle at path \"\(root.path)/other.xcdistributionlogs\".\n")
        }
        #expect(throws: ReleasePlanValidationError.self) {
            try XcodeExportDistributionEvidence.read(commandEvidence: evidence, plan: plan, attemptID: attempt)
        }
        #expect(throws: (any Error).self) { try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan) }
    }
}
