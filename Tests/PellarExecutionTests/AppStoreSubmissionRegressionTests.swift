import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

/// App Store submission regressions. Each case drives the real engine, journal and
/// App Store adapter; only App Store Connect is faked.
@Suite("App Store submission regressions")
struct AppStoreSubmissionRegressionTests {
    static func journalRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "pellar-191-\(label)-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// apply_accepted says `created`; the seal one event later must not say
    /// `adopted_existing` for the record the run just made.
    @Test("a version record this run created is sealed as created")
    func createdVersionKeepsItsOriginInTheSeal() async throws {
        let plan = try AppStoreFixtures.authoringPlan()
        let root = try Self.journalRoot("origin")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(
            plan: plan, store: store, until: .createAppStoreVersion
        )
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setVersionMissing(true)
        let engine = ReleaseExecutionEngine(
            plan: plan, journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now }),
            ]),
            artifactVerifier: PassingArtifactVerifier()
        )
        _ = try await engine.resume()

        let events = try store.load(boundTo: plan).events.filter {
            $0.stepID == "create-app-store-version"
        }
        let accepted = try #require(events.first { $0.kind == .applyAccepted })
        let sealed = try #require(events.last { $0.kind == .stepSucceeded })
        #expect(accepted.evidence["version_record_origin"] == .string("created"))
        #expect(sealed.evidence["version_record_origin"] == .string("created"))
        #expect(sealed.evidence["app_store_version_id"] == .string("version-1"))
    }

    /// Relabels a plan as sealed by an older binary and re-hashes it, as that
    /// binary sealed it: same content, older `schemaVersion`.
    static func sealedAs(
        _ schema: String, _ plan: ReleasePlan, appStore: [String: JSONValue] = [:]
    ) throws -> Data {
        var object = try CanonicalJSON.object(from: plan)
        object["schemaVersion"] = .string(schema)
        if case .object(var intent)? = object["appStore"] {
            intent.merge(appStore) { _, new in new }
            object["appStore"] = .object(intent)
        }
        var unsigned = object
        unsigned.removeValue(forKey: "planHash")
        object["planHash"] = .string(try CanonicalJSON.sha256(of: JSONValue.object(unsigned)))
        return try CanonicalJSON.data(for: JSONValue.object(object))
    }

    @Test("historical sealed schemas are rejected and never continued")
    func historicalSchemaRejected() throws {
        for schema in ["6.3.0", "6.6.0", "6.7.0"] {
            #expect(throws: UnsupportedReleasePlanSchemaError.self) {
                try ReleasePlanFile.decodePlan(Self.sealedAs(schema, AppStoreFixtures.authoringPlan()))
            }
        }
    }

    /// The calling agent needs to know the submission went in or the
    /// version went live, to tag the release commit. Pellar derives the milestones from the journal —
    /// including a release clicked in App Store Connect, which no release
    /// grant ever seals — and every later status derives the same tasks.
    @Test("milestones become agent tasks, including a release made outside Pellar")
    func milestonesBecomeAgentTasks() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = try Self.journalRoot("agent-tasks")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        let adapterTests = AppStoreReleaseAdapterTests()
        try adapterTests.seedPrerequisites(plan: plan, store: store)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        func engine(_ adapter: AppStoreReleaseAdapter) throws -> ReleaseExecutionEngine {
            ReleaseExecutionEngine(
                plan: plan, journal: store,
                adapters: try ReleaseAdapterSet([SealedAppStorePrerequisiteAdapter(), adapter]),
                artifactVerifier: PassingArtifactVerifier()
            )
        }
        // Acting is allowed for Pellar-authorized milestones only; a release
        // clicked in the web UI stays report-only.
        let binding = ReleaseProjectBinding(
            project: "sample", repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), rulesFile: "AGENTS.md",
            followUp: ReleaseFollowUpPolicy(
                rulesSection: "Release milestones", submittedForReview: .act, released: .act,
                releasedOutsidePellar: .reportOnly),
            tagPolicyDeclared: true)
        func tasks() throws -> [ReleaseAgentTask] {
            ReleaseAgentTasks.derive(plan: plan, journal: try store.load(boundTo: plan), binding: binding)
        }
        #expect(try tasks().isEmpty)

        let submitted = try await engine(AppStoreReleaseAdapter(
            client: client, submissionAuthorization: try adapterTests.submissionAuth(plan: plan),
            now: { AppStoreFixtures.now }
        )).resume()
        #expect(submitted.currentStepID == "monitor-app-store-review")
        let afterSubmit = try tasks()
        #expect(afterSubmit.map(\.milestone) == [.submittedForReview])
        let first = try #require(afterSubmit.first)
        #expect(first.kind == "release_milestone" && first.project == "sample")
        #expect(first.app.id == plan.app.id && first.app.bundleIdentifier == plan.app.bundleIdentifier)
        #expect(first.marketingVersion == plan.release.marketingVersion && first.build == plan.release.build)
        #expect(first.sourceCommit == plan.artifact.sourceCommit && first.planHash == plan.planHash)
        #expect(first.stepID == "submit-app-store-review")
        #expect(first.channel == "app-store" && first.repository == (try! RepositoryIdentity(host: "github.com", path: "owner/app")))
        #expect(first.rules == .init(file: "AGENTS.md", section: "Release milestones"))
        #expect(first.appleTimestampSource == "asc_review_submission_submitted_date")
        #expect(first.appleTimestamp != nil && first.appleTimestamp != first.occurredAt)
        #expect(first.followUp.permission == .act && first.followUp.tagPolicy)

        // Approved, then released by hand in App Store Connect. This run holds
        // no release grant, so reconcile can only observe.
        await client.setSubmissions([try AppStoreFixtures.submission()])
        await client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await client.setVersion(try AppStoreFixtures.version(state: "READY_FOR_DISTRIBUTION"))
        let writes = await client.writeCount()
        _ = try await engine(AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })).reconcile()
        #expect(await client.writeCount() == writes)
        let afterRelease = try tasks()
        #expect(afterRelease.map(\.milestone) == [.submittedForReview, .released])
        #expect(afterRelease.first == first)
        let released = try #require(afterRelease.last)
        #expect(released.releaseAuthority == "outside_pellar")
        #expect(released.followUp.permission == .reportOnly && released.followUp.reason == "released_outside_pellar")
        #expect(released.appleTimestamp == nil && released.appleTimestampSource == "not_exposed_by_asc")
        // Re-derivable: a later status on the same run states the same tasks.
        #expect(try tasks() == afterRelease)
    }

    // MARK: - Readiness re-seal

    static func sealedReadiness(
        _ store: ReleaseJournalStore, plan: ReleasePlan
    ) throws -> (event: ReleaseJournalEvent, snapshot: AppStoreReadinessSnapshot) {
        let event = try #require(try store.load(boundTo: plan).events.last {
            $0.kind == .stepSucceeded && $0.stepID == "check-app-store-readiness"
        })
        let snapshot = try JSONDecoder().decode(
            AppStoreReadinessSnapshot.self,
            from: CanonicalJSON.data(for: try #require(event.evidence["readiness_snapshot"]))
        )
        return (event, snapshot)
    }

    /// The grant an operator materializes from the template for the current
    /// seal: snapshot, gates and baseline exactly as the journal holds them.
    static func submissionGrant(
        _ store: ReleaseJournalStore, plan: ReleasePlan, id: String, bindSeal: Bool = true
    ) throws -> ReleaseAuthorizationArtifact {
        let sealed = try sealedReadiness(store, plan: plan)
        let snapshot = sealed.snapshot
        let baseline = try store.load(boundTo: plan).events.last {
            $0.stepID == "create-app-store-review-submission"
                && $0.evidence["baseline_review_submission_ids"] != nil
        }
        let ids: [String] = {
            guard case .array(let values)? = baseline?.evidence["baseline_review_submission_ids"] else { return [] }
            return values.compactMap { if case .string(let id) = $0 { id } else { nil } }
        }()
        return ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try store.load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: id,
                action: .appStoreSubmission,
                stepIDs: plan.steps.filter {
                    [.createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
                     .submitAppStoreReview].contains($0.kind)
                }.map(\.id),
                confirmationText: "Submit this exact App Store version for review?",
                authorizedAt: "2026-08-08T00:00:00Z",
                expiresAt: "2026-08-08T12:00:00Z",
                binding: .init(
                    snapshot: snapshot,
                    releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
                    acknowledgedManualGates: snapshot.manualGates,
                    baselineReviewSubmissionIDs: ids.sorted(),
                    firstProductionSubmissionAcknowledged: true,
                    testFlightTerminalEvidence: snapshot.testFlightTerminalEvidence,
                    readinessSealSHA256: bindSeal ? try CanonicalJSON.sha256(of: sealed.event.evidence) : nil
                )
            )]
        )
    }

    /// Screenshots added after readiness sealed make every template grant
    /// carry a stale snapshot. The same run re-seals and submits,
    /// the old grant is dead, and the re-seal closes once submission starts.
    @Test("readiness re-seals in the same run, kills the old grant, and closes once submission starts")
    func readinessResealsBeforeSubmissionOnly() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = try Self.journalRoot("reseal")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedScreenshotSet(setID: "set-61", displayType: "APP_IPHONE_61", ids: ["s1", "s2"])
        func engine(_ adapter: AppStoreReleaseAdapter, authorizer: (any ReleaseApplyAuthorizing)? = nil) throws -> ReleaseExecutionEngine {
            ReleaseExecutionEngine(
                plan: plan, journal: store,
                adapters: try ReleaseAdapterSet([SealedAppStorePrerequisiteAdapter(), adapter]),
                clock: clock, artifactVerifier: PassingArtifactVerifier(),
                applyAuthorizer: authorizer ?? PermissiveReleaseApplyAuthorizer()
            )
        }
        let reader = AppStoreReleaseAdapter(client: client, now: clock.now)
        _ = try await engine(reader).reconcile()
        let first = try Self.sealedReadiness(store, plan: plan)
        #expect(first.snapshot.screenshotCount == 2)
        let oldGrant = try Self.submissionGrant(store, plan: plan, id: "submit-old")

        // The Duo set lands after the seal.
        try await client.seedScreenshotSet(setID: "set-duo", displayType: "APP_IPHONE_DUO", ids: ["d1", "d2", "d3"])
        _ = try await engine(reader).resealReadiness()
        let second = try Self.sealedReadiness(store, plan: plan)
        #expect(second.snapshot.screenshotCount == 5)
        #expect(second.event.evidence[ReadinessReseal.supersededEvidenceKey]
            == .string(try CanonicalJSON.sha256(of: first.event.evidence)))
        #expect(await client.writeCount() == 0)

        // The grant confirmed against the superseded storefront is refused.
        let events = try store.load(boundTo: plan).events
        #expect(throws: ReleasePlanValidationError.self) {
            try ReleaseAuthorizationBundle.validated(
                artifact: oldGrant, plan: plan, journalEvents: events, now: clock.now
            )
        }

        // A fresh grant for the new seal submits through the same run.
        let newGrant = try Self.submissionGrant(store, plan: plan, id: "submit-new")
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: newGrant, plan: plan, journalEvents: events, now: clock.now
        )
        let submitter = AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: bundle.appStoreSubmissionAuthorization,
            now: clock.now
        )
        let submitted = try await engine(submitter, authorizer: bundle).resume()
        #expect(submitted.currentStepID == "monitor-app-store-review")
        #expect(await client.writeCount() == 3)

        // Submission has started: neither the engine nor a hand-written
        // journal line may re-seal now.
        try await client.seedScreenshotSet(setID: "set-67", displayType: "APP_IPHONE_67", ids: ["x1"])
        await #expect(throws: ReleaseJournalError.self) {
            _ = try await engine(reader).resealReadiness()
        }
        let current = try Self.sealedReadiness(store, plan: plan).event.evidence
        var forged = current
        forged["readiness_snapshot_hash"] = .string(String(repeating: "f", count: 64))
        forged[ReadinessReseal.supersededEvidenceKey] = .string(try CanonicalJSON.sha256(of: current))
        #expect(throws: ReleaseJournalError.self) {
            try store.append(
                .init(kind: .stepSucceeded, stepID: "check-app-store-readiness", evidence: forged),
                boundTo: plan, at: clock.now()
            )
        }
    }

    /// Reordering a set changes what customers see but not the order-blind
    /// snapshot hash, so the bundle and the adapter must both refuse the old
    /// order's grant, and the adapter must also refuse a live reorder the seal
    /// never saw.
    @Test("a reorder-only re-seal kills the old submission grant in bundle and adapter")
    func reorderOnlyResealKillsOldGrant() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = try Self.journalRoot("reorder")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedScreenshotSet(setID: "set-61", displayType: "APP_IPHONE_61", ids: ["s1", "s2"])
        func engine(_ adapter: AppStoreReleaseAdapter) throws -> ReleaseExecutionEngine {
            ReleaseExecutionEngine(
                plan: plan, journal: store,
                adapters: try ReleaseAdapterSet([SealedAppStorePrerequisiteAdapter(), adapter]),
                clock: clock, artifactVerifier: PassingArtifactVerifier(),
                applyAuthorizer: PermissiveReleaseApplyAuthorizer()
            )
        }
        func submitter(_ grant: ReleaseAuthorizationArtifact) throws -> AppStoreReleaseAdapter {
            // The adapter on its own, holding the grant's binding as resume
            // would hand it over, without the bundle's journal check.
            let entry = try #require(grant.authorizations.first)
            let binding = entry.binding
            return AppStoreReleaseAdapter(
                client: client,
                submissionAuthorization: .init(
                    authorizationID: entry.authorizationID, planHash: grant.planHash,
                    snapshot: try #require(binding.snapshot),
                    releasePolicyHash: try #require(binding.releasePolicyHash),
                    acknowledgedManualGates: try #require(binding.acknowledgedManualGates),
                    baselineReviewSubmissionIDs: try #require(binding.baselineReviewSubmissionIDs),
                    firstProductionSubmissionAcknowledged: true,
                    testFlightTerminalEvidence: try #require(binding.testFlightTerminalEvidence),
                    authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt,
                    readinessSealSHA256: binding.readinessSealSHA256
                ),
                now: clock.now
            )
        }
        let reader = AppStoreReleaseAdapter(client: client, now: clock.now)
        _ = try await engine(reader).reconcile()
        let first = try Self.sealedReadiness(store, plan: plan)
        let oldGrant = try Self.submissionGrant(store, plan: plan, id: "submit-old")
        // A grant that does not bind the readiness seal.
        let legacyGrant = try Self.submissionGrant(store, plan: plan, id: "submit-legacy", bindSeal: false)

        await client.reorderScreenshots(setID: "set-61", ids: ["s2", "s1"])
        // Before any re-seal the live order no longer matches the confirmed one.
        _ = try await engine(try submitter(oldGrant)).resume()
        #expect(await client.writeCount() == 0)

        _ = try await engine(reader).resealReadiness()
        let second = try Self.sealedReadiness(store, plan: plan)
        #expect(second.event.sequence > first.event.sequence)
        #expect(second.event.evidence["storefront_manifest"] != first.event.evidence["storefront_manifest"])
        #expect(second.event.evidence["readiness_snapshot_hash"] == first.event.evidence["readiness_snapshot_hash"])

        let events = try store.load(boundTo: plan).events
        for grant in [oldGrant, legacyGrant] {
            #expect(throws: ReleasePlanValidationError.self) {
                try ReleaseAuthorizationBundle.validated(
                    artifact: grant, plan: plan, journalEvents: events, now: clock.now
                )
            }
            _ = try await engine(try submitter(grant)).resume()
            #expect(await client.writeCount() == 0)
        }

        let newGrant = try Self.submissionGrant(store, plan: plan, id: "submit-new")
        _ = try ReleaseAuthorizationBundle.validated(
            artifact: newGrant, plan: plan, journalEvents: events, now: clock.now
        )
        let submitted = try await engine(try submitter(newGrant)).resume()
        #expect(submitted.currentStepID == "monitor-app-store-review")
        #expect(await client.writeCount() == 3)
    }

    // MARK: - Storefront manifest and the first-production gate

    /// A count and a hash do not show which display types are present, so a
    /// missing set surfaces only after the seal. The seal carries the
    /// complete storefront: every copy field per locale, and per display type
    /// the count, order, asset IDs and file names.
    @Test("readiness seals a complete storefront manifest")
    func readinessSealsStorefrontManifest() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = try Self.journalRoot("manifest")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedScreenshotSet(setID: "set-duo", displayType: "APP_IPHONE_DUO", ids: ["d1", "d2", "d3"])
        try await client.seedScreenshotSet(setID: "set-61", displayType: "APP_IPHONE_61", ids: ["s1", "s2"])
        _ = try await ReleaseExecutionEngine(
            plan: plan, journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now }),
            ]),
            artifactVerifier: PassingArtifactVerifier()
        ).reconcile()

        let seal = try Self.sealedReadiness(store, plan: plan).event
        func set(_ id: String, _ type: String, _ assets: [String]) -> JSONValue {
            .object([
                "displayType": .string(type), "setID": .string(id), "count": .int(assets.count),
                "assets": .array(assets.enumerated().map {
                    .object(["position": .int($0.offset + 1), "id": .string($0.element), "fileName": .string("\($0.element).png")])
                }),
            ])
        }
        #expect(seal.evidence["storefront_manifest"] == .object([
            "schemaVersion": "pellar/1.0.0",
            "appStoreVersionID": "version-1",
            "appSettings": try AppStoreFixtures.settingsSnapshot().manifest(),
            "locales": .array([.object([
                "locale": "en-US",
                "localizationID": "loc-1",
                "copy": .object([
                    "description": "Train smarter.", "keywords": "training",
                    "promotionalText": "Train with Sample.", "supportUrl": "https://example.com/support",
                    "marketingUrl": "https://example.com", "whatsNew": "Stability improvements.",
                ]),
                "screenshotSets": .array([
                    set("set-61", "APP_IPHONE_61", ["s1", "s2"]),
                    set("set-duo", "APP_IPHONE_DUO", ["d1", "d2", "d3"]),
                ]),
                "previewSets": .array([]),
            ])]),
        ]))
    }

    /// An app with an earlier released version must not have to acknowledge
    /// "this is the first production submission". Readiness asks App Store Connect; a
    /// grant for a later submission needs no such acknowledgement and submits.
    @Test("a later submission needs no first-production acknowledgement")
    func laterSubmissionDropsFirstProductionGate() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = try Self.journalRoot("first-production")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setVersionHistory([
            try AppStoreFixtures.resource(
                ASCAppStoreVersionResource.self,
                #"{"data":{"type":"appStoreVersions","id":"version-190","attributes":{"platform":"IOS","versionString":"1.7.0","appVersionState":"READY_FOR_DISTRIBUTION","appStoreState":"READY_FOR_SALE","releaseType":"MANUAL"}}}"#
            ),
        ])
        func engine(_ adapter: AppStoreReleaseAdapter, authorizer: any ReleaseApplyAuthorizing) throws -> ReleaseExecutionEngine {
            ReleaseExecutionEngine(
                plan: plan, journal: store,
                adapters: try ReleaseAdapterSet([SealedAppStorePrerequisiteAdapter(), adapter]),
                clock: clock, artifactVerifier: PassingArtifactVerifier(), applyAuthorizer: authorizer
            )
        }
        _ = try await engine(
            AppStoreReleaseAdapter(client: client, now: clock.now),
            authorizer: PermissiveReleaseApplyAuthorizer()
        ).reconcile()

        let template = try Self.submissionGrant(store, plan: plan, id: "submit-later")
        let entry = try #require(template.authorizations.first)
        let binding = entry.binding
        // Exactly what the operator confirms: the sealed gates, no
        // first-production acknowledgement.
        let grant = ReleaseAuthorizationArtifact(planHash: plan.planHash, runID: try store.load(boundTo: plan).runID, authorizations: [.init(
            authorizationID: entry.authorizationID, action: entry.action, stepIDs: entry.stepIDs,
            confirmationText: entry.confirmationText, authorizedAt: entry.authorizedAt,
            expiresAt: entry.expiresAt,
            binding: .init(
                snapshot: binding.snapshot, releasePolicyHash: binding.releasePolicyHash,
                acknowledgedManualGates: binding.acknowledgedManualGates,
                baselineReviewSubmissionIDs: binding.baselineReviewSubmissionIDs,
                testFlightTerminalEvidence: binding.testFlightTerminalEvidence
            )
        )])
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: grant, plan: plan,
            journalEvents: try store.load(boundTo: plan).events, now: clock.now
        )
        let submitted = try await engine(
            AppStoreReleaseAdapter(
                client: client,
                submissionAuthorization: bundle.appStoreSubmissionAuthorization,
                now: clock.now
            ),
            authorizer: bundle
        ).resume()
        #expect(submitted.currentStepID == "monitor-app-store-review")
        #expect(await client.writeCount() == 3)
    }

    // MARK: - Localization pre-write observation

    /// On an API-created version a localization row can already exist (copy
    /// inheritance is not established). The observation names the planned fields that differ and
    /// the locales that are absent — field names, never values.
    @Test("the localization observation names differing fields and absent locales")
    func localizationObservationNamesDifferences() async throws {
        let plan = try AppStoreFixtures.authoringPlan(localizations: [
            .init(locale: "en-US", whatsNew: "Faster sync.", description: "Train smarter.",
                  keywords: "training, sync", supportURL: "https://example.com/support"),
            .init(locale: "zh-Hans", whatsNew: "同步更快。"),
        ])
        let root = try Self.journalRoot("localization")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(
            plan: plan, store: store, until: .syncAppStoreLocalizations
        )
        // The row the new version already carries, as the previous version had it.
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        _ = try await ReleaseExecutionEngine(
            plan: plan, journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now }),
            ]),
            artifactVerifier: PassingArtifactVerifier()
        ).reconcile()

        let observed = try #require(try store.load(boundTo: plan).events.last {
            $0.stepID == "sync-app-store-localizations" && $0.kind == .stepObserved
        })
        #expect(observed.evidence["localization_differing_fields"] == .object([
            "en-US": .array(["whatsNew", "keywords"]),
        ]))
        #expect(observed.evidence["localization_missing_locales"] == .array(["zh-Hans"]))
        #expect(await client.writeCount() == 0)
    }
}
