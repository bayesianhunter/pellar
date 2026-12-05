import PellarCore
@testable import PellarExecution
import Foundation
import Testing

/// A run whose App Store submission grant expires one second after it is issued.
private struct ExpiringSubmissionRun {
    let plan: ReleasePlan
    let root: URL
    let store: ReleaseJournalStore
    let clock: AppStoreFlowClock
    let submission: AppStoreSubmissionAuthorization
    let entry: ReleaseAuthorizationArtifact.Entry
    let artifact: ReleaseAuthorizationArtifact

    init(
        baseline: [String] = [], adopt: String? = nil,
        authorizedAt: String = "2026-08-08T00:00:00Z", expiresAt: String = "2026-08-08T00:00:01Z"
    ) throws {
        plan = try AppStoreFixtures.plan()
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "authorization-hierarchy-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        let fixtures = AppStoreReleaseAdapterTests()
        try fixtures.seedPrerequisites(plan: plan, store: store)
        clock = AppStoreFlowClock(AppStoreFixtures.now)
        submission = try fixtures.submissionAuth(
            plan: plan, baseline: baseline, adopt: adopt, authorizedAt: authorizedAt, expiresAt: expiresAt
        )
        entry = .init(
            authorizationID: submission.authorizationID,
            action: .appStoreSubmission,
            stepIDs: plan.steps.filter { $0.kind.authorizationAction == .appStoreSubmission }.map(\.id),
            confirmationText: "Submit this exact App Store review flow?",
            authorizedAt: submission.authorizedAt,
            expiresAt: submission.expiresAt,
            binding: .init(
                snapshot: submission.snapshot,
                releasePolicyHash: submission.releasePolicyHash,
                acknowledgedManualGates: submission.acknowledgedManualGates,
                baselineReviewSubmissionIDs: submission.baselineReviewSubmissionIDs,
                firstProductionSubmissionAcknowledged: submission.firstProductionSubmissionAcknowledged,
                testFlightTerminalEvidence: submission.testFlightTerminalEvidence
            )
        )
        artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try store.load(boundTo: plan).runID, authorizations: [entry]
        )
    }

    func bundle() throws -> ReleaseAuthorizationBundle {
        try ReleaseAuthorizationBundle.validated(
            artifact: artifact, plan: plan, journalEvents: try store.load(boundTo: plan).events, now: clock.now
        )
    }

    /// Without the bundle the adapter is the only gate (`PermissiveReleaseApplyAuthorizer`).
    func engine(client: FakeAppStoreClient, authorizer: any ReleaseApplyAuthorizing,
                grant: AppStoreSubmissionAuthorization? = nil) throws -> ReleaseExecutionEngine {
        ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(client: client, submissionAuthorization: grant ?? submission, now: clock.now),
            ]),
            clock: clock,
            artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: authorizer
        )
    }

    func authorizer(_ withBundle: Bool) throws -> any ReleaseApplyAuthorizing {
        withBundle ? try bundle() : PermissiveReleaseApplyAuthorizer()
    }

    func sealedStepIDs() throws -> [String] {
        try store.load(boundTo: plan).events.filter { $0.kind == .stepSucceeded }.compactMap(\.stepID)
    }

    func bundleSeesFlowStarted() throws -> Bool {
        ReleaseAuthorizationBundle.flowStarted(
            entry: entry,
            bindingSHA256: try CanonicalJSON.sha256(of: entry),
            schemaVersion: artifact.schemaVersion,
            in: try store.load(boundTo: plan).events
        )
    }

    /// Seals readiness through review approval, so the next step is the release request.
    func sealReviewFlow() throws {
        let sealed: [String: JSONValue] = [
            ReleaseEvidenceKey.appStoreVersionID: .string(AppStoreFixtures.versionID),
            ReleaseEvidenceKey.buildUploadID: .string(AppStoreFixtures.buildUploadID),
            ReleaseEvidenceKey.remoteBuildID: .string(AppStoreFixtures.buildID),
            "platform": .string(plan.appStore.platform.rawValue),
            "marketing_version": .string(plan.release.marketingVersion),
            "app_version_state": "PREPARE_FOR_SUBMISSION",
            "readiness_snapshot_hash": .string(try submission.snapshot.canonicalHash()),
            "readiness_blockers": .array([]),
            "testflight_terminal_step_id": .string(submission.testFlightTerminalEvidence.sourceStepID),
            "testflight_terminal_evidence_hash": .string(submission.testFlightTerminalEvidence.sealedEvidenceHash),
            "blocking_review_submission_id": "none",
            "blocking_review_submission_observation": "none_blocking",
            "authorization_id": .string(submission.authorizationID),
            "authorization_at": .string(submission.authorizedAt),
            "review_submission_id": "review-1",
            "review_submission_item_id": "item-1",
            "review_submission_item_state": "READY_FOR_REVIEW",
            "review_submission_state": "WAITING_FOR_REVIEW",
            "submitted_date": "2026-08-08T00:00:00Z",
            "review_approved_evidence": "exact_item_and_version_state",
        ]
        let steps = plan.steps
            .drop { $0.kind != .checkAppStoreReadiness }
            .prefix { $0.kind != .requestAppStoreRelease }
        for step in steps {
            let evidence = sealed.merging(step.requiredEvidence.map { ($0, JSONValue.string("fixture")) }) { kept, _ in kept }
            _ = try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence, message: "Fixture review flow sealed."),
                boundTo: plan, at: AppStoreFixtures.now
            )
        }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

