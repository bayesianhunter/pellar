import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("Consent for existing and new listing locales")
struct ListingAuthorizationTests {
    private typealias Run = AppStoreWebSubmissionReconcileTests.Run
    private let step = "sync-app-store-listing"
    private let zh = FakeAppStoreClient.ListingRow(
        infoID: "appinfo-1", rowID: "zh", locale: "zh-Hans", subtitle: "Train smarter!")

    private func prepare(_ fixtures: AuthorizationRuleFixtures) throws -> Run {
        let base = try AppStoreFixtures.authoringPlan()
        let plan = try ReleasePlanFactory.create(from: .init(
            createdAt: base.createdAt, app: base.app, release: base.release, build: base.build,
            archive: base.archive, export: base.export, source: base.source, artifact: base.artifact,
            testFlight: base.testFlight, appStore: .init(
                submission: .submit, platform: .iOS, releasePolicy: .manual, phasedRelease: .disabled,
                readiness: base.appStore.readiness,
                listing: [.init(locale: "en-GB", name: "Sample", subtitle: "New")],
                metadataAuthoring: .enabled, reviewDetail: base.appStore.reviewDetail,
                usesNonExemptEncryption: false)))
        let store = ReleaseJournalStore(url: fixtures.root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store, until: .createAppStoreVersion)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        return Run(plan: plan, store: store, client: client, root: fixtures.root)
    }

    private func confirm(_ run: Run, _ state: ReleaseMachineState, _ fixtures: AuthorizationRuleFixtures,
                         creates: [String]) throws -> ReleaseAuthorizationBundle {
        let journal = try run.store.load(boundTo: run.plan)
        let template = ReleaseAuthorizationTemplate.entries(plan: run.plan, journal: journal, state: state)
        let entries = template.compactMap { value -> [String: JSONValue]? in
            guard case .object(let entry) = value, entry["action"] == "sync_app_store_listing" else { return nil }
            return entry
        }
        let entry = try #require(entries.first)
        guard case .array(let keys)? = entry["requiredReviewFields"] else {
            throw ReleasePlanValidationError(issues: ["missing listing review fields"])
        }
        #expect(keys.contains("binding.listingTargets"))
        #expect(keys.contains("binding.listingCreateLocales"))
        let known = try #require(entry["knownBinding"])
        let binding = try JSONDecoder().decode(
            ReleaseAuthorizationArtifact.Binding.self, from: CanonicalJSON.data(for: known))
        #expect(binding.listingCreateLocales == creates)
        #expect(binding.listingTargets?["app_info"] == "appinfo-1")
        let artifact = ReleaseAuthorizationArtifact(
            planHash: run.plan.planHash, runID: journal.runID,
            authorizations: [fixtures.entry(.syncAppStoreListing, stepIDs: [step], binding: binding)])
        return try ReleaseAuthorizationBundle.validated(
            artifact: artifact, plan: run.plan, journalEvents: journal.events, now: { AppStoreFixtures.now })
    }

    @Test(arguments: [false, true])
    func resumeCannotReinterpretAnUpdateAsACreateOrReplacement(replaced: Bool) async throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let run = try prepare(fixtures)
        let adapter = AppStoreReleaseAdapter(client: run.client, now: { AppStoreFixtures.now })
        var row = FakeAppStoreClient.ListingRow(
            infoID: "appinfo-1", rowID: "gb", locale: "en-GB", subtitle: "Old")
        await run.client.setListingRows([zh, row])
        let first = try await run.engine(adapter).reconcile()
        try #require(first.currentStepID == step)
        let grant = try confirm(run, first, fixtures, creates: [])
        let unbound = fixtures.entry(.syncAppStoreListing, stepIDs: [step], binding: .init(
            metadataSHA256: try CanonicalJSON.sha256(of: run.plan.appStore.listing), localizationLocales: ["en-GB"]))
        let journal = try run.store.load(boundTo: run.plan)
        #expect(!fixtures.issues(unbound, plan: run.plan, journal: journal).isEmpty)

        row.rowID = "replacement"
        await run.client.setListingRows(replaced ? [zh, row] : [zh])
        let stopped = try await run.engine(adapter, authorizer: grant).resume()
        #expect(stopped.nextAction == .requireUserAction)
        #expect(try run.events(step).allSatisfy { $0.kind != .applyStarted })
        #expect(await run.client.appInfoWrites == 0)
        let current = try run.store.load(boundTo: run.plan)
        let stale = try #require(grant.artifact.authorizations.first)
        #expect(!fixtures.issues(stale, plan: run.plan, journal: current).isEmpty)

