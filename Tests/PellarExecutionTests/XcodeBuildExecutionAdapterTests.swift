import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("Xcode build execution adapter")
struct XcodeBuildExecutionAdapterTests {
    private let exportAttemptID = "3ca47abd-7f26-45bc-b499-10bef9236b07"

    private func writeOptions(_ plan: ReleasePlan, options: [String: Any] = ["destination": "export"]) throws -> ReleaseObservationContext {
        let file = URL(fileURLWithPath: plan.export.optionsPath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = try PropertyListSerialization.data(fromPropertyList: options, format: .xml, options: 0)
        try bytes.write(to: file)
        return .init(sealed: .init(predecessors: [("archive", ["export_options_sha256": .string(try ArtifactHashing.sha256(of: file))])]))
    }

    private func writeArtifact(for plan: ReleasePlan, contents: String = "ipa") throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
    }

    private func prepare(
        _ plan: ReleasePlan,
        attemptID: String? = nil
    ) throws -> String {
        let resolved = attemptID ?? exportAttemptID
        try XcodeExportBuildUploadReservation.prepareForExport(
            artifactPath: plan.artifact.path, plan: plan, attemptID: resolved
        )
        return resolved
    }

    private func configuration(
        path: ReleaseArtifactExecutionPath = .cleanBuild
    ) throws -> XcodeBuildAdapterConfiguration {
        try XcodeBuildAdapterConfiguration(
            projectDirectory: FileManager.default.temporaryDirectory.standardized.path,
            workspacePath: FileManager.default.temporaryDirectory
                .appendingPathComponent("Explicit.xcworkspace").standardized.path,
            executionPath: path,
            environment: [:]
        )
    }

