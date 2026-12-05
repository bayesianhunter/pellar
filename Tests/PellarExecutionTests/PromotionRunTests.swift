import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Testing

private struct PromotionReviewSecrets: ReviewSecretProviding {
    func reviewAccount(for locator: ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator) throws -> (name: String, password: String) {
        (PromotionFixtures.demoAccountName, "fixture-password")
    }
}

private final class MutableRecoveryAuthorizer: ReleaseApplyAuthorizing, @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    func expire() { lock.withLock { valid = false } }
    func authorize(plan: ReleasePlan, step: ReleasePlan.ReleaseStep,
                   artifactFingerprint: ReleaseArtifactFingerprint?, journalEvents: [ReleaseJournalEvent]) -> ReleaseApplyAuthorizationDecision {
        .init(allowed: lock.withLock { valid }, authorizationID: "original-grant",
              authorizationEvidence: ["binding": .string("exact")], message: "fixture", recoverySuggestion: "Restore original authorization.")
    }
}

/// Post-upload TestFlight promotion, driven through the real execution engine
/// and a real on-disk journal.
@Suite("Post-upload TestFlight promotion")
struct PromotionRunTests {
    /// One promotion scenario: sealed predecessor on disk, promotion plan and
    /// journal on disk, real engine, fake ASC.
    private struct Harness {
        let root: URL
        let predecessorPlan: ReleasePlan
        let predecessorPlanURL: URL
        let predecessorJournalURL: URL
        let predecessor: ReleasePlan.PromotionPredecessor
        let plan: ReleasePlan
        let journalURL: URL
        let client: FakePromotionASCClient
        let forbidden: ForbiddenBuildAdapterCounter
        let engine: ReleaseExecutionEngine
    }