        let fresh = try confirm(run, stopped, fixtures, creates: replaced ? [] : ["en-GB"])
        _ = try await run.engine(adapter, authorizer: fresh).resume()
        #expect(try run.events(step).contains { $0.kind == .stepSucceeded })
        #expect(await run.client.appInfoWrites == 1)
        #expect(await run.client.appInfoCreates.count == (replaced ? 0 : 1))
    }

    @Test func listingAlreadySatisfiedNeedsNoGrant() async throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let run = try prepare(fixtures)
        await run.client.setListingRows([zh, .init(
            infoID: "appinfo-1", rowID: "gb", locale: "en-GB", subtitle: "New", name: "Sample")])
        let state = try await run.reconcileWithoutGrant()
        try #require(state.evidence[step] != nil)
        let journal = try run.store.load(boundTo: run.plan)
        let entries = ReleaseAuthorizationTemplate.entries(plan: run.plan, journal: journal, state: state)
        #expect(!entries.contains { entry in
            guard case .object(let item) = entry else { return false }
            return item["action"] == "sync_app_store_listing"
        })
        #expect(await run.client.appInfoWrites == 0)
    }

    @Test func readinessCannotSwitchFromAMatchingLiveListingToAnotherDraft() async throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let run = try prepare(fixtures)
        let live = FakeAppStoreClient.ListingRow(infoID: "live", rowID: "live-gb", locale: "en-GB",
            subtitle: "New", infoState: "READY_FOR_DISTRIBUTION", name: "Sample")
        let draft = FakeAppStoreClient.ListingRow(infoID: "draft", rowID: "draft-gb", locale: "en-GB",
            subtitle: "New", name: "Other")
        await run.client.setListingRows([live])
        await run.client.setClipLookupError(.init(code: .remoteStateError, message: "Transient"))
        let adapter = AppStoreReleaseAdapter(client: run.client, now: { AppStoreFixtures.now })
        let first = try await run.engine(adapter).resume()
        try #require(first.currentStepID == "check-app-store-readiness")
        #expect(first.evidence[step]?["app_info_id"] == "live")
        await run.client.setClipLookupError(nil)
        await run.client.setListingRows([live, draft])
        let writes = await run.client.writeCount()
        let stopped = try await run.reconcileWithoutGrant()
        #expect(stopped.status == .unknown)
        #expect(try run.events("check-app-store-readiness").allSatisfy { $0.kind != .stepSucceeded })
        #expect(try run.events("create-app-store-review-submission").isEmpty)
        #expect(await run.client.writeCount() == writes)
        await run.client.setListingRows([live])
        #expect(try await run.reconcileWithoutGrant().currentStepID == "create-app-store-review-submission")
    }

    @Test func createdRowIdentitySurvivesReconciliation() async throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let run = try prepare(fixtures)
        let adapter = AppStoreReleaseAdapter(client: run.client, now: { AppStoreFixtures.now })
        let state = try await run.reconcileWithoutGrant()
        let grant = try confirm(run, state, fixtures, creates: ["en-GB"])
        await run.client.setCreateReturnsForeignID(true)
        let first = try await run.engine(adapter, authorizer: grant).resume()
        try #require(first.status == .unknown)
        for _ in 0..<2 {
            let stillAmbiguous = try await run.reconcileWithoutGrant()
            #expect(stillAmbiguous.currentStepID == step && stillAmbiguous.status == .unknown)
            #expect(try run.events(step).allSatisfy { $0.kind != .stepSucceeded })
        }
        await run.client.setListingRows([zh, .init(infoID: "appinfo-1", rowID: "returned-elsewhere",
            locale: "en-gb", subtitle: "New", name: "Sample")])
        let resolved = try await run.reconcileWithoutGrant()
        #expect(resolved.evidence[step]?["listing_observation"] == "matched")
        await run.client.setListingRows([.init(infoID: "appinfo-1", rowID: "live-gb", locale: "en-GB",
            subtitle: "New", infoState: "READY_FOR_DISTRIBUTION", name: "Sample")])
        let live = try await run.reconcileWithoutGrant()
        #expect(live.currentStepID == resolved.currentStepID && live.status == resolved.status)
        #expect(await run.client.appInfoWrites == 1)
    }

    @Test func onlyLiveInfoDoesNotOpenAnUnrecoverableAttempt() async throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let run = try prepare(fixtures)
        let adapter = AppStoreReleaseAdapter(client: run.client, now: { AppStoreFixtures.now })
        var live = zh
        live.infoState = "READY_FOR_DISTRIBUTION"
        await run.client.setListingRows([live])
        let stopped = try await run.engine(adapter).resume()
        #expect(stopped.currentStepID == step)
        #expect(stopped.status == .unknown)
        #expect(try run.events(step).allSatisfy { $0.kind != .applyStarted })
        await run.client.setListingRows([zh])
        let ready = try await run.reconcileWithoutGrant()
        let grant = try confirm(run, ready, fixtures, creates: ["en-GB"])
        _ = try await run.engine(adapter, authorizer: grant).resume()
        #expect(try run.events(step).contains { $0.kind == .stepSucceeded })
        #expect(await run.client.appInfoCreates.count == 1)
    }
}