/// Replays the seals of steps a test has already written to the journal.
private struct SealedStepsAdapter: ReleaseExecutionAdapter {
    let supportedKinds: Set<ReleasePlan.StepKind>

    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety { .safeToRepeat }

    func observe(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        .init(state: .unknown, confidence: .unknown, recoverySuggestion: "This fixture requires journal context.")
    }

    func observe(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
    }

    func apply(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        .init(state: .failed, message: "These steps are pre-sealed in this fixture.")
    }
}

/// The real App Store adapter, serving only the release request and its monitor.
private struct ReleaseStepsOnly: ReleaseExecutionAdapter {
    let adapter: AppStoreReleaseAdapter
    let supportedKinds: Set<ReleasePlan.StepKind> = [.requestAppStoreRelease, .monitorAppStoreRelease]

    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety { adapter.replaySafety(for: step) }

    func observe(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        try await adapter.observe(plan: plan, step: step, artifactFingerprint: artifactFingerprint)
    }

    func observe(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        try await adapter.observe(plan: plan, step: step, artifactFingerprint: artifactFingerprint, context: context)
    }

    func apply(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        try await adapter.apply(plan: plan, step: step, attemptID: attemptID, artifactFingerprint: artifactFingerprint)
    }

    func apply(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext
    ) async throws -> ReleaseStepApplication {
        try await adapter.apply(
            plan: plan, step: step, attemptID: attemptID, artifactFingerprint: artifactFingerprint, context: context
        )
    }
}

@Suite("docs/engine.md G — authorization hierarchy in the shipped composition")
struct AuthorizationHierarchyTests {
    @Test("G-1: when the bundle says an expired flow never started, the App Store adapter alone refuses it too")
    func adapterRefusesFlowTheBundleSaysNeverStarted() async throws {
        let run = try ExpiringSubmissionRun()
        defer { run.cleanUp() }
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setCreateError(.init(
            code: .rateLimited, message: "HTTP 429",
            details: ["httpStatus": .int(429), "retryAfterSeconds": .int(30)]
        ))
        let deferred = try await run.engine(client: client, authorizer: try run.bundle()).resume()
        #expect(deferred.status == .waiting)
        run.clock.advance(60)
        #expect(try !run.bundleSeesFlowStarted())

        await client.setCreateError(nil)
        let writesBefore = await client.writeCount()
        let refused = try await run.engine(client: client, authorizer: PermissiveReleaseApplyAuthorizer()).resume()

        #expect(await client.writeCount() == writesBefore)
        #expect(refused.currentStepID == "create-app-store-review-submission")
        let last = try #require(try run.store.load(boundTo: run.plan).events.last)
        #expect(last.kind == .stepUnknown)
        #expect(last.message?.contains("expired") == true)
    }

