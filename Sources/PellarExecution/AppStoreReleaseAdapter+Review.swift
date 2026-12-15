import PellarASC
import PellarCore
import Foundation

extension AppStoreReleaseAdapter {
    /// Only `UNRESOLVED_ISSUES` blocks: it never resolves itself and keeps its
    /// item, so `POST /v1/reviewSubmissionItems` answers 409. A READY_FOR_REVIEW
    /// submission is adoptable, and one with Apple is not ours to clear.
    private static let blockingSubmissionStates: Set<String> = ["UNRESOLVED_ISSUES"]

    /// A submission other than this run's own that still holds this version.
    private func blockingReviewSubmission(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async throws -> ASCReviewSubmissionResource? {
        guard let versionID = runAppStoreVersionID(context: context) else { return nil }
        // "Ours" is the sealed submission or the authorized adoption; cancelling
        // a rejected one we resubmit would discard the item it reuses.
        let sealedOurs = try? predecessorIDs(context).submission
        let adopted = submissionAuthorization?.adoptReviewSubmissionID
        let ourIDs = Set([sealedOurs, adopted].compactMap { $0 })
        var blocker: ASCReviewSubmissionResource?
        for submission in try await client.listReviewSubmissions(appID: plan.app.id) {
            guard !ourIDs.contains(submission.id) else { continue }
            guard let platform = submission.attributes?.platform, let state = submission.attributes?.state,
                  ASCReviewSubmissionState(rawValue: state) != nil else {
                throw ReleasePlanValidationError(issues: ["Review submission state or platform is indeterminate."])
            }
            guard platform == plan.appStore.platform.rawValue, Self.blockingSubmissionStates.contains(state) else { continue }
            let items = try await client.listReviewSubmissionItems(submissionID: submission.id)
            let holds = items.contains {
                $0.relationships?.appStoreVersion?.data?.id == versionID
            }
            guard holds || !items.contains(where: { $0.relationships?.appStoreVersion?.data?.id == nil }) else {
                throw ReleasePlanValidationError(issues: ["A blocking review item has no readable version linkage."])
            }
            if holds {
                guard blocker == nil else {
                    throw ReleasePlanValidationError(issues: ["Multiple review submissions hold the same version."])
                }
                blocker = submission
            }
        }
        return blocker
    }

    func observeBlockingSubmission(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        guard let blocking = try await blockingReviewSubmission(plan: plan, context: context)
        else {
            if context.sealed.own["blocking_review_submission_observation"] == "canceled" {
                return .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
            }
            if context.attemptID != nil, context.attemptEvidence["blocking_review_submission_observation"] != "canceled" {
                guard case .object(let original)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
                      let id = string("blocking_review_submission_id", in: original),
                      let target = try await client.listReviewSubmissions(appID: plan.app.id).first(where: { $0.id == id }),
                      target.attributes?.platform == plan.appStore.platform.rawValue,
                      target.attributes?.state == ASCReviewSubmissionState.complete.rawValue else {
                    return reviewTransition(context: context, evidence: [:], repeatable: false,
                        check: "Read the original blocking review submission by ID and check its item linkage. A missing list row alone cannot confirm cancellation.")
                }
                return .init(state: .satisfied, confidence: .definitive, evidence: [
                    ReleaseEvidenceKey.appStoreVersionID: .string(runAppStoreVersionID(context: context) ?? ""),
                    "blocking_review_submission_id": .string(id), "blocking_review_submission_observation": "canceled"])
            }
            if context.attemptEvidence["blocking_review_submission_observation"] == "canceled" {
                return .init(state: .satisfied, confidence: .definitive, evidence: context.attemptEvidence.filter { !$0.key.hasPrefix("_ops_") })
            }
            return .init(state: .satisfied, confidence: .definitive, evidence: [
                ReleaseEvidenceKey.appStoreVersionID: .string(
                    runAppStoreVersionID(context: context) ?? ""
                ),
                // Explicit, so "nothing held this version" never looks like an
                // unrecorded cancellation.
                "blocking_review_submission_id": .string("none"),
                "blocking_review_submission_observation": .string("none_blocking"),
            ])
        }
        let observed: [String: JSONValue] = [
            "blocking_review_submission_id": .string(blocking.id),
            ReleaseEvidenceKey.appStoreVersionID: .string(runAppStoreVersionID(context: context) ?? "")]
        return reviewTransition(context: context, evidence: observed,
            repeatable: cancelAuthorization?.reviewSubmissionID == blocking.id,
            check: "Read the blocking submission and its exact version item with app-store-versions review-submissions.")
    }

    func cancelBlockingSubmission(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async -> ReleaseStepApplication {
        var writes = AuthoringWrites()
        do {
            guard let blocking = try await blockingReviewSubmission(plan: plan, context: context)
            else {
                return .init(
                    state: .unknown, evidence: [:],
                    message: "Nothing holds this version any more; there is nothing to cancel.",
                    recoverySuggestion: "Reconcile again; the step observes as satisfied when no submission blocks."
                )
            }
            guard let grant = cancelAuthorization, grant.reviewSubmissionID == blocking.id,
                  grant.appStoreVersionID == runAppStoreVersionID(context: context)
            else {
                return .init(
                    state: .unknown, evidence: [:],
                    message: "No authorization names review submission \(blocking.id).",
                    recoverySuggestion: "Confirm cancelling that exact submission, then resume."
                )
            }
            try grant.validate(now: now())
            writes.begin()
            let response = try await client.cancelReviewSubmission(id: blocking.id)
            writes.landed()
            guard response.id == blocking.id,
                  [ASCReviewSubmissionState.canceling.rawValue, ASCReviewSubmissionState.complete.rawValue].contains(response.attributes?.state ?? "") else {
                return .init(state: .unknown, recoverySuggestion: "Read the authorized review submission before another cancellation.")
            }
            // Cancellation is asynchronous, so success means the submission no
            // longer holds the version, not that the PATCH returned 200.
            let stillBlocking = try await blockingReviewSubmission(plan: plan, context: context)
            guard stillBlocking?.id != blocking.id else {
                return .init(
                    state: .unknown, evidence: [:],
                    message: "Review submission \(blocking.id) still holds this version after cancellation.",
                    recoverySuggestion: "App Store Connect cancels asynchronously; reconcile again in a moment."
                )
            }
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.appStoreVersionID: .string(runAppStoreVersionID(context: context) ?? ""),
                "blocking_review_submission_id": .string(blocking.id),
                "blocking_review_submission_observation": .string("canceled"),
            ], message: nil)
        } catch {
            return authoringFailure(
                error, operation: "cancelling the blocking review submission", writes: writes
            )
        }
    }