    @Test("several workspaces require explicit selection; none is special-cased")
    func workspaceExplicitOrAmbiguous() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-resolution-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for name in ["Sample.xcworkspace", "Portable.xcworkspace"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: false)
        }
        let explicit = root.appendingPathComponent("Portable.xcworkspace").path
        #expect(try XcodeBuildAdapterConfiguration.resolveContainer(
            projectDirectory: root.path, explicitWorkspacePath: explicit
        ).path == explicit)
        #expect(throws: CommandBoundaryError.self) {
            _ = try XcodeBuildAdapterConfiguration.resolveContainer(projectDirectory: root.path)
        }
    }

    @Test("one top-level workspace is unambiguous; nested entries are ignored")
    func singleWorkspace() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-discovery-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = root.appendingPathComponent("Portable.xcworkspace", isDirectory: true)
        try FileManager.default.createDirectory(at: expected, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(
            at: nested.appendingPathComponent("Ignored.xcworkspace", isDirectory: true),
            withIntermediateDirectories: false
        )
        let actual = try XcodeBuildAdapterConfiguration.resolveContainer(projectDirectory: root.path)
        #expect(URL(fileURLWithPath: actual.path).resolvingSymlinksInPath().path
                == expected.resolvingSymlinksInPath().path)
        #expect(actual.kind == .workspace)
    }

    @Test("Xcode 26 local export seals the exact Build Upload reservation")
    func sealsXcode26ExportReservation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-reservation-\(UUID().uuidString)", isDirectory: true)
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan)
        let id = "3ca47abd-7f26-45bc-b499-10bef9236b06"
        try Data("Received buildUploads ID: \(id)\n".utf8).write(
            to: logs.appendingPathComponent("ContentDelivery.log")
        )
        _ = try prepare(plan)
        let captured = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: [
                "command_stderr": .string("Created bundle at path \"\(logs.path)\".")
            ],
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )
        let record = captured
        let artifactSHA256 = try ArtifactHashing.sha256(
            of: URL(fileURLWithPath: plan.artifact.path)
        )
        #expect(record.buildUploadID == id)
        #expect(record.exportAttemptID == exportAttemptID)
        #expect(record.artifactSHA256 == artifactSHA256)
        #expect(try XcodeExportBuildUploadReservation.readIfPresent(
            artifactPath: plan.artifact.path, plan: plan
        )?.buildUploadID == id)
        let sidecar = root.appendingPathComponent(
            XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash)
        )
        let permissions = try FileManager.default.attributesOfItem(atPath: sidecar.path)[
            .posixPermissions
        ] as? NSNumber
        #expect(permissions?.intValue == 0o600)

        // A different plan sharing this export directory must not read this
        // plan's reservation, and must not be blocked by it either.
        let otherPlan = try BuildPipelineTestSupport.plan(root: root, build: "13")
        #expect(try XcodeExportBuildUploadReservation.readIfPresent(
            artifactPath: otherPlan.artifact.path, plan: otherPlan
        ) == nil)
    }

    @Test("the real engine accepts exact reservations and journals all ambiguous delivery logs as unknown", arguments: ExportReservationLogFixture.allCases)
    func retainsDistributionCompletionEvidence(_ delivery: ExportReservationLogFixture) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("export-manifest-\(UUID().uuidString)")
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan)
        try Data(delivery.contents.utf8).write(to: logs.appendingPathComponent("ContentDelivery.log"))
        let runner = ScriptedCommandRunner([.init(standardOutput: "** EXPORT SUCCEEDED **\n",
            standardError: "Created bundle at path \"\(logs.path)\".\n", exitCode: 0,
            durationMilliseconds: 1, terminationReason: .exited)])
        let adapter = XcodeBuildExecutionAdapter(runner: runner,
            inspector: FixedBuildInspector(evidence: BuildPipelineTestSupport.buildEvidence(plan: plan)), configuration: try configuration())
        let store = ReleaseJournalStore(url: root.appendingPathComponent("engine.jsonl"))
        let context = try writeOptions(plan)
        let harness = DistributionCompletionHarness(adapter: adapter, plan: plan, archive: context.sealed.from("archive"))
        let engine = ReleaseExecutionEngine(plan: plan, journal: store,
            adapters: try ReleaseAdapterSet([harness]))
        try engine.start()
        let state = try await engine.resume()
        #expect(state.status == .unknown)
        #expect(state.currentStepID == "export")
        let loaded = try store.load(boundTo: plan)
        #expect(loaded.events.contains { $0.stepID == "export" && $0.kind == .applyAccepted } == delivery.isValid)
        let intent = try #require(loaded.events.last { $0.stepID == "export" && $0.kind == .applyStarted })
        let attemptID = try #require(intent.attemptID)
        let completion = try #require(loaded.events.last {
            $0.stepID == "export" && $0.kind == (delivery.isValid ? .applyAccepted : .stepUnknown)
                && $0.evidence["attempt_id"] == .string(attemptID)
        })
        #expect(completion.sequence > intent.sequence)
        #expect((await runner.commands()).count == 1)
        let original = try XcodeExportDistributionEvidence.read(commandEvidence: completion.evidence, plan: plan, attemptID: attemptID)
        try original.validateRecorded(completion.evidence)
        #expect(original.manifest.exportAttemptID == attemptID)
        #expect(original.manifest.planHash == plan.planHash)
        #expect(original.manifest.contentDeliveryPresent)
        #expect(original.manifest.files.count == 1)
        #expect(completion.evidence["xcode_export_artifact_sha256"] != nil)
        #expect(!String(decoding: try Data(contentsOf: store.url), as: UTF8.self).contains("Received buildUploads ID:"))
        #expect(!loaded.events.contains { $0.stepID == "export" && $0.kind == .stepSucceeded })
        if delivery.isValid {
            #expect(try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan)?.buildUploadID == "exact-reservation")
        } else {
            #expect(throws: ReleasePlanValidationError.self) {
                try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan)
            }
            let sidecar = URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent()
                .appendingPathComponent(XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash))
            let pending = try JSONDecoder().decode(XcodeExportBuildUploadReservation.Record.self, from: Data(contentsOf: sidecar))
            #expect(pending.state == .pending)
            #expect(pending.exportAttemptID == attemptID)
        }
    }

    @Test("an export that seals no reservation discards the previous one")
    func discardsStaleReservationWhenExportSealsNothing() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-stale-\(UUID().uuidString)", isDirectory: true)
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan)
        let log = logs.appendingPathComponent("ContentDelivery.log")
        let stderr = JSONValue.string("Created bundle at path \"\(logs.path)\".")
        try Data("Received buildUploads ID: 3ca47abd-7f26-45bc-b499-10bef9236b06\n".utf8)
            .write(to: log)
        _ = try prepare(plan)
        _ = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: ["command_stderr": stderr],
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )

        // Re-export: absent ContentDelivery plus complete local-only proof
        // confirms that this run's Xcode created no reservation.
        try FileManager.default.removeItem(at: log)
        let localLogs = [
            "IDEDistribution.standard.log": #"Starting export with options: {"destination":"export","method":"app-store-connect","generateAppStoreInformation":false}"#,
            "IDEDistributionPipeline.log": "Processing step: IDEDistributionCreateIPAStep\n/usr/bin/ditto exited with 0\nSkipping step: IDEDistributionAppStoreInformationStep because it said so\n",
            "IDEDistribution.verbose.log": "local export\n",
            "IDEDistribution.critical.log": "", "DVTITunesSoftwareService.log": "",
            "IDEDistributionProvisioning.log": "",
        ]
        for (name, contents) in localLogs { try Data(contents.utf8).write(to: logs.appendingPathComponent(name)) }
        let secondAttemptID = try prepare(plan, attemptID: UUID().uuidString.lowercased())
        let noReservation = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: ["command_stderr": stderr, "command_stdout": .string("** EXPORT SUCCEEDED **\n"),
                "command_exit_code": .int(0), "command_termination_reason": .string("exited")],
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: secondAttemptID
        )
        #expect(noReservation.buildUploadID == nil)
        #expect(noReservation.exportAttemptID == secondAttemptID)
        #expect(try XcodeExportBuildUploadReservation.readIfPresent(
            artifactPath: plan.artifact.path, plan: plan
        )?.exportAttemptID == secondAttemptID)
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: FixedBuildInspector(
                evidence: BuildPipelineTestSupport.buildEvidence(
                    plan: plan, xcodeExportAttemptID: secondAttemptID
                )
            ),
            configuration: try configuration()
        )
        let export = try #require(plan.steps.first { $0.kind == .export })
        let observation = try await adapter.observe(
            plan: plan,
            step: export,
            artifactFingerprint: nil,
            context: .init(attemptID: secondAttemptID)
        )
        #expect(observation.state == .satisfied)
    }

    @Test("unreadable completion evidence leaves the current export attempt pending")
    func unreadableCompletionRemainsPending() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-tail-\(UUID().uuidString)", isDirectory: true)
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan)
        let id = "3ca47abd-7f26-45bc-b499-10bef9236b06"
        try Data("Received buildUploads ID: \(id)\n".utf8).write(
            to: logs.appendingPathComponent("ContentDelivery.log")
        )
        let stderrLog = root.appendingPathComponent("export.stderr.log")
        let marker = "Created bundle at path \"\(logs.path)\".\n"
        let stderrBytes = Data((marker + String(repeating: "note\n", count: 40_000)).utf8)
        try SecureLocalFile.writePrivate(stderrBytes, to: stderrLog.path)

        // The in-memory evidence is only the bounded tail, so the marker
        // survives solely in the recorded stderr log.
        let evidence: [String: JSONValue] = [
            "command_stderr": .string("note\nnote\n"),
            "command_stderr_log_path": .string(stderrLog.path),
            "command_stderr_log_bytes": .int(stderrBytes.count),
            "command_stderr_log_sha256": .string(try ArtifactHashing.sha256(of: stderrLog)),
        ]
        _ = try prepare(plan)
        let captured = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: evidence, artifactPath: plan.artifact.path, plan: plan,
            attemptID: exportAttemptID
        )
        #expect(captured.buildUploadID == id)

        // A new attempt's pending marker never falls back to the earlier reservation.
        let unreadableAttemptID = try prepare(
            plan, attemptID: UUID().uuidString.lowercased()
        )
        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.capture(
                commandEvidence: ["command_stderr": .string("note\n")],
                artifactPath: plan.artifact.path,
                plan: plan,
                attemptID: unreadableAttemptID
            )
        }
        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path, plan: plan
            )
        }
    }

    @Test("unreadable first-export evidence fails closed with a pending outcome")
    func unreadableFirstExportEvidenceFailsClosed() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-unreadable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan)
        _ = try prepare(plan)

        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.capture(
                commandEvidence: ["command_stderr": .string("export completed\n")],
                artifactPath: plan.artifact.path,
                plan: plan,
                attemptID: exportAttemptID
            )
        }
        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path, plan: plan
            )
        }
    }

    @Test("a new export invalidates stale reservation proof before Xcode starts")
    func newExportInvalidatesStaleReservationBeforeSpawn() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-attempt-binding-\(UUID().uuidString)", isDirectory: true)
        let logs = root.appendingPathComponent("old.xcdistributionlogs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan, contents: "old ipa")
        try Data("Received buildUploads ID: old-reservation\n".utf8).write(
            to: logs.appendingPathComponent("ContentDelivery.log")
        )
        _ = try prepare(plan)
        _ = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: [
                "command_stderr": .string("Created bundle at path \"\(logs.path)\".")
            ],
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )

        let runner = ScriptedCommandRunner([
            .init(
                standardError: "export completed without a distribution-log marker",
                exitCode: 0,
                durationMilliseconds: 10,
                terminationReason: .exited
            )
        ])
        let adapter = XcodeBuildExecutionAdapter(
            runner: runner,
            inspector: FixedBuildInspector(evidence: BuildPipelineTestSupport.buildEvidence(plan: plan)),
            configuration: try configuration()
        )
        let export = try #require(plan.steps.first { $0.kind == .export })
        let result = try await adapter.apply(
            plan: plan,
            step: export,
            attemptID: UUID().uuidString.lowercased(),
            artifactFingerprint: nil, context: try writeOptions(plan)
        )

        #expect(result.state == .unknown)
        #expect(await runner.commands().count == 1)
        #expect(result.evidence["xcode_export_artifact_sha256"] == .string(try ArtifactHashing.sha256(
            of: URL(fileURLWithPath: plan.artifact.path)
        )))
        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path, plan: plan
            )
        }
    }

    @Test("reservation proof is rejected after the IPA bytes change")
    func reservationBindsArtifactBytes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-artifact-binding-\(UUID().uuidString)", isDirectory: true)
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan, contents: "first ipa")
        try Data("Received buildUploads ID: exact-reservation\n".utf8).write(
            to: logs.appendingPathComponent("ContentDelivery.log")
        )
        _ = try prepare(plan)
        _ = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: [
                "command_stderr": .string("Created bundle at path \"\(logs.path)\".")
            ],
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )
        try writeArtifact(for: plan, contents: "different ipa")

        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path, plan: plan
            )
        }
    }

    @Test("capture refuses changed command-completion bytes before publishing a completed sidecar")
    func capturePreservesCompletionDigest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xcode-export-completion-digest-\(UUID().uuidString)")
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan, contents: "original ipa")
        let digest = try ArtifactHashing.sha256(of: URL(fileURLWithPath: plan.artifact.path))
        try Data("Received buildUploads ID: exact-reservation\n".utf8).write(to: logs.appendingPathComponent("ContentDelivery.log"))
        _ = try prepare(plan)
        try writeArtifact(for: plan, contents: "replacement ipa")
        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.capture(commandEvidence: [
                "command_stderr": .string("Created bundle at path \"\(logs.path)\"."),
                "xcode_export_artifact_sha256": .string(digest),
            ], artifactPath: plan.artifact.path, plan: plan, attemptID: exportAttemptID)
        }
        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.readIfPresent(artifactPath: plan.artifact.path, plan: plan)
        }
    }

    @Test("reservation sidecar symlinks are never followed")
    func reservationReadDoesNotFollowSymlink() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-no-follow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan)
        let target = root.appendingPathComponent("attacker.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        let sidecar = root.appendingPathComponent(
            XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash)
        )
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: target)

        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path, plan: plan
            )
        }
    }

    @Test("re-sealing over an unprotected sidecar restores 0600")
    func resealingRestoresPrivateMode() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-reseal-\(UUID().uuidString)", isDirectory: true)
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan)
        let sidecar = root.appendingPathComponent(
            XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash)
        )
        #expect(FileManager.default.createFile(
            atPath: sidecar.path, contents: Data("{}".utf8),
            attributes: [.posixPermissions: 0o644]
        ))
        try Data("Received buildUploads ID: 3ca47abd-7f26-45bc-b499-10bef9236b06\n".utf8).write(
            to: logs.appendingPathComponent("ContentDelivery.log")
        )
        _ = try prepare(plan)
        _ = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: [
                "command_stderr": .string("Created bundle at path \"\(logs.path)\".")
            ],
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )
        let permissions = try FileManager.default.attributesOfItem(atPath: sidecar.path)[
            .posixPermissions
        ] as? NSNumber
        #expect(permissions?.intValue == 0o600)
    }

    @Test("a group- or world-readable reservation sidecar is refused")
    func refusesUnprotectedReservationSidecar() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-mode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        let sidecar = root.appendingPathComponent(
            XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash)
        )
        let record = """
            {"schemaVersion":"pellar/3.0.0","state":"completed",\
            "buildUploadID":"3ca47abd-7f26-45bc-b499-10bef9236b06",\
            "planHash":"\(plan.planHash)","marketingVersion":"\(plan.release.marketingVersion)",\
            "build":"\(plan.release.build)","exportAttemptID":"\(exportAttemptID)",\
            "artifactSHA256":"\(String(repeating: "a", count: 64))"}
            """
        #expect(FileManager.default.createFile(
            atPath: sidecar.path,
            contents: Data(record.utf8),
            attributes: [.posixPermissions: 0o644]
        ))
        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path, plan: plan
            )
        }
    }

    @Test("archive binds the immutable plan build without editing project files")
    func commandContract() throws {
        let plan = try BuildPipelineTestSupport.plan()
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: FixedBuildInspector(evidence: BuildPipelineTestSupport.buildEvidence(plan: plan)),
            configuration: try configuration()
        )
        let archive = try adapter.archiveCommand(plan: plan)
        #expect(archive.executable == .absolutePath("/usr/bin/xcodebuild"))
        #expect(archive.arguments.contains("-allowProvisioningUpdates"))
        #expect(!archive.arguments.contains("-skipPackagePluginValidation"))
        #expect(archive.arguments.contains("archive"))
        #expect(archive.arguments.contains("CURRENT_PROJECT_VERSION=\(plan.release.build)"))

        #expect(archive.safeEvidence["command_argv"] == nil)
    }

    @Test("prebuilt adoption observes fingerprints without spawning archive or export")
    func prebuiltAdoptionIsObserveOnly() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let runner = ScriptedCommandRunner([])
        let evidence = BuildPipelineTestSupport.buildEvidence(
            plan: plan, executionPath: .prebuiltAdoption
        )
        let adapter = XcodeBuildExecutionAdapter(
            runner: runner,
            inspector: FixedBuildInspector(evidence: evidence),
            configuration: try configuration(path: .prebuiltAdoption)
        )
        for step in plan.steps.prefix(3) {
            let observation = try await adapter.observe(
                plan: plan, step: step, artifactFingerprint: nil
            )
            #expect(observation.state == .satisfied)
            #expect(observation.evidence["archive_sha256"] != nil)
            #expect(observation.evidence["dsym_sha256"] != nil)
            #expect(observation.evidence["export_options_sha256"] != nil)
            #expect(observation.evidence["source_commit"] == .string(plan.source.commit))
            #expect(observation.evidence["plan_hash"] == .string(plan.planHash))
        }
        #expect(await runner.commands().isEmpty)
    }

    @Test("archive evidence stays stable after the IPA appears")
    func archiveEvidenceExcludesLaterArtifact() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let archiveStep = try #require(plan.steps.first { $0.kind == .archive })
        let beforeExport = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: FixedBuildInspector(
                evidence: BuildPipelineTestSupport.buildEvidence(plan: plan, includesIPA: false)
            ),
            configuration: try configuration()
        )
        let afterExport = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: FixedBuildInspector(
                evidence: BuildPipelineTestSupport.buildEvidence(
                    plan: plan,
                    includesIPA: true,
                    xcodeExportBuildUploadID: "xcode-export-reservation"
                )
            ),
            configuration: try configuration()
        )

        let before = try await beforeExport.observe(
            plan: plan, step: archiveStep, artifactFingerprint: nil
        )
        let after = try await afterExport.observe(
            plan: plan, step: archiveStep, artifactFingerprint: nil
        )

        #expect(before.evidence == after.evidence)
        #expect(after.evidence["artifact_path"] == nil)
        #expect(after.evidence["artifact_sha256"] == nil)
        #expect(after.evidence["xcode_export_build_upload_id"] == nil)
    }

    @Test("archive identity mismatch fails before upload eligibility")
    func mismatchFailsClosed() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: FixedBuildInspector(
                evidence: BuildPipelineTestSupport.buildEvidence(plan: plan, build: "13")
            ),
            configuration: try configuration(path: .prebuiltAdoption)
        )
        let validateStep = try #require(plan.steps.first { $0.kind == .validateArtifact })
        let observation = try await adapter.observe(
            plan: plan, step: validateStep, artifactFingerprint: nil
        )
        #expect(observation.state == .unknown)
        #expect(observation.confidence == .unknown)
        #expect(observation.message?.contains("does not match") == true)
    }

    @Test("crash after pending marker cannot seal an old IPA as the current export attempt")
    func pendingMarkerPreventsCrashWindowAdoption() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xcode-export-pending-crash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try writeArtifact(for: plan, contents: "old ipa from an earlier export")
        let attemptID = try prepare(plan, attemptID: UUID().uuidString.lowercased())

        // Simulate a crash before execute(): the disk still has an old IPA,
        // while the only outcome for this durable attempt is pending.
        #expect(throws: (any Error).self) {
            try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path, plan: plan
            )
        }
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: FailingBuildInspector(message: "export outcome is pending"),
            configuration: try configuration()
        )
        let export = try #require(plan.steps.first { $0.kind == .export })
        let observation = try await adapter.observe(
            plan: plan,
            step: export,
            artifactFingerprint: nil,
            context: .init(attemptID: attemptID)
        )

        #expect(observation.state == .unknown)
        #expect(observation.message?.contains("no matching completed outcome") == true)
        #expect(observation.recoverySuggestion?.contains("do not automatically rerun") == true)

        let missingOutcomeAdapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([]),
            inspector: FixedBuildInspector(
                evidence: BuildPipelineTestSupport.buildEvidence(plan: plan)
            ),
            configuration: try configuration()
        )
        let missingOutcome = try await missingOutcomeAdapter.observe(
            plan: plan,
            step: export,
            artifactFingerprint: nil,
            context: .init(attemptID: attemptID)
        )
        #expect(missingOutcome.state == .unknown)
        #expect(missingOutcome.message?.contains("current durable export attempt") == true)
    }

    @Test("fake runner matrix maps every termination without false or unsealed success")
    func fakeRunnerMatrix() async throws {
        let stepKinds = try BuildPipelineTestSupport.plan().steps
        let exportStep = try #require(stepKinds.first { $0.kind == .export })
        let cases: [(CommandResult, ReleaseStepApplication.State)] = [
            (
                .init(exitCode: 0, durationMilliseconds: 10, terminationReason: .exited),
                // A zero exit proves the IPA, not whether Xcode also reserved an upload.
                .unknown
            ),
            (
                .init(exitCode: 65, durationMilliseconds: 10, terminationReason: .exited),
                .unknown
            ),
            (
                .init(signal: 15, durationMilliseconds: 10, terminationReason: .signaled),
                .unknown
            ),
            (.init(durationMilliseconds: 10, terminationReason: .timedOut), .unknown),
            (.init(durationMilliseconds: 10, terminationReason: .cancelled), .unknown),
            (
                .init(durationMilliseconds: 10, terminationReason: .outputLimitExceeded),
                .unknown
            ),
            (.init(durationMilliseconds: 10, terminationReason: .spawnFailed), .unknown),
            (.init(durationMilliseconds: 10, terminationReason: .notStarted), .abortedBeforeWrite),
        ]

        for (result, expected) in cases {
            let plan = try BuildPipelineTestSupport.plan()
            let root = URL(fileURLWithPath: plan.export.optionsPath).deletingLastPathComponent()
            defer { try? FileManager.default.removeItem(at: root) }
            let adapter = XcodeBuildExecutionAdapter(
                runner: ScriptedCommandRunner([result]),
                inspector: FixedBuildInspector(evidence: BuildPipelineTestSupport.buildEvidence(plan: plan)),
                configuration: try configuration()
            )
            let application = try await adapter.apply(
                plan: plan,
                step: exportStep,
                attemptID: UUID().uuidString.lowercased(),
                artifactFingerprint: nil, context: try writeOptions(plan)
            )
            #expect(application.state == expected)
            #expect(application.evidence["command_argv"] == nil)
        }
    }

    @Test("local export dispatches the checked bytes from a private snapshot", arguments: [true, false])
    func stagesCheckedOptions(generated: Bool) async throws {
        let original = try BuildPipelineTestSupport.plan()
        let source = URL(fileURLWithPath: original.export.optionsPath)
        let root = source.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try writeOptions(original, options: generated ? ["destination": "export"] : ["method": "app-store-connect"])
        let expected = try Data(contentsOf: source)
        let plan = try BuildPipelineTestSupport.plan(root: root,
            generatedOptionsSHA256: generated ? try ArtifactHashing.sha256(of: source) : nil)
        let runner = ExportSnapshotProbe(source: source, expected: expected)
        let adapter = XcodeBuildExecutionAdapter(runner: runner, configuration: try configuration())
        let step = try #require(plan.steps.first { $0.kind == .export })
        _ = try await adapter.apply(plan: plan, step: step, attemptID: exportAttemptID,
            artifactFingerprint: nil, context: context)
        let snapshot = try #require(await runner.snapshot)
        #expect(!FileManager.default.fileExists(atPath: snapshot.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: source) == Data("changed original".utf8))
    }

    @Test("invalid or unbound options abort before Xcode or a reservation marker",
        arguments: ["upload", "invalid-destination", "changed-plan-bytes", "changed-archive-bytes", "missing-archive"])
    func rejectsInvalidOptions(_ scenario: String) async throws {
        let plan = try BuildPipelineTestSupport.plan(generatedOptionsSHA256:
            scenario == "changed-plan-bytes" ? String(repeating: "0", count: 64) : nil)
        let root = URL(fileURLWithPath: plan.export.optionsPath).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        var options: [String: Any] = ["destination": "export"]
        if scenario == "upload" { options["destination"] = "upload" }
        if scenario == "invalid-destination" { options["destination"] = false }
        var context = try writeOptions(plan, options: options)
        if scenario == "changed-archive-bytes" { _ = try writeOptions(plan, options: [:]) }
        if scenario == "missing-archive" { context = .none }
        let runner = ScriptedCommandRunner([])
        let adapter = XcodeBuildExecutionAdapter(runner: runner, configuration: try configuration())
        let step = try #require(plan.steps.first { $0.kind == .export })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: exportAttemptID,
            artifactFingerprint: nil, context: context)
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.evidence["command_dispatched"] == false)
        #expect(await runner.commands().isEmpty)
        #expect(!FileManager.default.fileExists(atPath:
            root.appendingPathComponent(XcodeExportBuildUploadReservation.fileName(planHash: plan.planHash)).path))
    }

    @Test("nonzero exit with partial artifact is unknown, never failed-or-uploadable")
    func partialArtifact() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("partial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try Data("partial".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let adapter = XcodeBuildExecutionAdapter(
            runner: ScriptedCommandRunner([
                .init(exitCode: 65, durationMilliseconds: 10, terminationReason: .exited)
            ]),
            inspector: FixedBuildInspector(evidence: BuildPipelineTestSupport.buildEvidence(plan: plan)),
            configuration: try configuration()
        )
        let exportStep = try #require(plan.steps.first { $0.kind == .export })
        let result = try await adapter.apply(
            plan: plan,
            step: exportStep,
            attemptID: UUID().uuidString.lowercased(),
            artifactFingerprint: nil, context: try writeOptions(plan)
        )
        #expect(result.state == .unknown)
        #expect(result.evidence["partial_artifact"] == .bool(true))
    }
}

