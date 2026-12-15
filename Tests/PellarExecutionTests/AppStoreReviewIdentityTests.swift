import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("Review identity and release authority")
struct AppStoreReviewIdentityTests {
    typealias Web = AppStoreWebSubmissionReconcileTests

    enum Conflict: CaseIterable {
        case rejected, removed, unknown, staleDate, futureDate, malformedDate, differentPolicy, versionNotSubmitted
    }

    @Test(arguments: Conflict.allCases, [false, true])
    func contradictoryWebEvidenceCannotSeal(_ conflict: Conflict, withGrant: Bool) async throws {
        let run = try await Web.unresolvedSubmit(dispatched: false)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let state = switch conflict {
        case .rejected: "REJECTED"
        case .removed: "REMOVED"
        case .unknown: "UNRECOGNIZED"
        default: "READY_FOR_REVIEW"
        }
        let date = switch conflict {
        case .staleDate: "2026-08-07T23:59:59Z"
        case .futureDate: "2026-08-09T00:00:00Z"
        case .malformedDate: "invalid"
        default: "2026-08-08T00:00:00.438Z"
        }
        await run.client.setItems([try AppStoreFixtures.item(state: state)])
        await run.client.setVersion(try AppStoreFixtures.version(
            state: conflict == .versionNotSubmitted ? "READY_FOR_REVIEW" : "IN_REVIEW",
            releaseType: conflict == .differentPolicy ? "AFTER_APPROVAL" : "MANUAL"))
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "IN_REVIEW", submittedDate: date)])
        let auth = try AppStoreReleaseAdapterTests().submissionAuth(plan: run.plan)
        let adapter = AppStoreReleaseAdapter(
            client: run.client, submissionAuthorization: withGrant ? auth : nil, now: { AppStoreFixtures.now })
        let writes = await run.client.writeCount()
        let result = try await run.engine(adapter).reconcile()
        #expect(result.status == .unknown)
        #expect(result.currentStepID == "submit-app-store-review")
        #expect(try run.events("submit-app-store-review").allSatisfy { $0.kind != .stepSucceeded })
        #expect(try run.events("monitor-app-store-review").isEmpty)
        #expect(await run.client.writeCount() == writes)
    }

    @Test func futureSubmissionCannotPinTheReviewOrAuthorizeFollowUp() async throws {
        let run = try await Web.unresolvedSubmit(dispatched: true)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let writes = await run.client.writeCount()
        await run.client.setVersion(try run.version("WAITING_FOR_REVIEW"))
        await run.client.setSubmissions([try AppStoreFixtures.submission(
            state: "WAITING_FOR_REVIEW", submittedDate: "2026-08-09T00:00:00Z")])
        let stopped = try await run.reconcileWithoutGrant()
        #expect(stopped.status == .unknown)
        #expect(try WebSubmissionFollowUpTests.tasks(run).isEmpty)
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        await run.client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await run.client.setVersion(try run.version("PENDING_DEVELOPER_RELEASE"))
        #expect(try await run.reconcileWithoutGrant().currentStepID == "request-app-store-release")
        #expect(await run.client.writeCount() == writes)
    }

    @Test func policyDriftBeforeAndAfterRecoveryBlocksProgress() async throws {
        let run = try await Web.refusedItem()
        defer { try? FileManager.default.removeItem(at: run.root) }
        let writes = await run.client.writeCount()
        await run.client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        await run.client.setSubmissions([try AppStoreFixtures.submission(
            state: "IN_REVIEW", submittedDate: "2026-08-08T08:00:00.438+08:00")])
        let automatic = try AppStoreFixtures.version(state: "IN_REVIEW", releaseType: "AFTER_APPROVAL")
        await run.client.setVersion(automatic)
        let first = try await run.reconcileWithoutGrant()
        #expect(first.status == .unknown)
        #expect(first.currentStepID == "add-app-store-review-submission-item")
        #expect(try run.events("submit-app-store-review").isEmpty)
        await run.client.setVersion(try AppStoreFixtures.version(state: "IN_REVIEW"))
        #expect(try await run.reconcileWithoutGrant().status == .waiting)
        await run.client.setVersion(automatic)
        let second = try await run.reconcileWithoutGrant()
        #expect(second.status == .unknown)
        #expect(second.currentStepID == "monitor-app-store-review")
        await run.client.setVersion(try AppStoreFixtures.version(state: "IN_REVIEW"))
        await run.client.setSubmissions([try AppStoreFixtures.submission(
            state: "IN_REVIEW", submittedDate: "2026-08-08T00:00:00.438Z")])
        #expect(try await run.reconcileWithoutGrant().status == .waiting)
        await run.client.setSubmissions([try AppStoreFixtures.submission(
            state: "IN_REVIEW", submittedDate: "2026-08-09T00:00:00.438Z")])
        #expect(try await run.reconcileWithoutGrant().status == .unknown)
        #expect(await run.client.writeCount() == writes)
    }

    @Test(arguments: [false, true])
    func replacementItemCannotAuthorizeRelease(approvedBeforeChange: Bool) async throws {
        let run = try await Web.refusedItem()
        defer { try? FileManager.default.removeItem(at: run.root) }
        let writes = await run.client.writeCount()
        await run.client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        await run.client.setVersion(try AppStoreFixtures.version(state: "IN_REVIEW"))
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "IN_REVIEW")])
        #expect(try await run.reconcileWithoutGrant().status == .waiting)
        await run.client.setVersion(try AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"))
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        if approvedBeforeChange {
            await run.client.setItems([try AppStoreFixtures.item()])
            #expect(try await run.reconcileWithoutGrant().currentStepID == "request-app-store-release")
        }
        let other = try AppStoreFixtures.resource(
            ASCReviewSubmissionItemResource.self,
            #"{"data":{"type":"reviewSubmissionItems","id":"item-2","attributes":{"state":"APPROVED"},"relationships":{"appStoreVersion":{"data":{"type":"appStoreVersions","id":"version-1"}}}}}"#)
        await run.client.setItems([other])
        let result = try await run.reconcileWithoutGrant()
        #expect(result.status == .unknown)
        #expect(await run.client.writeCount() == writes)
        #expect(try run.events("request-app-store-release").allSatisfy { $0.kind != .applyStarted })
        if !approvedBeforeChange {
            #expect(try run.events("monitor-app-store-review").allSatisfy { $0.kind != .stepSucceeded })
        }
    }

    @Test(arguments: [false, true])
    func openItemAttemptCannotAdoptAnotherItem(resolveTimedOut: Bool) async throws {
        let run = try await Web.refusedItem()
        defer { try? FileManager.default.removeItem(at: run.root) }
        let previous = try run.store.load(boundTo: run.plan).events.filter { $0.kind == .stepSucceeded }
            .compactMap { e in e.stepID.map { ($0, e.evidence) } }
        let itemStep = try #require(
            run.plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        await run.client.setItems([try Web.item(id: "item-2", version: "version-1")])
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "IN_REVIEW")])
        await run.client.setVersion(try AppStoreFixtures.version(state: "IN_REVIEW"))
        var evidence: [String: JSONValue] = ["attempt_id": "a1", "review_submission_id": "review-1"]
        if resolveTimedOut {
            evidence[ReleaseEvidenceKey.initialObservation] = .object([
                "review_submission_item_id": "item-1", "review_submission_item_state": "REJECTED",
            ])
        } else {
            evidence["review_submission_item_id"] = "item-1"
        }
        let result = try await AppStoreReleaseAdapter(client: run.client, now: { AppStoreFixtures.now })
            .observe(
                plan: run.plan, step: itemStep, artifactFingerprint: nil,
                context: .init(attemptID: "a1", attemptEvidence: evidence, sealed: .init(predecessors: previous)))
        #expect(result.state == .unknown)
    }

    @Test(arguments: [false, true])
    func grantDoesNotChangeTheOriginOfAPendingReview(dispatched: Bool) async throws {
        let run = try await Web.unresolvedSubmit(dispatched: dispatched, releasePolicy: .automaticAfterApproval)
        defer { try? FileManager.default.removeItem(at: run.root) }
        let granted = try #require(run.granted)
        let writes = await run.client.writeCount()
        await run.client.setVersion(try run.version("IN_REVIEW"))
        await run.client.setSubmissions([try AppStoreFixtures.submission(state: "IN_REVIEW")])
        let state = try await run.engine(granted.adapter, authorizer: granted.authorizer).reconcile()
        #expect(state.status == .waiting)
        let seal = try #require(try run.events("submit-app-store-review").last { $0.kind == .stepSucceeded })
        #expect(seal.evidence["review_submission_origin"] == (dispatched ? "unattributed" : "outside_pellar"))
        let task = try #require(try WebSubmissionFollowUpTests.tasks(run).first)
        #expect(task.followUp.permission == (dispatched ? .act : .reportOnly))
        #expect(await run.client.writeCount() == writes)
    }
}