    private func makeHarness(
        client: FakePromotionASCClient,
        authorizations: [UserAuthorization]? = nil,
        whatToTest: String = "Try the new statistics tab.",
        tamperPredecessor: (
            (ReleasePlan.PromotionPredecessor) -> ReleasePlan.PromotionPredecessor
        )? = nil,
        resolverOverride: (any PromotionPredecessorResolving)? = nil,
        demoAccountRequired: Bool = false,
        secrets: (any ReviewSecretProviding)? = nil,
        applyAuthorizer: any ReleaseApplyAuthorizing = PermissiveReleaseApplyAuthorizer(),
        credentialIdentity: APICredentialIdentity? = nil
    ) throws -> Harness {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("promotion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let predecessorPlan = try PromotionFixtures.predecessorPlan(root: root)
        let predecessorPlanURL = root.appendingPathComponent("predecessor.plan.json")
        try ReleasePlanFile.write(predecessorPlan, to: predecessorPlanURL)
        let predecessorJournalURL = root.appendingPathComponent("predecessor.journal.jsonl")
        let predecessorJournal = try PromotionFixtures.sealPredecessor(
            plan: predecessorPlan, journalURL: predecessorJournalURL
        )
        let derived = try PromotionPredecessorFactory.derive(
            plan: predecessorPlan, journal: predecessorJournal
        )
        let predecessor = tamperPredecessor.map { $0(derived.predecessor) } ?? derived.predecessor

        let plan = try PromotionFixtures.promotionPlan(
            root: root, predecessor: predecessor, whatToTest: whatToTest,
            demoAccountRequired: demoAccountRequired
        )
        let journalURL = root.appendingPathComponent("promotion.journal.jsonl")
        let store = ReleaseJournalStore(url: journalURL)
        try store.start(
            plan: plan,
            runID: "99999999-8888-7777-6666-555555555555",
            at: Date(timeIntervalSince1970: 100)
        )

        let grants = try authorizations ?? [
            PromotionFixtures.metadataAuthorization(plan: plan),
            PromotionFixtures.reviewAuthorization(plan: plan),
            PromotionFixtures.assignAuthorization(plan: plan),
        ]
        let forbidden = ForbiddenBuildAdapterCounter()
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                PredecessorBuildAdoptionAdapter(
                    client: client,
                    resolver: resolverOverride
                        ?? SealedJournalPromotionPredecessorResolver(
                            planURL: predecessorPlanURL,
                            journalURL: predecessorJournalURL
                        )
                ),
                TestFlightDistributionAdapter(client: client, authorizations: grants),
                BetaReviewAdapter(
                    client: client,
                    authorizations: grants,
                    secrets: secrets
                ),
                ForbiddenBuildAdapter(counter: forbidden),
            ]),
            clock: FixedPromotionClock(), applyAuthorizer: applyAuthorizer,
            credentialIdentity: credentialIdentity
        )
        return Harness(
            root: root,
            predecessorPlan: predecessorPlan,
            predecessorPlanURL: predecessorPlanURL,
            predecessorJournalURL: predecessorJournalURL,
            predecessor: predecessor,
            plan: plan,
            journalURL: journalURL,
            client: client,
            forbidden: forbidden,
            engine: engine
        )
    }

    // MARK: - Plan shape

    @Test("a promotion plan contains no archive, export, upload, or App Store step")
    func promotionTaxonomyOmitsBuildSteps() throws {
        let harness = try makeHarness(client: FakePromotionASCClient())
        #expect(harness.plan.isPromotion)
        #expect(harness.plan.steps.map(\.id) == [
            "adopt-predecessor-build", "sync-beta-review-metadata", "submit-beta-review",
            "distribute-testflight",
        ])
        #expect(harness.plan.artifactFingerprintBoundStepIndex == nil)
        #expect(harness.plan.planHash != harness.predecessorPlan.planHash)
    }

    @Test("a promotion can submit the adopted build without ever building one")
    func promotionCarriesAppStoreIntentWithoutBuilding() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("promotion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let predecessor = ReleasePlan.PromotionPredecessor(
            planHash: String(repeating: "a", count: 64),
            runID: "11111111-2222-3333-4444-555555555555",
            stepID: "wait-for-build-processing",
            evidenceSHA256: String(repeating: "c", count: 64),
            buildUploadID: PromotionFixtures.buildUploadID,
            buildID: PromotionFixtures.buildID,
            artifactSHA256: PromotionFixtures.artifactSHA256
        )
        // Submitting an already-uploaded build is the normal path. What a
        // promotion must never do is produce a new binary, so the assertion is
        // "composes no build or upload step", not "refuses the intent".
        let plan = try ReleasePlanFactory.create(
                from: .init(
                    createdAt: "2026-08-10T02:00:00Z",
                    app: .init(id: "app-1", bundleIdentifier: "com.example.SampleApp"),
                    release: .init(marketingVersion: "1.8.0", build: "9"),
                    build: .init(scheme: "PellarSample", configuration: "Release"),
                    archive: .init(path: root.appendingPathComponent("a.xcarchive").path),
                    export: .init(optionsPath: root.appendingPathComponent("o.plist").path),
                    source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: PromotionFixtures.commit, dirty: false),
                    artifact: .init(
                        path: root.appendingPathComponent("PellarSample.ipa").path,
                        sourceCommit: PromotionFixtures.commit,
                        bundleIdentifier: "com.example.SampleApp",
                        marketingVersion: "1.8.0",
                        build: "9"
                    ),
                    testFlight: .init(
                        groups: [.init(id: "alpha", audience: .internal, distribution: .automatic)],
                        betaReviewIntent: .none
                    ),
                    appStore: .init(submission: .submit)
                ),
                predecessor: predecessor
            )

        let kinds = Set(plan.steps.map(\.kind))
        // The whole point of a promotion: the binary already exists.
        #expect(!kinds.contains(.archive))
        #expect(!kinds.contains(.export))
        #expect(!kinds.contains(.upload))
        #expect(!kinds.contains(.validateArtifact))
        #expect(!kinds.contains(.waitForBuildProcessing))
        // …and it can still reach App Store review from the adopted build.
        #expect(kinds.contains(.adoptPredecessorBuild))
        #expect(kinds.contains(.checkAppStoreReadiness))
        #expect(kinds.contains(.submitAppStoreReview))
    }

    @Test("adding a predecessor never changes the hash of a non-promotion plan")
    func nonPromotionPlanHashIsUnchanged() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("promotion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let plan = try PromotionFixtures.predecessorPlan(root: root)
        #expect(plan.predecessor == nil)
        // The optional field is omitted from canonical JSON when absent, so
        // plans created before it existed still validate against their hash.
        #expect(!(try CanonicalJSON.string(for: plan)).contains("predecessor"))
        try ReleasePlanFactory.validate(plan)
    }

    // MARK: - Promotion after upload

    @Test("confirming What to Test after upload promotes without rebuilding anything")
    func firstSubmissionPromotesExistingBuild() async throws {
        let client = FakePromotionASCClient()
        let harness = try makeHarness(client: client)

        // Round 1: adopt the sealed build, write review metadata, submit.
        var state = try await harness.engine.resume()
        #expect(state.status == .waiting)
        #expect(state.currentStepID == "submit-beta-review")
        #expect(state.evidence["adopt-predecessor-build"]?["build_upload_id"]
            == .string(PromotionFixtures.buildUploadID))
        var counts = await client.writeCounts()
        #expect(counts.submissions == 1)
        #expect(counts.localizations == 1)

        // Round 2: still in review; nothing new is written.
        await client.setReviewState("IN_REVIEW")
        state = try await harness.engine.resume()
        #expect(state.status == .waiting)
        counts = await client.writeCounts()
        #expect(counts.submissions == 1)

        // Round 3: approved, so the external group assignment becomes eligible.
        await client.setReviewState("APPROVED")
        state = try await harness.engine.resume()
        #expect(state.status == .completed)
        counts = await client.writeCounts()
        #expect(counts.adds == 1)
        #expect(counts.submissions == 1)
        #expect(await client.addBuildCalls.map(\.group) == [PromotionFixtures.externalGroupID])

        let sealed = try #require(state.evidence["distribute-testflight"])
        #expect(sealed["remote_build_id"] == .string(PromotionFixtures.buildID))
        #expect(sealed["beta_review_state"] == .string("APPROVED"))

        try await expectNoBuildAdapterCalls(harness)
    }

    @Test("promotion never calls an archive, export, or upload adapter")
    func promotionMakesZeroBuildAdapterCalls() async throws {
        let client = FakePromotionASCClient(reviewState: "APPROVED")
        let harness = try makeHarness(client: client)
        _ = try await harness.engine.reconcile()
        _ = try await harness.engine.resume()
        _ = try await harness.engine.resume()
        _ = try await harness.engine.reconcile()
        try await expectNoBuildAdapterCalls(harness)
    }

    // MARK: - Idempotent convergence

    @Test("an existing What to Test value is converged, not rewritten")
    func existingWhatToTestIsIdempotent() async throws {
        let client = FakePromotionASCClient(
            localizations: [("en-US", "Try the new statistics tab.")]
        )
        let harness = try makeHarness(client: client)
        _ = try await harness.engine.resume()
        let counts = await client.writeCounts()
        #expect(counts.localizations == 0)
        #expect(counts.submissions == 1)
    }

    @Test("an existing group relationship seals without a second assignment write")
    func existingGroupRelationshipIsIdempotent() async throws {
        let client = FakePromotionASCClient(
            groupLinks: [
                PromotionFixtures.externalGroupID: [
                    .init(type: "builds", id: PromotionFixtures.buildID)
                ]
            ],
            reviewState: "APPROVED"
        )
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .completed)
        #expect(await client.writeCounts().adds == 0)
        #expect(await client.writeCounts().submissions == 0)
    }

    @Test("an approved review with no submittedDate still seals")
    func approvedReviewWithoutSubmittedDateSeals() async throws {
        // Apple can report an APPROVED submission with a null
        // submittedDate. Inventing a timestamp would misreport remote state,
        // so absence is sealed as an explicit marker instead.
        let client = FakePromotionASCClient(
            reviewState: "APPROVED", reportsSubmittedDate: false
        )
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .completed)
        #expect(state.evidence["submit-beta-review"]?["submitted_at"]
            == .string(BetaReviewEvidence.submittedDateNotReported))
        #expect(await client.writeCounts().submissions == 0)
    }

    @Test("an already-approved review seals without resubmitting")
    func approvedReviewNeedsNoSubmission() async throws {
        let client = FakePromotionASCClient(reviewState: "APPROVED")
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .completed)
        #expect(await client.writeCounts().submissions == 0)
    }

    // MARK: - Review states

    @Test(
        "waiting and in-review keep the run non-terminal",
        arguments: ["WAITING_FOR_REVIEW", "IN_REVIEW"]
    )
    func pendingReviewStatesWait(state raw: String) async throws {
        let client = FakePromotionASCClient(reviewState: raw)
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .waiting)
        #expect(state.currentStepID == "sync-beta-review-metadata")
        #expect(await client.writeCounts().submissions == 0)
        #expect(await client.writeCounts().adds == 0)
    }

    @Test("a rejected review fails the step and never assigns the external group")
    func rejectedReviewBlocksExternalAssignment() async throws {
        let client = FakePromotionASCClient(reviewState: "REJECTED")
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .failed)
        #expect(state.currentStepID == "submit-beta-review")
        #expect(await client.writeCounts().adds == 0)
        try await expectNoBuildAdapterCalls(harness)
    }

    @Test("an unknown review state never becomes approval")
    func unknownReviewStateStaysUnknown() async throws {
        let client = FakePromotionASCClient(reviewState: "SOME_NEW_APPLE_STATE")
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .unknown)
        #expect(await client.writeCounts().submissions == 0)
    }

    // MARK: - Authorization

    @Test("without write authorization reconcile reports facts and requires user action")
    func missingAuthorizationBlocksEveryWrite() async throws {
        let client = FakePromotionASCClient(reviewState: nil)
        let harness = try makeHarness(client: client, authorizations: [])
        let state = try await harness.engine.resume()

        // No grant means `.unknown`, never the engine's apply signal, so the run
        // stays recoverable once the grant arrives.
        #expect(state.status == .unknown)
        #expect(state.currentStepID == "sync-beta-review-metadata")
        #expect(state.recoverySuggestion?.contains("sync_beta_review_metadata") == true)
        let observed = try #require(state.latestEvidence["sync-beta-review-metadata"])
        #expect(observed["remote_build_id"] == .string(PromotionFixtures.buildID))
        let counts = await client.writeCounts()
        #expect(counts == (adds: 0, submissions: 0, details: 0, localizations: 0))
        try await expectNoBuildAdapterCalls(harness)
    }

    @Test("a run blocked by a missing grant completes once the grant is supplied")
    func missingAuthorizationIsRecoverable() async throws {
        let client = FakePromotionASCClient(reviewState: "APPROVED")
        let blocked = try makeHarness(client: client, authorizations: [])
        #expect(try await blocked.engine.resume().status == .unknown)

        // Same plan, same journal, same run: only the grant is new. If the
        // ungranted observation had used `.notSatisfied/.definitive`, the step
        // would already be dead here.
        let store = ReleaseJournalStore(url: blocked.journalURL)
        let engine = ReleaseExecutionEngine(
            plan: blocked.plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                PredecessorBuildAdoptionAdapter(
                    client: client,
                    resolver: SealedJournalPromotionPredecessorResolver(
                        planURL: blocked.predecessorPlanURL,
                        journalURL: blocked.predecessorJournalURL
                    )
                ),
                TestFlightDistributionAdapter(
                    client: client,
                    authorizations: [PromotionFixtures.assignAuthorization(plan: blocked.plan)]
                ),
                BetaReviewAdapter(
                    client: client,
                    authorizations: [
                        try PromotionFixtures.metadataAuthorization(plan: blocked.plan)
                    ]
                ),
                ForbiddenBuildAdapter(counter: blocked.forbidden),
            ]),
            clock: FixedPromotionClock()
        )
        let state = try await engine.resume()
        #expect(state.status == .completed)
        #expect(await client.writeCounts().adds == 1)
        try await expectNoBuildAdapterCalls(blocked)
    }

    /// A Keychain review login that is not strict JSON stops the authorized
    /// metadata sync before any ASC write, so a fixed login resumes without
    /// `run recover-beta-copy`.
    @Test("a malformed Keychain review login stops before any write; once fixed, a new grant resumes normally")
    func malformedReviewLoginIsResumable() async throws {
        let client = FakePromotionASCClient(reviewState: nil)
        let blocked = try makeHarness(
            client: client,
            demoAccountRequired: true,
            secrets: RuntimeReviewSecretProvider(
                secretVault: SecretVault(),
                keychainLoader: { _ in Data("review@example.com".utf8) }
            )
        )
        let first = try await blocked.engine.resume()
        #expect(first.status == .unknown)
        #expect(first.nextAction == .requireUserAction)
        #expect(first.currentStepID == "sync-beta-review-metadata")
        #expect(await client.writeCounts().details == 0)

        let store = ReleaseJournalStore(url: blocked.journalURL)
        let freshGrant = UserAuthorization(
            authorizationID: "auth-review-metadata-after-keychain-fix",
            action: .syncBetaReviewMetadata,
            planHash: blocked.plan.planHash,
            buildUploadID: PromotionFixtures.buildUploadID,
            buildID: PromotionFixtures.buildID,
            targetIDs: [blocked.plan.app.id, PromotionFixtures.buildID].sorted(),
            metadataSHA256: try CanonicalJSON.sha256(of: blocked.plan.testFlight),
            authorizedAt: "2026-08-10T02:30:00Z"
        )
        let engine = ReleaseExecutionEngine(
            plan: blocked.plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                PredecessorBuildAdoptionAdapter(
                    client: client,
                    resolver: SealedJournalPromotionPredecessorResolver(
                        planURL: blocked.predecessorPlanURL,
                        journalURL: blocked.predecessorJournalURL
                    )
                ),
                TestFlightDistributionAdapter(
                    client: client,
                    authorizations: [PromotionFixtures.assignAuthorization(plan: blocked.plan)]
                ),
                BetaReviewAdapter(
                    client: client,
                    authorizations: [freshGrant, PromotionFixtures.reviewAuthorization(plan: blocked.plan)],
                    secrets: RuntimeReviewSecretProvider(
                        secretVault: SecretVault(),
                        keychainLoader: { _ in
                            Data(#"{"name":"review@example.com","password":"fixture-only"}"#.utf8)
                        }
                    )
                ),
                ForbiddenBuildAdapter(counter: blocked.forbidden),
            ]),
            clock: FixedPromotionClock()
        )
        let resumed = try await engine.resume()
        #expect(resumed.currentStepID != "sync-beta-review-metadata")
        let events = try store.load(boundTo: blocked.plan).events
        #expect(events.contains {
            $0.stepID == "sync-beta-review-metadata" && $0.kind == .stepSucceeded
        })
        #expect(await client.writeCounts().details == 1)
        try await expectNoBuildAdapterCalls(blocked)
    }

    /// The counterpart that must not change: once the review-detail PATCH has
    /// been issued, a timeout is ambiguous. The attempt stays unresolved and a
    /// later resume observes instead of sending the PATCH again.
    @Test("normal resume recovers only the existing copy after a lost metadata response")
    func resumeRecoversExistingBetaCopy() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client)
        #expect(try await harness.engine.resume().status == .unknown)
        let first = await client.writeCounts()
        #expect(first.details == 1)
        #expect(first.localizations == 0)
        let resumed = try await harness.engine.resume()
        #expect(resumed.status == .waiting)
        #expect(resumed.currentStepID == "submit-beta-review")
        let after = await client.writeCounts()
        #expect(after.details == 1)
        #expect(after.localizations == 1)
        let events = try ReleaseJournalStore(url: harness.journalURL).load(boundTo: harness.plan).events
            .filter { $0.stepID == "sync-beta-review-metadata" && $0.kind == .applyStarted }
        #expect(events.count == 2)
        #expect(Set(events.compactMap(\.attemptID)).count == 1)
    }

    @Test("a third-party copy change blocks normal recovery")
    func thirdPartyCopyChangeBlocksRecovery() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client)
        #expect(try await harness.engine.resume().status == .unknown)
        await client.setLocalizations([("en-US", "Third-party copy")])
        #expect(try await harness.engine.resume().status == .unknown)
        #expect(await client.writeCounts().details == 1)
        #expect(await client.writeCounts().localizations == 0)
    }

    @Test("changed locale identity blocks normal recovery")
    func changedLocaleIdentityBlocksRecovery() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client)
        #expect(try await harness.engine.resume().status == .unknown)
        await client.setLocalizationIDPrefix("replacement")
        #expect(try await harness.engine.resume().status == .unknown)
        #expect(await client.writeCounts().localizations == 0)
    }

    @Test("changed signing identity blocks narrow recovery before the exact build read")
    func changedIdentityBlocksBetaCopyRecovery() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let original = APICredentialIdentity.team(issuerID: "issuer-a", keyID: "key-a")
        let harness = try makeHarness(client: client, credentialIdentity: original)
        #expect(try await harness.engine.resume().status == .unknown)
        let store = ReleaseJournalStore(url: harness.journalURL)
        let attempt = try #require(store.load(boundTo: harness.plan).events.last { $0.kind == .applyStarted }?.attemptID)
        let reads = await client.buildReadCalls
        let adapter = BetaReviewAdapter(client: client, authorizations: [try PromotionFixtures.metadataAuthorization(plan: harness.plan)])
        let other = ReleaseExecutionEngine(plan: harness.plan, journal: store, adapters: try ReleaseAdapterSet([adapter]),
            credentialIdentity: .team(issuerID: "issuer-b", keyID: "key-b"))
        #expect(try await other.resumeRecovery(stepID: "sync-beta-review-metadata", attemptID: attempt).status == .unknown)
        #expect(await client.buildReadCalls == reads)
        #expect(await client.writeCounts().localizations == 0)
    }

    @Test("review scope changing after the original attempt blocks copy recovery")
    func changedReviewScopeBlocksRecovery() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client)
        #expect(try await harness.engine.resume().status == .unknown)
        await client.setReviewState("IN_REVIEW")
        #expect(try await harness.engine.resume().status == .unknown)
        #expect(await client.writeCounts().localizations == 0)
    }

    @Test("unproven demo password after an ambiguous detail write never seals or replays")
    func opaqueDemoPasswordBlocksRecovery() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client, demoAccountRequired: true, secrets: PromotionReviewSecrets())
        #expect(try await harness.engine.resume().status == .unknown)
        #expect(try await harness.engine.resume().status == .unknown)
        #expect(await client.writeCounts().details == 1)
        #expect(await client.writeCounts().localizations == 0)
    }

    @Test("accepted demo detail proof permits copy-only recovery without replaying password")
    func acceptedDemoDetailPermitsCopyRecovery() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setLocalizationUpdateFailure(true)
        let harness = try makeHarness(client: client, demoAccountRequired: true, secrets: PromotionReviewSecrets())
        #expect(try await harness.engine.resume().status == .unknown)
        let events = try ReleaseJournalStore(url: harness.journalURL).load(boundTo: harness.plan).events
        #expect(events.last?.evidence["review_detail_accepted_id"] == .string("detail-1"))
        #expect(try await harness.engine.resume().status == .waiting)
        #expect(await client.writeCounts().details == 1)
        #expect(await client.writeCounts().localizations == 2)
    }

    @Test("authorization expiring after the recovery claim blocks the copy PATCH")
    func recoveryRechecksAuthorizationAfterClaim() async throws {
        let gate = MutableRecoveryAuthorizer()
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client, applyAuthorizer: gate)
        #expect(try await harness.engine.resume().status == .unknown)
        let store = ReleaseJournalStore(url: harness.journalURL)
        await client.setLocalizationReadHook {
            guard let journal = try? store.load(boundTo: harness.plan),
                journal.events.last?.kind == .applyStarted,
                journal.events.filter({ $0.stepID == "sync-beta-review-metadata" && $0.kind == .applyStarted }).count == 2 else { return }
            gate.expire()
        }
        #expect(try await harness.engine.resume().status == .unknown)
        #expect(await client.writeCounts().details == 1)
        #expect(await client.writeCounts().localizations == 0)
    }

    @Test("a concurrent cancellation after claim cannot be overwritten or followed by PATCH")
    func concurrentCancellationBlocksRecoveryWrite() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client)
        #expect(try await harness.engine.resume().status == .unknown)
        let store = ReleaseJournalStore(url: harness.journalURL)
        await client.setLocalizationReadHook {
            guard let journal = try? store.load(boundTo: harness.plan),
                let claim = journal.events.last, claim.kind == .applyStarted,
                journal.events.filter({ $0.stepID == "sync-beta-review-metadata" && $0.kind == .applyStarted }).count == 2 else { return }
            _ = try? store.append(.init(kind: .runCancelled, stepID: "sync-beta-review-metadata", attemptID: claim.attemptID),
                                  boundTo: harness.plan, at: Date(timeIntervalSince1970: 1_786_000_000))
        }
        await #expect(throws: ReleaseJournalError.self) { try await harness.engine.resume() }
        #expect(try store.load(boundTo: harness.plan).events.last?.kind == .runCancelled)
        #expect(await client.writeCounts().localizations == 0)
    }

    @Test("narrow recovery uses the same claim and never enters Beta submission")
    func narrowRecoveryUsesEngineWithoutAdvancing() async throws {
        let client = FakePromotionASCClient(localizations: [("en-US", "Old copy")])
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client)
        #expect(try await harness.engine.resume().status == .unknown)
        let store = ReleaseJournalStore(url: harness.journalURL)
        let started = try #require(store.load(boundTo: harness.plan).events.last {
            $0.kind == .applyStarted && $0.stepID == "sync-beta-review-metadata"
        })
        let attempt = try #require(started.attemptID)
        let recovered = try await harness.engine.resumeRecovery(stepID: "sync-beta-review-metadata", attemptID: attempt)
        #expect(recovered.evidence["sync-beta-review-metadata"] != nil)
        #expect(await client.writeCounts().details == 1)
        #expect(await client.writeCounts().localizations == 1)
        #expect(await client.writeCounts().submissions == 0)
    }

    @Test("a review-detail PATCH that times out after it was sent stays unresolved and is not replayed")
    func timedOutMetadataWriteIsNotReplayed() async throws {
        let client = FakePromotionASCClient(reviewState: nil)
        await client.setDetailUpdateFailure(true)
        let harness = try makeHarness(client: client)

        #expect(try await harness.engine.resume().status == .unknown)
        let again = try await harness.engine.resume()
        #expect(again.status == .unknown)
        #expect(again.currentStepID == "sync-beta-review-metadata")
        #expect(await client.writeCounts().details == 1)
        let store = ReleaseJournalStore(url: harness.journalURL)
        let last = try #require(store.load(boundTo: harness.plan).events.last)
        #expect(last.kind == .stepUnknown)
    }

    // MARK: - Identity binding

    @Test("a predecessor evidence digest that does not match the sealed run is unknown")
    func tamperedPredecessorDigestBlocksPromotion() async throws {
        let client = FakePromotionASCClient(reviewState: "APPROVED")
        let harness = try makeHarness(client: client) { original in
            .init(
                planHash: original.planHash,
                runID: original.runID,
                stepID: original.stepID,
                evidenceSHA256: String(repeating: "f", count: 64),
                buildUploadID: original.buildUploadID,
                buildID: original.buildID,
                artifactSHA256: original.artifactSHA256
            )
        }
        let state = try await harness.engine.resume()
        #expect(state.status == .unknown)
        #expect(state.currentStepID == "adopt-predecessor-build")
        #expect(state.recoverySuggestion?.isEmpty == false)
        let counts = await client.writeCounts()
        #expect(counts == (adds: 0, submissions: 0, details: 0, localizations: 0))
        try await expectNoBuildAdapterCalls(harness)
    }

    @Test("a predecessor plan hash from another run is unknown, never adopted")
    func foreignPredecessorPlanHashBlocksPromotion() async throws {
        let client = FakePromotionASCClient(reviewState: "APPROVED")
        let harness = try makeHarness(client: client) { original in
            .init(
                planHash: String(repeating: "1", count: 64),
                runID: original.runID,
                stepID: original.stepID,
                evidenceSHA256: original.evidenceSHA256,
                buildUploadID: original.buildUploadID,
                buildID: original.buildID,
                artifactSHA256: original.artifactSHA256
            )
        }
        let state = try await harness.engine.resume()
        #expect(state.status == .unknown)
        #expect(state.currentStepID == "adopt-predecessor-build")
        #expect(await client.writeCounts().adds == 0)
    }

    @Test("a Build Upload whose remote build relationship disagrees is unknown")
    func wrongRemoteBuildIdentityBlocksPromotion() async throws {
        let client = FakePromotionASCClient(
            uploadBuildID: "some-other-build", reviewState: "APPROVED"
        )
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .unknown)
        #expect(state.currentStepID == "adopt-predecessor-build")
        #expect(state.recoverySuggestion?.contains("Do not promote this plan") == true)
        let counts = await client.writeCounts()
        #expect(counts == (adds: 0, submissions: 0, details: 0, localizations: 0))
    }

    @Test("a missing predecessor journal is recoverable, never a dead run")
    func missingPredecessorInputIsRecoverable() async throws {
        let client = FakePromotionASCClient(reviewState: "APPROVED")
        let harness = try makeHarness(
            client: client,
            resolverOverride: SealedJournalPromotionPredecessorResolver(
                planURL: nil, journalURL: nil
            )
        )
        let state = try await harness.engine.resume()
        #expect(state.status == .unknown)
        #expect(state.recoverySuggestion?.contains("--predecessor-journal") == true)

        // Supplying the paths revives the same run.
        let engine = ReleaseExecutionEngine(
            plan: harness.plan,
            journal: ReleaseJournalStore(url: harness.journalURL),
            adapters: try ReleaseAdapterSet([
                PredecessorBuildAdoptionAdapter(
                    client: client,
                    resolver: SealedJournalPromotionPredecessorResolver(
                        planURL: harness.predecessorPlanURL,
                        journalURL: harness.predecessorJournalURL
                    )
                ),
                TestFlightDistributionAdapter(
                    client: client,
                    authorizations: [PromotionFixtures.assignAuthorization(plan: harness.plan)]
                ),
                BetaReviewAdapter(
                    client: client,
                    authorizations: [
                        try PromotionFixtures.metadataAuthorization(plan: harness.plan)
                    ]
                ),
                ForbiddenBuildAdapter(counter: harness.forbidden),
            ]),
            clock: FixedPromotionClock()
        )
        #expect(try await engine.resume().status == .completed)
    }

    @Test("an expired predecessor build can never be promoted")
    func expiredPredecessorBuildFails() async throws {
        let client = FakePromotionASCClient(expired: true, reviewState: "APPROVED")
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .failed)
        #expect(state.currentStepID == "adopt-predecessor-build")
        #expect(await client.writeCounts().adds == 0)
    }

    // MARK: - Ambiguity and restart

    @Test("an ambiguous submission stays observe-only and carries recovery identity")
    func ambiguousSubmissionIsNotReplayed() async throws {
        let client = FakePromotionASCClient()
        await client.setSubmissionCreateFailure(true)
        let harness = try makeHarness(client: client)

        let state = try await harness.engine.resume()
        #expect(state.status == .unknown)
        #expect(state.currentStepID == "submit-beta-review")
        // The ambiguous write must name what to reconcile against.
        let latest = try #require(state.latestEvidence["submit-beta-review"])
        #expect(latest["authorization_id"] == .string("auth-review"))
        #expect(latest["remote_build_id"] == .string(PromotionFixtures.buildID))
        #expect(latest["attempt_id"] != nil)

        // The irreversible attempt is never replayed automatically, even after
        // the transport recovers.
        await client.setSubmissionCreateFailure(false)
        let again = try await harness.engine.resume()
        #expect(again.status == .unknown)
        #expect(await client.writeCounts().submissions == 1)
    }

    @Test("restarting after submission does not submit or assign twice")
    func restartAfterSubmissionDoesNotDuplicate() async throws {
        let client = FakePromotionASCClient()
        let harness = try makeHarness(client: client)
        _ = try await harness.engine.resume()
        #expect(await client.writeCounts().submissions == 1)

        await client.setReviewState("APPROVED")
        // A brand-new engine over the same on-disk journal: this is the
        // "process died, run it again" path.
        let restarted = ReleaseExecutionEngine(
            plan: harness.plan,
            journal: ReleaseJournalStore(url: harness.journalURL),
            adapters: try ReleaseAdapterSet([
                PredecessorBuildAdoptionAdapter(
                    client: client,
                    resolver: SealedJournalPromotionPredecessorResolver(
                        planURL: harness.predecessorPlanURL,
                        journalURL: harness.predecessorJournalURL
                    )
                ),
                TestFlightDistributionAdapter(
                    client: client,
                    authorizations: [PromotionFixtures.assignAuthorization(plan: harness.plan)]
                ),
                BetaReviewAdapter(
                    client: client,
                    authorizations: [
                        try PromotionFixtures.metadataAuthorization(plan: harness.plan),
                        PromotionFixtures.reviewAuthorization(plan: harness.plan),
                    ]
                ),
                ForbiddenBuildAdapter(counter: harness.forbidden),
            ]),
            clock: FixedPromotionClock()
        )
        #expect(try await restarted.resume().status == .completed)
        #expect(try await restarted.resume().status == .completed)
        let counts = await client.writeCounts()
        #expect(counts.submissions == 1)
        #expect(counts.adds == 1)
        try await expectNoBuildAdapterCalls(harness)
    }

    @Test("polling after an accepted write survives repeated reconciles")
    func pollingAfterAcceptedWriteDoesNotDegradeToUnknown() async throws {
        let client = FakePromotionASCClient()
        let harness = try makeHarness(client: client)
        #expect(try await harness.engine.resume().status == .waiting)
        // The engine's `_ops_observation_*` metadata must never reach an adapter
        // as attempt evidence, or a healthy poll turns `unknown` on its second pass.
        for _ in 0..<3 {
            let state = try await harness.engine.resume()
            #expect(state.status == .waiting)
            #expect(state.currentStepID == "submit-beta-review")
        }
        #expect(await client.writeCounts().submissions == 1)
    }

    @Test("re-observing a sealed adoption stays byte-identical across reconciles")
    func sealedAdoptionEvidenceIsStable() async throws {
        let client = FakePromotionASCClient(reviewState: "APPROVED")
        let harness = try makeHarness(client: client)
        _ = try await harness.engine.resume()
        let first = try await harness.engine.reconcile()
        let second = try await harness.engine.reconcile()
        // Only terminally stable facts are sealed, so repeated reconciles never
        // halt the run on evidence drift.
        #expect(first.evidence["adopt-predecessor-build"]
            == second.evidence["adopt-predecessor-build"])
        #expect(second.status == .completed)
    }

    // MARK: - Real external group shapes

    @Test(
        "both real external group shapes assign the build",
        arguments: [true, false]
    )
    func externalGroupAccessFlagShapes(omitted: Bool) async throws {
        let client = FakePromotionASCClient(
            groupAccessToAllBuilds: omitted ? nil : false,
            reviewState: "APPROVED"
        )
        let harness = try makeHarness(client: client)
        let state = try await harness.engine.resume()
        #expect(state.status == .completed)
        #expect(await client.writeCounts().adds == 1)
    }

    // MARK: - Helpers

    private func expectNoBuildAdapterCalls(
        _ harness: Harness,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let detail = await harness.forbidden.detail()
        #expect(
            detail.observe.isEmpty,
            "a promotion run observed build steps: \(detail.observe)",
            sourceLocation: sourceLocation
        )
        #expect(
            detail.apply.isEmpty,
            "a promotion run applied build steps: \(detail.apply)",
            sourceLocation: sourceLocation
        )
        #expect(await harness.forbidden.total() == 0, sourceLocation: sourceLocation)
    }
}

