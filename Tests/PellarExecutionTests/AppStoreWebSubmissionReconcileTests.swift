import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

/// The owner submits the run's exact draft in App Store Connect; a read-only
/// reconcile of the original plan and journal, with no grant, must recover it.
@Suite("Reconcile after a submission made in App Store Connect")
struct AppStoreWebSubmissionReconcileTests {
    struct Run {
        let plan: ReleasePlan
        let store: ReleaseJournalStore
        let client: FakeAppStoreClient
        let root: URL
        /// The submission grant the fixture ran under, and its authorizer.
        var granted: (adapter: AppStoreReleaseAdapter, authorizer: any ReleaseApplyAuthorizing)? = nil

        /// The version as App Store Connect reports it for this plan's release policy.
        func version(_ state: String) throws -> ASCAppStoreVersionResource {
            try AppStoreFixtures.version(state: state,
                releaseType: plan.appStore.releasePolicy == .automaticAfterApproval ? "AFTER_APPROVAL" : "MANUAL")
        }

        func engine(_ adapter: AppStoreReleaseAdapter,
                    authorizer: any ReleaseApplyAuthorizing = PermissiveReleaseApplyAuthorizer()) throws -> ReleaseExecutionEngine {
            ReleaseExecutionEngine(
                plan: plan, journal: store,
                adapters: try ReleaseAdapterSet([SealedAppStorePrerequisiteAdapter(), adapter]),
                artifactVerifier: PassingArtifactVerifier(), applyAuthorizer: authorizer
            )
        }