    private func validatedSubmissionAuth(
        plan: ReleasePlan,
        context: ReleaseObservationContext
    ) throws -> AppStoreSubmissionAuthorization {
        guard let auth = submissionAuthorization else {
            throw ReleasePlanValidationError(issues: ["independent App Store submission authorization is missing"])
        }
        try requireCurrentSubmissionGrant(auth, plan: plan, context: context)
        return auth
    }

    /// Reads before a write can outlast the grant, so each review write checks
    /// it again right before dispatch. A flow whose create landed in time may finish.
    private func requireCurrentSubmissionGrant(
        _ auth: AppStoreSubmissionAuthorization,
        plan: ReleasePlan,
        context: ReleaseObservationContext
    ) throws {
        try auth.validate(plan: plan, now: now(), requireCurrent: !flowStarted(auth, context: context))
    }

    /// Only the grant attached to the accepted create response can outlive its window.
    private static let createGrantHash = "review_submission_create_grant_sha256"

    private func flowStarted(_ auth: AppStoreSubmissionAuthorization, context: ReleaseObservationContext) throws -> Bool {
        let hash = JSONValue.string(try CanonicalJSON.sha256(of: auth))
        let create = context.sealed.from("create-app-store-review-submission")
        return (create[Self.createGrantHash] == hash && create["review_submission_correlation"] == "exact_201_response")
            || (context.lastApplicationAccepted && context.attemptEvidence[Self.createGrantHash] == hash)
    }

    private func validateSealedReadiness(
        _ auth: AppStoreSubmissionAuthorization,
        context: ReleaseObservationContext
    ) throws {
        let evidence = context.sealed.from("check-app-store-readiness")
        guard !evidence.isEmpty else {
            throw ReleasePlanValidationError(issues: ["journal-sealed App Store readiness evidence is missing"])
        }
        let snapshotHash = try auth.snapshot.canonicalHash()
        guard string("readiness_snapshot_hash", in: evidence) == snapshotHash,
              string(ReleaseEvidenceKey.appStoreVersionID, in: evidence) == auth.snapshot.appStoreVersionID,
              string(ReleaseEvidenceKey.buildUploadID, in: evidence) == auth.snapshot.buildUploadID,
              string(ReleaseEvidenceKey.remoteBuildID, in: evidence) == auth.snapshot.buildID,
              string("testflight_terminal_step_id", in: evidence) == auth.testFlightTerminalEvidence.sourceStepID,
              string("testflight_terminal_evidence_hash", in: evidence) == auth.testFlightTerminalEvidence.sealedEvidenceHash,
              evidence["readiness_blockers"] == .array([])
        else {
            throw ReleasePlanValidationError(issues: ["authorization does not match journal-sealed App Store readiness evidence"])
        }
        if let issue = ReadinessReseal.grantIssue(sealSHA256: auth.readinessSealSHA256, current: evidence) {
            throw ReleasePlanValidationError(issues: [issue])
        }
    }

    private func validateExact(_ exact: ExactAppStoreRelease, auth: AppStoreSubmissionAuthorization, plan: ReleasePlan, context: ReleaseObservationContext) async throws {
        if auth.snapshot.appSettingsHash != nil || !plan.appStore.listing.isEmpty {
            let settings = try await appStoreSettings(plan: plan, context: context)
            if let sealedHash = auth.snapshot.appSettingsHash, try settings.canonicalHash() != sealedHash {
                throw ReleasePlanValidationError(issues: [
                    "app listing or age rating settings changed after readiness confirmation; re-seal readiness and confirm again"
                ])
            }
        }
        // The sealed manifest pins display order, which the storefront hash
        // ignores. Seals without a manifest compare by hash alone.
        if case .object(let manifest)? = context.sealed.from("check-app-store-readiness")["storefront_manifest"],
           let sealedLocales = manifest["locales"],
           try await storefrontManifestLocales(versionID: exact.version.id) != sealedLocales
        {
            throw ReleasePlanValidationError(issues: [
                "the storefront changed after the readiness seal this authorization confirmed; re-seal readiness and confirm again"
            ])
        }
        let forwardStates: [ASCAppVersionState] = [
            .prepareForSubmission, .readyForReview, .waitingForReview, .inReview,
            .accepted, .pendingDeveloperRelease, .pendingAppleRelease,
            .processingForDistribution, .readyForDistribution,
            .rejected, .metadataRejected, .developerRejected, .invalidBinary,
        ]
        let allowedStates = Set(forwardStates.map(\.rawValue))
        let allowedState = allowedStates.contains(exact.state)
            && !(auth.snapshot.appStoreState == ASCAppVersionState.readyForReview.rawValue
                && exact.state == ASCAppVersionState.prepareForSubmission.rawValue)
        let currentStorefrontHash = try await storefrontEvidenceHash(plan: plan, versionID: exact.version.id)
        let currentPhasedState: String
        if plan.appStore.phasedRelease == .requireConfigured {
            currentPhasedState = try await client.getAppStoreVersionPhasedRelease(versionID: exact.version.id)?.attributes?.phasedReleaseState ?? "UNKNOWN"
        } else {
            guard try await !phasedReleaseExists(versionID: exact.version.id) else {
                throw ReleasePlanValidationError(issues: ["disabled phased-release authorization requires the ASC configuration to remain absent"])
            }
            currentPhasedState = "DISABLED_BY_PLAN"
        }
        let currentAppClipID = try await client.getAppClipDefaultExperienceID(versionID: exact.version.id)
        guard exact.version.id == auth.snapshot.appStoreVersionID,
              exact.build.id == auth.snapshot.buildID,
              exact.buildUploadID == auth.snapshot.buildUploadID,
              allowedState,
              exact.version.attributes?.releaseType == auth.snapshot.releaseType,
              exact.build.attributes?.usesNonExemptEncryption == auth.snapshot.usesNonExemptEncryption,
              currentPhasedState == auth.snapshot.phasedReleaseState,
              currentStorefrontHash == auth.snapshot.storefrontEvidenceHash,
              currentAppClipID == auth.snapshot.appClipDefaultExperienceID,
              try auth.snapshot.canonicalHash().isEmpty == false
        else { throw ReleasePlanValidationError(issues: ["authorization exact version/build/readiness binding mismatch"]) }
    }