    @Test("G-1: an adopted submission does not start the flow, so the App Store adapter alone refuses an expired grant")
    func adapterRefusesExpiredGrantAfterAdoption() async throws {
        let run = try ExpiringSubmissionRun(baseline: ["review-1"], adopt: "review-1")
        defer { run.cleanUp() }
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            submissions: [try AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)]
        )
        await client.setItemError(Self.rateLimited)
        let deferred = try await run.engine(client: client, authorizer: PermissiveReleaseApplyAuthorizer()).resume()
        #expect(deferred.status == .waiting)
        #expect(deferred.currentStepID == "add-app-store-review-submission-item")
        run.clock.advance(60)
        #expect(throws: ReleasePlanValidationError.self) { try run.bundle() }

        await client.setItemError(nil)
        let writesBefore = await client.writeCount()
        let refused = try await run.engine(client: client, authorizer: PermissiveReleaseApplyAuthorizer()).resume()

        #expect(await client.writeCount() == writesBefore)
        #expect(refused.currentStepID == "add-app-store-review-submission-item")
        let last = try #require(try run.store.load(boundTo: run.plan).events.last)
        #expect(last.kind == .stepUnknown)
        #expect(last.message?.contains("expired") == true)
    }

    @Test("G-1: a flow whose create was written in time finishes after expiry", arguments: [true, false])
    func startedFlowFinishesAfterExpiry(withBundle: Bool) async throws {
        let run = try ExpiringSubmissionRun()
        defer { run.cleanUp() }
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setItemError(Self.rateLimited)
        let deferred = try await run.engine(client: client, authorizer: try run.authorizer(withBundle)).resume()
        #expect(deferred.status == .waiting)
        #expect(deferred.currentStepID == "add-app-store-review-submission-item")
        run.clock.advance(60)

        await client.setItemError(nil)
        _ = try await run.engine(client: client, authorizer: try run.authorizer(withBundle)).resume()

        let sealed = try run.sealedStepIDs()
        #expect(sealed.contains("add-app-store-review-submission-item"))
        #expect(sealed.contains("submit-app-store-review"))
    }

    @Test("a changed expired grant cannot inherit an accepted create", arguments: [true, false])
    func changedGrantAfterCreate(changedExpiry: Bool) async throws {
        let run = try ExpiringSubmissionRun()
        defer { run.cleanUp() }
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let authorizer = PermissiveReleaseApplyAuthorizer()
        await client.setItemError(Self.rateLimited)
        let deferred = try await run.engine(client: client, authorizer: authorizer).resume()
        #expect(deferred.currentStepID == "add-app-store-review-submission-item")
        run.clock.advance(60)
        await client.setItemError(nil)
        let changed = try AppStoreReleaseAdapterTests().submissionAuth(plan: run.plan,
            baseline: changedExpiry ? [] : ["different-draft"],
            expiresAt: changedExpiry ? "2026-08-08T00:00:02Z" : run.submission.expiresAt)
        let writes = await client.writeCount()
        let refused = try await run.engine(client: client, authorizer: authorizer, grant: changed).resume()
        #expect(refused.currentStepID == deferred.currentStepID)
        #expect(await client.writeCount() == writes)
        #expect(try run.store.load(boundTo: run.plan).events.last?.message?.contains("expired") == true)
    }

    @Test("G-1: a cancel grant that expires during the blocking-submission reads cancels nothing under the adapter alone")
    func adapterRefusesExpiredCancelGrant() async throws {
        let run = try ExpiringSubmissionRun()
        defer { run.cleanUp() }
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            submissions: [try AppStoreFixtures.submission(state: "UNRESOLVED_ISSUES")],
            items: [try AppStoreFixtures.item(state: "REJECTED")]
        )
        let cancel = AppStoreCancelSubmissionAuthorization(
            authorizationID: "cancel-auth", appStoreVersionID: AppStoreFixtures.versionID,
            reviewSubmissionID: "review-1",
            authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-08T00:00:01Z"
        )
        await client.setOnItemsRead { run.clock.advance(1) }
        let engine = ReleaseExecutionEngine(
            plan: run.plan,
            journal: run.store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(client: client, cancelAuthorization: cancel, now: run.clock.now),
            ]),
            clock: run.clock,
            artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: PermissiveReleaseApplyAuthorizer()
        )
        let refused = try await engine.resume()

        #expect(await client.writeCount() == 0)
        #expect(await client.canceledSubmissionIDs.isEmpty)
        #expect(refused.currentStepID == "cancel-blocking-review-submission")
        let last = try #require(try run.store.load(boundTo: run.plan).events.last)
        #expect(last.message?.contains("expired") == true)
    }

    @Test("G-1: a release grant that expires during the approval reads releases nothing under the adapter alone")
    func adapterRefusesExpiredReleaseGrant() async throws {
        let run = try ExpiringSubmissionRun()
        defer { run.cleanUp() }
        try run.sealReviewFlow()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"),
            submissions: [try AppStoreFixtures.submission(state: "COMPLETE")],
            items: [try AppStoreFixtures.item(state: "APPROVED")]
        )
        let release = AppStoreReleaseAuthorization(
            authorizationID: "release-auth", planHash: run.plan.planHash,
            appStoreVersionID: AppStoreFixtures.versionID, buildUploadID: AppStoreFixtures.buildUploadID,
            buildID: AppStoreFixtures.buildID, reviewSubmissionID: "review-1",
            releasePolicyHash: try CanonicalJSON.sha256(of: run.plan.appStore),
            releaseSideEffectsAcknowledged: true,
            authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-08T00:00:01Z"
        )
        // Observing reads the approval once; requesting reads it again.
        await client.setOnItemsRead { run.clock.advance(0.5) }
        let engine = ReleaseExecutionEngine(
            plan: run.plan,
            journal: run.store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                SealedStepsAdapter(supportedKinds: [
                    .checkAppStoreReadiness, .cancelBlockingReviewSubmission, .createAppStoreReviewSubmission,
                    .addAppStoreReviewSubmissionItem, .submitAppStoreReview, .monitorAppStoreReview,
                ]),
                ReleaseStepsOnly(
                    adapter: AppStoreReleaseAdapter(client: client, releaseAuthorization: release, now: run.clock.now)
                ),
            ]),
            clock: run.clock,
            artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: PermissiveReleaseApplyAuthorizer()
        )
        let refused = try await engine.resume()

        #expect(await client.writeCount() == 0)
        #expect(refused.currentStepID == "request-app-store-release")
        let last = try #require(try run.store.load(boundTo: run.plan).events.last)
        #expect(last.message?.contains("expired") == true)
    }

    @Test("a fractional-second grant opens and closes at the same instants in the bundle and the adapter")
    func fractionalSecondsReadTheSameInBothLayers() throws {
        let run = try ExpiringSubmissionRun(
            authorizedAt: "2026-08-08T00:00:00.000Z", expiresAt: "2026-08-08T00:00:01.500Z"
        )
        defer { run.cleanUp() }
        _ = try run.bundle()
        try run.submission.validate(plan: run.plan, now: run.clock.now())

        run.clock.advance(1.5)
        #expect(throws: ReleasePlanValidationError.self) { try run.bundle() }
        #expect(throws: ReleasePlanValidationError.self) {
            try run.submission.validate(plan: run.plan, now: run.clock.now())
        }
    }

    private static let rateLimited = OpsError(
        code: .rateLimited, message: "HTTP 429",
        details: ["httpStatus": .int(429), "retryAfterSeconds": .int(30)]
    )

    @Test("G-2: every irreversible step's grant is refused beyond the seven-day ASC write window")
    func irreversibleWritesHaveTTLCeiling() throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let local = Set(ReleaseAuthorizationAction.allCases.filter { !$0.rule.isRemoteWrite })
        #expect(local == [.archive, .export])
        for plan in [try fixtures.fullPlan(), try RemoteBuildAdoptionTests.plan()] {
            let journal = try fixtures.journal(for: plan)
            for step in plan.steps where step.irreversible {
                let action = try #require(step.kind.authorizationAction, "\(step.kind) has no grant")
                let ceiling = "authorization grant-\(action.rawValue) exceeds the seven-day ASC write window"
                let atCeiling = fixtures.entry(action, stepIDs: [step.id], expiresAt: "2026-08-15T00:00:00Z")
                let beyond = fixtures.entry(action, stepIDs: [step.id], expiresAt: "2026-08-15T00:00:01Z")
                #expect(!fixtures.issues(atCeiling, plan: plan, journal: journal).contains(ceiling), "\(step.id)")
                #expect(fixtures.issues(beyond, plan: plan, journal: journal).contains(ceiling), "\(step.id)")
            }
        }
    }
}
