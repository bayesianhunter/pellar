import PellarASC
import PellarCore
import Foundation

extension AppStoreReleaseAdapter {
    private func validatedReleaseAuth(plan: ReleasePlan) throws -> AppStoreReleaseAuthorization {
        guard let auth = releaseAuthorization else {
            throw ReleasePlanValidationError(issues: ["separate manual release authorization is missing"])
        }
        try auth.validate(plan: plan, now: now())
        return auth
    }

    private func validateApprovedReview(_ auth: AppStoreReleaseAuthorization, exact: ExactAppStoreRelease, plan: ReleasePlan) async throws {
        try await validateApprovedReview(
            submissionID: auth.reviewSubmissionID,
            exact: exact,
            plan: plan
        )
    }

    private func validateApprovedReview(
        submissionID: String,
        exact: ExactAppStoreRelease,
        plan: ReleasePlan
    ) async throws {
        let submissions = try await client.listReviewSubmissions(appID: plan.app.id)
        guard let submission = submissions.first(where: { $0.id == submissionID }),
              submission.attributes?.platform == plan.appStore.platform.rawValue,
              submission.attributes?.state == ASCReviewSubmissionState.complete.rawValue
        else { throw ReleasePlanValidationError(issues: ["manual release authorization review submission is not exact and COMPLETE"]) }
        let items = try await client.listReviewSubmissionItems(submissionID: submissionID)
            .filter { $0.relationships?.appStoreVersion?.data?.id == exact.version.id }
        guard items.count == 1, [ASCReviewSubmissionItemState.accepted.rawValue, ASCReviewSubmissionItemState.approved.rawValue].contains(items[0].attributes?.state ?? "")
        else { throw ReleasePlanValidationError(issues: ["manual release requires one exact ACCEPTED/APPROVED review item"]) }
    }

