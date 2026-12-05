import PellarASC
import PellarCore
import Foundation

public struct BetaReviewAdapter: ReleaseExecutionAdapter, Sendable {
    public let supportedKinds: Set<ReleasePlan.StepKind> = [
        .syncBetaReviewMetadata, .submitBetaReview,
    ]
    private let client: any TestFlightASCClienting
    private let authorizations: [UserAuthorization]
    private let secrets: (any ReviewSecretProviding)?
    private let secretVault: SecretVault
    private let now: @Sendable () -> Date

    public init(
        client: any TestFlightASCClienting,
        authorizations: [UserAuthorization] = [],
        secrets: (any ReviewSecretProviding)? = nil,
        secretVault: SecretVault = SecretVault(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.authorizations = authorizations
        self.secrets = secrets
        self.secretVault = secretVault
        self.now = now
    }

    public init(
        client: any TestFlightASCClienting,
        authorization: UserAuthorization?,
        secrets: (any ReviewSecretProviding)? = nil,
        secretVault: SecretVault = SecretVault(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            client: client,
            authorizations: authorization.map { [$0] } ?? [],
            secrets: secrets,
            secretVault: secretVault,
            now: now
        )
    }

    public func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        .observeOnlyAfterAmbiguousWrite
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        try await observe(
            plan: plan, step: step, artifactFingerprint: artifactFingerprint, context: .none
        )
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        let exact = try await TestFlightBuildResolver.resolve(
            client: client, plan: plan, context: context
        )
        var evidence = exact.evidence
        if exact.build.attributes?.expired == true {
            evidence["beta_review_state"] = .string("EXPIRED")
            return .init(state: .failed, confidence: .definitive, evidence: evidence)
        }
        guard exact.build.attributes?.buildAudienceType == "APP_STORE_ELIGIBLE" else {
            evidence["build_audience_type"] = exact.build.attributes?.buildAudienceType
                .map(JSONValue.string) ?? .null
            return .init(
                state: .failed, confidence: .definitive, evidence: evidence,
                message: "Beta App Review requires an APP_STORE_ELIGIBLE build."
            )
        }
        switch step.kind {
        case .syncBetaReviewMetadata:
            return try await observeMetadata(plan: plan, exact: exact, evidence: evidence, context: context)
        case .submitBetaReview:
            return try await observeSubmission(plan: plan, exact: exact, evidence: evidence, context: context)
        default:
            throw OpsError(code: .usageError, message: "Unsupported Beta Review step kind.")
        }
    }