private actor ExportSnapshotProbe: CommandRunning {
    let source: URL
    let expected: Data
    private(set) var snapshot: URL?

    init(source: URL, expected: Data) { self.source = source; self.expected = expected }

    func run(_ spec: CommandSpec) async -> CommandResult {
        do {
            #expect(spec.executable == .absolutePath("/usr/bin/xcodebuild"))
            #expect(spec.arguments.contains("-exportArchive"))
            #expect(!spec.arguments.contains(where: { $0.contains("CURRENT_PROJECT_VERSION") }))
            let index = try #require(spec.arguments.firstIndex(of: "-exportOptionsPlist"))
            let file = URL(fileURLWithPath: spec.arguments[index + 1])
            snapshot = file
            #expect(file.path != source.path)
            try Data("changed original".utf8).write(to: source, options: .atomic)
            #expect(try Data(contentsOf: file) == expected)
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let parent = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)
            #expect(attrs[.posixPermissions] as? Int == 0o600)
            #expect(parent[.posixPermissions] as? Int == 0o700)
        } catch { Issue.record("Could not check the dispatched options: \(error)") }
        return .init(exitCode: 65, durationMilliseconds: 0, terminationReason: .exited)
    }
}

/// Leaves the export unresolved after its real adapter completion so the
/// engine's durable accepted/unknown events can be inspected.
private actor DistributionCompletionHarness: ReleaseExecutionAdapter {
    nonisolated let supportedKinds: Set<ReleasePlan.StepKind>
    private let adapter: XcodeBuildExecutionAdapter
    private let archiveEvidence: [String: JSONValue]
    private var applied = false

    init(adapter: XcodeBuildExecutionAdapter, plan: ReleasePlan, archive: [String: JSONValue]) {
        self.adapter = adapter
        supportedKinds = Set(plan.steps.map(\.kind))
        archiveEvidence = BuildPipelineTestSupport.buildEvidence(plan: plan, includesIPA: false).archiveEvidence
            .merging(archive) { _, checked in checked }
    }

    nonisolated func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety { .safeToRepeat }

    func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepObservation {
        if step.kind == .archive { return .init(state: .satisfied, confidence: .definitive, evidence: archiveEvidence) }
        if step.kind == .export, !applied { return .init(state: .notSatisfied, confidence: .definitive) }
        return .init(state: .unknown, confidence: .unknown,
            recoverySuggestion: "Fixture stops after the original export completion; inspect its durable evidence.")
    }

    func apply(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepApplication {
        try await apply(plan: plan, step: step, attemptID: attemptID, artifactFingerprint: artifactFingerprint, context: .none)
    }

    func apply(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext) async throws -> ReleaseStepApplication {
        let completion = try await adapter.apply(plan: plan, step: step, attemptID: attemptID,
            artifactFingerprint: artifactFingerprint, context: context)
        applied = true
        return completion
    }
}
