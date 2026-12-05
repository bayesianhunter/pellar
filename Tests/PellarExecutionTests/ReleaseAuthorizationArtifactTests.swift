import PellarCore
@testable import PellarExecution
import Foundation
import Testing

private final class AuthorizationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

private enum AuthorizationFixtures {
    static let now = ISO8601DateFormatter().date(from: "2026-08-08T00:30:00Z")!
    static let authorizedAt = "2026-08-08T00:00:00Z"
    static let expiresAt = "2026-08-08T01:00:00Z"

    static let runID = "11111111-2222-4333-8444-555555555555"
    static func events(_ plan: ReleasePlan) throws -> [ReleaseJournalEvent] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
            .start(plan: plan, runID: runID, at: now).events
    }

    static func plan() throws -> ReleasePlan {
        let commit = "0123456789abcdef0123456789abcdef01234567"
        return try ReleasePlanFactory.create(from: .init(
            createdAt: "2026-08-08T00:00:00Z",
            app: .init(id: "app-1", bundleIdentifier: "com.example.PellarSample"),
            release: .init(marketingVersion: "1.8.0", build: "12"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: "/tmp/PellarSample.xcarchive"),
            export: .init(optionsPath: "/tmp/InputExportOptions.plist"),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: commit, dirty: false),
            artifact: .init(
                path: "/tmp/PellarSample.ipa", sourceCommit: commit,
                bundleIdentifier: "com.example.PellarSample", marketingVersion: "1.8.0", build: "12"
            ),
            testFlight: .init(
                groups: [
                    .init(id: "external-1", audience: .external, distribution: .manual),
                    .init(id: "internal-1", audience: .internal, distribution: .automatic),
                ],
                betaReviewIntent: .submit,
                reviewNotes: "Review this exact release candidate.",
                reviewContact: .init(
                    firstName: "PellarSample", lastName: "Team",
                    email: "release@example.com", phone: "+1-555-0100"
                ),
                whatToTest: [
                    .init(locale: "en-US", text: "Exercise the release flow.")
                ],
                reviewAccess: .init(demoAccountRequired: false)
            ),
            appStore: .init(
                submission: .submit,
                platform: .iOS,
                releasePolicy: .manual,
                readiness: .init(requiredLocales: ["en-US"])
            )
        ))
    }

    static func entry(
        id: String,
        action: ReleaseAuthorizationAction,
        stepIDs: [String],
        binding: ReleaseAuthorizationArtifact.Binding = .init(),
        expiresAt: String = AuthorizationFixtures.expiresAt
    ) -> ReleaseAuthorizationArtifact.Entry {
        .init(
            authorizationID: id,
            action: action,
            stepIDs: stepIDs,
            confirmationText: "Authorize \(action.rawValue) for this exact test action?",
            authorizedAt: authorizedAt,
            expiresAt: expiresAt,
            binding: binding
        )
    }
}