    private func observeMetadata(
        plan: ReleasePlan,
        exact: ExactTestFlightBuild,
        evidence supplied: [String: JSONValue],
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        var evidence = supplied
        let hash = try CanonicalJSON.sha256(of: plan.testFlight)
        evidence["planned_review_metadata_hash"] = .string(hash)
        // Read-back equality is proven against the plan's non-secret account
        // name, so observation stays credential-free and works on any machine.
        let ready = try await metadataReady(plan: plan, buildID: exact.buildID)
        evidence["review_metadata_observation"] = .string(
            ready ? "nonsecret_fields_matched" : "mismatch"
        )
        let isAmbiguous = context.attemptID != nil && !context.lastApplicationAccepted
            && context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil
        let sensitiveRequired = plan.testFlight.reviewAccess?.demoAccountRequired == true
        let proofID = context.attemptEvidence["review_detail_accepted_id"]
            ?? context.sealed.own["review_detail_accepted_id"]
        let detailID = sensitiveRequired ? try await client.getBetaAppReviewDetail(appID: plan.app.id).id : nil
        let sensitiveProven = !sensitiveRequired || (detailID != nil && proofID == detailID.map(JSONValue.string))
        let scope = (!ready || isAmbiguous) ? try await betaCopyScope(plan: plan, exact: exact) : nil
        if let scope { evidence["beta_copy_scope"] = .object(scope) }
        if isAmbiguous {
            if !ready, context.attemptEvidence["error_code"] == .string("rate_limited") {
                guard let deadline = RetryDeadline(.iso, in: context.attemptEvidence) else {
                    return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                        recoverySuggestion: "The previous Beta metadata rate limit has no usable retry time.")
                }
                if let wait = deadline.remainingSeconds(at: now()) {
                    return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence, retryAfterSeconds: wait)
                }
            }
            guard sensitiveProven, let scope,
                betaCopyRecoverySafe(plan: plan, context: context, current: scope),
                case .string(let scopeDetailID)? = scope["detail_id"],
                try await reviewDetailReady(plan: plan, expectedDetailID: scopeDetailID) else {
                return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                    recoverySuggestion: "Reconcile the original Beta review detail, existing locale identities and exact copy; do not rewrite an opaque password.")
            }
            if ready && betaCopyValuesMatchPlan(plan: plan, scope: scope) {
                if sensitiveRequired, let proofID { evidence["review_detail_accepted_id"] = proofID }
                evidence.removeValue(forKey: "beta_copy_scope")
                return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
            }
            if let attemptID = context.attemptID {
                return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence,
                    recoveryProof: .init(attemptID: attemptID, evidence: ["beta_copy_targets": scope["targets"]!]))
            }
        }
        if ready && sensitiveProven {
            if sensitiveRequired, let proofID { evidence["review_detail_accepted_id"] = proofID }
            evidence.removeValue(forKey: "beta_copy_scope")
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        if sensitiveRequired, context.attemptID != nil, !sensitiveProven {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: "The review password cannot be read back; resolve the original sensitive write before sealing.")
        }

        let submissions = try await client.listBetaReviewSubmissions(buildID: exact.buildID)
        guard submissions.count <= 1 else {
            return .init(
                state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: "Resolve duplicate Beta App Review submissions."
            )
        }
        if let raw = submissions.first?.attributes?.betaReviewState,
           let state = ASCBetaReviewState(rawValue: raw),
           [ASCBetaReviewState.waitingForReview, .inReview].contains(state) {
            evidence["beta_review_state"] = .string(raw)
            return .init(
                state: .waiting, confidence: .eventuallyConsistent, evidence: evidence,
                message: "Review metadata differs while Beta App Review is active; wait for a terminal review state before changing it.",
                retryAfterSeconds: 60
            )
        }
        guard validAuthorization(
            action: .syncBetaReviewMetadata,
            plan: plan,
            exact: exact,
            metadataSHA256: hash
        ) else {
            return .init(
                state: .unknown, confidence: .unknown, evidence: evidence,
                message: "Review metadata does not match the immutable plan and no current authorization covers the exact copy.",
                recoverySuggestion: "Show the exact localized What to Test copy and review-login verification to the user, then obtain sync_beta_review_metadata authorization."
            )
        }
        return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence)
    }

    private func observeSubmission(
        plan: ReleasePlan,
        exact: ExactTestFlightBuild,
        evidence supplied: [String: JSONValue],
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        var evidence = supplied
        let submissions = try await client.listBetaReviewSubmissions(buildID: exact.buildID)
        evidence.merge(observedSubmissionEvidence(submissions, buildID: exact.buildID)) { _, new in new }
        guard submissions.count <= 1 else {
            return .init(
                state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: "Resolve duplicate Beta App Review submissions."
            )
        }
        if let submission = submissions.first {
            guard submission.relationships?.build?.data?.type == "builds",
                  submission.relationships?.build?.data?.id == exact.buildID,
                  !submission.id.isEmpty, let raw = submission.attributes?.betaReviewState else {
                return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                             recoverySuggestion: "Read the Beta App Review submission with beta-review status; it does not name this exact build or a review state.")
            }
            evidence["beta_review_state"] = .string(raw)
            evidence["submitted_at"] = .string(
                submission.attributes?.submittedDate
                    ?? BetaReviewEvidence.submittedDateNotReported
            )
            switch ASCBetaReviewState(rawValue: raw) {
            case .approved:
                return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
            case .waitingForReview, .inReview:
                return .init(
                    state: .waiting, confidence: .eventuallyConsistent, evidence: evidence,
                    retryAfterSeconds: 60
                )
            case .rejected:
                return .init(state: .failed, confidence: .definitive, evidence: evidence)
            case nil:
                return .init(
                    state: .unknown, confidence: .unknown, evidence: evidence,
                    recoverySuggestion: "Inspect the unknown Beta App Review state."
                )
            }
        }
        if context.attemptID != nil {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let raw = context.attemptStartedAt, let started = formatter.date(from: raw) {
                let remaining = 120 - now().timeIntervalSince(started)
                if remaining > 0 {
                    return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence,
                        message: "The submitted review may not yet be visible.", retryAfterSeconds: max(1, Int(min(remaining.rounded(.up), 120))))
                }
            }
            if hasObservedSubmission(context) {
                return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                    message: "Apple previously reported a review submission for the exact build.",
                    recoverySuggestion: submissionInvestigation(buildID: exact.buildID, context: context, observedEvidence: evidence))
            }
        }
        let linkage = try await client.getBetaReviewSubmissionLinkage(buildID: exact.buildID)
        guard linkage?.hasExplicitNull == true else {
            evidence.merge(observedLinkageEvidence(linkage)) { _, new in new }
            return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: submissionInvestigation(buildID: exact.buildID, context: context, observedEvidence: evidence))
        }
        guard let detail = try await client.getBuildBetaDetail(buildID: exact.buildID),
            detail.relationships?.build?.data?.type == "builds",
            detail.relationships?.build?.data?.id == exact.buildID,
            let externalState = detail.attributes?.externalBuildState else {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: submissionInvestigation(buildID: exact.buildID, context: context, observedEvidence: evidence))
        }
        evidence["external_build_state"] = .string(externalState)
        evidence.merge(observedExternalReviewEvidence(externalState)) { _, new in new }
        if ["WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW"].contains(externalState) {
            return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence,
                message: "The exact build reports Beta Review in progress; wait for the submission record.", retryAfterSeconds: 60)
        }
        if externalState == "BETA_REJECTED" {
            return .init(state: .failed, confidence: .definitive, evidence: evidence,
                message: "The exact build reports Beta Review rejection.")
        }
        // All three absence signals can lag an accepted POST.
        guard externalState == "READY_FOR_BETA_SUBMISSION", context.attemptID == nil else {
            return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: submissionInvestigation(buildID: exact.buildID, context: context, observedEvidence: evidence))
        }
        evidence["beta_review_state"] = .string("NOT_SUBMITTED")
        guard validAuthorization(action: .submitBetaReview, plan: plan, exact: exact) else {
            return .init(
                state: .unknown, confidence: .unknown, evidence: evidence,
                message: "Review metadata is sealed, but no current authorization covers Beta App Review submission.",
                recoverySuggestion: "Obtain a separate submit_beta_review authorization for this exact build."
            )
        }
        return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence)
    }

    private static let submittedExternalStates: Set<String> = [
        "WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW", "BETA_APPROVED", "BETA_REJECTED",
        "READY_FOR_BETA_TESTING", "IN_BETA_TESTING",
    ]

    private func hasObservedSubmission(_ context: ReleaseObservationContext) -> Bool {
        let evidence = context.attemptEvidence
        if evidence["beta_review_submission_id"] != nil || evidence["beta_review_submission_observed"] == .bool(true) {
            return true
        }
        if case .string(let state)? = evidence["external_build_state"] {
            return Self.submittedExternalStates.contains(state)
        }
        return false
    }

    private func observedSubmissionEvidence(_ submissions: [ASCBetaAppReviewSubmissionResource],
                                            buildID: String) -> [String: JSONValue] {
        guard let submission = submissions.first(where: {
            !$0.id.isEmpty && $0.relationships?.build?.data == ASCResourceLinkage(type: "builds", id: buildID)
        }) else { return [:] }
        return ["beta_review_submission_id": .string(submission.id)]
    }

    private func observedLinkageEvidence(_ linkage: ASCToOneRelationship?) -> [String: JSONValue] {
        guard let data = linkage?.data, data.type == "betaAppReviewSubmissions", !data.id.isEmpty else { return [:] }
        return ["beta_review_submission_id": .string(data.id)]
    }

    private func observedExternalReviewEvidence(_ state: String) -> [String: JSONValue] {
        Self.submittedExternalStates.contains(state) ? ["beta_review_submission_observed": .bool(true)] : [:]
    }

    private func submissionInvestigation(buildID: String, context: ReleaseObservationContext,
                                         observedEvidence: [String: JSONValue] = [:]) -> String {
        let prefix = "Use pellar run reconcile with the original plan and journal for build \(buildID). "
        let observed = hasObservedSubmission(context)
            || observedEvidence["beta_review_submission_id"] != nil
            || observedEvidence["beta_review_submission_observed"] == .bool(true)
        if observed {
            return prefix + "Apple has already reported a submission for this build. Do not resend the POST even if the submission later disappears."
        }
        if context.attemptID != nil {
            return prefix + "The original POST may have succeeded even if the list is empty, the relationship is null and the build is ready. Do not resend the POST."
        }
        return prefix + "Readback must establish the exact build and review state before starting a submission."
    }

    private func validAuthorization(
        action: UserAuthorization.Action,
        plan: ReleasePlan,
        exact: ExactTestFlightBuild,
        metadataSHA256: String? = nil
    ) -> Bool {
        guard let authorization = authorizations.first(where: { $0.action == action }) else {
            return false
        }
        return (try? authorization.validate(
            action: action,
            plan: plan,
            buildUploadID: exact.buildUploadID,
            buildID: exact.buildID,
            targetIDs: [plan.app.id, exact.buildID],
            metadataSHA256: metadataSHA256
        )) != nil
    }

    public func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        switch step.kind {
        case .syncBetaReviewMetadata:
            return await applyMetadata(plan: plan, attemptID: attemptID)
        case .submitBetaReview:
            return await applySubmission(plan: plan, attemptID: attemptID)
        default:
            return .init(state: .failed, message: "Unsupported Beta Review step kind.")
        }
    }

    public func apply(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext
    ) async throws -> ReleaseStepApplication {
        if step.kind == .submitBetaReview {
            return await applySubmission(plan: plan, attemptID: attemptID, context: context)
        }
        if step.kind == .syncBetaReviewMetadata, context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil {
            return await recoverExistingCopy(plan: plan, attemptID: attemptID, context: context) {
                try context.validateRecoveryWrite()
            }
        }
        return try await apply(plan: plan, step: step, attemptID: attemptID, artifactFingerprint: artifactFingerprint)
    }

    private func applyMetadata(
        plan: ReleasePlan,
        attemptID: String
    ) async -> ReleaseStepApplication {
        guard let authorization = authorizations.first(where: {
            $0.action == .syncBetaReviewMetadata
        }) else {
            return missingAuthorization(
                action: "sync_beta_review_metadata", attemptID: attemptID
            )
        }
        var acceptedWrite = false
        var acceptedDetailID: String?
        // Set before the first write is issued, unlike `acceptedWrite`; only this
        // one can prove nothing left the process.
        var writeSent = false
        do {
            let exact = try await exactBuild(plan: plan, authorization: authorization)
            let password = try await reviewPassword(plan: plan)
            try Task.checkCancellation()
            let hash = try CanonicalJSON.sha256(of: plan.testFlight)
            try authorization.validate(
                action: .syncBetaReviewMetadata,
                plan: plan,
                buildUploadID: exact.buildUploadID,
                buildID: exact.buildID,
                targetIDs: [plan.app.id, exact.buildID],
                metadataSHA256: hash
            )
            let submissions = try await client.listBetaReviewSubmissions(buildID: exact.buildID)
            guard submissions.count <= 1 else {
                return .init(
                    state: .unknown,
                    message: "Duplicate Beta App Review submissions require manual resolution.",
                    recoverySuggestion: "Resolve duplicate submissions before metadata sync."
                )
            }
            if let raw = submissions.first?.attributes?.betaReviewState,
               let state = ASCBetaReviewState(rawValue: raw),
               [ASCBetaReviewState.waitingForReview, .inReview].contains(state) {
                return .init(
                    state: .deferred,
                    message: "Beta App Review is active; metadata was not changed.",
                    retryAfterSeconds: 60
                )
            }
            try await reconcileMetadata(
                plan: plan,
                buildID: exact.buildID,
                password: password,
                willSendWrite: { writeSent = true },
                didAcceptDetail: { acceptedDetailID = $0 },
                didAcceptWrite: { acceptedWrite = true }
            )
            guard try await metadataReady(plan: plan, buildID: exact.buildID) else {
                var evidence = authorizationEvidence(authorization, attemptID: attemptID)
                evidence["accepted_write_before_failure"] = .bool(true)
                if let acceptedDetailID { evidence["review_detail_accepted_id"] = .string(acceptedDetailID) }
                return .init(
                    state: .unknown,
                    evidence: evidence,
                    message: "ASC review metadata has not yet converged to the authorized plan after an accepted write.",
                    recoverySuggestion: "Observe the exact metadata again before any explicit retry."
                )
            }
            var acceptedEvidence: [String: JSONValue] = [
                ReleaseEvidenceKey.attemptID: .string(attemptID), "authorization_id": .string(authorization.authorizationID),
                "authorization_at": .string(authorization.authorizedAt), ReleaseEvidenceKey.buildUploadID: .string(exact.buildUploadID),
                ReleaseEvidenceKey.remoteBuildID: .string(exact.buildID), "planned_review_metadata_hash": .string(hash),
                "review_sensitive_fields": .string("authorized_write_sent"),
            ]
            if let acceptedDetailID { acceptedEvidence["review_detail_accepted_id"] = .string(acceptedDetailID) }
            return .init(state: .accepted, evidence: acceptedEvidence)
        } catch let error as OpsError where error.code == .rateLimited {
            guard acceptedWrite else { return deferredRateLimit(error, operation: "Beta Review metadata sync") }
            var evidence = ReleaseRateLimit.journalEvidence(for: error, retryAtFrom: now())
            evidence.merge(authorizationEvidence(authorization, attemptID: attemptID)) { _, newer in newer }
            if let acceptedDetailID { evidence["review_detail_accepted_id"] = .string(acceptedDetailID) }
            return .init(state: .unknown, evidence: evidence,
                message: "Beta metadata was rate limited after an earlier write was accepted.",
                recoverySuggestion: "Wait for the recorded delay and reconcile the exact copy and review scope.")
        } catch let error as OpsError where !acceptedWrite && ASCWriteRejection(error) != nil {
            var evidence = authorizationEvidence(authorization, attemptID: attemptID)
            evidence.merge(ASCErrorDiagnostics.evidence(for: error)) { _, diagnostic in diagnostic }
            let recovery: String
            if !writeSent {
                recovery = "Repair the reported App Store Connect read, then resume this run. No metadata write was sent."
            } else {
                switch ASCWriteRejection(error) {
                case .credentials?: recovery = ASCWriteRejection.credentialRecovery
                case .conflict(let codes)?: recovery = ASCWriteRejection.conflictRepair(codes: codes)
                default:
                    recovery = "Apple refused the first metadata write. Check the reported error and reconcile the exact metadata before resuming or changing the plan."
                }
            }
            return .init(state: .abortedBeforeWrite, evidence: evidence, message: ASCErrorDiagnostics.message(for: error),
                recoverySuggestion: recovery)
        } catch let error as OpsError where !writeSent && error.code == .remoteStateError {
            return .init(state: .failed, message: error.message)
        } catch let error as OpsError
            where !writeSent
                && (error.code == .configurationError || error.code == .interactionRequired)
        {
            // A missing or malformed review login is repairable and nothing was
            // sent, so the attempt closes instead of failing the run.
            return .init(
                state: .abortedBeforeWrite,
                evidence: authorizationEvidence(authorization, attemptID: attemptID),
                message: error.message,
                recoverySuggestion: "Provide the runtime review login named by the plan locator, then resume; no metadata was written."
            )
        } catch let error as OpsError where acceptedWrite {
            var evidence = authorizationEvidence(authorization, attemptID: attemptID)
            evidence.merge(ASCErrorDiagnostics.evidence(for: error)) { _, diagnostic in diagnostic }
            evidence["accepted_write_before_failure"] = .bool(true)
            if let acceptedDetailID { evidence["review_detail_accepted_id"] = .string(acceptedDetailID) }
            return .init(
                state: .unknown,
                evidence: evidence,
                message: ASCErrorDiagnostics.message(for: error),
                recoverySuggestion: "Observe the exact metadata again before any explicit retry."
            )
        } catch let error where !writeSent
            && (error is CancellationError || (error as? URLError)?.code == .cancelled)
        {
            return .init(
                state: .abortedBeforeWrite,
                evidence: authorizationEvidence(authorization, attemptID: attemptID),
                message: "Cancelled before any Beta App Review metadata was sent.",
                recoverySuggestion: "Resume the same run; no metadata was written."
            )
        } catch {
            // Keep the exact binding identity so an ambiguous write can be
            // reconciled by ID.
            var evidence = authorizationEvidence(authorization, attemptID: attemptID)
            evidence["accepted_write_before_failure"] = .bool(acceptedWrite)
            if let acceptedDetailID { evidence["review_detail_accepted_id"] = .string(acceptedDetailID) }
            return .init(
                state: .unknown, evidence: evidence,
                message: "Beta Review metadata sync returned a partial or ambiguous result.",
                recoverySuggestion: "Observe exact metadata before any explicit retry."
            )
        }
    }

    private func applySubmission(
        plan: ReleasePlan,
        attemptID: String,
        context: ReleaseObservationContext = .none
    ) async -> ReleaseStepApplication {
        guard !context.isRecoveryDispatch else {
            return .init(state: .unknown,
                recoverySuggestion: "Reconcile this attempt with the original plan and journal. Do not resend the POST.")
        }
        guard let authorization = authorizations.first(where: {
            $0.action == .submitBetaReview
        }) else {
            return missingAuthorization(action: "submit_beta_review", attemptID: attemptID)
        }
        var submissionSent = false
        do {
            let exact = try await exactBuild(plan: plan, authorization: authorization)
            try authorization.validate(
                action: .submitBetaReview,
                plan: plan,
                buildUploadID: exact.buildUploadID,
                buildID: exact.buildID,
                targetIDs: [plan.app.id, exact.buildID]
            )
            let descriptions = try await client.listBetaAppLocalizations(appID: plan.app.id)
            guard !descriptions.isEmpty,
                  descriptions.allSatisfy({
                      $0.attributes?.description?.trimmingCharacters(
                          in: .whitespacesAndNewlines
                      ).isEmpty == false
                  }) else {
                return .init(
                    state: .failed,
                    message: "Every betaAppLocalization needs a non-empty description before submission."
                )
            }
            let existing = try await client.listBetaReviewSubmissions(buildID: exact.buildID)
            let existingEvidence = observedSubmissionEvidence(existing, buildID: exact.buildID)
            guard existing.count <= 1 else {
                return .init(state: .unknown, evidence: existingEvidence,
                    recoverySuggestion: "Resolve duplicate Beta Review submissions for the exact build.")
            }
            if let submission = existing.first {
                guard !submission.id.isEmpty,
                    submission.relationships?.build?.data?.type == "builds",
                    submission.relationships?.build?.data?.id == exact.buildID,
                    let raw = submission.attributes?.betaReviewState,
                    let state = ASCBetaReviewState(rawValue: raw) else {
                    return .init(state: .unknown, evidence: existingEvidence,
                        recoverySuggestion: "Reconcile the exact Beta Review submission and build relationship.")
                }
                switch state {
                case .waitingForReview, .inReview, .approved:
                    return .init(state: .accepted, evidence: existingEvidence,
                        message: "The exact build already has a review submission.")
                case .rejected:
                    return .init(state: .failed, message: "Beta App Review rejected this build.")
                }
            }
            guard !context.lastApplicationAccepted, !hasObservedSubmission(context),
                  context.attemptEvidence[ReleaseEvidenceKey.attemptID] == nil else {
                return .init(state: .unknown, recoverySuggestion: submissionInvestigation(buildID: exact.buildID, context: context))
            }
            let linkage = try await client.getBetaReviewSubmissionLinkage(buildID: exact.buildID)
            guard linkage?.hasExplicitNull == true else {
                let evidence = observedLinkageEvidence(linkage)
                if linkage?.data == nil {
                    return .init(state: .abortedBeforeWrite,
                        message: "App Store Connect omitted the exact build's review relationship before submission.",
                        recoverySuggestion: "Restore the review relationship read, then reconcile and resume. No POST was sent.")
                }
                return .init(state: .unknown, evidence: evidence,
                    recoverySuggestion: submissionInvestigation(buildID: exact.buildID, context: context, observedEvidence: evidence))
            }
            guard let detail = try await client.getBuildBetaDetail(buildID: exact.buildID),
                detail.relationships?.build?.data?.type == "builds",
                detail.relationships?.build?.data?.id == exact.buildID,
                let externalState = detail.attributes?.externalBuildState else {
                return .init(state: .abortedBeforeWrite,
                    message: "App Store Connect did not return the exact build's external review state before submission.",
                    recoverySuggestion: "Restore the build state read, then reconcile and resume. No POST was sent.")
            }
            guard externalState == "READY_FOR_BETA_SUBMISSION" else {
                var evidence = observedExternalReviewEvidence(externalState)
                evidence["external_build_state"] = .string(externalState)
                return .init(state: .unknown, evidence: evidence,
                    recoverySuggestion: submissionInvestigation(buildID: exact.buildID, context: context, observedEvidence: evidence))
            }
            // Submission is irreversible and ASC stays editable after the sync
            // step, so exact equality is re-proved here, without a credential.
            guard try await metadataReady(plan: plan, buildID: exact.buildID) else {
                return .init(
                    state: .failed,
                    message: "ASC review metadata drifted from the plan after it was sealed; nothing was submitted.",
                    recoverySuggestion: "Reconcile the sync-beta-review-metadata step and re-authorize the exact copy before submitting."
                )
            }
            submissionSent = true
            let submission = try await client.createBetaReviewSubmission(buildID: exact.buildID)
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.attemptID: .string(attemptID),
                "authorization_id": .string(authorization.authorizationID),
                "authorization_at": .string(authorization.authorizedAt),
                ReleaseEvidenceKey.buildUploadID: .string(exact.buildUploadID),
                ReleaseEvidenceKey.remoteBuildID: .string(exact.buildID),
                "beta_review_submission_id": .string(submission.id),
            ])
        } catch let error as OpsError
            where error.code == .rateLimited && (!submissionSent || ASCWriteRejection.noEffect(error) != nil)
        {
            return deferredRateLimit(error, operation: "Beta App Review submission")
        } catch let error as OpsError where submissionSent && ASCWriteRejection(error) != nil {
            let recovery: String
            switch ASCWriteRejection(error) {
            case .credentials?: recovery = ASCWriteRejection.credentialRecovery
            case .conflict(let codes)?: recovery = ASCWriteRejection.conflictRepair(codes: codes)
            default: recovery = "Apple refused the submission. Repair the reported error, then reconcile before resuming."
            }
            return .init(state: .abortedBeforeWrite,
                evidence: authorizationEvidence(authorization, attemptID: attemptID)
                    .merging(ASCErrorDiagnostics.evidence(for: error)) { original, _ in original },
                message: ASCErrorDiagnostics.message(for: error), recoverySuggestion: recovery)
        } catch where !submissionSent {
            return .init(state: .abortedBeforeWrite,
                evidence: authorizationEvidence(authorization, attemptID: attemptID)
                    .merging(DurableErrorSummary.evidence(for: error)) { original, _ in original },
                message: "Could not prove the exact Beta Review state before submission.",
                recoverySuggestion: "Resolve the read-only identity or relationship error, then reconcile before resuming.")
        } catch {
            return .init(
                state: .unknown,
                evidence: authorizationEvidence(authorization, attemptID: attemptID)
                    .merging(DurableErrorSummary.evidence(for: error)) { original, _ in original },
                message: "Beta App Review submission returned an ambiguous result.",
                recoverySuggestion: "Reconcile this attempt with the original plan and journal. Do not resend the POST."
            )
        }
    }

    private func exactBuild(
        plan: ReleasePlan,
        authorization: UserAuthorization
    ) async throws -> ExactTestFlightBuild {
        let exact = try await TestFlightBuildResolver.resolve(
            client: client, plan: plan,
            buildUploadID: authorization.buildUploadID, buildID: authorization.buildID
        )
        guard exact.build.attributes?.processingState == "VALID",
              exact.build.attributes?.expired != true,
              exact.build.attributes?.buildAudienceType == "APP_STORE_ELIGIBLE" else {
            throw OpsError(code: .remoteStateError, message: "Exact build is not reviewable.")
        }
        return exact
    }

    private func missingAuthorization(
        action: String,
        attemptID: String
    ) -> ReleaseStepApplication {
        .init(
            state: .abortedBeforeWrite,
            evidence: [ReleaseEvidenceKey.attemptID: .string(attemptID)],
            message: "Explicit \(action) authorization is missing; no write was sent.",
            recoverySuggestion: "Obtain a fresh exact authorization, then resume."
        )
    }

    private func authorizationEvidence(
        _ authorization: UserAuthorization,
        attemptID: String
    ) -> [String: JSONValue] {
        [
            ReleaseEvidenceKey.attemptID: .string(attemptID),
            "authorization_id": .string(authorization.authorizationID),
            "authorization_at": .string(authorization.authorizedAt),
            ReleaseEvidenceKey.buildUploadID: .string(authorization.buildUploadID),
            ReleaseEvidenceKey.remoteBuildID: .string(authorization.buildID),
        ]
    }

    /// Resolves the review password at the authorized write boundary only. The
    /// locator's account name must match the plan, so a swapped Keychain item
    /// fails closed.
    private func reviewPassword(plan: ReleasePlan) async throws -> String? {
        guard let access = plan.testFlight.reviewAccess else {
            throw OpsError(code: .usageError, message: "Review metadata is incomplete.")
        }
        guard access.demoAccountRequired else { return nil }
        guard let secrets, let locator = access.runtimeLogin else {
            throw OpsError(code: .interactionRequired, message: "Review secrets are unavailable.")
        }
        let account = try await secrets.reviewAccount(for: locator)
        secretVault.registerSensitive(account.password)
        guard account.name == access.demoAccountName else {
            throw OpsError(
                code: .configurationError,
                message: "The review credential at the plan's locator belongs to a different demo account than the plan authorizes."
            )
        }
        return account.password
    }

    /// Explicit recovery of the copy-only remainder of a paused metadata sync.
    /// Every intended locale must already exist and the review detail must
    /// already match. This path PATCHes exact localization IDs only, without
    /// resolving or sending a password, creating resources, or replaying the
    /// compound review-detail write.
    func recoverExistingCopy(
        plan: ReleasePlan,
        attemptID: String,
        context: ReleaseObservationContext? = nil,
        beforeWrite: @Sendable () throws -> Void
    ) async -> ReleaseStepApplication {
        var evidence: [String: JSONValue] = [
            ReleaseEvidenceKey.attemptID: .string(attemptID),
            "recovery_kind": .string("existing_beta_copy_only"),
        ]
        var patched = 0
        do {
            guard UUID(uuidString: attemptID) != nil,
                  let authorization = authorizations.first(where: { $0.action == .syncBetaReviewMetadata }) else {
                throw OpsError(code: .interactionRequired, message: "Exact metadata authorization is required.")
            }
            let exact = try await exactBuild(plan: plan, authorization: authorization)
            let hash = try CanonicalJSON.sha256(of: plan.testFlight)
            try authorization.validate(action: .syncBetaReviewMetadata, plan: plan,
                buildUploadID: exact.buildUploadID, buildID: exact.buildID,
                targetIDs: [plan.app.id, exact.buildID], metadataSHA256: hash)
            evidence.merge(authorizationEvidence(authorization, attemptID: attemptID)) { _, new in new }
            evidence[ReleaseEvidenceKey.buildUploadID] = .string(exact.buildUploadID)
            evidence[ReleaseEvidenceKey.remoteBuildID] = .string(exact.buildID)
            evidence["planned_review_metadata_hash"] = .string(hash)
            let submissions = try await client.listBetaReviewSubmissions(buildID: exact.buildID)
            guard submissions.isEmpty || (submissions.count == 1
                && submissions.first?.relationships?.build?.data?.id == exact.buildID
                && submissions.first?.attributes?.betaReviewState == "APPROVED") else {
                throw OpsError(code: .interactionRequired, message: "Review is active, rejected, unknown, or duplicated; copy recovery is blocked.")
            }
            guard try await reviewDetailReady(plan: plan, requiresExistingPassword: context == nil) else {
                throw OpsError(code: .interactionRequired, message: "Existing review detail does not match; copy-only recovery cannot change it.")
            }
            let descriptions = try await client.listBetaAppLocalizations(appID: plan.app.id)
            guard !descriptions.isEmpty && descriptions.allSatisfy({
                $0.attributes?.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }) else {
                throw OpsError(code: .interactionRequired, message: "Beta descriptions are incomplete; copy recovery is blocked.")
            }
            let current = try await validatedBuildLocalizations(plan: plan, buildID: exact.buildID, acceptedWrite: false)
            guard Set(current.compactMap { $0.attributes?.locale }) == Set(plan.testFlight.whatToTest.map(\.locale)),
                  Set(current.map(\.id)).count == current.count,
                  current.allSatisfy({ !$0.id.isEmpty }) else {
                throw OpsError(code: .interactionRequired, message: "Copy recovery requires one existing exact ID for every intended locale.")
            }
            if let context {
                guard let scope = try await betaCopyScope(plan: plan, exact: exact),
                    betaCopyRecoverySafe(plan: plan, context: context, current: scope) else {
                    throw OpsError(code: .interactionRequired, message: "The original Beta copy scope or values changed.")
                }
            }
            for intended in plan.testFlight.whatToTest {
                guard let localization = current.first(where: { $0.attributes?.locale == intended.locale }) else {
                    throw OpsError(code: .interactionRequired, message: "Exact localization identity disappeared before recovery.")
                }
                if localization.attributes?.whatsNew != intended.text {
                    // Earlier reads and PATCHes can outlast the grant; `beforeWrite`
                    // lets the caller re-prove intent and expiry before each write.
                    if let context {
                        guard let scope = try await betaCopyScope(plan: plan, exact: exact),
                            betaCopyRecoverySafe(plan: plan, context: context, current: scope),
                            case .string(let scopeDetailID)? = scope["detail_id"],
                            try await reviewDetailReady(plan: plan, expectedDetailID: scopeDetailID),
                            case .object(let values)? = scope["values"] else {
                            throw OpsError(code: .interactionRequired, message: "The Beta copy or review scope changed before the PATCH.")
                        }
                        let wanted = try CanonicalJSON.sha256(of: Optional(intended.text))
                        if values[intended.locale] == .string(wanted) { continue }
                    }
                    try beforeWrite()
                    evidence["recovery_localization_id"] = .string(localization.id)
                    _ = try await client.updateBetaBuildLocalization(id: localization.id, whatsNew: intended.text)
                    patched += 1
                }
            }
            if let context {
                guard let scope = try await betaCopyScope(plan: plan, exact: exact),
                    betaCopyRecoverySafe(plan: plan, context: context, current: scope) else {
                    throw OpsError(code: .interactionRequired, message: "The Beta copy or review scope changed after the PATCH.")
                }
            }
            guard try await metadataReady(plan: plan, buildID: exact.buildID) else {
                throw OpsError(code: .interactionRequired, message: "Copy recovery has not converged; observe before any further recovery.")
            }
            evidence["copy_patch_count"] = .int(patched)
            return .init(state: .accepted, evidence: evidence, message: "Existing What to Test copy matches the authorized plan; review credentials were preserved.")
        } catch let error as OpsError where error.code == .rateLimited {
            evidence.merge(ReleaseRateLimit.journalEvidence(for: error, retryAtFrom: now())) { _, newer in newer }
            evidence["copy_patch_count"] = .int(patched)
            return .init(state: .unknown, evidence: evidence,
                message: "Beta copy recovery was rate limited.",
                recoverySuggestion: "Wait for the recorded delay and reconcile the original attempt.")
        } catch {
            evidence["copy_patch_count"] = .int(patched)
            return .init(state: .unknown, evidence: evidence,
                message: "Copy-only recovery is incomplete: \(error.localizedDescription)",
                recoverySuggestion: "Reconcile the original run and inspect exact localization IDs; do not replay the compound metadata write.")
        }
    }

    private func betaCopyScope(plan: ReleasePlan, exact: ExactTestFlightBuild) async throws -> [String: JSONValue]? {
        let detail = try await client.getBetaAppReviewDetail(appID: plan.app.id)
        guard PhasedReleasePolicyContext.validResourceID(detail.id) else { return nil }
        let submissions = try await client.listBetaReviewSubmissions(buildID: exact.buildID)
        let reviewScope: JSONValue
        if submissions.isEmpty {
            guard let linkage = try await client.getBetaReviewSubmissionLinkage(buildID: exact.buildID),
                linkage.hasExplicitNull,
                let beta = try await client.getBuildBetaDetail(buildID: exact.buildID),
                beta.relationships?.build?.data?.type == "builds",
                beta.relationships?.build?.data?.id == exact.buildID,
                beta.attributes?.externalBuildState == "READY_FOR_BETA_SUBMISSION" else { return nil }
            reviewScope = .string("none_ready")
        } else {
            guard submissions.count == 1, let item = submissions.first,
                PhasedReleasePolicyContext.validResourceID(item.id),
                item.relationships?.build?.data?.type == "builds",
                item.relationships?.build?.data?.id == exact.buildID,
                item.attributes?.betaReviewState == "APPROVED" else { return nil }
            reviewScope = .object(["id": .string(item.id), "state": .string("APPROVED")])
        }
        let rows = try await client.listBetaBuildLocalizations(buildID: exact.buildID)
        var localeIDs: [String: JSONValue] = [:]
        var values: [String: JSONValue] = [:]
        for row in rows {
            guard let locale = row.attributes?.locale, !locale.isEmpty,
                PhasedReleasePolicyContext.validResourceID(row.id), localeIDs[locale] == nil else { return nil }
            localeIDs[locale] = .string(row.id)
            values[locale] = .string(try CanonicalJSON.sha256(of: row.attributes?.whatsNew))
        }
        guard Set(localeIDs.keys) == Set(plan.testFlight.whatToTest.map(\.locale)),
            Set(rows.map(\.id)).count == rows.count else { return nil }
        let descriptions = try await client.listBetaAppLocalizations(appID: plan.app.id)
        guard !descriptions.isEmpty else { return nil }
        var descriptionScope: [String: JSONValue] = [:]
        var descriptionLocales = Set<String>()
        for row in descriptions {
            guard PhasedReleasePolicyContext.validResourceID(row.id), descriptionScope[row.id] == nil,
                let locale = row.attributes?.locale, !locale.isEmpty,
                descriptionLocales.insert(locale).inserted,
                let text = row.attributes?.description, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            descriptionScope[row.id] = .string(try CanonicalJSON.sha256(of: [locale, text]))
        }
        return [
            "detail_id": .string(detail.id),
            "targets": .object([
                ReleaseEvidenceKey.buildUploadID: .string(exact.buildUploadID), "build_id": .string(exact.buildID),
                "detail_id": .string(detail.id), "locales": .object(localeIDs),
                "descriptions": .object(descriptionScope), "review": reviewScope,
            ]),
            "values": .object(values),
        ]
    }

    private func betaCopyValuesMatchPlan(plan: ReleasePlan, scope: [String: JSONValue]) -> Bool {
        guard case .object(let values)? = scope["values"] else { return false }
        return plan.testFlight.whatToTest.allSatisfy { intended in
            guard let wanted = try? CanonicalJSON.sha256(of: Optional(intended.text)) else { return false }
            return values[intended.locale] == .string(wanted)
        }
    }

    private func betaCopyRecoverySafe(plan: ReleasePlan, context: ReleaseObservationContext,
                                      current: [String: JSONValue]) -> Bool {
        guard case .object(let initial)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
            case .object(let original)? = initial["beta_copy_scope"],
            original["targets"] == current["targets"],
            case .object(let originalValues)? = original["values"],
            case .object(let currentValues)? = current["values"],
            Set(originalValues.keys) == Set(currentValues.keys) else { return false }
        for intended in plan.testFlight.whatToTest {
            guard let value = currentValues[intended.locale],
                let wanted = try? CanonicalJSON.sha256(of: Optional(intended.text)),
                value == originalValues[intended.locale] || value == .string(wanted) else { return false }
        }
        if plan.testFlight.reviewAccess?.demoAccountRequired == true {
            guard let detailID = current["detail_id"],
                context.attemptEvidence["review_detail_accepted_id"] == detailID else { return false }
        }
        return true
    }

    private func reviewDetailReady(
        plan: ReleasePlan, requiresExistingPassword: Bool = false, expectedDetailID: String? = nil
    ) async throws -> Bool {
        guard let contact = plan.testFlight.reviewContact,
              let notes = plan.testFlight.reviewNotes,
              let access = plan.testFlight.reviewAccess else { return false }
        let detail = try await client.getBetaAppReviewDetail(appID: plan.app.id)
        guard expectedDetailID == nil || detail.id == expectedDetailID else { return false }
        let attrs = detail.attributes
        if let password = attrs?.demoAccountPassword { secretVault.registerSensitive(password) }
        return attrs?.contactFirstName == contact.firstName
            && attrs?.contactLastName == contact.lastName
            && attrs?.contactEmail == contact.email
            && attrs?.contactPhone == contact.phone
            && attrs?.notes == notes
            && attrs?.demoAccountRequired == access.demoAccountRequired
            && demoAccessReady(attributes: attrs, required: access.demoAccountRequired,
                expectedAccountName: access.demoAccountName)
            && (!requiresExistingPassword || !access.demoAccountRequired
                || attrs?.demoAccountPassword?.isEmpty == false)
    }

    private func metadataReady(
        plan: ReleasePlan,
        buildID: String
    ) async throws -> Bool {
        guard try await reviewDetailReady(plan: plan) else { return false }
        let localized = try await client.listBetaBuildLocalizations(buildID: buildID)
        let observedLocales = localized.compactMap { $0.attributes?.locale }
        let plannedLocales = plan.testFlight.whatToTest.map(\.locale)
        guard observedLocales.count == localized.count,
              Set(observedLocales).count == localized.count,
              Set(observedLocales) == Set(plannedLocales) else { return false }
        for intended in plan.testFlight.whatToTest {
            guard localized.contains(where: {
                $0.attributes?.locale == intended.locale
                    && $0.attributes?.whatsNew == intended.text
            }) else { return false }
        }
        let descriptions = try await client.listBetaAppLocalizations(appID: plan.app.id)
        return !descriptions.isEmpty && descriptions.allSatisfy {
            $0.attributes?.description?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty == false
        }
    }

    private func demoAccessReady(
        attributes: ASCBetaAppReviewDetailResource.Attributes?,
        required: Bool,
        expectedAccountName: String?
    ) -> Bool {
        if required { return attributes?.demoAccountName == expectedAccountName }
        return attributes?.demoAccountName?.isEmpty != false
            && attributes?.demoAccountPassword?.isEmpty != false
    }

    private func reconcileMetadata(
        plan: ReleasePlan,
        buildID: String,
        password: String?,
        willSendWrite: () -> Void,
        didAcceptDetail: (String) -> Void,
        didAcceptWrite: () -> Void
    ) async throws {
        guard let contact = plan.testFlight.reviewContact,
              let notes = plan.testFlight.reviewNotes,
              let access = plan.testFlight.reviewAccess else {
            throw OpsError(code: .usageError, message: "Review metadata is incomplete.")
        }
        _ = try await validatedBuildLocalizations(
            plan: plan, buildID: buildID, acceptedWrite: false
        )

        let detail = try await client.getBetaAppReviewDetail(appID: plan.app.id)
        willSendWrite()
        _ = try await client.updateBetaAppReviewDetail(
            id: detail.id,
            update: .init(
                contactFirstName: contact.firstName,
                contactLastName: contact.lastName,
                contactEmail: contact.email,
                contactPhone: contact.phone,
                notes: notes,
                demoAccountRequired: access.demoAccountRequired,
                demoAccountName: access.demoAccountName,
                demoAccountPassword: password
            )
        )
        didAcceptDetail(detail.id)
        didAcceptWrite()
        let current = try await validatedBuildLocalizations(
            plan: plan, buildID: buildID, acceptedWrite: true
        )
        for intended in plan.testFlight.whatToTest {
            let matches = current.filter { $0.attributes?.locale == intended.locale }
            if let match = matches.first {
                if match.attributes?.whatsNew != intended.text {
                    _ = try await client.updateBetaBuildLocalization(
                        id: match.id, whatsNew: intended.text
                    )
                    didAcceptWrite()
                }
            } else {
                _ = try await client.createBetaBuildLocalization(
                    buildID: buildID, locale: intended.locale, whatsNew: intended.text
                )
                didAcceptWrite()
            }
        }
    }

    private func validatedBuildLocalizations(
        plan: ReleasePlan,
        buildID: String,
        acceptedWrite: Bool
    ) async throws -> [ASCBetaBuildLocalizationResource] {
        let current = try await client.listBetaBuildLocalizations(buildID: buildID)
        let plannedLocales = Set(plan.testFlight.whatToTest.map(\.locale))
        let currentLocales = current.compactMap { $0.attributes?.locale }
        let writeState = acceptedWrite
            ? "The app-level review detail write may already have been accepted."
            : "No metadata was written."
        guard currentLocales.count == current.count,
              Set(currentLocales).count == current.count else {
            throw OpsError(
                code: .interactionRequired,
                message: "ASC returned duplicate or missing What to Test locale identities. \(writeState)"
            )
        }
        let extraLocales = Set(currentLocales).subtracting(plannedLocales).sorted()
        guard extraLocales.isEmpty else {
            throw OpsError(
                code: .interactionRequired,
                message: "ASC has unplanned What to Test locales (\(extraLocales.joined(separator: ", "))); remove them or include their exact copy in a new plan and confirmation. \(writeState)"
            )
        }
        return current
    }
}