    func observeReleaseRequest(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        if let correlation = string("release_request_correlation", in: context.sealed.own),
           ["exact_release_request_id", "exact_version_state_transition", "already_released"].contains(correlation)
        {
            return .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
        }
        let exact: ExactAppStoreRelease
        let reviewSubmissionID: String
        let authorizationEvidence: [String: JSONValue]
        if context.attemptID != nil {
            let uploadID = string(ReleaseEvidenceKey.buildUploadID, in: context.attemptEvidence)
            if let versionID = string(ReleaseEvidenceKey.appStoreVersionID, in: context.attemptEvidence),
               (uploadID != nil || (plan.remoteBuild != nil && plan.remoteBuild?.buildUploadID == nil && context.attemptEvidence[ReleaseEvidenceKey.buildUploadID] == .null)),
               let buildID = string(ReleaseEvidenceKey.remoteBuildID, in: context.attemptEvidence),
               let submissionID = string("review_submission_id", in: context.attemptEvidence)
            {
                exact = try await self.exact(plan: plan, context: context)
                guard exact.version.id == versionID, exact.build.id == buildID, exact.buildUploadID == uploadID else {
                    throw ReleasePlanValidationError(issues: [
                        "durable manual release attempt exact identity mismatch"
                    ])
                }
                reviewSubmissionID = submissionID
                try await validateApprovedReview(
                    submissionID: submissionID,
                    exact: exact,
                    plan: plan
                )
                authorizationEvidence = context.attemptEvidence.filter {
                    ["authorization_id", "authorization_at", "release_side_effects_acknowledged"]
                        .contains($0.key)
                }
            } else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "Read the release request's sealed version, upload, build and approved submission IDs from the original intent.")
            }
        } else {
            exact = try await self.exact(plan: plan, context: context)
            guard let sealedSubmissionID = try? predecessorIDs(context).submission,
                  !sealedSubmissionID.isEmpty
            else {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    recoverySuggestion: "Manual release eligibility requires the exact sealed review submission ID."
                )
            }
            reviewSubmissionID = sealedSubmissionID
            try await validateApprovedReview(
                submissionID: sealedSubmissionID,
                exact: exact,
                plan: plan
            )
            authorizationEvidence = [:]
        }
        var evidence = baseEvidence(exact, plan: plan)
        evidence.merge([
            "review_submission_id": .string(reviewSubmissionID),
            "release_policy": .string(plan.appStore.releasePolicy.rawValue),
        ]) { _, new in new }
        evidence.merge(authorizationEvidence) { _, new in new }
        if let requestID = string("release_request_id", in: context.attemptEvidence) {
            evidence["release_request_id"] = .string(requestID); evidence["release_request_correlation"] = .string("exact_release_request_id")
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        let advanced = [ASCAppVersionState.processingForDistribution.rawValue, ASCAppVersionState.pendingAppleRelease.rawValue, ASCAppVersionState.readyForDistribution.rawValue].contains(exact.state)
        if context.attemptID != nil, advanced {
            evidence["release_request_id"] = .null; evidence["release_request_correlation"] = .string("exact_version_state_transition")
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        if context.attemptID != nil {
            evidence["release_request_id"] = .null; evidence["release_request_correlation"] = .string("unknown_after_durable_attempt")
            return reviewTransition(context: context, evidence: evidence, repeatable: false,
                check: "Use app-store-versions list for the sealed version and build. Until the version advances or a release request ID is known, its POST outcome is unknown.")
        }
        if exact.state == ASCAppVersionState.readyForDistribution.rawValue {
            evidence["release_request_id"] = .null; evidence["release_request_correlation"] = .string("already_released")
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        guard exact.state == ASCAppVersionState.pendingDeveloperRelease.rawValue else { return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence, retryAfterSeconds: 60) }
        return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence)
    }

    func requestRelease(
        plan: ReleasePlan, attemptID: String, context: ReleaseObservationContext
    ) async -> ReleaseStepApplication {
        let auth: AppStoreReleaseAuthorization
        let exact: ExactAppStoreRelease
        do {
            auth = try validatedReleaseAuth(plan: plan)
            exact = try await self.exact(plan: plan, context: context)
            guard exact.version.id == auth.appStoreVersionID, exact.build.id == auth.buildID, exact.state == ASCAppVersionState.pendingDeveloperRelease.rawValue else { return .init(state: .failed, message: "Manual release requires exact PENDING_DEVELOPER_RELEASE version/build.") }
            try await validateApprovedReview(auth, exact: exact, plan: plan)
            // The reads above can outlast the grant; the POST cannot be undone.
            try auth.validate(plan: plan, now: now())
        } catch { return preflightFailure(error, operation: "Manual release request") }
        do {
            let value = try await client.requestAppStoreVersionRelease(versionID: exact.version.id)
            // Apple's `AppStoreVersionReleaseRequest` has no `relationships`; its
            // `id` is the strongest correlation the response offers.
            guard !value.id.isEmpty else {
                return .init(
                    state: .unknown,
                    recoverySuggestion: "App Store Connect returned a release request without an ID; reconcile the version state rather than repeating this irreversible POST."
                )
            }
            var evidence = baseEvidence(exact, plan: plan)
            evidence.merge([ReleaseEvidenceKey.attemptID: .string(attemptID), "review_submission_id": .string(auth.reviewSubmissionID), "authorization_id": .string(auth.authorizationID), "authorization_at": .string(auth.authorizedAt), "release_side_effects_acknowledged": .bool(true), "release_policy": .string(plan.appStore.releasePolicy.rawValue), "release_request_id": .string(value.id), "release_request_correlation": .string("exact_release_request_id")]) { _, new in new }
            return .init(state: .accepted, evidence: evidence)
        } catch {
            return writeFailure(
                error,
                ambiguousMessage: "Manual release request may have been accepted.",
                recovery: "Observe exact version state; never automatically repeat this high-impact POST. The CLI provides no automated rollback.",
                firstWrite: true
            )
        }
    }

    func observeRelease(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        let exact = try await exact(plan: plan, context: context)
        var evidence = baseEvidence(exact, plan: plan)
        evidence["release_policy"] = .string(plan.appStore.releasePolicy.rawValue)
        let phasedState = plan.appStore.phasedRelease == .disabled
            ? "DISABLED_BY_PLAN"
            : ((try? await client.getAppStoreVersionPhasedRelease(versionID: exact.version.id)?.attributes?.phasedReleaseState) ?? "UNKNOWN")
        evidence["phased_release_state"] = .string(phasedState)
        evidence["released_evidence"] = .string(exact.state == ASCAppVersionState.readyForDistribution.rawValue ? "exact_ready_for_distribution" : "pending")
        if plan.appStore.phasedRelease == .requireConfigured,
           ASCPhasedReleaseState(rawValue: phasedState) == nil
        {
            // Diagnostics keep the live value; nothing is sealed.
            return .init(
                state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: "The plan requires phased release, but its exact resource is absent or unknown."
            )
        }
        if exact.state == ASCAppVersionState.readyForDistribution.rawValue {
            // Seal the category, not the live value: a phased rollout advances on
            // its own for days. Readiness keeps the live value because its grant
            // pins what the operator confirmed in one sitting.
            evidence["phased_release_state"] = .string(
                plan.appStore.phasedRelease == .disabled ? "DISABLED_BY_PLAN" : "CONFIGURED_BY_PLAN"
            )
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        if [ASCAppVersionState.rejected.rawValue, ASCAppVersionState.metadataRejected.rawValue, ASCAppVersionState.developerRejected.rawValue, ASCAppVersionState.invalidBinary.rawValue].contains(exact.state) { return .init(state: .failed, confidence: .definitive, evidence: evidence) }
        return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence, retryAfterSeconds: 60)
    }
}
