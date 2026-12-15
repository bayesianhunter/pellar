import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

/// Milestones the owner made in App Store Connect are reported, not acted on,
/// until the owner approves that run's milestone.
@Suite("Follow-up after a submission made in App Store Connect")
struct WebSubmissionFollowUpTests {
    typealias Web = AppStoreWebSubmissionReconcileTests

    static let binding = ReleaseProjectBinding(
        project: "sample", repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), rulesFile: "AGENTS.md",
        followUp: ReleaseFollowUpPolicy(submittedForReview: .act, released: .act, releasedOutsidePellar: .reportOnly),
        tagPolicyDeclared: true)

    static func tasks(_ run: Web.Run) throws -> [ReleaseAgentTask] {
        ReleaseAgentTasks.derive(plan: run.plan, journal: try run.store.load(boundTo: run.plan), binding: binding)
    }

    /// Submits in App Store Connect (or lets the open attempt's PATCH land),
    /// reconciles, then has Apple approve and release the version.
    static func submitThenRelease(_ run: Web.Run) async throws -> (submitted: [ReleaseAgentTask], released: [ReleaseAgentTask]) {
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "WAITING_FOR_REVIEW")])
        await run.client.setVersion(try run.version("WAITING_FOR_REVIEW"))
        _ = try await run.reconcileWithoutGrant()
        let submitted = try tasks(run)
        await run.client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await run.client.setVersion(try run.version("READY_FOR_DISTRIBUTION"))
        _ = try await run.reconcileWithoutGrant()
        return (submitted, try tasks(run))
    }

    @Test(arguments: [ReleasePlan.AppStoreIntent.ReleasePolicy.manual, .automaticAfterApproval])
    func webSubmissionIsReportedOutsidePellar(policy: ReleasePlan.AppStoreIntent.ReleasePolicy) async throws {
        let run = try await Web.unresolvedSubmit(dispatched: false, releasePolicy: policy)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let (submitted, released) = try await Self.submitThenRelease(run)

        let submit = try #require(submitted.first)
        #expect(submitted.map(\.milestone) == [.submittedForReview])
        #expect(submit.followUp.permission == .reportOnly && submit.followUp.reason == "submitted_outside_pellar")
        #expect(submit.releaseAuthority == nil && submit.appleTimestamp == "2026-08-08T00:00:00Z")

        #expect(released.map(\.milestone) == [.submittedForReview, .released])
        let release = try #require(released.last)
        #expect(release.releaseAuthority == "outside_pellar")
        #expect(release.followUp.permission == .reportOnly && release.followUp.reason == "released_outside_pellar")
        #expect(try Self.tasks(run) == released)
    }

    @Test func ownerApprovalTakesBackOnlyTheNamedMilestone() async throws {
        let run = try await Web.unresolvedSubmit(dispatched: false, releasePolicy: .automaticAfterApproval)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let (_, released) = try await Self.submitThenRelease(run)

        let approved = ReleaseAgentTasks.approvedByOwner(released, milestones: [.released])
        #expect(approved.first == released.first)
        let release = try #require(approved.last)
        #expect(release.followUp.permission == .act && release.followUp.reason == "owner_approved")
        #expect(release.releaseAuthority == "outside_pellar")
        #expect(release.followUp.tagPolicy && release.eventSequence == released.last?.eventSequence)
        // Approval is not stored: the next derivation reports the milestone again.
        #expect(try Self.tasks(run) == released)
    }

    @Test func approvalNeverWidensAProjectsOwnReportOnlyChoice() async throws {
        let run = try await Web.unresolvedSubmit(dispatched: true)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let (submitted, _) = try await Self.submitThenRelease(run)
        let strict = ReleaseProjectBinding(
            project: "sample", repository: Self.binding.repository, rulesFile: "AGENTS.md",
            followUp: ReleaseFollowUpPolicy(), tagPolicyDeclared: true)
        let own = ReleaseAgentTasks.derive(plan: run.plan, journal: try run.store.load(boundTo: run.plan), binding: strict)
        #expect(own.first?.followUp.reason == "project_policy" && own.first?.followUp.permission == .reportOnly)
        #expect(ReleaseAgentTasks.approvedByOwner(own, milestones: [.submittedForReview]) == own)
        #expect(submitted.first?.followUp.reason == "project_policy")
    }

    /// An open submit attempt's PATCH is the likely source, so the run stays Pellar's.
    @Test func unattributedSubmissionKeepsPellarAuthority() async throws {
        let run = try await Web.unresolvedSubmit(dispatched: true, releasePolicy: .automaticAfterApproval)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let (submitted, released) = try await Self.submitThenRelease(run)
        #expect(submitted.first?.followUp.reason == "project_policy" && submitted.first?.followUp.permission == .act)
        #expect(released.last?.releaseAuthority == "pellar_automatic_after_approval")
        #expect(released.last?.followUp.permission == .act)
    }

    /// With a grant, a submission Pellar never sent is still the owner's; a
    /// completed review is named so only with manual approval evidence.
    @Test(arguments: [ReleasePlan.AppStoreIntent.ReleasePolicy.manual, .automaticAfterApproval])
    func grantedReconcileOfACompletedReview(policy: ReleasePlan.AppStoreIntent.ReleasePolicy) async throws {
        let run = try await Web.unresolvedSubmit(dispatched: false, releasePolicy: policy)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let granted = try #require(run.granted)
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        await run.client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await run.client.setVersion(try run.version(policy == .manual ? "PENDING_DEVELOPER_RELEASE" : "READY_FOR_DISTRIBUTION"))
        _ = try await run.engine(granted.adapter, authorizer: granted.authorizer).reconcile()
        let submit = try #require(try run.events("submit-app-store-review").last { $0.kind == .stepSucceeded })
        #expect(submit.evidence["review_submission_origin"] == (policy == .manual ? "outside_pellar" : nil))
        // No submit write was ever started, which the journal itself proves.
        let tasks = try Self.tasks(run)
        #expect(tasks.first?.followUp.reason == "submitted_outside_pellar")
        if policy == .automaticAfterApproval {
            #expect(tasks.last?.releaseAuthority == "outside_pellar" && tasks.last?.followUp.permission == .reportOnly)
        }
    }

    /// Apple refused Pellar's submit with a 429, closing that attempt; the owner
    /// then submitted in App Store Connect and Apple released automatically.
    @Test func closedPellarAttemptLeavesAWebSubmissionOutside() async throws {
        let run = try await Web.unresolvedSubmit(dispatched: false, releasePolicy: .automaticAfterApproval)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let granted = try #require(run.granted)
        await run.client.setSubmitError(OpsError(code: .rateLimited, message: "rate limit",
            details: ["httpStatus": .int(429), "retryAfterSeconds": .int(60)]))
        _ = try await run.engine(granted.adapter, authorizer: granted.authorizer).resume()
        let attempt = try run.events("submit-app-store-review")
        let started = try #require(attempt.last { $0.kind == .applyStarted })
        #expect(attempt.contains { $0.kind == .stepWaiting && $0.attemptID == started.attemptID })
        await run.client.setSubmitError(nil)
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        await run.client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await run.client.setVersion(try run.version("READY_FOR_DISTRIBUTION"))
        _ = try await run.engine(granted.adapter, authorizer: granted.authorizer).reconcile()
        let submit = try #require(try run.events("submit-app-store-review").last { $0.kind == .stepSucceeded })
        #expect(submit.evidence["review_submission_origin"] == nil)
        let tasks = try Self.tasks(run)
        #expect(tasks.first?.followUp.reason == "submitted_outside_pellar" && tasks.first?.followUp.permission == .reportOnly)
        #expect(tasks.last?.releaseAuthority == "outside_pellar" && tasks.last?.followUp.permission == .reportOnly)
    }

    @Test func manualReleaseOnWebCompletesWithoutAReleaseGrant() async throws {
        let run = try await Web.unresolvedSubmit(dispatched: false)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let writes = await run.client.writeCount()
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        await run.client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await run.client.setVersion(try run.version("PENDING_DEVELOPER_RELEASE"))
        #expect(try await run.reconcileWithoutGrant().currentStepID == "request-app-store-release")
        await run.client.setVersion(try run.version("READY_FOR_DISTRIBUTION"))
        for _ in 0..<2 {
            #expect(try await run.reconcileWithoutGrant().status == .completed)
            let release = try #require(try Self.tasks(run).last)
            #expect(release.releaseAuthority == "outside_pellar")
            #expect(release.followUp.reason == "released_outside_pellar")
            #expect(release.followUp.permission == .reportOnly)
        }
        let events = try run.events("request-app-store-release")
        #expect(events.allSatisfy { $0.kind != .applyStarted })
        let seal = try #require(events.first { $0.kind == .stepSucceeded })
        #expect(seal.evidence["release_request_correlation"] == "already_released")
        #expect(seal.evidence["authorization_id"] == .null)
        #expect(await run.client.writeCount() == writes)
    }

    @Test func firstObservationOfEachResubmissionSuppliesTheMilestone() async throws {
        let run = try await Web.unresolvedSubmit(dispatched: true)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let writes = await run.client.writeCount()
        let now = AppStoreFixtures.now.addingTimeInterval(180)
        func observe(_ date: String, approved: Bool = false) async throws -> ReleaseAgentTask {
            await run.client.setSubmissions([try AppStoreFixtures.submission(
                state: approved ? "COMPLETE" : "WAITING_FOR_REVIEW", submittedDate: date)])
            await run.client.setItems([try AppStoreFixtures.item(state: approved ? "APPROVED" : "READY_FOR_REVIEW")])
            await run.client.setVersion(try run.version(approved ? "PENDING_DEVELOPER_RELEASE" : "WAITING_FOR_REVIEW"))
            let engine = try run.engine(AppStoreReleaseAdapter(client: run.client, now: { now }))
            let result = try await engine.reconcile()
            try #require(result.currentStepID == (approved ? "request-app-store-release" : "monitor-app-store-review"))
            return try #require(try Self.tasks(run).first { $0.milestone == .submittedForReview })
        }
        let original = try await observe("2026-08-08T00:00:00Z")
        let first = try await observe("2026-08-08T00:01:00Z")
        #expect(first.eventSequence > original.eventSequence)
        #expect(first.followUp.reason == "submitted_outside_pellar")
        #expect(try await observe("2026-08-08T00:01:00Z") == first)
        #expect(try await observe("2026-08-08T08:01:00.000+08:00") == first)
        let next = try await observe("2026-08-08T00:02:00Z")
        #expect(next.eventSequence > first.eventSequence)
        #expect(next.appleTimestamp == "2026-08-08T00:02:00Z")
        #expect(try await observe("2026-08-08T00:02:00Z", approved: true) == next)
        #expect(await run.client.writeCount() == writes)
    }

    @Test(arguments: [ReleasePlan.AppStoreIntent.ReleasePolicy.manual, .automaticAfterApproval])
    func sameReviewResubmittedOnWeb(policy: ReleasePlan.AppStoreIntent.ReleasePolicy) async throws {
        let run = try await Web.unresolvedSubmit(dispatched: true, releasePolicy: policy)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let writes = await run.client.writeCount()
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "IN_REVIEW")])
        await run.client.setVersion(try run.version("IN_REVIEW"))
        #expect(try await run.reconcileWithoutGrant().status == .waiting)
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "UNRESOLVED_ISSUES")])
        await run.client.setItems([try AppStoreFixtures.item(state: "REJECTED")])
        let blocked = try await run.reconcileWithoutGrant()
        #expect(blocked.status == .unknown)
        #expect(blocked.currentStepID == "cancel-blocking-review-submission")
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        let rejected = try await run.reconcileWithoutGrant()
        #expect(rejected.status == .unknown)
        #expect(rejected.currentStepID == "monitor-app-store-review")
        #expect(try run.events("monitor-app-store-review").allSatisfy { $0.kind != .stepFailed })
        let later = "2026-08-08T00:01:00Z"
        let now = AppStoreFixtures.now.addingTimeInterval(120)
        let engine = try run.engine(AppStoreReleaseAdapter(client: run.client, now: { now }))
        await run.client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        await run.client.setVersion(try run.version("WAITING_FOR_REVIEW"))
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "WAITING_FOR_REVIEW", submittedDate: later)])
        #expect(try await engine.reconcile().status == .waiting)
        #expect(try Self.tasks(run).first?.followUp.reason == "submitted_outside_pellar")
        await run.client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await run.client.setVersion(try run.version(policy == .manual ? "PENDING_DEVELOPER_RELEASE" : "READY_FOR_DISTRIBUTION"))
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        #expect(try await engine.reconcile().status == .unknown)
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE", submittedDate: later)])
        await run.client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        #expect(try await engine.reconcile().status == .unknown)
        await run.client.setItems([try Web.item(id: "different", version: "version-1")])
        #expect(try await engine.reconcile().status == .unknown)
        await run.client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        let result = try await engine.reconcile()
        let tasks = try Self.tasks(run)
        #expect(tasks.first?.followUp.reason == "submitted_outside_pellar")
        #expect(tasks.first?.appleTimestamp == later)
        if policy == .manual {
            #expect(result.currentStepID == "request-app-store-release")
            func resume(id: String, authorizedAt: String) async throws {
                let grant = AppStoreReleaseAuthorization(
                    authorizationID: id, planHash: run.plan.planHash, appStoreVersionID: "version-1",
                    buildUploadID: "upload-1", buildID: "build-1", reviewSubmissionID: "review-1",
                    releasePolicyHash: try CanonicalJSON.sha256(of: run.plan.appStore), releaseSideEffectsAcknowledged: true,
                    authorizedAt: authorizedAt, expiresAt: "2026-08-09T00:00:00Z")
                _ = try await run.engine(AppStoreReleaseAdapter(client: run.client, releaseAuthorization: grant, now: { now })).resume()
            }
            try await resume(id: "old", authorizedAt: "2026-08-08T00:00:00Z")
            #expect(await run.client.writeCount() == writes)
            await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
            #expect(try await engine.reconcile().status == .unknown)
            await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE", submittedDate: later)])
            try await resume(id: "fresh", authorizedAt: "2026-08-08T00:02:00Z")
            #expect(await run.client.writeCount() == writes + 1)
            let release = try #require(try run.events("request-app-store-release").first { $0.kind == .stepSucceeded })
            #expect(release.evidence["authorization_id"] == "fresh")
        } else {
            #expect(result.status == .completed)
            #expect(tasks.last?.releaseAuthority == "outside_pellar")
            #expect(await run.client.writeCount() == writes)
        }
    }

    /// Better 1.10.1: submitted on the web, then released by Pellar under its own grant.
    @Test func pellarReleaseAfterAWebSubmissionIsPellars() async throws {
        let run = try await Web.unresolvedSubmit(dispatched: false)
        defer { try? FileManager.default.removeItem(at: run.root) }
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        await run.client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await run.client.setVersion(try run.version("PENDING_DEVELOPER_RELEASE"))
        #expect(try await run.reconcileWithoutGrant().currentStepID == "request-app-store-release")
        let releaseAuth = AppStoreReleaseAuthorization(
            authorizationID: "release-auth", planHash: run.plan.planHash,
            appStoreVersionID: "version-1", buildUploadID: "upload-1", buildID: "build-1",
            reviewSubmissionID: "review-1", releasePolicyHash: try CanonicalJSON.sha256(of: run.plan.appStore),
            releaseSideEffectsAcknowledged: true,
            authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-09T00:00:00Z")
        _ = try await run.engine(AppStoreReleaseAdapter(
            client: run.client, releaseAuthorization: releaseAuth, now: { AppStoreFixtures.now })).resume()
        #expect(try run.events("request-app-store-release").contains { $0.kind == .stepSucceeded })
        await run.client.setVersion(try run.version("READY_FOR_DISTRIBUTION"))
        _ = try await run.reconcileWithoutGrant()
        let tasks = try Self.tasks(run)
        #expect(tasks.map(\.milestone) == [.submittedForReview, .released])
        #expect(tasks.first?.followUp.permission == .reportOnly && tasks.first?.followUp.reason == "submitted_outside_pellar")
        #expect(tasks.last?.releaseAuthority == "pellar_release_grant" && tasks.last?.followUp.permission == .act)
    }

    @Test func automaticReleaseAfterPellarSubmitStaysPellars() async throws {
        let plan = try AppStoreFixtures.plan(releasePolicy: .automaticAfterApproval)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-auto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(releaseType: "AFTER_APPROVAL"))
        let run = Web.Run(plan: plan, store: store, client: client, root: root)
        _ = try await run.reconcileWithoutGrant()
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: try AppStoreSubmissionRegressionTests.submissionGrant(store, plan: plan, id: "submit-auto"),
            plan: plan, journalEvents: try store.load(boundTo: plan).events, now: { AppStoreFixtures.now })
        _ = try await run.engine(AppStoreReleaseAdapter(
            client: client, submissionAuthorization: try #require(bundle.appStoreSubmissionAuthorization), now: { AppStoreFixtures.now }
        ), authorizer: bundle).resume()
        let submit = try #require(try run.events("submit-app-store-review").last { $0.kind == .stepSucceeded })
        #expect(submit.evidence["review_submission_origin"] == nil)
        await client.setSubmissions([try AppStoreFixtures.submission()])
        await client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await client.setVersion(try run.version("READY_FOR_DISTRIBUTION"))
        _ = try await run.reconcileWithoutGrant()
        let tasks = try Self.tasks(run)
        #expect(tasks.first?.followUp.reason == "project_policy")
        #expect(tasks.last?.releaseAuthority == "pellar_automatic_after_approval" && tasks.last?.followUp.permission == .act)
    }
}