@Suite("release authorization artifacts")
struct ReleaseAuthorizationArtifactTests {
    private func applyStartedEvent(
        plan: ReleasePlan,
        stepID: String,
        evidence: [String: JSONValue]
    ) throws -> ReleaseJournalEvent {
        let encodedEvidence = try #require(
            String(data: CanonicalJSON.data(for: evidence), encoding: .utf8)
        )
        let json = """
            {"schemaVersion":"pellar/1.0.0","sequence":1,
            "eventID":"\(UUID().uuidString.lowercased())",
            "runID":"\(AuthorizationFixtures.runID)","planHash":"\(plan.planHash)",
            "occurredAt":"2026-08-08T00:10:00Z","kind":"apply_started",
            "stepID":"\(stepID)","attemptID":"\(UUID().uuidString.lowercased())",
            "evidence":\(encodedEvidence),"message":null,"retryAfterSeconds":null,
            "recoverySuggestion":null,"previousEventHash":null,
            "eventHash":"\(String(repeating: "a", count: 64))"}
            """
        return try JSONDecoder().decode(ReleaseJournalEvent.self, from: Data(json.utf8))
    }

    @Test("run-bound authorization rejects another run of the identical plan")
    func authorizationCannotTransferRuns() throws {
        let plan = try AuthorizationFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try ReleaseJournalStore(url: root.appendingPathComponent("first.jsonl"))
            .start(plan: plan, runID: UUID().uuidString.lowercased(), at: AuthorizationFixtures.now)
        let second = try ReleaseJournalStore(url: root.appendingPathComponent("second.jsonl"))
            .start(plan: plan, runID: UUID().uuidString.lowercased(), at: AuthorizationFixtures.now)
        let step = try #require(plan.steps.first { $0.kind == .archive })
        let entry = AuthorizationFixtures.entry(id: "run-bound", action: .archive, stepIDs: [step.id])
        let artifact = ReleaseAuthorizationArtifact(schemaVersion: "pellar/3.1.0", planHash: plan.planHash,
                                                   runID: first.runID, authorizations: [entry])
        let bundle = try ReleaseAuthorizationBundle.validated(artifact: artifact, plan: plan,
            journalEvents: first.events, now: { AuthorizationFixtures.now })
        #expect(bundle.authorize(plan: plan, step: step, artifactFingerprint: nil, journalEvents: first.events).allowed)
        #expect(!bundle.authorize(plan: plan, step: step, artifactFingerprint: nil, journalEvents: second.events).allowed)
        for events in [second.events, []] {
            #expect(throws: ReleasePlanValidationError.self) {
                try ReleaseAuthorizationArtifactFile.validate(artifact, plan: plan, journalEvents: events, now: AuthorizationFixtures.now)
            }
        }
        let missing = ReleaseAuthorizationArtifact(schemaVersion: "pellar/3.1.0", planHash: plan.planHash, runID: AuthorizationFixtures.runID, authorizations: [entry])
        #expect(throws: ReleasePlanValidationError.self) {
            try ReleaseAuthorizationArtifactFile.validate(missing, plan: plan, journalEvents: first.events, now: AuthorizationFixtures.now)
        }

    }

    private func deliveryJournal(_ plan: ReleasePlan) throws -> ReleaseJournal {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        return try ReleaseJournalStore(url: root.appendingPathComponent("journal.jsonl"))
            .start(plan: plan, runID: UUID().uuidString.lowercased(), at: AuthorizationFixtures.now)
    }

    @Test("one original delivery confirmation can back later exact grants without widening step authority")
    func originalConfirmationSupportsLaterStepGrants() throws {
        let plan = try AuthorizationFixtures.plan()
        let journal = try deliveryJournal(plan)
        let prompt = "Deliver this exact source and build to external-1: archive, export, upload, sync the displayed What to Test, submit Beta Review if needed and assign the group. No App Store changes."
        let later = AuthorizationFixtures.now.addingTimeInterval(300)
        for (action, kind) in [(ReleaseAuthorizationAction.archive, ReleasePlan.StepKind.archive), (.export, .export)] {
            let step = try #require(plan.steps.first { $0.kind == kind })
            let entry = ReleaseAuthorizationArtifact.Entry(
                authorizationID: "delivery-\(action.rawValue)", action: action, stepIDs: [step.id],
                confirmationText: prompt, authorizedAt: AuthorizationFixtures.authorizedAt,
                expiresAt: AuthorizationFixtures.expiresAt
            )
            let bundle = try ReleaseAuthorizationBundle.validated(
                artifact: .init(planHash: plan.planHash, runID: journal.runID, authorizations: [entry]),
                plan: plan, journalEvents: journal.events, now: { later }
            )
            #expect(bundle.authorize(plan: plan, step: step, artifactFingerprint: nil, journalEvents: journal.events).allowed)
            let other = try #require(plan.steps.first { $0.kind == .submitBetaReview })
            #expect(!bundle.authorize(plan: plan, step: other, artifactFingerprint: nil, journalEvents: journal.events).allowed)
            #expect(throws: ReleasePlanValidationError.self) {
                _ = try ReleaseAuthorizationBundle.validated(
                    artifact: .init(planHash: plan.planHash, runID: journal.runID, authorizations: [entry]),
                    plan: plan, journalEvents: journal.events, now: { later.addingTimeInterval(7200) }
                )
            }
        }
    }

    @Test("original TestFlight consent survives a review wait while metadata, submission and assignment stay separate")
    func deliveryGrantsAcrossReviewWait() throws {
        let plan = try AuthorizationFixtures.plan()
        let journal = try deliveryJournal(plan)
        let prompt = "For this run, deliver app-1 version 1.8.0 build 12 to external-1, including the reviewed What to Test and Beta Review if required. Consent expires 2026-08-15. No App Store actions."
        let deadline = "2026-08-15T00:00:00Z"
        let later = ISO8601DateFormatter().date(from: "2026-08-10T00:00:00Z")!
        let hash = try CanonicalJSON.sha256(of: plan.testFlight)
        let cases: [(ReleaseAuthorizationAction, ReleasePlan.StepKind)] = [
            (.syncBetaReviewMetadata, .syncBetaReviewMetadata),
            (.submitBetaReview, .submitBetaReview),
            (.assignBetaGroups, .distributeTestFlight),
        ]
        let entries = try cases.map { action, kind -> ReleaseAuthorizationArtifact.Entry in
            let step = try #require(plan.steps.first { $0.kind == kind && $0.id != "distribute-internal-testflight" })
            return .init(
                authorizationID: "delivery-\(action.rawValue)", action: action, stepIDs: [step.id],
                confirmationText: prompt, authorizedAt: AuthorizationFixtures.authorizedAt, expiresAt: deadline,
                binding: .init(
                    buildUploadID: "upload-1", buildID: "build-1",
                    targetIDs: action == .assignBetaGroups ? ["external-1"] : ["app-1", "build-1"],
                    metadataSHA256: action == .syncBetaReviewMetadata ? hash : nil
                )
            )
        }
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: .init(planHash: plan.planHash, runID: journal.runID, authorizations: entries), plan: plan, journalEvents: journal.events, now: { later }
        )
        #expect(bundle.testFlightAuthorizations.count == 3)
        #expect(bundle.testFlightAuthorizations.allSatisfy { $0.authorizedAt == AuthorizationFixtures.authorizedAt })
        let production = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        #expect(!bundle.authorize(plan: plan, step: production, artifactFingerprint: nil, journalEvents: journal.events).allowed)
    }

    @Test("upload reservation is verified before durable apply intent")
    func uploadReservationIsPartOfApplyAuthorization() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-authorizer-reservation-\(UUID().uuidString)", isDirectory: true)
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try Data("ipa bytes".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let reservationID = "xcode-export-reservation"
        let exportAttemptID = UUID().uuidString.lowercased()
        try Data("Received buildUploads ID: \(reservationID)\n".utf8).write(
            to: logs.appendingPathComponent("ContentDelivery.log")
        )
        try XcodeExportBuildUploadReservation.prepareForExport(
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )
        _ = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: [
                "command_stderr": .string("Created bundle at path \"\(logs.path)\".")
            ],
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )
        let upload = try #require(plan.steps.first { $0.kind == .upload })

        func bundle(adopting id: String?) throws -> ReleaseAuthorizationBundle {
            try ReleaseAuthorizationBundle.validated(
                artifact: .init(
                    planHash: plan.planHash, runID: AuthorizationFixtures.runID,
                    authorizations: [
                        AuthorizationFixtures.entry(
                            id: "upload-authorization",
                            action: .upload,
                            stepIDs: [upload.id],
                            binding: .init(
                                artifactSHA256: fingerprint.sha256,
                                adoptExistingBuildUploadID: id
                            )
                        )
                    ]
                ),
                plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
                now: { AuthorizationFixtures.now }
            )
        }

        let missingAdoption = try bundle(adopting: nil).authorize(
            plan: plan, step: upload, artifactFingerprint: fingerprint, journalEvents: try AuthorizationFixtures.events(plan)
        )
        #expect(!missingAdoption.allowed)

        let authorized = try bundle(adopting: reservationID).authorize(
            plan: plan, step: upload, artifactFingerprint: fingerprint, journalEvents: try AuthorizationFixtures.events(plan)
        )
        #expect(authorized.allowed)
        #expect(authorized.authorizationEvidence["xcode_export_build_upload_id"] == .string(reservationID))
        #expect(authorized.authorizationEvidence["xcode_export_attempt_id"] == .string(exportAttemptID))
        #expect(authorized.authorizationEvidence["xcode_export_artifact_sha256"] == .string(fingerprint.sha256))

        var startedEvidence = authorized.authorizationEvidence
        startedEvidence["authorization_id"] = .string("upload-authorization")
        startedEvidence["replaySafety"] = .string("observe_only_after_ambiguous_write")
        let started = try applyStartedEvent(
            plan: plan, stepID: upload.id, evidence: startedEvidence
        )
        try XcodeExportBuildUploadReservation.prepareForExport(
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: UUID().uuidString.lowercased()
        )
        let resumed = try bundle(adopting: reservationID).authorize(
            plan: plan,
            step: upload,
            artifactFingerprint: fingerprint,
            journalEvents: try AuthorizationFixtures.events(plan) + [started]
        )
        #expect(resumed.allowed)
        #expect(resumed.authorizationEvidence == authorized.authorizationEvidence)
    }

    @Test("manual release durable intent receives every exact non-secret recovery identifier")
    func manualReleaseRecoveryEvidence() throws {
        let plan = try AuthorizationFixtures.plan()
        let step = try #require(plan.steps.first { $0.kind == .requestAppStoreRelease })
        let policyHash = try CanonicalJSON.sha256(of: plan.appStore)
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: .init(
                planHash: plan.planHash, runID: AuthorizationFixtures.runID,
                authorizations: [
                    AuthorizationFixtures.entry(
                        id: "release-1",
                        action: .requestAppStoreRelease,
                        stepIDs: [step.id],
                        binding: .init(
                            buildUploadID: "upload-1",
                            buildID: "build-1",
                            releasePolicyHash: policyHash,
                            appStoreVersionID: "version-1",
                            reviewSubmissionID: "review-1",
                            releaseSideEffectsAcknowledged: true
                        )
                    ),
                ]
            ),
            plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
            now: { AuthorizationFixtures.now }
        )

        let decision = bundle.authorize(
            plan: plan, step: step, artifactFingerprint: nil, journalEvents: try AuthorizationFixtures.events(plan)
        )
        #expect(decision.allowed)
        #expect(decision.authorizationEvidence["app_store_version_id"] == .string("version-1"))
        #expect(decision.authorizationEvidence["build_upload_id"] == .string("upload-1"))
        #expect(decision.authorizationEvidence["remote_build_id"] == .string("build-1"))
        #expect(decision.authorizationEvidence["review_submission_id"] == .string("review-1"))
        #expect(decision.authorizationEvidence["release_policy_hash"] == .string(policyHash))
        #expect(decision.authorizationEvidence["release_side_effects_acknowledged"] == .bool(true))
    }

    @Test("duplicate step grants fail with a typed error and never process-trap")
    func duplicateStepsNoCrash() throws {
        let plan = try AuthorizationFixtures.plan()
        let archive = try #require(plan.steps.first(where: { $0.kind == .archive }))
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: AuthorizationFixtures.runID,
            authorizations: [
                AuthorizationFixtures.entry(
                    id: "archive-1", action: .archive, stepIDs: [archive.id]
                ),
                AuthorizationFixtures.entry(
                    id: "archive-2", action: .archive, stepIDs: [archive.id]
                ),
            ]
        )
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationBundle.validated(
                artifact: artifact,
                plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
                now: { AuthorizationFixtures.now }
            )
        }
    }

    @Test("expiry is rechecked at every apply decision")
    func expiryCrossing() throws {
        let plan = try AuthorizationFixtures.plan()
        let archive = try #require(plan.steps.first(where: { $0.kind == .archive }))
        let clock = AuthorizationClock(AuthorizationFixtures.now)
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: .init(
                planHash: plan.planHash, runID: AuthorizationFixtures.runID,
                authorizations: [
                    AuthorizationFixtures.entry(
                        id: "archive-1", action: .archive, stepIDs: [archive.id]
                    ),
                ]
            ),
            plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
            now: clock.now
        )

        #expect(bundle.authorize(
            plan: plan, step: archive, artifactFingerprint: nil, journalEvents: try AuthorizationFixtures.events(plan)
        ).allowed)
        clock.advance(31 * 60)
        let expired = bundle.authorize(
            plan: plan, step: archive, artifactFingerprint: nil, journalEvents: try AuthorizationFixtures.events(plan)
        )
        #expect(!expired.allowed)
        #expect(expired.recoverySuggestion.contains("fresh authorization"))
    }

    @Test("authorization requires the exact displayed confirmation prompt")
    func confirmationPromptRequired() throws {
        let plan = try AuthorizationFixtures.plan()
        let archive = try #require(plan.steps.first(where: { $0.kind == .archive }))
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: AuthorizationFixtures.runID,
            authorizations: [
                .init(
                    authorizationID: "archive-without-prompt",
                    action: .archive,
                    stepIDs: [archive.id],
                    confirmationText: " \n ",
                    authorizedAt: AuthorizationFixtures.authorizedAt,
                    expiresAt: AuthorizationFixtures.expiresAt
                )
            ]
        )

        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationBundle.validated(
                artifact: artifact,
                plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
                now: { AuthorizationFixtures.now }
            )
        }
    }

    @Test("only external manual distribution receives an assignment grant")
    func mixedDistributionGrants() throws {
        let plan = try AuthorizationFixtures.plan()
        let steps = plan.steps.filter { $0.kind == .distributeTestFlight }
        #expect(steps.count == 2)
        let internalStep = try #require(steps.first(where: {
            $0.id == "distribute-internal-testflight"
        }))
        let externalStep = try #require(steps.first(where: {
            $0.id == "distribute-testflight"
        }))
        let common = (uploadID: "upload-1", buildID: "build-1")
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: AuthorizationFixtures.runID,
            authorizations: [
                AuthorizationFixtures.entry(
                    id: "external-auth", action: .assignBetaGroups,
                    stepIDs: [externalStep.id],
                    binding: .init(
                        buildUploadID: common.uploadID,
                        buildID: common.buildID,
                        targetIDs: ["external-1"]
                    )
                ),
            ]
        )
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: artifact,
            plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
            now: { AuthorizationFixtures.now }
        )

        let values = Dictionary(uniqueKeysWithValues: bundle.testFlightAuthorizations.map {
            ($0.authorizationID, $0.targetIDs)
        })
        #expect(values == [
            "external-auth": ["external-1"],
        ])
        #expect(!bundle.authorize(
            plan: plan, step: internalStep, artifactFingerprint: nil, journalEvents: try AuthorizationFixtures.events(plan)
        ).allowed)

        let unsafeCombined = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: AuthorizationFixtures.runID,
            authorizations: [
                AuthorizationFixtures.entry(
                    id: "combined", action: .assignBetaGroups,
                    stepIDs: [internalStep.id, externalStep.id],
                    binding: .init(
                        buildUploadID: common.uploadID,
                        buildID: common.buildID,
                        targetIDs: ["external-1", "internal-1"]
                    )
                ),
            ]
        )
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationBundle.validated(
                artifact: unsafeCombined,
                plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
                now: { AuthorizationFixtures.now }
            )
        }
    }

    @Test("one App Store submission grant routes to the exact three-write flow")
    func exactAppStoreFlowGrant() throws {
        let plan = try AuthorizationFixtures.plan()
        let stepIDs = plan.steps.filter {
            [.createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
             .submitAppStoreReview].contains($0.kind)
        }.map(\.id)
        #expect(stepIDs.count == 3)
        let gates = plan.appStore.readiness.manualGates.map(\.rawValue).sorted()
        let terminalEvidence = TestFlightTerminalEvidence(
            sourceStepID: "distribute-internal-testflight",
            buildUploadID: "upload-1",
            buildID: "build-1",
            sealedEvidenceHash: String(repeating: "b", count: 64)
        )
        let snapshot = AppStoreReadinessSnapshot(
            appStoreVersionID: "version-1", buildUploadID: "upload-1", buildID: "build-1",
            platform: plan.appStore.platform.rawValue,
            marketingVersion: plan.release.marketingVersion,
            appStoreState: "PREPARE_FOR_SUBMISSION", stateEvidenceSource: "appStoreState",
            releaseType: "MANUAL", phasedReleaseState: "DISABLED",
            localeIDs: ["en-US"], screenshotCount: 1, previewCount: 0,
            reviewDetailValid: true, storefrontEvidenceHash: String(repeating: "a", count: 64),
            usesNonExemptEncryption: false, blockers: [], manualGates: gates,
            testFlightTerminalEvidence: terminalEvidence
        )
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: AuthorizationFixtures.runID,
            authorizations: [
                AuthorizationFixtures.entry(
                    id: "submission-flow-1", action: .appStoreSubmission, stepIDs: stepIDs,
                    binding: .init(
                        snapshot: snapshot,
                        releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
                        acknowledgedManualGates: gates,
                        baselineReviewSubmissionIDs: [],
                        firstProductionSubmissionAcknowledged: true,
                        testFlightTerminalEvidence: terminalEvidence
                    )
                ),
            ]
        )
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: artifact,
            plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
            now: { AuthorizationFixtures.now }
        )

        #expect(bundle.appStoreSubmissionAuthorization?.authorizationID == "submission-flow-1")
        let decisions = try stepIDs.map { id in
            bundle.authorize(
                plan: plan,
                step: try #require(plan.steps.first(where: { $0.id == id })),
                artifactFingerprint: nil,
                journalEvents: try AuthorizationFixtures.events(plan)
            )
        }
        #expect(decisions.map(\.allowed) == [true, true, true])
        #expect(Set(decisions.compactMap(\.authorizationID)) == ["submission-flow-1"])
        let digests = decisions.compactMap { decision -> String? in
            guard case .string(let value)? = decision.authorizationEvidence[
                "authorization_binding_sha256"
            ] else { return nil }
            return value
        }
        #expect(Set(digests).count == 1)
        let mismatchedTerminalEvidence = TestFlightTerminalEvidence(
            sourceStepID: terminalEvidence.sourceStepID,
            buildUploadID: terminalEvidence.buildUploadID,
            buildID: terminalEvidence.buildID,
            sealedEvidenceHash: String(repeating: "c", count: 64)
        )
        let mismatchedArtifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: AuthorizationFixtures.runID,
            authorizations: [
                AuthorizationFixtures.entry(
                    id: "submission-flow-mismatch", action: .appStoreSubmission,
                    stepIDs: stepIDs,
                    binding: .init(
                        snapshot: snapshot,
                        releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
                        acknowledgedManualGates: gates,
                        baselineReviewSubmissionIDs: [],
                        firstProductionSubmissionAcknowledged: true,
                        testFlightTerminalEvidence: mismatchedTerminalEvidence
                    )
                ),
            ]
        )
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationBundle.validated(
                artifact: mismatchedArtifact,
                plan: plan, journalEvents: try AuthorizationFixtures.events(plan),
                now: { AuthorizationFixtures.now }
            )
        }
        let confirmationDigests = decisions.compactMap { decision -> String? in
            guard case .string(let value)? = decision.authorizationEvidence[
                "authorization_confirmation_sha256"
            ] else { return nil }
            return value
        }
        #expect(Set(confirmationDigests).count == 1)
        #expect(confirmationDigests.first?.count == 64)
    }

    @Test("strict file parsing rejects unknown fields, loose permissions, and oversized input")
    func strictFileBoundary() throws {
        let plan = try AuthorizationFixtures.plan()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "authorization-file-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("authorization.json")
        let raw = """
        {"schemaVersion":"pellar/3.0.0","planHash":"\(plan.planHash)","authorizations":[],"unknown":true}
        """
        try Data(raw.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationArtifactFile.read(
                at: url, plan: plan, now: { AuthorizationFixtures.now }
            )
        }

        let valid = try CanonicalJSON.data(for: ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: AuthorizationFixtures.runID,
            authorizations: []
        ))
        try valid.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationArtifactFile.read(
                at: url, plan: plan, now: { AuthorizationFixtures.now }
            )
        }

        try valid.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let symlink = directory.appendingPathComponent("linked.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationArtifactFile.read(
                at: symlink, plan: plan, now: { AuthorizationFixtures.now }
            )
        }

        let archive = try #require(plan.steps.first(where: { $0.kind == .archive }))
        let secretLike = """
        {"schemaVersion":"pellar/3.0.0","planHash":"\(plan.planHash)","authorizations":[{"authorizationID":"eyJabcdefgh.abcdefgh.abcdefgh","action":"archive","stepIDs":["\(archive.id)"],"confirmationText":"Archive this exact source?","authorizedAt":"\(AuthorizationFixtures.authorizedAt)","expiresAt":"\(AuthorizationFixtures.expiresAt)","binding":{}}]}
        """
        try Data(secretLike.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationArtifactFile.read(
                at: url, plan: plan, now: { AuthorizationFixtures.now }
            )
        }

        try Data(repeating: 0x20, count: 1_048_577).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationArtifactFile.read(
                at: url, plan: plan, now: { AuthorizationFixtures.now }
            )
        }
    }
}