        func reconcileWithoutGrant() async throws -> ReleaseMachineState {
            try await engine(AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })).reconcile()
        }

        func events(_ stepID: String) throws -> [ReleaseJournalEvent] {
            try store.load(boundTo: plan).events.filter { $0.stepID == stepID }
        }
    }

    /// Seals readiness, the review submission and its item with a grant, and
    /// leaves `submit-app-store-review` unresolved. `dispatched` leaves an open
    /// attempt whose PATCH may have landed; otherwise Pellar never sent one.
    static func unresolvedSubmit(
        dispatched: Bool, authoring: Bool = false,
        releasePolicy: ReleasePlan.AppStoreIntent.ReleasePolicy = .manual
    ) async throws -> Run {
        let plan = try authoring ? AppStoreFixtures.authoringPlan() : AppStoreFixtures.plan(releasePolicy: releasePolicy)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "pellar-web-submission-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        // An authoring plan runs its version, copy and listing steps for real.
        try AppStoreReleaseAdapterTests().seedPrerequisites(
            plan: plan, store: store, until: authoring ? .createAppStoreVersion : .checkAppStoreReadiness)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(
            releaseType: releasePolicy == .automaticAfterApproval ? "AFTER_APPROVAL" : "MANUAL"))
        let run = Run(plan: plan, store: store, client: client, root: root)
        var authorizer: any ReleaseApplyAuthorizing = PermissiveReleaseApplyAuthorizer()
        var grant = try AppStoreReleaseAdapterTests().submissionAuth(plan: plan)
        if !dispatched {
            // An item that already exists on a version still being prepared
            // halts the item step at waiting; once the version is ready, a
            // reconcile seals the item and stops before the submit write.
            await client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        }
        if authoring || releasePolicy != .manual {
            // The grant must confirm the readiness this plan actually sealed.
            _ = try await run.engine(AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })).resume()
            let bundle = try ReleaseAuthorizationBundle.validated(
                artifact: try AppStoreSubmissionRegressionTests.submissionGrant(store, plan: plan, id: "submit-web"),
                plan: plan, journalEvents: try store.load(boundTo: plan).events, now: { AppStoreFixtures.now })
            grant = try #require(bundle.appStoreSubmissionAuthorization)
            authorizer = bundle
        }
        let granted = AppStoreReleaseAdapter(client: client, submissionAuthorization: grant, now: { AppStoreFixtures.now })
        if dispatched {
            await client.setWriteFailures(submit: true)
            _ = try await run.engine(granted, authorizer: authorizer).resume()
            #expect(try run.events("submit-app-store-review").contains { $0.kind == .applyStarted })
        } else {
            _ = try await run.engine(granted, authorizer: authorizer).resume()
            await client.setVersion(try run.version("READY_FOR_REVIEW"))
            _ = try await run.engine(granted, authorizer: authorizer).reconcile()
            #expect(try run.events("submit-app-store-review").allSatisfy { $0.kind != .applyStarted })
        }
        #expect(try run.events("add-app-store-review-submission-item").contains { $0.kind == .stepSucceeded })
        #expect(try run.events("submit-app-store-review").allSatisfy { $0.kind != .stepSucceeded })
        var result = run
        result.granted = (granted, authorizer)
        return result
    }

    static func item(id: String, version: String) throws -> ASCReviewSubmissionItemResource {
        try AppStoreFixtures.resource(ASCReviewSubmissionItemResource.self, #"{"data":{"type":"reviewSubmissionItems","id":"\#(id)","attributes":{"state":"READY_FOR_REVIEW"},"relationships":{"appStoreVersion":{"data":{"type":"appStoreVersions","id":"\#(version)"}}}}}"#)
    }

    @Test(arguments: [false, true], ["WAITING_FOR_REVIEW", "IN_REVIEW"])
    func webSubmissionIsObserved(dispatched: Bool, state: String) async throws {
        try await Self.expectObserved(dispatched: dispatched, state: state, authoring: false)
    }

    @Test func authoringStepsStaySatisfiedAfterAWebSubmission() async throws {
        try await Self.expectObserved(dispatched: false, state: "WAITING_FOR_REVIEW", authoring: true)
    }

    static func expectObserved(dispatched: Bool, state: String, authoring: Bool) async throws {
        let run = try await Self.unresolvedSubmit(dispatched: dispatched, authoring: authoring)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let before = try run.store.load(boundTo: run.plan).events.map(\.eventHash)
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: state)])
        await run.client.setVersion(try AppStoreFixtures.version(state: state))
        let writes = await run.client.writeCount()

        let first = try await run.reconcileWithoutGrant()
        #expect(first.currentStepID == "monitor-app-store-review")
        #expect(first.status == .waiting)
        let events = try run.store.load(boundTo: run.plan).events
        #expect(Array(events.map(\.eventHash).prefix(before.count)) == before)
        #expect(!events.contains { $0.kind == .stepFailed })
        let sealed = try #require(try run.events("submit-app-store-review").last { $0.kind == .stepSucceeded })
        #expect(sealed.evidence["review_submission_id"] == "review-1")
        #expect(sealed.evidence["review_submission_item_id"] == "item-1")
        #expect(sealed.evidence["review_submission_state"] == .string(state))
        #expect(sealed.evidence["submitted_date"] == "2026-08-08T00:00:00Z")
        // An open attempt's PATCH may be what landed, so only a run that never
        // dispatched one can say the submission came from outside Pellar.
        #expect(sealed.evidence["review_submission_origin"] == (dispatched ? "unattributed" : "outside_pellar"))
        let item = try #require(try run.events("add-app-store-review-submission-item").last { $0.kind == .stepSucceeded })
        #expect(sealed.evidence["authorization_id"] == item.evidence["authorization_id"])

        let second = try await run.reconcileWithoutGrant()
        #expect(second.currentStepID == "monitor-app-store-review")
        #expect(second.status == .waiting)
        #expect(try run.events("submit-app-store-review").filter { $0.kind == .stepSucceeded }.count == 1)
        #expect(try !run.events("monitor-app-store-review").contains { $0.kind == .stepSucceeded })
        #expect(await run.client.writeCount() == writes)
    }

    enum Mismatch: String, CaseIterable, Sendable {
        case draftStillReady, otherSubmission, rejectedWithOldDate, extraItem, otherItem,
             unlinkedItem, otherBuild, versionNotSubmitted
    }

    @Test(arguments: Mismatch.allCases)
    func inconsistentEvidenceStaysUnknown(_ mismatch: Mismatch) async throws {
        let run = try await Self.unresolvedSubmit(dispatched: false)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let client = run.client
        await client.setSubmissions([try AppStoreFixtures.submission(state: "WAITING_FOR_REVIEW")])
        await client.setVersion(try AppStoreFixtures.version(state: "WAITING_FOR_REVIEW"))
        switch mismatch {
        case .draftStillReady:
            await client.setSubmissions([try AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)])
        case .otherSubmission:
            // Never adopt another web submission because the version moved.
            await client.setSubmissions([
                try AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil),
                try AppStoreFixtures.submission(id: "review-2", state: "WAITING_FOR_REVIEW"),
            ])
            await client.setItemsBySubmission([
                "review-1": [try AppStoreFixtures.item(state: "READY_FOR_REVIEW")],
                "review-2": [try Self.item(id: "item-2", version: "version-1")],
            ])
        case .rejectedWithOldDate:
            await client.setSubmissions([try AppStoreFixtures.submission(
                state: "UNRESOLVED_ISSUES", submittedDate: "2026-08-01T00:00:00Z")])
            await client.setVersion(try AppStoreFixtures.version(state: "REJECTED"))
        case .extraItem:
            await client.setItems([
                try AppStoreFixtures.item(state: "READY_FOR_REVIEW"),
                try Self.item(id: "item-2", version: "version-2"),
            ])
        case .otherItem:
            await client.setItems([try Self.item(id: "item-9", version: "version-1")])
        case .unlinkedItem:
            await client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW", linked: false)])
        case .otherBuild:
            await client.setVersion(try AppStoreFixtures.version(state: "WAITING_FOR_REVIEW", bound: "build-2"))
        case .versionNotSubmitted:
            await client.setVersion(try AppStoreFixtures.version(state: "READY_FOR_REVIEW"))
        }
        // A changed build fails readiness first; a held, rejected submission
        // fails the blocking-submission check first.
        let haltsAt = switch mismatch {
        case .otherBuild: "check-app-store-readiness"
        case .rejectedWithOldDate: "cancel-blocking-review-submission"
        default: "submit-app-store-review"
        }
        let names: String? = switch mismatch {
        case .draftStillReady: "review-1 is READY_FOR_REVIEW with no submitted date"
        case .otherSubmission: "review-1 is READY_FOR_REVIEW with no submitted date"
        case .extraItem: "item-2 → version-2"
        case .otherItem: "item-9 → version-1"
        case .unlinkedItem: "item-1 → no version linkage"
        case .versionNotSubmitted: "AppStoreVersion version-1 is READY_FOR_REVIEW"
        case .otherBuild, .rejectedWithOldDate: nil
        }
        let writes = await client.writeCount()
        for _ in 0..<2 {
            let state = try await run.reconcileWithoutGrant()
            #expect(state.status == .unknown)
            #expect(state.currentStepID == haltsAt)
            #expect(state.recoverySuggestion?.isEmpty == false)
            if let names {
                let message = try run.events(haltsAt).last { $0.kind == .stepUnknown }?.message ?? ""
                #expect(message.contains(names), "\(message)")
            }
            #expect(try run.events("submit-app-store-review").allSatisfy { $0.kind != .stepSucceeded })
            #expect(try !run.store.load(boundTo: run.plan).events.contains { $0.kind == .stepFailed })
        }
        #expect(await client.writeCount() == writes)
    }

    /// Apple refuses the item with 409 and writes nothing; the owner fixes the
    /// cause, adds the version to the run's own draft and submits it on the web.
    static func refusedItem() async throws -> Run {
        let plan = try AppStoreFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "pellar-web-item-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let run = Run(plan: plan, store: store, client: client, root: root)
        let grant = try AppStoreReleaseAdapterTests().submissionAuth(plan: plan)
        await client.setItemError(ASCRefusalFixtures.classified(
            409, codes: ["STATE_ERROR.ENTITY_STATE_INVALID", "STATE_ERROR.ICP_NUMBER_MIIT_PROVIDER_NAME_MISMATCH"]))
        _ = try await run.engine(AppStoreReleaseAdapter(
            client: client, submissionAuthorization: grant, now: { AppStoreFixtures.now })).resume()
        #expect(try run.events("add-app-store-review-submission-item").contains { $0.kind == .stepWaiting })
        return run
    }

    @Test(arguments: [false, true])
    func refusedItemThenWebSubmissionIsObserved(withGrant: Bool) async throws {
        let run = try await Self.refusedItem()
        defer { try? FileManager.default.removeItem(at: run.root) }
        let plan = run.plan
        let client = run.client
        let grant = try AppStoreReleaseAdapterTests().submissionAuth(plan: plan)
        let writes = await client.writeCount()

        await client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        await client.setSubmissions([try AppStoreFixtures.submission(state: "WAITING_FOR_REVIEW")])
        await client.setVersion(try AppStoreFixtures.version(state: "WAITING_FOR_REVIEW"))
        let reader = AppStoreReleaseAdapter(
            client: client, submissionAuthorization: withGrant ? grant : nil, now: { AppStoreFixtures.now })
        for _ in 0..<2 {
            let state = try await run.engine(reader).reconcile()
            #expect(state.currentStepID == "monitor-app-store-review")
            #expect(state.status == .waiting)
        }
        let item = try #require(try run.events("add-app-store-review-submission-item").last { $0.kind == .stepSucceeded })
        #expect(item.evidence["review_submission_item_origin"] == "outside_pellar")
        #expect(item.evidence["app_version_state"] == "WAITING_FOR_REVIEW")
        let create = try #require(try run.events("create-app-store-review-submission").last { $0.kind == .stepSucceeded })
        #expect(item.evidence["authorization_id"] == create.evidence["authorization_id"])
        let submit = try #require(try run.events("submit-app-store-review").last { $0.kind == .stepSucceeded })
        #expect(submit.evidence["review_submission_id"] == "review-1")
        #expect(submit.evidence["review_submission_origin"] == "outside_pellar")
        #expect(try run.events("submit-app-store-review").filter { $0.kind == .stepSucceeded }.count == 1)
        #expect(await client.writeCount() == writes)
    }

    @Test func recoveredItemRequiresItsOwnReviewStateAndSubmissionDate() async throws {
        let run = try await Self.refusedItem()
        defer { try? FileManager.default.removeItem(at: run.root) }
        let prefix = try Data(contentsOf: run.store.url)
        await run.client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "IN_REVIEW")])
        await run.client.setVersion(try run.version("IN_REVIEW"))
        _ = try await run.reconcileWithoutGrant()
        let step = "add-app-store-review-submission-item"
        let seal = try #require(try run.events(step).last { $0.kind == .stepSucceeded })
        let candidate = ReleaseJournalStore(url: run.root.appendingPathComponent("candidate.jsonl"))
        try SecureLocalFile.writePrivate(prefix, to: candidate.url.path)
        func append(_ evidence: [String: JSONValue]) throws {
            _ = try candidate.append(.init(kind: .stepSucceeded, stepID: step, evidence: evidence),
                                     boundTo: run.plan, at: Date())
        }
        for key in ["submitted_date", "review_submission_state"] {
            var partial = seal.evidence
            partial[key] = nil
            #expect(throws: ReleaseJournalError.self) { try append(partial) }
            #expect(try Data(contentsOf: candidate.url) == prefix)
        }
        try append(seal.evidence)
        #expect(try candidate.load(boundTo: run.plan).events.last?.evidence == seal.evidence)
    }

    @Test(arguments: ["APPROVED", "ACCEPTED"], [false, true])
    func approvedOnFirstReadStopsBeforeManualRelease(itemState: String, itemAlreadySealed: Bool) async throws {
        let run = try await itemAlreadySealed
            ? Self.unresolvedSubmit(dispatched: false, authoring: true) : Self.refusedItem()
        defer { try? FileManager.default.removeItem(at: run.root) }
        let before = try run.store.load(boundTo: run.plan).events
        let writes = await run.client.writeCount()
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        await run.client.setItems([try AppStoreFixtures.item(state: itemState)])
        await run.client.setVersion(try AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"))

        for _ in 0..<2 {
            let state = try await run.reconcileWithoutGrant()
            #expect(state.currentStepID == "request-app-store-release")
            #expect(state.nextAction == .apply)
            #expect(try run.events("request-app-store-release").allSatisfy { $0.kind != .applyStarted && $0.kind != .stepSucceeded })
            #expect(await run.client.writeCount() == writes)
        }
        let after = try run.store.load(boundTo: run.plan).events
        #expect(after.starts(with: before))
        let start = itemAlreadySealed ? "submit-app-store-review" : "add-app-store-review-submission-item"
        let seal = try #require(try run.events(start).last { $0.kind == .stepSucceeded })
        #expect(seal.evidence["review_submission_state"] == "COMPLETE")
        #expect(seal.evidence["submitted_date"] == "2026-08-08T00:00:00Z")
        #expect(seal.evidence["review_submission_item_state"] == .string(itemState))
        #expect(seal.evidence["app_version_state"] == "PENDING_DEVELOPER_RELEASE")
        if !itemAlreadySealed { #expect(seal.evidence["review_submission_item_origin"] == "outside_pellar") }
        let submitted = try #require(try run.events("submit-app-store-review").last { $0.kind == .stepSucceeded })
        #expect(submitted.evidence["review_submission_origin"] == "outside_pellar")
        #expect(submitted.evidence["authorization_id"] == seal.evidence["authorization_id"])
        let approvals = try run.events("monitor-app-store-review").filter { $0.kind == .stepSucceeded }
        #expect(approvals.count == 1)
        #expect(approvals.first?.evidence["review_approved_evidence"] == "exact_item_and_version_state")
    }

    enum ApprovalConflict: CaseIterable, Sendable {
        case notApproved, rejected, noDate, inReview, otherVersion, otherBuild, extraItem, noVersionLink, automatic, stillWaiting
    }

    @Test(arguments: ApprovalConflict.allCases, [false, true])
    func partialApprovalCannotSeal(_ conflict: ApprovalConflict, itemAlreadySealed: Bool) async throws {
        let run = try await itemAlreadySealed ? Self.unresolvedSubmit(dispatched: false) : Self.refusedItem()
        defer { try? FileManager.default.removeItem(at: run.root) }
        let writes = await run.client.writeCount()
        let item = try AppStoreFixtures.item(
            state: conflict == .notApproved ? "READY_FOR_REVIEW" : conflict == .rejected ? "REJECTED" : "APPROVED",
            linked: conflict != .noVersionLink)
        var items = [item]
        if conflict == .extraItem { items.append(try Self.item(id: "item-2", version: "version-2")) }
        if conflict == .otherVersion { items = [try Self.item(id: "item-1", version: "version-2")] }
        await run.client.setItems(items)
        await run.client.setSubmissions([try AppStoreFixtures.submission(
            state: conflict == .inReview ? "IN_REVIEW" : "COMPLETE",
            submittedDate: conflict == .noDate ? nil : "2026-08-08T00:00:00Z")])
        await run.client.setVersion(try AppStoreFixtures.version(
            state: conflict == .stillWaiting ? "WAITING_FOR_REVIEW" : "PENDING_DEVELOPER_RELEASE",
            bound: conflict == .otherBuild ? "build-2" : "build-1",
            releaseType: conflict == .automatic ? "AFTER_APPROVAL" : "MANUAL"))

        let state = try await run.reconcileWithoutGrant()
        #expect(state.status == .unknown)
        if !itemAlreadySealed {
            #expect(try run.events("add-app-store-review-submission-item").allSatisfy { $0.kind != .stepSucceeded })
        }
        #expect(try run.events("submit-app-store-review").allSatisfy { $0.kind != .stepSucceeded })
        #expect(try run.events("monitor-app-store-review").allSatisfy { $0.kind != .stepSucceeded })
        #expect(await run.client.writeCount() == writes)
    }

    /// A web submission of another draft never completes this run's item step.
    @Test func itemOnAnotherWebSubmissionStaysUnknown() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "pellar-web-item-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let run = Run(plan: plan, store: store, client: client, root: root)
        await client.setItemError(ASCRefusalFixtures.classified(409, codes: ["STATE_ERROR.ENTITY_STATE_INVALID"]))
        _ = try await run.engine(AppStoreReleaseAdapter(
            client: client, submissionAuthorization: try AppStoreReleaseAdapterTests().submissionAuth(plan: plan),
            now: { AppStoreFixtures.now })).resume()
        let writes = await client.writeCount()
        await client.setSubmissions([
            try AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil),
            try AppStoreFixtures.submission(id: "review-2", state: "WAITING_FOR_REVIEW"),
        ])
        await client.setItemsBySubmission(["review-1": [], "review-2": [try Self.item(id: "item-2", version: "version-1")]])
        await client.setVersion(try AppStoreFixtures.version(state: "WAITING_FOR_REVIEW"))
        let state = try await run.reconcileWithoutGrant()
        #expect(state.status == .unknown)
        #expect(state.currentStepID != "monitor-app-store-review")
        #expect(try run.events("add-app-store-review-submission-item").allSatisfy { $0.kind != .stepSucceeded })
        #expect(await client.writeCount() == writes)
    }

    @Test func rejectedSubmissionDateIsNotASubmission() async throws {
        let run = try await Self.unresolvedSubmit(dispatched: false)
        defer { try? FileManager.default.removeItem(at: run.root) }
        await run.client.setSubmissions([try AppStoreFixtures.submission(
            state: "UNRESOLVED_ISSUES", submittedDate: "2026-08-01T00:00:00Z")])
        await run.client.setVersion(try AppStoreFixtures.version(state: "WAITING_FOR_REVIEW"))
        let step = try #require(run.plan.steps.first { $0.kind == .submitAppStoreReview })
        let sealed = try run.store.load(boundTo: run.plan).events
            .filter { $0.kind == .stepSucceeded }
            .compactMap { event in event.stepID.map { ($0, event.evidence) } }
        let observed = try await AppStoreReleaseAdapter(client: run.client, now: { AppStoreFixtures.now }).observe(
            plan: run.plan, step: step, artifactFingerprint: nil,
            context: .init(sealed: .init(predecessors: sealed)))
        #expect(observed.state == .unknown)
        #expect(observed.message?.contains("UNRESOLVED_ISSUES") == true)
    }
}
