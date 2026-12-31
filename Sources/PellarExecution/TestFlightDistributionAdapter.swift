import PellarASC
import PellarCore
import Foundation

public struct TestFlightDistributionAdapter: ReleaseExecutionAdapter, Sendable {
    public let supportedKinds: Set<ReleasePlan.StepKind> = [.distributeTestFlight]
    private let client: any TestFlightASCClienting
    private let authorizations: [UserAuthorization]
    private let now: @Sendable () -> Date

    public init(client: any TestFlightASCClienting, authorizations: [UserAuthorization] = [],
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.authorizations = authorizations
        self.now = now
    }

    public func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        .observeOnlyAfterAmbiguousWrite
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        try await observe(plan: plan, step: step, artifactFingerprint: artifactFingerprint, context: .none)
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        let audience: ReleasePlan.TestFlightIntent.BetaGroup.Audience =
            step.id == "distribute-internal-testflight" ? .internal : .external
        let targets = plan.testFlight.groups.filter { $0.audience == audience }
        let manualIDs = targets.filter { $0.distribution == .manual }.map(\.id).sorted()
        if audience == .internal, !manualIDs.isEmpty {
            return .init(state: .failed, confidence: .definitive,
                message: "Release plans require automatic internal distribution.")
        }
        let exact = try await TestFlightBuildResolver.resolve(client: client, plan: plan, context: context)
        if exact.build.attributes?.expired == true {
            return failedBuild(exact, state: "expired")
        }
        if !manualIDs.isEmpty, exact.build.attributes?.expired == nil {
            var evidence = exact.evidence
            evidence["expired"] = .null
            return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                recoverySuggestion: "Confirm that the exact build is unexpired before manual distribution.")
        }
        guard exact.build.attributes?.processingState == "VALID" else {
            return .init(
                state: .unknown,
                confidence: .unknown,
                evidence: exact.evidence,
                recoverySuggestion: "Reconcile the exact build processing state before distribution."
            )
        }
        if audience == .external,
            exact.build.attributes?.buildAudienceType != "APP_STORE_ELIGIBLE"
        {
            var evidence = exact.evidence
            evidence["build_audience_type"] = exact.build.attributes?.buildAudienceType
                .map(JSONValue.string) ?? .null
            return .init(
                state: .failed,
                confidence: .definitive,
                evidence: evidence,
                message: "External testing requires an APP_STORE_ELIGIBLE build."
            )
        }

        var missing: [ReleasePlan.TestFlightIntent.BetaGroup] = []
        var presence: [String: JSONValue] = [:]
        for target in targets {
            let group = try await client.getBetaGroup(id: target.id)
            let expectedAutomatic = target.distribution == .automatic
            let distributionMatches = group.attributes?.hasAccessToAllBuilds == expectedAutomatic
                || (target.audience == .external && target.distribution == .manual
                    && group.attributes?.hasAccessToAllBuilds == nil)
            guard group.id == target.id,
                group.relationships?.app?.data?.type == "apps",
                group.relationships?.app?.data?.id == plan.app.id,
                group.attributes?.isInternalGroup == (target.audience == .internal),
                distributionMatches
            else {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    evidence: exact.evidence.merging([
                        "identity_mismatch_group_id": .string(target.id)
                    ]) { _, new in new },
                    recoverySuggestion: "Correct the explicit group ID/audience/distribution plan binding."
                )
            }
            let links = try await client.listBuildIDs(betaGroupID: target.id)
            guard links.allSatisfy({ $0.type == "builds" && PhasedReleasePolicyContext.validResourceID($0.id) }),
                Set(links.map(\.id)).count == links.count
            else {
                return .init(
                    state: .unknown, confidence: .unknown, evidence: exact.evidence,
                    recoverySuggestion: "Resolve malformed or duplicate group-build relationship data."
                )
            }
            let visible = links.contains(where: { $0.id == exact.buildID })
            presence[target.id] = .bool(visible)
            if !visible { missing.append(target) }
        }

        var evidence = exact.evidence
        evidence["group_ids"] = .array(targets.map { .string($0.id) })
        evidence["group_visibility"] = .string(missing.isEmpty ? "visible" : "missing")
        evidence["distribution_modes"] = .object(
            Dictionary(uniqueKeysWithValues: targets.map { ($0.id, .string($0.distribution.rawValue)) })
        )
        if audience == .external {
            let review = try await reviewState(buildID: exact.buildID)
            evidence["beta_review_state"] = .string(review.raw)
            switch review.state {
            case .approved: break
            case .waiting, .inReview:
                return .init(
                    state: .waiting, confidence: .eventuallyConsistent, evidence: evidence,
                    message: "Beta App Review is not approved yet.", retryAfterSeconds: 60
                )
            case .rejected, .expired:
                return failedBuild(exact, state: review.raw, evidence: evidence)
            case .unknown:
                return .init(
                    state: .unknown, confidence: .unknown, evidence: evidence,
                    recoverySuggestion: "Resolve the unknown or ambiguous Beta App Review state."
                )
            }
        }
        if missing.isEmpty {
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        }
        evidence["group_relationships"] = .object(presence)
        if context.attemptEvidence["error_code"] == .string("rate_limited") {
            guard let deadline = RetryDeadline(.iso, in: context.attemptEvidence) else {
                return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                    recoverySuggestion: "The previous group rate limit has no usable retry time; inspect it before resuming.")
            }
            if let wait = deadline.remainingSeconds(at: now()) {
                return .init(state: .waiting, confidence: .eventuallyConsistent, evidence: evidence,
                    message: "Wait for the previous group rate limit before adding missing relationships.",
                    retryAfterSeconds: wait)
            }
        }
        let missingManual = missing.filter { $0.distribution == .manual }
        let missingAutomatic = missing.filter { $0.distribution == .automatic }
        if !missingManual.isEmpty {
            // A definitive `notSatisfied` tells the engine to write now. Without a
            // grant that write would be refused and end the run, so a missing grant
            // stays a repairable `unknown` with the full evidence recorded.
            guard authorization(
                plan: plan,
                exact: exact,
                targetIDs: manualIDs
            ) != nil else {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    evidence: evidence,
                    message: "The exact build is eligible for manual assignment but no current authorization covers it.",
                    recoverySuggestion: "Obtain an assign_beta_groups authorization bound to plan \(plan.planHash), Build Upload \(exact.buildUploadID), build \(exact.buildID), and all manual groups \(manualIDs.joined(separator: ", ")). Only missing relationships will be added."
                )
            }
            var proof: ReleaseAttemptRecoveryProof?
            if let attemptID = context.attemptID,
                context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil,
                case .object(let initial)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
                initial[ReleaseEvidenceKey.buildUploadID] == evidence[ReleaseEvidenceKey.buildUploadID],
                initial[ReleaseEvidenceKey.remoteBuildID] == evidence[ReleaseEvidenceKey.remoteBuildID],
                initial["group_ids"] == evidence["group_ids"],
                initial["distribution_modes"] == evidence["distribution_modes"],
                case .object(let original)? = initial["group_relationships"],
                Set(original.keys) == Set(presence.keys),
                original.allSatisfy({ key, value in
                    value == .bool(false) || (value == .bool(true) && presence[key] == .bool(true))
                }) {
                proof = .init(attemptID: attemptID, evidence: [
                    ReleaseEvidenceKey.buildUploadID: .string(exact.buildUploadID),
                    ReleaseEvidenceKey.remoteBuildID: .string(exact.buildID),
                    "group_ids": evidence["group_ids"]!,
                    "group_relationships": .object(presence),
                ])
            }
            return .init(state: .notSatisfied, confidence: .definitive, evidence: evidence,
                         recoveryProof: proof)
        }
        if !missingAutomatic.isEmpty {
            return .init(
                state: .waiting,
                confidence: .eventuallyConsistent,
                evidence: evidence,
                message: "Automatic internal distribution has no assignment write; waiting for official group visibility.",
                retryAfterSeconds: 30
            )
        }
        return .init(state: .unknown, confidence: .unknown, evidence: evidence,
                     recoverySuggestion: "Read the planned groups' build relationships and reconcile; their visibility does not match a known distribution state.")
    }

    public func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        await applyAuthorized(plan: plan, step: step, attemptID: attemptID)
    }

    public func apply(
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext
    ) async throws -> ReleaseStepApplication {
        await applyAuthorized(plan: plan, step: step, attemptID: attemptID, context: context)
    }

    public func applyAuthorized(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        context: ReleaseObservationContext = .none
    ) async -> ReleaseStepApplication {
        let audience: ReleasePlan.TestFlightIntent.BetaGroup.Audience =
            step.id == "distribute-internal-testflight" ? .internal : .external
        guard audience == .external else {
            return .init(state: .failed, message: "Release plans only observe internal TestFlight group visibility.")
        }
        let allTargets = plan.testFlight.groups.filter { $0.audience == audience }
        let targets = allTargets.filter { $0.distribution == .manual }
        if context.attemptEvidence["error_code"] == .string("rate_limited") {
            guard let deadline = RetryDeadline(.iso, in: context.attemptEvidence),
                deadline.remainingSeconds(at: now()) == nil else {
                return .init(state: .unknown, recoverySuggestion: "Wait for the original group rate limit before resuming.")
            }
        }
        guard !targets.isEmpty,
            let auth = authorizations.first(where: {
                $0.action == .assignBetaGroups && $0.planHash == plan.planHash
                    && $0.targetIDs == targets.map(\.id).sorted()
            })
        else {
            // A missing grant is repairable and nothing was sent: close the
            // attempt with its identity instead of a terminal `.failed`.
            return .init(
                state: .abortedBeforeWrite,
                evidence: [
                    ReleaseEvidenceKey.attemptID: .string(attemptID),
                    "plan_hash": .string(plan.planHash),
                    "target_ids": .array(targets.map { .string($0.id) }),
                ],
                message: "No current authorization matches this exact manual group assignment; nothing was written.",
                recoverySuggestion: "Obtain an assign_beta_groups authorization bound to this exact plan, Build Upload, build, and group set, then resume."
            )
        }
        var acceptedWrite = false
        do {
            try auth.validate(
                action: .assignBetaGroups,
                plan: plan,
                buildUploadID: auth.buildUploadID,
                buildID: auth.buildID,
                targetIDs: targets.map(\.id)
            )
            let exact = try await TestFlightBuildResolver.resolve(
                client: client, plan: plan,
                buildUploadID: auth.buildUploadID, buildID: auth.buildID
            )
            guard exact.build.attributes?.processingState == "VALID",
                exact.build.attributes?.expired != true
            else { return .init(state: .failed, message: "Exact build is not distributable.") }
            guard exact.build.attributes?.expired == false else {
                return .init(state: .unknown, recoverySuggestion: "Confirm that the exact build is unexpired before manual distribution.")
            }
            if exact.build.attributes?.buildAudienceType != "APP_STORE_ELIGIBLE" {
                return .init(
                    state: .failed,
                    message: "External testing requires an APP_STORE_ELIGIBLE build."
                )
            }
            let review = try await reviewState(buildID: exact.buildID)
            guard review.state == .approved else {
                return .init(state: .unknown, recoverySuggestion: "Reconcile the exact Beta Review state before group assignment.")
            }
            var missingManual: [ReleasePlan.TestFlightIntent.BetaGroup] = []
            var currentPresence: [String: JSONValue] = [:]
            for target in allTargets {
                let group = try await client.getBetaGroup(id: target.id)
                let automatic = target.distribution == .automatic
                let distributionMatches = group.attributes?.hasAccessToAllBuilds == automatic
                    || (target.audience == .external && !automatic && group.attributes?.hasAccessToAllBuilds == nil)
                guard group.id == target.id, group.relationships?.app?.data?.type == "apps",
                    group.relationships?.app?.data?.id == plan.app.id,
                    group.attributes?.isInternalGroup == (target.audience == .internal), distributionMatches else {
                    return .init(state: .unknown, recoverySuggestion: "Reconcile the exact group identity and distribution mode.")
                }
                let links = try await client.listBuildIDs(betaGroupID: target.id)
                guard links.allSatisfy({ $0.type == "builds" && PhasedReleasePolicyContext.validResourceID($0.id) }),
                    Set(links.map(\.id)).count == links.count else {
                    return .init(state: .unknown, recoverySuggestion: "Resolve malformed or duplicate group-build links.")
                }
                let visible = links.contains(where: { $0.id == exact.buildID })
                currentPresence[target.id] = .bool(visible)
                if !automatic && !visible { missingManual.append(target) }
            }
            if context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil {
                guard case .object(let initial)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
                    initial[ReleaseEvidenceKey.buildUploadID] == .string(exact.buildUploadID),
                    initial[ReleaseEvidenceKey.remoteBuildID] == .string(exact.buildID),
                    initial["group_ids"] == .array(allTargets.map { .string($0.id) }),
                    initial["distribution_modes"] == .object(Dictionary(uniqueKeysWithValues:
                        allTargets.map { ($0.id, JSONValue.string($0.distribution.rawValue)) })),
                    case .object(let original)? = initial["group_relationships"],
                    Set(original.keys) == Set(currentPresence.keys),
                    original.allSatisfy({ key, value in
                        value == .bool(false) || (value == .bool(true) && currentPresence[key] == .bool(true))
                    }) else {
                    return .init(state: .unknown, recoverySuggestion: "Reconcile the original group and build relationships before resuming.")
                }
            }
            for target in missingManual {
                do {
                    try await client.addBuild(id: exact.buildID, toBetaGroupID: target.id)
                } catch let error as OpsError where ASCWriteRejection(error) != nil {
                    var evidence = ASCErrorDiagnostics.evidence(for: error)
                    evidence[ReleaseEvidenceKey.attemptID] = .string(attemptID)
                    evidence[ReleaseEvidenceKey.buildUploadID] = .string(exact.buildUploadID)
                    evidence[ReleaseEvidenceKey.remoteBuildID] = .string(exact.buildID)
                    evidence["authorization_id"] = .string(auth.authorizationID)
                    evidence["authorization_at"] = .string(auth.authorizedAt)
                    evidence["refused_group_id"] = .string(target.id)
                    evidence["accepted_write_before_failure"] = .bool(acceptedWrite)
                    return .init(state: acceptedWrite ? .unknown : .abortedBeforeWrite, evidence: evidence,
                        message: ASCErrorDiagnostics.message(for: error),
                        recoverySuggestion: "Apple rejected this group assignment. Check the key and group eligibility, then reconcile every relationship before resuming.")
                }
                acceptedWrite = true
            }
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.attemptID: .string(attemptID),
                "authorization_id": .string(auth.authorizationID),
                "authorization_at": .string(auth.authorizedAt),
                ReleaseEvidenceKey.buildUploadID: .string(exact.buildUploadID),
                ReleaseEvidenceKey.remoteBuildID: .string(exact.buildID),
                "target_ids": .array(targets.map { .string($0.id) }),
            ])
        } catch let error as OpsError where error.code == .rateLimited {
            guard acceptedWrite else {
                return deferredRateLimit(error, operation: "manual TestFlight group assignment")
            }
            let evidence = ReleaseRateLimit.journalEvidence(for: error, retryAtFrom: now())
            return .init(state: .unknown, evidence: evidence,
                message: "A group request was rate limited after an earlier group write was accepted.",
                recoverySuggestion: "Wait for the recorded delay, then reconcile the exact group relationships before resuming.")
        } catch {
            // An ambiguous write keeps its binding identity so it can be
            // reconciled later.
            return .init(
                state: .unknown,
                evidence: [
                    ReleaseEvidenceKey.attemptID: .string(attemptID),
                    "authorization_id": .string(auth.authorizationID),
                    "authorization_at": .string(auth.authorizedAt),
                    ReleaseEvidenceKey.buildUploadID: .string(auth.buildUploadID),
                    ReleaseEvidenceKey.remoteBuildID: .string(auth.buildID),
                    "target_ids": .array(targets.map { .string($0.id) }),
                    "accepted_write_before_failure": .bool(acceptedWrite),
                ],
                message: "Manual group assignment returned a partial or ambiguous result.",
                recoverySuggestion: "Observe every exact group relationship before any explicit retry."
            )
        }
    }

    private func authorization(
        plan: ReleasePlan, exact: ExactTestFlightBuild, targetIDs: [String]
    ) -> UserAuthorization? {
        authorizations.first { value in
            (try? value.validate(
                action: .assignBetaGroups,
                plan: plan,
                buildUploadID: exact.buildUploadID,
                buildID: exact.buildID,
                targetIDs: targetIDs
            )) != nil
        }
    }

    private enum ReviewStatus { case waiting, inReview, approved, rejected, expired, unknown }
    private func reviewState(buildID: String) async throws -> (state: ReviewStatus, raw: String) {
        let values = try await client.listBetaReviewSubmissions(buildID: buildID)
        guard values.count == 1,
            values[0].relationships?.build?.data?.type == "builds",
            values[0].relationships?.build?.data?.id == buildID,
            let raw = values[0].attributes?.betaReviewState
        else { return (.unknown, values.isEmpty ? "ABSENT" : "AMBIGUOUS") }
        switch ASCBetaReviewState(rawValue: raw) {
        case .waitingForReview: return (.waiting, raw)
        case .inReview: return (.inReview, raw)
        case .approved: return (.approved, raw)
        case .rejected: return (.rejected, raw)
        case nil: return (.unknown, raw)
        }
    }

    private func failedBuild(
        _ exact: ExactTestFlightBuild,
        state: String,
        evidence supplied: [String: JSONValue]? = nil
    ) -> ReleaseStepObservation {
        var evidence = supplied ?? exact.evidence
        evidence["beta_review_state"] = evidence["beta_review_state"] ?? .string(state)
        return .init(
            state: .failed, confidence: .definitive, evidence: evidence,
            message: "TestFlight delivery reached terminal state \(state)."
        )
    }
}