extension ReleaseAuthorizationArtifactTests {
    @Test("native ASC write grants have a seven-day ceiling for the current run-bound schema", arguments: [true])
    func writeGrantWindow(runBound: Bool) throws {
        let plan = try AuthorizationFixtures.plan()
        let journal = try deliveryJournal(plan)
        let actions: [(ReleaseAuthorizationAction, ReleasePlan.StepKind, ReleaseAuthorizationArtifact.Binding)] = [
            (.upload, .upload, .init(artifactSHA256: String(repeating: "a", count: 64))),
            (.assignBetaGroups, .distributeTestFlight, .init(buildUploadID: "upload-1", buildID: "build-1", targetIDs: ["external-1"])),
            (.submitBetaReview, .submitBetaReview, .init(buildUploadID: "upload-1", buildID: "build-1", targetIDs: ["app-1", "build-1"])),
        ]
        let start = ISO8601DateFormatter().date(from: AuthorizationFixtures.authorizedAt)!
        for (action, kind, binding) in actions {
            let step = try #require(plan.steps.first { $0.kind == kind && (action != .assignBetaGroups || $0.id == "distribute-testflight") })
            for seconds in [7 * 24 * 3600, 7 * 24 * 3600 + 1, 80 * 365 * 24 * 3600] {
                let entry = AuthorizationFixtures.entry(id: "ttl-" + action.rawValue, action: action, stepIDs: [step.id], binding: binding,
                    expiresAt: ISO8601DateFormatter().string(from: start.addingTimeInterval(Double(seconds))))
                let artifact = ReleaseAuthorizationArtifact(planHash: plan.planHash, runID: runBound ? journal.runID : nil, authorizations: [entry])
                if seconds == 7 * 24 * 3600 {
                    _ = try ReleaseAuthorizationBundle.validated(artifact: artifact, plan: plan,
                        journalEvents: runBound ? journal.events : [], now: { AuthorizationFixtures.now })
                } else {
                    #expect(throws: ReleasePlanValidationError.self) {
                        _ = try ReleaseAuthorizationBundle.validated(artifact: artifact, plan: plan,
                            journalEvents: runBound ? journal.events : [], now: { AuthorizationFixtures.now })
                    }
                }
            }
        }
    }
}