/// The predecessor's TestFlight terminal, sealed at plan creation: a
/// promotion's terminal producer is the predecessor run.
@Suite("predecessor TestFlight terminal")
struct PredecessorTestFlightTerminalTests {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("terminal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A predecessor whose beta review was approved.
    private func approvedPredecessor(
        root: URL, buildID: String = PromotionFixtures.buildID
    ) throws -> (plan: ReleasePlan, journal: ReleaseJournal) {
        let plan = try ReleasePlanFactory.create(from: .init(
            createdAt: "2026-08-10T00:00:00Z",
            app: .init(id: "app-1", bundleIdentifier: "com.example.SampleApp"),
            release: .init(marketingVersion: "1.8.0", build: "9"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: root.appendingPathComponent("PellarSample.xcarchive").path),
            export: .init(optionsPath: root.appendingPathComponent("o.plist").path),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: PromotionFixtures.commit, dirty: false),
            artifact: .init(
                path: root.appendingPathComponent("PellarSample.ipa").path,
                sourceCommit: PromotionFixtures.commit,
                bundleIdentifier: "com.example.SampleApp",
                marketingVersion: "1.8.0", build: "9"
            ),
            testFlight: .init(
                groups: [
                    .init(id: "alpha", audience: .internal, distribution: .automatic),
                    .init(id: "external-beta", audience: .external, distribution: .manual),
                ],
                betaReviewIntent: .submit,
                reviewNotes: "Review this build.",
                reviewContact: .init(
                    firstName: "PellarSample", lastName: "Team",
                    email: "release@example.com", phone: "+1-555-0100"
                ),
                whatToTest: [.init(locale: "zh-Hans", text: "跑一遍训练流程。")],
                reviewAccess: .init(demoAccountRequired: false)
            )
        ))
        let store = ReleaseJournalStore(url: root.appendingPathComponent("j.jsonl"))
        var journal = try store.start(
            plan: plan, runID: "11111111-2222-3333-4444-555555555555",
            at: Date(timeIntervalSince1970: 0)
        )
        for step in plan.steps {
            // Each step declares its own required evidence; fill it generically
            // so the journal accepts the seal, then set the keys this test is
            // actually about.
            var evidence = PromotionFixtures.evidence(step, plan: plan)
            // Top up any key a step still declares before setting the ones under test.
            for key in step.requiredEvidence where evidence[key] == nil {
                evidence[key] = .string("sealed")
            }
            evidence["build_upload_id"] = .string(PromotionFixtures.buildUploadID)
            evidence["remote_build_id"] = .string(buildID)
            evidence["artifact_sha256"] = .string(PromotionFixtures.artifactSHA256)
            if step.kind == .syncBetaReviewMetadata {
                evidence["planned_review_metadata_hash"] =
                    .string(try CanonicalJSON.sha256(of: plan.testFlight))
                evidence["review_metadata_observation"] = .string("nonsecret_fields_matched")
            }
            // Approval is what the whole fixture is about, so it rides on every
            // step that has to prove it, not just the review step itself.
            evidence["beta_review_state"] = .string("APPROVED")
            evidence["beta_review_submission_id"] = .string("beta-1")
            if step.kind == .distributeTestFlight {
                let audience: ReleasePlan.TestFlightIntent.BetaGroup.Audience =
                    step.id == "distribute-internal-testflight" ? .internal : .external
                let targets = plan.testFlight.groups.filter { $0.audience == audience }
                evidence["group_visibility"] = .string("visible")
                evidence["group_ids"] = .array(targets.map { .string($0.id) })
                evidence["distribution_modes"] = .object(
                    Dictionary(uniqueKeysWithValues: targets.map {
                        ($0.id, JSONValue.string($0.distribution.rawValue))
                    })
                )
            }

            journal = try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                boundTo: plan, at: Date(timeIntervalSince1970: 1)
            )
        }
        return (plan, journal)
    }

    /// An Alpha-only train: no beta review, one internal group, and the
    /// terminal sealed by `distribute-internal-testflight`.
    @Test("internal distribution is sealed as the terminal")
    func internalDistributionIsSealed() throws {
        let root = try root()
        let plan = try PromotionFixtures.predecessorPlan(root: root)
        let store = ReleaseJournalStore(url: root.appendingPathComponent("j.jsonl"))
        var journal = try store.start(
            plan: plan, runID: "11111111-2222-3333-4444-555555555555",
            at: Date(timeIntervalSince1970: 0)
        )
        for step in plan.steps {
            var evidence = PromotionFixtures.evidence(step, plan: plan)
            for key in step.requiredEvidence where evidence[key] == nil {
                evidence[key] = .string("sealed")
            }
            if step.kind == .distributeTestFlight {
                let targets = plan.testFlight.groups.filter { $0.audience == .internal }
                evidence["build_upload_id"] = .string(PromotionFixtures.buildUploadID)
                evidence["remote_build_id"] = .string(PromotionFixtures.buildID)
                evidence["group_visibility"] = .string("visible")
                evidence["group_ids"] = .array(targets.map { .string($0.id) })
                evidence["distribution_modes"] = .object(
                    Dictionary(uniqueKeysWithValues: targets.map {
                        ($0.id, JSONValue.string($0.distribution.rawValue))
                    })
                )
            }
            journal = try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                boundTo: plan, at: Date(timeIntervalSince1970: 1)
            )
        }
        let resolved = try PromotionPredecessorFactory.derive(plan: plan, journal: journal)
        let terminal = try #require(resolved.predecessor.testFlightTerminal)
        #expect(terminal.stepID == "distribute-internal-testflight")
        #expect(terminal.buildID == PromotionFixtures.buildID)
    }

    @Test("an approved beta review is sealed as the terminal")
    func approvedReviewIsSealed() throws {
        let root = try root()
        let (plan, journal) = try approvedPredecessor(root: root)
        let resolved = try PromotionPredecessorFactory.derive(plan: plan, journal: journal)
        let terminal = try #require(resolved.predecessor.testFlightTerminal)
        #expect(terminal.stepID == "submit-beta-review")
        #expect(terminal.buildID == PromotionFixtures.buildID)
        #expect(terminal.buildUploadID == PromotionFixtures.buildUploadID)
        #expect(terminal.evidenceSHA256.count == 64)
    }

    /// Absence has to be a statement, not a hole. A key that appears only
    /// sometimes reads as "nothing to see here" when it means "nobody tested
    /// this build".
    @Test("a predecessor that never distributed seals an explicit absence")
    func absenceIsExplicit() throws {
        let root = try root()
        let plan = try PromotionFixtures.predecessorPlan(root: root)
        let journal = try PromotionFixtures.sealPredecessor(
            plan: plan, journalURL: root.appendingPathComponent("j.jsonl")
        )
        let resolved = try PromotionPredecessorFactory.derive(plan: plan, journal: journal)
        #expect(resolved.predecessor.testFlightTerminal == nil)
        #expect(
            resolved.predecessor.evidence["testflight_terminal_step_id"]
                == .string(ReleasePlan.PromotionPredecessor.testFlightTerminalAbsent)
        )
    }

    /// A promotion may chain off another promotion. When the middle link never
    /// had a terminal, its adoption evidence carries the absent sentinel — and
    /// inheriting that string as if it were a step ID would turn "nobody tested
    /// this" into a terminal named `none_sealed_by_predecessor`, which readiness
    /// would happily accept.
    @Test("a chained promotion never inherits the absent sentinel as a terminal")
    func chainedAbsenceIsNotInherited() throws {
        let root = try root()
        let plan = try PromotionFixtures.predecessorPlan(root: root)
        let journal = try PromotionFixtures.sealPredecessor(
            plan: plan, journalURL: root.appendingPathComponent("j.jsonl")
        )
        let first = try PromotionPredecessorFactory.derive(plan: plan, journal: journal)
        #expect(first.predecessor.testFlightTerminal == nil)

        // Build the middle link: a promotion plan whose adoption step seals the
        // absent sentinel, exactly as `evidence` emits it.
        let middle = try ReleasePlanFactory.create(
            from: .init(
                createdAt: "2026-08-10T02:00:00Z",
                app: .init(id: "app-1", bundleIdentifier: "com.example.SampleApp"),
                release: .init(marketingVersion: "1.8.0", build: "9"),
                build: .init(scheme: "PellarSample", configuration: "Release"),
                archive: .init(path: root.appendingPathComponent("a.xcarchive").path),
                export: .init(optionsPath: root.appendingPathComponent("o.plist").path),
                source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: PromotionFixtures.commit, dirty: false),
                artifact: .init(
                    path: root.appendingPathComponent("PellarSample.ipa").path,
                    sourceCommit: PromotionFixtures.commit,
                    bundleIdentifier: "com.example.SampleApp",
                    marketingVersion: "1.8.0", build: "9"
                ),
                testFlight: .init(
                    groups: [.init(id: "alpha", audience: .internal, distribution: .automatic)],
                    betaReviewIntent: .none
                )
            ),
            predecessor: first.predecessor
        )
        let middleStore = ReleaseJournalStore(url: root.appendingPathComponent("m.jsonl"))
        var middleJournal = try middleStore.start(
            plan: middle, runID: "22222222-3333-4444-5555-666666666666",
            at: Date(timeIntervalSince1970: 0)
        )
        middleJournal = try middleStore.append(
            .init(
                kind: .stepSucceeded, stepID: "adopt-predecessor-build",
                evidence: first.predecessor.evidence
            ),
            boundTo: middle, at: Date(timeIntervalSince1970: 1)
        )
        let chained = try PromotionPredecessorFactory.derive(
            plan: middle, journal: middleJournal
        )
        #expect(chained.predecessor.testFlightTerminal == nil)
    }

    /// Plans sealed before this field existed must still decode, and a plan
    /// without a terminal must still hash the way it did.
    @Test("the new field is additive")
    func additiveEncoding() throws {
        let without = ReleasePlan.PromotionPredecessor(
            planHash: String(repeating: "a", count: 64),
            runID: "11111111-2222-3333-4444-555555555555",
            stepID: "wait-for-build-processing",
            evidenceSHA256: String(repeating: "c", count: 64),
            buildUploadID: PromotionFixtures.buildUploadID,
            buildID: PromotionFixtures.buildID,
            artifactSHA256: PromotionFixtures.artifactSHA256
        )
        let encoded = try JSONEncoder().encode(without)
        let text = try #require(String(data: encoded, encoding: .utf8))
        #expect(!text.contains("testFlightTerminal"))
        let decoded = try JSONDecoder().decode(
            ReleasePlan.PromotionPredecessor.self, from: encoded
        )
        #expect(decoded == without)
        #expect(decoded.testFlightTerminal == nil)
    }
}