    private func submissionEvidence(_ auth: AppStoreSubmissionAuthorization) throws -> [String: JSONValue] {
        [
            "authorization_id": .string(auth.authorizationID),
            "authorization_at": .string(auth.authorizedAt),
            "readiness_snapshot_hash": .string(try auth.snapshot.canonicalHash()),
            "testflight_terminal_step_id": .string(auth.testFlightTerminalEvidence.sourceStepID),
            "testflight_terminal_evidence_hash": .string(auth.testFlightTerminalEvidence.sealedEvidenceHash),
        ]
    }

    /// A once-only transition needs fresh stable witnesses beyond the poll window.
    /// An empty collection without a target-specific witness never permits creation.
    func reviewTransition(context: ReleaseObservationContext, evidence: [String: JSONValue],
                                  repeatable: Bool, check: String) -> ReleaseStepObservation {
        guard let attempt = context.attemptID else {
            return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence)
        }
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let timestamp = context.attemptStartedAt, let start = clock.date(from: timestamp) else {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence, recoverySuggestion: check)
        }
        let remaining = 60 - now().timeIntervalSince(start)
        if remaining > 0 {
            return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence, retryAfterSeconds: max(1, Int(ceil(min(remaining, 60)))), recoverySuggestion: check)
        }
        guard repeatable, context.attemptEvidence[ReleaseEvidenceKey.initialObservation] == .object(evidence) else {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence, recoverySuggestion: check)
        }
        return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence,
                     recoveryProof: .init(attemptID: attempt, evidence: evidence))
    }

    func observeSubmissionCreation(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        if string("review_submission_id", in: context.sealed.own)?.isEmpty == false {
            return .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
        }
        if submissionAuthorization == nil {
            let exact = try await exact(plan: plan, context: context)
            let candidates = try await client.listReviewSubmissions(appID: plan.app.id)
                .filter { $0.attributes?.platform == plan.appStore.platform.rawValue }
            guard Set(candidates.map(\.id)).count == candidates.count else {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    recoverySuggestion: "Resolve duplicate App Store review submission identities before authorization."
                )
            }
            var evidence = baseEvidence(exact, plan: plan)
            evidence["baseline_review_submission_ids"] = .array(
                candidates.map(\.id).sorted().map(JSONValue.string)
            )
            return .init(
                state: .notSatisfied,
                confidence: .definitive,
                evidence: evidence,
                message: "The exact review-submission baseline is ready for authorization."
            )
        }
        let auth = try validatedSubmissionAuth(plan: plan, context: context)
        let exact = try await exact(plan: plan, context: context)
        let submissions = try await client.listReviewSubmissions(appID: plan.app.id)
        let candidates = submissions.filter { $0.attributes?.platform == plan.appStore.platform.rawValue }
        try await validateExact(exact, auth: auth, plan: plan, context: context)
        let exactID: String?
        var correlation = "absent"
        if let returned = string("review_submission_id", in: context.attemptEvidence), candidates.contains(where: { $0.id == returned }) {
            exactID = returned; correlation = "exact_201_response"
        } else if let adopted = auth.adoptReviewSubmissionID, candidates.contains(where: { $0.id == adopted }), auth.baselineReviewSubmissionIDs.contains(adopted) {
            exactID = adopted; correlation = "explicit_authorized_adoption"
        } else if context.attemptID != nil {
            exactID = nil
            correlation = "unconfirmed_after_durable_attempt"
        } else { exactID = nil }
        var evidence = baseEvidence(exact, plan: plan).merging(try submissionEvidence(auth)) { _, new in new }
        evidence["review_submission_correlation"] = .string(correlation)
        if correlation == "exact_201_response" {
            evidence[Self.createGrantHash] = context.attemptEvidence[Self.createGrantHash]
        }
        if let exactID, let submission = candidates.first(where: { $0.id == exactID }) {
            evidence["review_submission_id"] = .string(exactID)
            evidence["review_submission_state"] = submission.attributes?.state.map(JSONValue.string) ?? .null
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        if context.attemptID != nil {
            let possible = candidates.map(\.id).filter { !auth.baselineReviewSubmissionIDs.contains($0) }.sorted()
            evidence["candidate_review_submission_ids"] = .array(possible.map(JSONValue.string))
            if !possible.isEmpty {
                return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                    recoverySuggestion: "Inspect the candidate review submission IDs and original create response. A new draft alone cannot identify its creator.")
            }
            return reviewTransition(context: context, evidence: evidence, repeatable: false,
                check: "Use app-store-versions review-submissions for this app/platform. Correlate the response ID or an explicitly authorized adoption with its baseline; an empty list cannot rule out a pending POST.")
        }
        guard candidates.map(\.id).sorted() == auth.baselineReviewSubmissionIDs else {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence, recoverySuggestion: "Authorize explicit adoption or refresh the baseline review submission ID set.")
        }
        return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence)
    }

    func createSubmission(plan: ReleasePlan, attemptID: String, context: ReleaseObservationContext) async -> ReleaseStepApplication {
        let auth: AppStoreSubmissionAuthorization
        let exact: ExactAppStoreRelease
        let grantHash: String
        do {
            auth = try validatedSubmissionAuth(plan: plan, context: context)
            try validateSealedReadiness(auth, context: context)
            exact = try await self.exact(plan: plan, context: context)
            try await validateExact(exact, auth: auth, plan: plan, context: context)
            // Apply refuses state drift before writing, as observe reports it.
            guard exact.state == auth.snapshot.appStoreState else {
                return .init(
                    state: .abortedBeforeWrite,
                    message: "AppStoreVersion is \(exact.state), not the authorized \(auth.snapshot.appStoreState); review submission create was not sent.",
                    recoverySuggestion: "Reconcile to observe the current version state, then obtain a fresh submission authorization for it."
                )
            }
            let current = try await client.listReviewSubmissions(appID: plan.app.id).filter { $0.attributes?.platform == plan.appStore.platform.rawValue }.map(\.id).sorted()
            guard current == auth.baselineReviewSubmissionIDs else {
                return .init(
                    state: .abortedBeforeWrite,
                    message: "Review submission baseline changed; create was not sent.",
                    recoverySuggestion: "Authorize explicit adoption or refresh the baseline review submission ID set, then resume."
                )
            }
            grantHash = try CanonicalJSON.sha256(of: auth)
            try auth.validate(plan: plan, now: now())
        } catch { return preflightFailure(error, operation: "Review submission create") }
        do {
            let value = try await client.createReviewSubmission(appID: plan.app.id, platform: plan.appStore.platform.rawValue)
            var evidence = baseEvidence(exact, plan: plan).merging(try submissionEvidence(auth)) { _, new in new }
            evidence[Self.createGrantHash] = .string(grantHash)
            evidence.merge([ReleaseEvidenceKey.attemptID: .string(attemptID), "review_submission_id": .string(value.id), "review_submission_state": value.attributes?.state.map(JSONValue.string) ?? .null]) { _, new in new }
            return .init(state: .accepted, evidence: evidence)
        } catch {
            return writeFailure(
                error,
                ambiguousMessage: "Review submission create may have been accepted.",
                recovery: "Observe the baseline ID set and never automatically repeat the POST.",
                firstWrite: true
            )
        }
    }

    /// An attempt can supply a new ID but cannot replace a sealed one.
    func predecessorIDs(
        _ context: ReleaseObservationContext
    ) throws -> (submission: String, item: String?) {
        func resolve(_ key: String) throws -> String? {
            let attempted = string(key, in: context.attemptEvidence)
            let sealed = context.sealed.nearest(key)?[key]
            // A timed-out resolve had a target before the PATCH, even if no response ID arrived.
            var initial: String?
            if case .object(let baseline)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
               baseline["review_submission_item_state"] == "REJECTED" {
                initial = string(key, in: baseline)
            }
            let identities = Set([sealed, attempted, initial].compactMap { $0 })
            guard identities.count <= 1 else {
                throw ReleasePlanValidationError(issues: ["attempt \(key) differs from the sealed review identity"])
            }
            return identities.first
        }
        guard let submission = try resolve("review_submission_id") else {
            throw ReleasePlanValidationError(issues: [
                "review submission ID is missing from trusted predecessor evidence"
            ])
        }
        return (submission, try resolve("review_submission_item_id"))
    }

    private func notFutureReviewDate(_ raw: String?) -> Bool {
        guard let raw, let date = GrantWindow.timestamp(raw) else { return false }
        return floor(date.timeIntervalSince1970) <= floor(now().timeIntervalSince1970)
    }

    /// A resubmission can reuse both IDs. Keep following the review we observed.
    func matchesSubmittedDate(_ value: String?, context: ReleaseObservationContext) -> Bool {
        guard let previous = context.sealed.nearestTuple(["review_submission_id", "submitted_date"])?["submitted_date"]
        else { return true }
        guard let value, let submitted = GrantWindow.timestamp(value),
              let sealed = GrantWindow.timestamp(previous) else { return false }
        return submitted == sealed
    }

    func observeItem(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        if string("review_submission_item_id", in: context.sealed.own)?.isEmpty == false {
            return .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
        }
        if let observed = try await itemSubmittedOutsideRun(plan: plan, context: context) {
            return observed
        }
        let auth = try validatedSubmissionAuth(plan: plan, context: context)
        let exact = try await exact(plan: plan, context: context)
        let ids = try predecessorIDs(context)
        let allItems = try await client.listReviewSubmissionItems(submissionID: ids.submission)
        let items = allItems.filter { $0.relationships?.appStoreVersion?.data?.id == exact.version.id }
        var evidence = baseEvidence(exact, plan: plan).merging(try submissionEvidence(auth)) { _, new in new }
        evidence["review_submission_id"] = .string(ids.submission)
        // An item with an unreadable version may be ours; treating it as absent
        // would create a duplicate and fail with 409.
        if items.isEmpty, allItems.contains(where: { $0.relationships?.appStoreVersion?.data?.id == nil }) {
            return .init(
                state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: "This review submission carries items whose AppStoreVersion linkage App Store Connect did not return; resolve which version they belong to before creating another."
            )
        }
        guard items.count <= 1 else { return .init(state: .unknown, confidence: .unknown, evidence: evidence, recoverySuggestion: "Resolve duplicate review submission items for the exact AppStoreVersion.") }
        // Only an invalid binary is terminal here. A rejected version before our
        // item exists is the previous review's verdict, and a resubmission
        // starts from it.
        if exact.state == ASCAppVersionState.invalidBinary.rawValue {
            return .init(
                state: .failed, confidence: .definitive, evidence: evidence,
                message: "AppStoreVersion binary is invalid; resubmitting it cannot succeed."
            )
        }
        guard let item = items.first else {
            return reviewTransition(context: context, evidence: evidence, repeatable: false,
                check: "Read all items on the sealed submission with app-store-versions review-submissions. An empty item list cannot exclude an in-flight creation.")
        }
        guard ids.item == nil || ids.item == item.id else {
            return .init(state: .unknown, confidence: .unknown,
                recoverySuggestion: "Verify the review item from the original write attempt before proceeding.")
        }
        evidence["review_submission_item_id"] = .string(item.id)
        evidence["review_submission_item_state"] = item.attributes?.state.map(JSONValue.string) ?? .null
        // A rejected item is the previous review's verdict; on a resubmission it
        // stays and `PATCH submitted` asks for another look.
        if item.attributes?.state == ASCReviewSubmissionItemState.removed.rawValue {
            return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence)
        }
        try await validateExact(exact, auth: auth, plan: plan, context: context)
        // Apply resolves a rejected item back to READY_FOR_REVIEW.
        if item.attributes?.state == ASCReviewSubmissionItemState.rejected.rawValue {
            return reviewTransition(context: context, evidence: evidence, repeatable: true,
                check: "Read the sealed version and rejected item; only that same item may be resolved.")
        }
        guard item.attributes?.state == ASCReviewSubmissionItemState.readyForReview.rawValue,
              exact.state == ASCAppVersionState.readyForReview.rawValue
        else {
            guard item.attributes?.state == ASCReviewSubmissionItemState.readyForReview.rawValue,
                  ReleasePlan.preparableAppStoreVersionStates.contains(exact.state)
            else { return .init(state: .unknown, confidence: .unknown, evidence: evidence, recoverySuggestion: "Inspect non-transitional item/version state before submission.") }
            return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence, retryAfterSeconds: 30)
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
    }

    /// A completed review can be the first observation after a refused item.
    /// Only the run's own draft can supply the missing item and submission.
    private func itemSubmittedOutsideRun(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation? {
        guard let ids = try? predecessorIDs(context) else { return nil }
        let submissionID = ids.submission
        let matches = try await client.listReviewSubmissions(appID: plan.app.id).filter { $0.id == submissionID }
        guard matches.count == 1, let submission = matches.first,
              submission.attributes?.platform == plan.appStore.platform.rawValue,
              let state = submission.attributes?.state,
              ReleasePlan.pendingReviewStates.contains(state) || state == ASCReviewSubmissionState.complete.rawValue
        else { return nil }
        let exact = try await exact(plan: plan, context: context)
        let items = try await client.listReviewSubmissionItems(submissionID: submissionID)
        guard items.count == 1, let item = items.first,
              ids.item == nil || ids.item == item.id,
              item.relationships?.appStoreVersion?.data?.id == exact.version.id
        else {
            let found = items.map { "\($0.id) → \($0.relationships?.appStoreVersion?.data?.id ?? "no version linkage")" }
            return .init(
                state: .unknown, confidence: .unknown,
                message: "Review submission \(submissionID) holds [\(found.joined(separator: ", "))]; expected \(ids.item ?? "exactly one item") for AppStoreVersion \(exact.version.id).",
                recoverySuggestion: "Check the sealed submission, its items and the version together with app-store-versions review-submissions."
            )
        }
        return observedWebReview(exact: exact, submission: submission, item: item, plan: plan, context: context, recordingItem: true)
    }

    /// The submission grant's binding as an earlier review step sealed it.
    func sealedGrantBinding(from seal: [String: JSONValue]) -> [String: JSONValue]? {
        var binding: [String: JSONValue] = [:]
        for key in ["authorization_id", "authorization_at", "readiness_snapshot_hash",
                    "testflight_terminal_step_id", "testflight_terminal_evidence_hash"] {
            guard let value = string(key, in: seal), !value.isEmpty else { return nil }
            binding[key] = .string(value)
        }
        return binding
    }

    private func reviewChangedBeforeWrite(_ context: ReleaseObservationContext) -> ReleaseStepApplication {
        // Closing an earlier ambiguous dispatch would erase its attribution.
        .init(state: context.isRecoveryDispatch || context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil ? .unknown : .abortedBeforeWrite,
              recoverySuggestion: "Reconcile the sealed submission, item and version. No new review write was sent.")
    }

    func createItem(plan: ReleasePlan, attemptID: String, context: ReleaseObservationContext) async -> ReleaseStepApplication {
        let auth: AppStoreSubmissionAuthorization
        let exact: ExactAppStoreRelease
        let submissionID: String
        // The rejected-item resolve is a write; once sent, failures are no
        // longer preflight.
        var resolveSent = false
        var resolveLanded = false
        do {
            auth = try validatedSubmissionAuth(plan: plan, context: context)
            try validateSealedReadiness(auth, context: context)
            exact = try await self.exact(plan: plan, context: context)
            try await validateExact(exact, auth: auth, plan: plan, context: context)
            // On a resubmission the version still carries the previous rejection;
            // adding the item is what moves it.
            let submissions = try await client.listReviewSubmissions(appID: plan.app.id)
            guard let ids = try? predecessorIDs(context),
                  let submission = submissions.first(where: {
                    $0.id == ids.submission
                        && $0.attributes?.platform == plan.appStore.platform.rawValue
                  }),
                  [ASCReviewSubmissionState.readyForReview.rawValue,
                   ASCReviewSubmissionState.unresolvedIssues.rawValue]
                    .contains(submission.attributes?.state ?? "")
            else {
                return reviewChangedBeforeWrite(context)
            }
            // Separate from the cancellation rule: an active submission may hold
            // the version without being cancellable, and no item write may go
            // to another submission while it does.
            let holdingStates: Set<String> = ["READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "UNRESOLVED_ISSUES"]
            var occupants: [String] = []
            for other in submissions where other.id != submission.id {
                guard let platform = other.attributes?.platform, let state = other.attributes?.state,
                      ASCReviewSubmissionState(rawValue: state) != nil else {
                    return .init(state: .abortedBeforeWrite, recoverySuggestion: "Read the other submission's platform and state before adding the item.")
                }
                guard platform == plan.appStore.platform.rawValue, holdingStates.contains(state) else { continue }
                let items = try await client.listReviewSubmissionItems(submissionID: other.id)
                guard items.allSatisfy({ item in
                    guard let state = item.attributes?.state,
                          ASCReviewSubmissionItemState(rawValue: state) != nil,
                          let relationship = item.relationships?.appStoreVersion else { return false }
                    if relationship.hasExplicitNull { return true }
                    guard let version = relationship.data else { return false }
                    return version.type == "appStoreVersions" && !version.id.isEmpty
                }) else {
                    return .init(state: .abortedBeforeWrite, recoverySuggestion: "Read every active submission item's version linkage and state.")
                }
                if items.contains(where: { $0.relationships?.appStoreVersion?.data?.id == exact.version.id && $0.attributes?.state != ASCReviewSubmissionItemState.removed.rawValue }) {
                    occupants.append(other.id)
                }
            }
            if !occupants.isEmpty {
                let ids = Array(Set(occupants)).sorted()
                return .init(state: .abortedBeforeWrite, evidence: [
                    "occupying_review_submission_id": .string(ids[0]),
                    "occupying_review_submission_ids": .array(ids.map(JSONValue.string)),
                    ReleaseEvidenceKey.appStoreVersionID: .string(exact.version.id),
                ], recoverySuggestion: "Inspect the identified submissions and decide how to resolve the existing version linkage.")
            }
            guard ReleasePlan.preparableAppStoreVersionStates.contains(exact.state) else {
                return reviewChangedBeforeWrite(context)
            }
            // A second POST for the same version answers 409; resolving the
            // rejected item returns it to READY_FOR_REVIEW ("Update Review").
            let allItems = try await client.listReviewSubmissionItems(submissionID: submission.id)
            let existingItems = allItems.filter { $0.relationships?.appStoreVersion?.data?.id == exact.version.id }
            try requireCurrentSubmissionGrant(auth, plan: plan, context: context)
            guard ids.item == nil || existingItems.first?.id == ids.item else {
                return reviewChangedBeforeWrite(context)
            }
            guard existingItems.count <= 1, allItems.allSatisfy({ $0.relationships?.appStoreVersion?.data?.id != nil }) else {
                return reviewChangedBeforeWrite(context)
            }
            if let rejected = existingItems.first(where: {
                $0.attributes?.state == ASCReviewSubmissionItemState.rejected.rawValue
            }) {
                resolveSent = true
                _ = try await client.resolveReviewSubmissionItem(id: rejected.id)
                resolveLanded = true
                let readBack = try await client.listReviewSubmissionItems(
                    submissionID: submission.id
                ).first { $0.id == rejected.id }
                guard readBack?.attributes?.state
                    == ASCReviewSubmissionItemState.readyForReview.rawValue
                else {
                    return .init(
                        state: .unknown,
                        message: "Review item \(rejected.id) did not read back READY_FOR_REVIEW after resolving.",
                        recoverySuggestion: "Observe the exact item state before retrying; nothing was submitted."
                    )
                }
                return .init(state: .accepted, evidence: [
                    "review_submission_id": .string(submission.id),
                    "review_submission_item_id": .string(rejected.id),
                    "review_submission_item_resolution": .string("resolved_rejected_item"),
                ], message: nil)
            }
            submissionID = submission.id
            guard existingItems.allSatisfy({ $0.attributes?.state == ASCReviewSubmissionItemState.removed.rawValue }) else { return .init(state: .accepted, message: "Exact review submission item already exists.") }
        } catch {
            guard resolveSent else {
                return preflightFailure(error, operation: "Review submission item create")
            }
            guard !resolveLanded else {
                return .init(
                    state: .unknown,
                    evidence: (error as? OpsError).map { ASCErrorDiagnostics.evidence(for: $0) } ?? [:],
                    message: "App Store Connect accepted resolving the rejected review item, but reading it back failed (\(DurableErrorSummary.message(for: error)))",
                    recoverySuggestion: "Observe the exact item state before retrying; the resolve was accepted and must not be repeated blindly."
                )
            }
            return writeFailure(
                error,
                ambiguousMessage: "Resolving the rejected review item may or may not have been accepted by App Store Connect.",
                recovery: "Observe the exact item state before retrying; do not repeat the resolve blindly.",
                firstWrite: true
            )
        }
        do {
            let item = try await client.createReviewSubmissionItem(submissionID: submissionID, appStoreVersionID: exact.version.id)
            var evidence = baseEvidence(exact, plan: plan).merging(try submissionEvidence(auth)) { _, new in new }
            evidence.merge([ReleaseEvidenceKey.attemptID: .string(attemptID), "review_submission_id": .string(submissionID), "review_submission_item_id": .string(item.id), "review_submission_item_state": item.attributes?.state.map(JSONValue.string) ?? .null]) { _, new in new }
            return .init(state: .accepted, evidence: evidence)
        } catch {
            return writeFailure(
                error,
                ambiguousMessage: "Review submission item create may have been accepted.",
                recovery: "Observe exact submission items; never automatically repeat the POST.",
                firstWrite: true
            )
        }
    }

    func observeSubmit(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        // A sealed `submitted_date` from a previous, rejected submission does
        // not prove this run submitted.
        if string("review_submission_id", in: context.sealed.own)?.isEmpty == false,
           string("review_submission_item_id", in: context.sealed.own)?.isEmpty == false,
           string("submitted_date", in: context.sealed.own)?.isEmpty == false,
           string("review_submission_state", in: context.sealed.own)
               != ASCReviewSubmissionState.unresolvedIssues.rawValue
        {
            return .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
        }
        let exact = try await exact(plan: plan, context: context)
        let ids = try predecessorIDs(context)
        let submissions = try await client.listReviewSubmissions(appID: plan.app.id).filter { $0.id == ids.submission }
        guard submissions.count == 1, let submission = submissions.first,
              submission.attributes?.platform == plan.appStore.platform.rawValue else {
            return .init(state: .unknown, confidence: .unknown,
                message: "App Store Connect returned \(submissions.count) review submission(s) with the sealed ID \(ids.submission) on platform \(submissions.first?.attributes?.platform ?? "none"); expected one on \(plan.appStore.platform.rawValue).",
                recoverySuggestion: "Read the exact sealed review submission and its platform.")
        }
        let items = try await client.listReviewSubmissionItems(submissionID: ids.submission)
        guard items.count == 1, let item = items.first, item.id == ids.item,
              item.relationships?.appStoreVersion?.data?.id == exact.version.id else {
            let found = items.map { "\($0.id) → \($0.relationships?.appStoreVersion?.data?.id ?? "no version linkage")" }
            return .init(state: .unknown, confidence: .unknown,
                message: "Review submission \(ids.submission) holds [\(found.joined(separator: ", "))]; expected only the sealed item \(ids.item ?? "(none sealed)") → \(exact.version.id).",
                recoverySuggestion: "Read all items for the sealed submission. Its exact item and version must match the authorized scope.")
        }
        // Possessing a grant does not prove that Pellar submitted the draft.
        let state = submission.attributes?.state
        let submitted = ReleasePlan.pendingReviewStates.contains(state ?? "") || state == "COMPLETE" || state == "COMPLETING"
        // A completed automatic release still requires the full grant and readiness checks.
        let automaticApproval = plan.appStore.releasePolicy == .automaticAfterApproval && state == "COMPLETE"
            && ["ACCEPTED", "APPROVED"].contains(item.attributes?.state ?? "")
            && ["PENDING_APPLE_RELEASE", "PROCESSING_FOR_DISTRIBUTION", "READY_FOR_DISTRIBUTION"].contains(exact.state)
        if submissionAuthorization == nil || (submitted && !context.lastApplicationAccepted && !automaticApproval) {
            return observedWebReview(exact: exact, submission: submission, item: item, plan: plan, context: context, recordingItem: false)
        }
        let auth = try validatedSubmissionAuth(plan: plan, context: context)
        try await validateExact(exact, auth: auth, plan: plan, context: context)
        var evidence = baseEvidence(exact, plan: plan).merging(try submissionEvidence(auth)) { _, new in new }
        evidence.merge([
            "review_submission_id": .string(submission.id),
            "review_submission_item_id": .string(item.id),
            "review_submission_state": submission.attributes?.state.map(JSONValue.string) ?? .null,
            "review_submission_item_state": item.attributes?.state.map(JSONValue.string) ?? .null,
            "submitted_date": submission.attributes?.submittedDate.map(JSONValue.string) ?? .null,
        ]) { _, new in new }
        // A rejected submission keeps its old `submittedDate`; only the state
        // says whether this submission is with Apple.
        if let date = submission.attributes?.submittedDate, submitted, notFutureReviewDate(date),
           plan.isCurrentReviewDate(date, authorizedAt: auth.authorizedAt),
           matchesSubmittedDate(date, context: context) {
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        let ready = state == "READY_FOR_REVIEW" && submission.attributes?.submittedDate == nil
            && item.attributes?.state == "READY_FOR_REVIEW" && exact.state == "READY_FOR_REVIEW"
        let rejected = state == "UNRESOLVED_ISSUES" && item.attributes?.state == "READY_FOR_REVIEW"
        guard ready || rejected else {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: "Read the submission, item and version together; their states or submittedDate are inconsistent.")
        }
        return reviewTransition(context: context, evidence: evidence, repeatable: ready || rejected,
            check: "Read the submission, version and item together with app-store-versions review-submissions.")

    }

    /// Each step inherits the preceding seal's submission binding. A pending
    /// write could have landed, so only a step with no open attempt can claim
    /// the owner made the change outside Pellar.
    private func observedWebReview(
        exact: ExactAppStoreRelease, submission: ASCReviewSubmissionResource,
        item: ASCReviewSubmissionItemResource, plan: ReleasePlan, context: ReleaseObservationContext,
        recordingItem: Bool
    ) -> ReleaseStepObservation {
        let state = submission.attributes?.state ?? "missing"
        let itemState = item.attributes?.state ?? "missing"
        var evidence = baseEvidence(exact, plan: plan)
        evidence.merge([
            "review_submission_id": .string(submission.id),
            "review_submission_item_id": .string(item.id),
            "review_submission_state": .string(state),
            "review_submission_item_state": .string(itemState),
            "submitted_date": submission.attributes?.submittedDate.map(JSONValue.string) ?? .null,
        ]) { _, new in new }
        let predecessor: ReleasePlan.StepKind = recordingItem ? .createAppStoreReviewSubmission : .addAppStoreReviewSubmissionItem
        guard let step = plan.steps.first(where: { $0.kind == predecessor }),
              context.sealed.from(step.id)["review_submission_id"] == .string(submission.id),
              let binding = sealedGrantBinding(from: context.sealed.from(step.id)) else {
            return .init(
                state: .unknown, confidence: .unknown,
                message: "The preceding review step has no sealed submission authorization binding.",
                recoverySuggestion: "Inspect the preceding step's sealed evidence before recording this review."
            )
        }
        evidence.merge(binding) { _, new in new }
        guard !item.id.isEmpty, plan.matchesRecoveredReview(evidence), notFutureReviewDate(submission.attributes?.submittedDate),
              matchesSubmittedDate(submission.attributes?.submittedDate, context: context) else {
            let date = submission.attributes?.submittedDate.map { "dated \($0)" } ?? "with no submitted date"
            return .init(
                state: .unknown, confidence: .unknown,
                message: "Review submission \(submission.id) is \(state) \(date), item \(item.id) is \(itemState), AppStoreVersion \(exact.version.id) is \(exact.state). Release type \(exact.version.attributes?.releaseType ?? "missing"), expected \(plan.appStore.releasePolicy.ascReleaseType).",
                recoverySuggestion: "Verify the release policy and a submission dated between authorization and now. Confirm the item and version are in review or approved for manual release. Do not resubmit a completed review."
            )
        }
        let origin = recordingItem ? "review_submission_item_origin" : "review_submission_origin"
        if recordingItem || !context.lastApplicationAccepted {
            evidence[origin] = .string(context.attemptID == nil ? "outside_pellar" : "unattributed")
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
    }

    func submit(plan: ReleasePlan, attemptID: String, context: ReleaseObservationContext) async -> ReleaseStepApplication {
        let auth: AppStoreSubmissionAuthorization
        let exact: ExactAppStoreRelease
        let submissionID: String
        let item: ASCReviewSubmissionItemResource
        do {
            auth = try validatedSubmissionAuth(plan: plan, context: context)
            try validateSealedReadiness(auth, context: context)
            exact = try await self.exact(plan: plan, context: context)
            try await validateExact(exact, auth: auth, plan: plan, context: context)
            // On a resubmission the version still carries the previous rejection;
            // `PATCH submitted` moves it.
            guard ReleasePlan.preparableAppStoreVersionStates.contains(exact.state)
            else { return reviewChangedBeforeWrite(context) }
            let ids = try predecessorIDs(context)
            let submissions = try await client.listReviewSubmissions(appID: plan.app.id).filter { $0.id == ids.submission }
            guard submissions.count == 1, let current = submissions.first,
                  current.attributes?.platform == plan.appStore.platform.rawValue,
                  ["READY_FOR_REVIEW", "UNRESOLVED_ISSUES"].contains(current.attributes?.state ?? "") else {
                return reviewChangedBeforeWrite(context)
            }
            submissionID = ids.submission
            let items = try await client.listReviewSubmissionItems(submissionID: submissionID)
            guard items.count == 1, items[0].id == ids.item,
                  items[0].relationships?.appStoreVersion?.data?.id == exact.version.id,
                  items[0].attributes?.state == ASCReviewSubmissionItemState.readyForReview.rawValue else {
                return reviewChangedBeforeWrite(context)
            }
            try requireCurrentSubmissionGrant(auth, plan: plan, context: context)
            item = items[0]
        } catch { return preflightFailure(error, operation: "Review submission PATCH") }
        do {
            let value = try await client.submitReviewSubmission(id: submissionID)
            var evidence = baseEvidence(exact, plan: plan).merging(try submissionEvidence(auth)) { _, new in new }
            evidence.merge([ReleaseEvidenceKey.attemptID: .string(attemptID), "review_submission_id": .string(submissionID), "review_submission_item_id": .string(item.id), "review_submission_state": value.attributes?.state.map(JSONValue.string) ?? .null, "submitted_date": value.attributes?.submittedDate.map(JSONValue.string) ?? .null]) { _, new in new }
            return .init(state: .accepted, evidence: evidence)
        } catch {
            return writeFailure(
                error,
                ambiguousMessage: "Review submission PATCH may have been accepted.",
                recovery: "Resume to reconcile the sealed submission, item and version before another PATCH.",
                firstWrite: true
            )
        }
    }

    func observeReview(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        let exact = try await exact(plan: plan, context: context)
        let ids = try predecessorIDs(context)
        let submissions = try await client.listReviewSubmissions(appID: plan.app.id).filter { $0.id == ids.submission }
        guard submissions.count == 1, let submission = submissions.first,
              submission.attributes?.platform == plan.appStore.platform.rawValue,
              let submittedDate = submission.attributes?.submittedDate, !submittedDate.isEmpty,
              exact.version.attributes?.releaseType == plan.appStore.releasePolicy.ascReleaseType else {
            return .init(state: .unknown, confidence: .unknown,
                recoverySuggestion: "Verify the exact dated submission, platform and planned release type \(plan.appStore.releasePolicy.ascReleaseType).")
        }
        let items = try await client.listReviewSubmissionItems(submissionID: ids.submission)
        guard items.count == 1, let item = items.first, ids.item == nil || item.id == ids.item,
              item.relationships?.appStoreVersion?.data?.id == exact.version.id else {
            return .init(state: .unknown, confidence: .unknown,
                recoverySuggestion: "Verify the submission still has only the sealed review item and version.")
        }
        let submissionState = submission.attributes?.state
        let itemState = item.attributes?.state
        var evidence = baseEvidence(exact, plan: plan)
        evidence.merge([
            "review_submission_id": .string(submission.id), "review_submission_item_id": .string(item.id),
            "review_submission_state": submissionState.map(JSONValue.string) ?? .null,
            "review_submission_item_state": itemState.map(JSONValue.string) ?? .null,
            "submitted_date": .string(submittedDate), "review_approved_evidence": .string("pending"),
        ]) { _, new in new }
        let approvedVersionStates = ["PENDING_DEVELOPER_RELEASE", "PROCESSING_FOR_DISTRIBUTION", "PENDING_APPLE_RELEASE", "READY_FOR_DISTRIBUTION"]
        let approved = ["APPROVED", "ACCEPTED"].contains(itemState ?? "") && approvedVersionStates.contains(exact.state)
        if let pending = context.latestPendingReviewDate {
            guard let earliest = GrantWindow.timestamp(pending), let observed = GrantWindow.timestamp(submittedDate),
                  observed >= earliest else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "The review predates the last observed resubmission. Recheck the exact submission and item.")
            }
        }
        if let sealedDate = string("submitted_date", in: context.sealed.own) {
            guard let sealed = GrantWindow.timestamp(sealedDate), GrantWindow.timestamp(submittedDate) == sealed else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "The submitted date changed after approval. Verify the approved review before release.")
            }
        } else if !matchesSubmittedDate(submittedDate, context: context) {
            // The owner may resubmit the same item. Only the monitor may follow a later cycle.
            let pending = ReleasePlan.pendingReviewStates.contains(submissionState ?? "")
                && ReleasePlan.pendingReviewStates.contains(exact.state) && itemState == "READY_FOR_REVIEW"
            guard context.sealed.own.isEmpty, ids.item == item.id,
                  let previous = context.sealed.nearestTuple(["review_submission_id", "submitted_date"])?["submitted_date"],
                  let first = GrantWindow.timestamp(previous), let later = GrantWindow.timestamp(submittedDate),
                  later > first, notFutureReviewDate(submittedDate),
                  pending || (submissionState == "COMPLETE" && approved) else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "Verify a later submission of the same item, version and build, with consistent review states.")
            }
            evidence["review_resubmission_origin"] = "outside_pellar"
        }
        if itemState == "REMOVED" || exact.state == "INVALID_BINARY" {
            return .init(state: .failed, confidence: .definitive, evidence: evidence, message: "The review item was removed or the binary is invalid.")
        }
        if itemState == "REJECTED" || submissionState == "UNRESOLVED_ISSUES"
            || ["REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED"].contains(exact.state) {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: "Resolve the review issues. Reconcile after resubmitting the same item and build, or prepare a new plan for a replacement.")
        }
        if string("review_approved_evidence", in: context.sealed.own)
            == "exact_item_and_version_state",
           string("review_submission_id", in: context.sealed.own) == submission.id,
           string("review_submission_item_id", in: context.sealed.own) == item.id
        {
            return .init(
                state: .satisfied, confidence: .definitive,
                evidence: context.sealed.own
            )
        }
        if approved {
            evidence["review_approved_evidence"] = .string("exact_item_and_version_state")
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        if ASCReviewSubmissionState(rawValue: submissionState ?? "") == nil || ASCReviewSubmissionItemState(rawValue: itemState ?? "") == nil { return .init(state: .unknown, confidence: .unknown, evidence: evidence, recoverySuggestion: "Inspect unknown ReviewSubmission or ReviewSubmissionItem state.") }
        return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence, retryAfterSeconds: 60)
    }
}
