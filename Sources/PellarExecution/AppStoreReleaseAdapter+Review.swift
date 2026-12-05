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
        if let sealedHash = auth.snapshot.appSettingsHash,
           try await appStoreSettings(appID: plan.app.id).canonicalHash() != sealedHash {
            throw ReleasePlanValidationError(issues: [
                "app listing or age rating settings changed after readiness confirmation; re-seal readiness and confirm again"
            ])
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

    /// The review submission this run is about: this attempt's own response
    /// first, then the nearest predecessor that sealed one.
    func predecessorIDs(
        _ context: ReleaseObservationContext
    ) throws -> (submission: String, item: String?) {
        func resolve(_ key: String) -> String? {
            string(key, in: context.attemptEvidence) ?? context.sealed.nearest(key)?[key]
        }
        guard let submission = resolve("review_submission_id") else {
            throw ReleasePlanValidationError(issues: [
                "review submission ID is missing from trusted predecessor evidence"
            ])
        }
        return (submission, resolve("review_submission_item_id"))
    }

    func observeItem(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        if string("review_submission_item_id", in: context.sealed.own)?.isEmpty == false {
            return .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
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
            guard let predecessorID = try? predecessorIDs(context).submission,
                  let submission = submissions.first(where: {
                    $0.id == predecessorID
                        && $0.attributes?.platform == plan.appStore.platform.rawValue
                  }),
                  [ASCReviewSubmissionState.readyForReview.rawValue,
                   ASCReviewSubmissionState.unresolvedIssues.rawValue]
                    .contains(submission.attributes?.state ?? "")
            else {
                return .init(state: .failed, message: "Journal-sealed submission is not in a state items may be added to.")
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
                return .init(state: .failed, message: "AppStoreVersion is not in a state an item may be added from; item creation was not sent.")
            }
            // A second POST for the same version answers 409; resolving the
            // rejected item returns it to READY_FOR_REVIEW ("Update Review").
            let allItems = try await client.listReviewSubmissionItems(submissionID: submission.id)
            let existingItems = allItems.filter { $0.relationships?.appStoreVersion?.data?.id == exact.version.id }
            guard existingItems.count <= 1, allItems.allSatisfy({ $0.relationships?.appStoreVersion?.data?.id != nil }) else {
                return .init(state: .unknown, recoverySuggestion: "Read the complete version linkages before changing this review submission.")
            }
            if let rejected = existingItems.first(where: {
                $0.attributes?.state == ASCReviewSubmissionItemState.rejected.rawValue
            }) {
                try requireCurrentSubmissionGrant(auth, plan: plan, context: context)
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
            try requireCurrentSubmissionGrant(auth, plan: plan, context: context)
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
        let auth = try validatedSubmissionAuth(plan: plan, context: context)
        let exact = try await exact(plan: plan, context: context)
        let ids = try predecessorIDs(context)
        let submissions = try await client.listReviewSubmissions(appID: plan.app.id).filter { $0.id == ids.submission }
        guard submissions.count == 1, let submission = submissions.first,
              submission.attributes?.platform == plan.appStore.platform.rawValue else {
            return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Read the exact sealed review submission and its platform.")
        }
        let items = try await client.listReviewSubmissionItems(submissionID: ids.submission)
        guard items.count == 1, let item = items.first, item.id == ids.item,
              item.relationships?.appStoreVersion?.data?.id == exact.version.id else {
            return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Read all items for the sealed submission. Its exact item and version must match the authorized scope.")
        }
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
        let state = submission.attributes?.state
        if submission.attributes?.submittedDate != nil, ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"].contains(state ?? "") {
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
            else { return .init(state: .failed, message: "AppStoreVersion is not in a submittable state after item read-back.") }
            let ids = try predecessorIDs(context)
            let submissions = try await client.listReviewSubmissions(appID: plan.app.id).filter { $0.id == ids.submission }
            guard submissions.count == 1, let current = submissions.first,
                  current.attributes?.platform == plan.appStore.platform.rawValue,
                  ["READY_FOR_REVIEW", "UNRESOLVED_ISSUES"].contains(current.attributes?.state ?? "") else {
                return .init(state: .unknown, recoverySuggestion: "Reconcile the exact submission and platform before attempting the submission transition.")
            }
            submissionID = ids.submission
            let items = try await client.listReviewSubmissionItems(submissionID: submissionID)
            guard items.count == 1, items[0].id == ids.item,
                  items[0].relationships?.appStoreVersion?.data?.id == exact.version.id,
                  items[0].attributes?.state == ASCReviewSubmissionItemState.readyForReview.rawValue else {
                return .init(state: .unknown, recoverySuggestion: "Read every item in the sealed submission; dispatch requires the single authorized item and version.")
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
        let submissions = try await client.listReviewSubmissions(appID: plan.app.id)
        guard let submission = submissions.first(where: { $0.id == ids.submission }), let submittedDate = submission.attributes?.submittedDate else { return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Review monitoring requires exact submitted submission evidence.") }
        let items = try await client.listReviewSubmissionItems(submissionID: ids.submission).filter { $0.relationships?.appStoreVersion?.data?.id == exact.version.id }
        guard items.count == 1 else { return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Review item identity is ambiguous.") }
        let item = items[0]
        let submissionState = submission.attributes?.state
        let itemState = item.attributes?.state
        var evidence = baseEvidence(exact, plan: plan)
        evidence.merge([
            "review_submission_id": .string(submission.id), "review_submission_item_id": .string(item.id),
            "review_submission_state": submissionState.map(JSONValue.string) ?? .null,
            "review_submission_item_state": itemState.map(JSONValue.string) ?? .null,
            "submitted_date": .string(submittedDate), "review_approved_evidence": .string("pending"),
        ]) { _, new in new }
        if itemState == ASCReviewSubmissionItemState.rejected.rawValue || itemState == ASCReviewSubmissionItemState.removed.rawValue || submissionState == ASCReviewSubmissionState.unresolvedIssues.rawValue || [ASCAppVersionState.rejected.rawValue, ASCAppVersionState.metadataRejected.rawValue, ASCAppVersionState.developerRejected.rawValue, ASCAppVersionState.invalidBinary.rawValue].contains(exact.state) {
            return .init(state: .failed, confidence: .definitive, evidence: evidence, message: "App Store review reached a terminal rejection/issues state.")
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
        let approvedVersionStates = [ASCAppVersionState.pendingDeveloperRelease.rawValue, ASCAppVersionState.processingForDistribution.rawValue, ASCAppVersionState.pendingAppleRelease.rawValue, ASCAppVersionState.readyForDistribution.rawValue]
        if (itemState == ASCReviewSubmissionItemState.approved.rawValue || itemState == ASCReviewSubmissionItemState.accepted.rawValue) && approvedVersionStates.contains(exact.state) {
            evidence["review_approved_evidence"] = .string("exact_item_and_version_state")
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        if ASCReviewSubmissionState(rawValue: submissionState ?? "") == nil || ASCReviewSubmissionItemState(rawValue: itemState ?? "") == nil { return .init(state: .unknown, confidence: .unknown, evidence: evidence, recoverySuggestion: "Inspect unknown ReviewSubmission or ReviewSubmissionItem state.") }
        return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence, retryAfterSeconds: 60)
    }
}