/// Shape and identity rules for the sealed terminal.
///
/// The engine reads a plan through `PlanSchemaShape` before it trusts any
/// field, so a key the shape does not know about is refused outright, before a
/// single step runs. These pin both
/// halves: the shape accepts it, and the validator refuses a terminal that
/// contradicts the predecessor it hangs off.
@Suite("sealed terminal shape and validation")
struct SealedTerminalValidationTests {
    private func predecessor(
        terminal: ReleasePlan.PromotionPredecessor.TestFlightTerminal?
    ) -> ReleasePlan.PromotionPredecessor {
        .init(
            planHash: String(repeating: "a", count: 64),
            runID: "11111111-2222-3333-4444-555555555555",
            stepID: "wait-for-build-processing",
            evidenceSHA256: String(repeating: "c", count: 64),
            buildUploadID: PromotionFixtures.buildUploadID,
            buildID: PromotionFixtures.buildID,
            artifactSHA256: PromotionFixtures.artifactSHA256,
            testFlightTerminal: terminal
        )
    }

    private func plan(
        terminal: ReleasePlan.PromotionPredecessor.TestFlightTerminal?
    ) throws -> ReleasePlan {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shape-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try ReleasePlanFactory.create(
            from: .init(
                createdAt: "2026-08-10T02:00:00Z",
                app: .init(id: "app-1", bundleIdentifier: "com.example.SampleApp"),
                release: .init(marketingVersion: "1.8.0", build: "9"),
                build: .init(scheme: "PellarSample", configuration: "Release"),
                archive: .init(path: root.appendingPathComponent("a.xcarchive").path),
                export: .init(optionsPath: root.appendingPathComponent("o.plist").path),
                source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: PromotionFixtures.commit, dirty: false),
                artifact: .init(
                    path: root.appendingPathComponent("PellarSample.ipa").path,
                    sourceCommit: PromotionFixtures.commit,
                    bundleIdentifier: "com.example.SampleApp",
                    marketingVersion: "1.8.0", build: "9"
                ),
                testFlight: .init(
                    groups: [.init(id: "alpha", audience: .internal, distribution: .automatic)],
                    betaReviewIntent: .none
                )
            ),
            predecessor: predecessor(terminal: terminal)
        )
    }

    /// The whole point of the field is that a sealed plan carrying it survives
    /// the round trip the engine actually performs.
    @Test("a plan carrying a sealed terminal decodes through the schema shape")
    func shapeAcceptsTerminal() throws {
        let plan = try plan(terminal: .init(
            stepID: "submit-beta-review",
            buildUploadID: PromotionFixtures.buildUploadID,
            buildID: PromotionFixtures.buildID,
            evidenceSHA256: String(repeating: "d", count: 64)
        ))
        let decoded = try ReleasePlanFile.decodePlan(CanonicalJSON.data(for: plan))
        #expect(decoded.predecessor?.testFlightTerminal?.stepID == "submit-beta-review")
        #expect(decoded.planHash == plan.planHash)
    }

    @Test("a terminal naming a different build is refused")
    func foreignBuildRefused() throws {
        #expect(throws: (any Error).self) {
            try ReleasePlanFactory.validate(try plan(terminal: .init(
                stepID: "submit-beta-review",
                buildUploadID: PromotionFixtures.buildUploadID,
                buildID: "someone-elses-build",
                evidenceSHA256: String(repeating: "d", count: 64)
            )))
        }
    }

    /// The sentinel is what `evidence` emits for *no terminal*. Accepting it as
    /// a step ID would let "nobody tested this" masquerade as a terminal.
    @Test("the absent sentinel is not a valid step ID")
    func sentinelRefused() throws {
        #expect(throws: (any Error).self) {
            try ReleasePlanFactory.validate(try plan(terminal: .init(
                stepID: ReleasePlan.PromotionPredecessor.testFlightTerminalAbsent,
                buildUploadID: PromotionFixtures.buildUploadID,
                buildID: PromotionFixtures.buildID,
                evidenceSHA256: String(repeating: "d", count: 64)
            )))
        }
    }
}
