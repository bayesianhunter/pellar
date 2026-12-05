import PellarASC
import PellarCore
import Foundation

public enum OfficialUploadSeamKind: String, Codable, Sendable {
    case buildUploadAPI = "build_upload_api"
    case xcrunAltool = "xcrun_altool"
}

public enum OfficialUploadSeamStatus: String, Codable, Sendable {
    /// The seam's contract exists but no upload has proved it end to end.
    case liveVerificationPending = "live_verification_pending"
}

public struct OfficialUploadSeam: Equatable, Sendable {
    public let kind: OfficialUploadSeamKind
    public let status: OfficialUploadSeamStatus

    public init(kind: OfficialUploadSeamKind, status: OfficialUploadSeamStatus) {
        self.kind = kind
        self.status = status
    }

    public static let buildUploadAPIPending = OfficialUploadSeam(
        kind: .buildUploadAPI, status: .liveVerificationPending
    )
    public static let officialCLIPending = OfficialUploadSeam(
        kind: .xcrunAltool, status: .liveVerificationPending
    )
}

public struct UploadAuthorization: Equatable, Sendable {
    public let authorizationID: String
    public let planHash: String
    public let artifactSHA256: String
    public let authorizedAt: String?
    /// Explicit human adoption of a pre-existing remote Build Upload. This is
    /// remote-identity approval, not proof that ASC bytes equal the local SHA.
    public let adoptExistingBuildUploadID: String?

    public init(
        authorizationID: String,
        planHash: String,
        artifactSHA256: String,
        authorizedAt: String? = nil,
        adoptExistingBuildUploadID: String? = nil
    ) {
        self.authorizationID = authorizationID
        self.planHash = planHash
        self.artifactSHA256 = artifactSHA256
        self.authorizedAt = authorizedAt
        self.adoptExistingBuildUploadID = adoptExistingBuildUploadID
    }

    public func validate(plan: ReleasePlan, fingerprint: ReleaseArtifactFingerprint) throws {
        var issues: [String] = []
        if authorizationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("upload authorization ID is required")
        }
        if planHash != plan.planHash { issues.append("upload authorization plan hash mismatch") }
        if artifactSHA256 != fingerprint.sha256 {
            issues.append("upload authorization artifact SHA-256 mismatch")
        }
        if let adoptExistingBuildUploadID,
           adoptExistingBuildUploadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("adopted Build Upload ID must not be empty")
        }
        guard issues.isEmpty else { throw ReleasePlanValidationError(issues: issues) }
    }
}

public enum OfficialUploadCorrelationStrength: String, Codable, Sendable {
    /// A real Build Upload ID returned by the official write seam and restored
    /// from durable attempt evidence.
    case exactBuildUploadID = "exact_build_upload_id"
    /// A pre-existing Build Upload explicitly selected by the user.
    case explicitAuthorizedAdoption = "explicit_authorized_adoption"
}

public struct OfficialUploadValidation: Equatable, Sendable {
    public enum State: String, Sendable { case validated, rejected, unknown }
    public let state: State
    public let evidence: [String: JSONValue]
    public let message: String?

    public init(state: State, evidence: [String: JSONValue] = [:], message: String? = nil) {
        self.state = state
        self.evidence = evidence
        self.message = message
    }
}

public struct OfficialUploadSubmission: Equatable, Sendable {
    /// `rejected`: no write of this call took effect — none was sent, or
    /// Apple answered the first one with a repairable 4xx (credentials, role,
    /// or an existing Build Upload for this build number).
    public enum State: String, Sendable { case accepted, deferred, failed, rejected, unknown }
    public let state: State
    public let evidence: [String: JSONValue]
    public let message: String?
    public let recoverySuggestion: String?

    public init(
        state: State,
        evidence: [String: JSONValue] = [:],
        message: String? = nil,
        recoverySuggestion: String? = nil
    ) {
        self.state = state
        self.evidence = evidence
        self.message = message
        self.recoverySuggestion = recoverySuggestion
    }
}

public struct OfficialRemoteBuildObservation: Equatable, Sendable {
    public enum State: String, Sendable {
        case absent
        case processing
        case valid
        case invalid
        case unknown
    }

    public let state: State
    public let buildUploadID: String?
    public let buildID: String?
    public let buildUploadState: String?
    public let processingState: String?
    public let createdDate: String?
    public let uploadedDate: String?
    public let correlationStrength: OfficialUploadCorrelationStrength?
    public let observedAt: String
    public let confidence: ReleaseObservationConfidence
    public let retryAfterSeconds: Int?
    public let evidence: [String: JSONValue]

    public init(
        state: State,
        buildUploadID: String? = nil,
        buildID: String? = nil,
        buildUploadState: String? = nil,
        processingState: String? = nil,
        createdDate: String? = nil,
        uploadedDate: String? = nil,
        correlationStrength: OfficialUploadCorrelationStrength? = nil,
        observedAt: String,
        confidence: ReleaseObservationConfidence,
        retryAfterSeconds: Int? = nil,
        evidence: [String: JSONValue] = [:]
    ) {
        self.state = state
        self.buildUploadID = buildUploadID
        self.buildID = buildID
        self.buildUploadState = buildUploadState
        self.processingState = processingState
        self.createdDate = createdDate
        self.uploadedDate = uploadedDate
        self.correlationStrength = correlationStrength
        self.observedAt = observedAt
        self.confidence = confidence
        self.retryAfterSeconds = retryAfterSeconds
        self.evidence = evidence
    }
}

/// Replaceable interface shared by the direct Build Upload API and Apple's
/// official CLI fallback. No credential or transport type leaks into Core,
/// plans, or journals.
public protocol OfficialBuildUploading: Sendable {
    var seam: OfficialUploadSeam { get }
    func validate(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        attemptID: String
    ) async -> OfficialUploadValidation
    func upload(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        attemptID: String,
        existingBuildUploadID: String?
    ) async -> OfficialUploadSubmission
    func observe(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        context: ReleaseObservationContext,
        authorizedAdoptionBuildUploadID: String?
    ) async throws -> OfficialRemoteBuildObservation
}

public struct AppStoreBuildUploadAdapter: ReleaseExecutionAdapter, Sendable {
    public let supportedKinds: Set<ReleasePlan.StepKind> = [.upload, .waitForBuildProcessing]

    private let client: any OfficialBuildUploading
    private let authorization: UploadAuthorization?
    private let artifactVerifier: any ReleaseArtifactVerifying
    private let now: @Sendable () -> Date

    public init(
        client: any OfficialBuildUploading,
        authorization: UploadAuthorization?,
        artifactVerifier: any ReleaseArtifactVerifying = LocalReleaseArtifactVerifier(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.authorization = authorization
        self.artifactVerifier = artifactVerifier
        self.now = now
    }

    public func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        step.kind == .upload ? .observeOnlyAfterAmbiguousWrite : .safeToRepeat
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        try await observe(
            plan: plan,
            step: step,
            artifactFingerprint: artifactFingerprint,
            context: .none
        )
    }

    public func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        guard let fingerprint = artifactFingerprint else {
            return .init(
                state: .unknown,
                confidence: .unknown,
                message: "Upload observation requires the journal-bound typed fingerprint.",
                recoverySuggestion: "Complete validate-artifact before any upload observation."
            )
        }
        try fingerprint.validate(against: plan)
        // Decided before the engine can record durable apply intent: an
        // authorization that does not match the sealed reservation is a local
        // fault the operator fixes in seconds, not an irreversible attempt.
        if step.kind == .upload, context.attemptID == nil, let authorization,
            let fault = sealedReservationFault(plan: plan, authorization: authorization)
        {
            return .init(
                state: .unknown,
                confidence: .unknown,
                message: fault.message,
                recoverySuggestion: fault.recovery
            )
        }
        let authorizedAdoptionBuildUploadID: String?
        if context.attemptID == nil,
            let authorization,
            authorization.adoptExistingBuildUploadID != nil
        {
            do {
                try authorization.validate(plan: plan, fingerprint: fingerprint)
                authorizedAdoptionBuildUploadID = authorization.adoptExistingBuildUploadID
            } catch {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    message: "Build Upload adoption authorization does not bind the current plan and artifact: \(error.localizedDescription)",
                    recoverySuggestion: "Obtain a fresh authorization for the exact plan, IPA SHA-256, and Build Upload ID."
                )
            }
        } else {
            authorizedAdoptionBuildUploadID = nil
        }
        let remote = try await client.observe(
            plan: plan,
            fingerprint: fingerprint,
            context: context,
            authorizedAdoptionBuildUploadID: authorizedAdoptionBuildUploadID
        )
        switch step.kind {
        case .upload:
            if let attempt = context.attemptID, remote.state == .unknown,
               let direct = client as? DirectBuildUploadAPIUploader,
               let identity = authorization?.authorizationID,
               context.attemptEvidence["authorization_id"] == .string(identity),
               let parent = try await direct.pendingReserve(plan: plan, fingerprint: fingerprint, context: context) {
                if let delay = RetryDeadline(.epoch, in: context.attemptEvidence)?.remainingSeconds(at: now()) {
                    return .init(state: .waiting, confidence: .eventuallyConsistent, retryAfterSeconds: delay)
                }
                let proof: [String: JSONValue] = [ReleaseEvidenceKey.buildUploadID: .string(parent), "reserve_definitively_rejected": true]
                return .init(state: .notSatisfied, confidence: .definitive, evidence: proof,
                             recoveryProof: .init(attemptID: attempt, evidence: proof))
            }
            if let attempt = context.attemptID, remote.state == .unknown,
               remote.buildUploadState == "AWAITING_UPLOAD", remote.buildID == nil,
               let direct = client as? DirectBuildUploadAPIUploader,
               let identity = authorization?.authorizationID,
               context.attemptEvidence["authorization_id"] == .string(identity),
               let file = try await direct.pendingFile(plan: plan, fingerprint: fingerprint, context: context) {
                if let delay = RetryDeadline(.epoch, in: context.attemptEvidence)?.remainingSeconds(at: now()) {
                    return .init(state: .waiting, confidence: .eventuallyConsistent, retryAfterSeconds: delay)
                }
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                guard let start = context.attemptStartedAt.flatMap(formatter.date(from:)),
                      let observed = ISO8601DateFormatter().date(from: remote.observedAt) else {
                    return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Inspect the timestamp of the original upload attempt.")
                }
                let remaining = 60 - observed.timeIntervalSince(start)
                if remaining > 0 {
                    return .init(state: .waiting, confidence: .eventuallyConsistent, retryAfterSeconds: Int(ceil(min(60, remaining))))
                }
                let proof: [String: JSONValue] = ["build_upload_file_id": .string(file.id), "checksum_sha256": .string(fingerprint.sha256)]
                return .init(state: .notSatisfied, confidence: .definitive, evidence: proof,
                             recoveryProof: .init(attemptID: attempt, evidence: proof))
            }
            return uploadObservation(remote, fingerprint: fingerprint, plan: plan)
        case .waitForBuildProcessing:
            // Carried forward from whichever step sealed the identity — this
            // step's own seal is empty until it succeeds, and the identity it
            // reports belongs to `upload`.
            return processingObservation(
                remote,
                trustedEvidence: context.sealed.own.isEmpty
                    ? context.sealed.from("upload") : context.sealed.own
            )
        default:
            return .init(
                state: .unknown,
                confidence: .unknown,
                recoverySuggestion: "Register the adapter that owns \(step.kind.rawValue)."
            )
        }
    }

    public func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        try await apply(
            plan: plan,
            step: step,
            attemptID: attemptID,
            artifactFingerprint: artifactFingerprint,
            context: .none
        )
    }

    public func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepApplication {
        guard step.kind == .upload else {
            return .init(
                state: .failed,
                message: "Build processing is observe/poll only and has no apply operation."
            )
        }
        guard let fingerprint = artifactFingerprint else {
            return .init(state: .failed, message: "Upload requires a typed artifact fingerprint.")
        }
        try fingerprint.validate(against: plan)
        guard let authorization else {
            return .init(
                state: .failed,
                message: "Explicit upload authorization is missing.",
                recoverySuggestion: "Obtain user authorization bound to this plan hash and IPA SHA-256."
            )
        }
        try authorization.validate(plan: plan, fingerprint: fingerprint)
        if let fault = sealedReservationFaultForApply(
            plan: plan, authorization: authorization, context: context
        ) {
            var evidence: [String: JSONValue] = [
                "authorization_id": .string(authorization.authorizationID),
                "authorization_at": authorization.authorizedAt.map(JSONValue.string) ?? .null,
            ]
            evidence.merge(context.attemptEvidence) { _, durable in durable }
            return .init(
                state: .unknown,
                evidence: evidence,
                message: fault.message,
                recoverySuggestion: fault.recovery
            )
        }
        try artifactVerifier.verifyArtifact(fingerprint, against: plan)
        if context.attemptEvidence["reserve_definitively_rejected"] == true {
            guard let direct = client as? DirectBuildUploadAPIUploader, context.attemptID == attemptID,
                  context.attemptEvidence["authorization_id"] == .string(authorization.authorizationID),
                  let parent = try await direct.pendingReserve(plan: plan, fingerprint: fingerprint, context: context) else {
                return .init(state: .unknown, recoverySuggestion: "Read the exact original Build Upload and restore its authorization before reserving.")
            }
            let result = await direct.upload(plan: plan, fingerprint: fingerprint, attemptID: attemptID, existingBuildUploadID: parent)
            return .init(state: result.state == .accepted ? .accepted : .unknown, evidence: result.evidence,
                         message: result.message,
                         recoverySuggestion: result.recoverySuggestion ?? "Reconcile the original Build Upload before another dispatch.")
        }
        if context.attemptEvidence["build_upload_file_id"] != nil {
            guard let direct = client as? DirectBuildUploadAPIUploader, context.attemptID == attemptID,
                  context.attemptEvidence["authorization_id"] == .string(authorization.authorizationID) else {
                return .init(state: .unknown, recoverySuggestion: "Restore the original upload authorization and file identity.")
            }
            return await direct.finishPendingFile(plan: plan, fingerprint: fingerprint, context: context)
        }

        let validation = await client.validate(
            plan: plan, fingerprint: fingerprint, attemptID: attemptID
        )
        var evidence = validation.evidence
        evidence["authorization_id"] = .string(authorization.authorizationID)
        evidence["authorization_at"] = authorization.authorizedAt.map(JSONValue.string) ?? .null
        evidence["official_upload_seam"] = .string(client.seam.kind.rawValue)
        evidence["official_upload_seam_status"] = .string(client.seam.status.rawValue)
        evidence["validation_state"] = .string(validation.state.rawValue)
        switch validation.state {
        case .rejected:
            return .init(
                state: .failed,
                evidence: evidence,
                message: validation.message ?? "Apple validation rejected the artifact."
            )
        case .unknown:
            return .init(
                state: .unknown,
                evidence: evidence,
                message: validation.message ?? "Apple validation result is ambiguous.",
                recoverySuggestion: "Inspect validation evidence; do not upload until validation is definitive."
            )
        case .validated:
            break
        }

        // Close the validate→upload TOCTOU window. The engine already hashes
        // before durable write intent; this second check proves the exact same
        // typed bytes are still present after official validation.
        try artifactVerifier.verifyArtifact(fingerprint, against: plan)
        let upload = await client.upload(
            plan: plan,
            fingerprint: fingerprint,
            attemptID: attemptID,
            existingBuildUploadID: authorization.adoptExistingBuildUploadID
        )
        evidence.merge(upload.evidence) { _, new in new }
        switch upload.state {
        case .deferred:
            guard case .int(let seconds)? = upload.evidence["retryAfterSeconds"] else {
                return .init(state: .unknown, recoverySuggestion: "Observe the original upload before another dispatch.")
            }
            return .init(state: .deferred, evidence: evidence, retryAfterSeconds: seconds)

        case .accepted:
            return .init(
                state: .accepted,
                evidence: evidence,
                message: upload.message ?? "Official upload seam accepted the artifact."
            )
        case .failed:
            return .init(
                state: .failed,
                evidence: evidence,
                message: upload.message ?? "Official upload seam rejected the request."
            )
        case .rejected:
            return .init(
                state: .abortedBeforeWrite,
                evidence: evidence,
                message: upload.message ?? "No Build Upload write took effect.",
                recoverySuggestion: upload.recoverySuggestion
                    ?? "Repair the reported condition, then resume with a current exact upload authorization."
            )
        case .unknown:
            return .init(
                state: .unknown,
                evidence: evidence,
                message: upload.message ?? "Upload timed out or returned a partial result.",
                recoverySuggestion: upload.recoverySuggestion
                    ?? "Recover the exact Build Upload ID from official upload or journal evidence; never infer ownership from timestamps or submit a duplicate upload."
            )
        }
    }

    /// The sealed sidecar, not the authorization template, says whether this
    /// export left an empty reservation; ignoring it would create a second Build
    /// Upload. Decided during observation because the engine records
    /// irreversible apply intent before calling the adapter; `apply` repeats the
    /// check for direct callers.
    private func sealedReservationFault(
        plan: ReleasePlan,
        authorization: UploadAuthorization
    ) -> (message: String, recovery: String)? {
        let sealed: XcodeExportBuildUploadReservation.Record?
        do {
            sealed = try XcodeExportBuildUploadReservation.readIfPresent(
                artifactPath: plan.artifact.path, plan: plan
            )
        } catch {
            return (
                "The Xcode export Build Upload reservation sidecar could not be read: \(error.localizedDescription)",
                "Restore or remove the sidecar next to the planned IPA, then reconcile; nothing was uploaded."
            )
        }
        // Adoption without a local sidecar is gated by exact authorization and
        // remote identity; only a reservation this export sealed constrains the
        // authorization.
        guard let sealedID = sealed?.buildUploadID else { return nil }
        switch authorization.adoptExistingBuildUploadID {
        case sealedID:
            return nil
        case nil:
            return (
                "This export sealed empty Build Upload \(sealedID); the upload authorization does not adopt it.",
                "Obtain an upload authorization whose binding.adoptExistingBuildUploadID is exactly \(sealedID); uploading without it would create a duplicate Build Upload."
            )
        case let adopted?:
            return (
                "The upload authorization adopts Build Upload \(adopted), but this export sealed \(sealedID).",
                "Obtain an authorization bound to the exact sealed reservation; ownership is never inferred from a list response or a timestamp."
            )
        }
    }

    /// The public engine path seals the reservation identity into
    /// apply_started before calling the adapter. Consume that immutable binding
    /// instead of reopening a path that may drift after durable intent. Direct
    /// library callers have no such context, so they retain the defensive disk
    /// check and receive a recoverable unknown on mismatch.
    private func sealedReservationFaultForApply(
        plan: ReleasePlan,
        authorization: UploadAuthorization,
        context: ReleaseObservationContext
    ) -> (message: String, recovery: String)? {
        if context.attemptID != nil {
            guard case .string(let sealedID)? = context.attemptEvidence[
                "xcode_export_build_upload_id"
            ] else {
                // The public authorizer observed no Xcode-created reservation.
                // Explicit adoption of an older remote resource remains valid.
                return nil
            }
            guard authorization.adoptExistingBuildUploadID != sealedID else { return nil }
            return (
                "The durable upload intent binds Xcode export reservation \(sealedID), but the adapter authorization differs.",
                "Reconcile the exact durable attempt; do not reinterpret it with a changed authorization."
            )
        }
        return sealedReservationFault(plan: plan, authorization: authorization)
    }

    private func uploadObservation(
        _ remote: OfficialRemoteBuildObservation,
        fingerprint: ReleaseArtifactFingerprint,
        plan: ReleasePlan
    ) -> ReleaseStepObservation {
        switch remote.state {
        case .processing, .valid, .invalid:
            guard let buildUploadID = remote.buildUploadID,
                let correlation = remote.correlationStrength
            else {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    evidence: remote.evidence,
                    message: "A remote build exists, but no auditable Build Upload correlation proves this attempt owns it.",
                    recoverySuggestion: "Use the exact Build Upload ID from durable attempt evidence. Explicit exact-ID adoption is only for a pre-existing resource when no unresolved attempt exists; timestamps never prove ownership."
                )
            }
            // Upload success proves a stable correlation, not a snapshot of
            // mutable processing state. Preserve only durable attempt/audit
            // fields so PROCESSING -> COMPLETE does not look like a regression
            // on the next reconcile pass.
            let durableKeys: Set<String> = [
                ReleaseEvidenceKey.attemptID, "authorization_at", "authorization_id",
                "build_upload_file_committed", "build_upload_file_id",
                "checksum_algorithm", "checksum_sha256", "official_upload_seam",
                "official_upload_seam_status", "upload_operation_count",
                "validation_scope", "validation_state",
            ]
            var evidence = remote.evidence.filter { durableKeys.contains($0.key) }
            evidence[ReleaseEvidenceKey.buildUploadID] = .string(buildUploadID)
            evidence["correlation_strength"] = .string(correlation.rawValue)
            evidence["remote_identity_kind"] = .string("build_upload")
            return .init(
                state: remote.state == .invalid ? .failed : .satisfied,
                confidence: remote.confidence,
                evidence: evidence,
                message: remote.state == .invalid
                    ? "The correlated Build Upload failed."
                    : "A remote Build Upload is auditable as correlated to this authorized attempt; ASC does not expose binary SHA equality."
            )
        case .absent:
            guard let authorization else {
                return .init(
                    state: .notSatisfied,
                    confidence: remote.confidence,
                    evidence: [
                        "official_upload_seam": .string(client.seam.kind.rawValue),
                        "official_upload_seam_status": .string(client.seam.status.rawValue),
                    ],
                    message: "No matching remote build is currently visible. Upload remains an eligible write, subject to exact user authorization."
                )
            }
            do { try authorization.validate(plan: plan, fingerprint: fingerprint) } catch {
                return .init(
                    state: .unknown,
                    confidence: .unknown,
                    message: "Upload authorization does not bind the current artifact: \(error.localizedDescription)",
                    recoverySuggestion: "Obtain a fresh authorization for the exact plan and bytes."
                )
            }
            return .init(
                state: .notSatisfied,
                confidence: remote.confidence,
                evidence: remote.evidence,
                message: "No matching remote build is currently visible.",
                retryAfterSeconds: remote.retryAfterSeconds
            )
        case .unknown:
            // An AWAITING_UPLOAD reservation that already carries a build is
            // not empty; it stays ambiguous, exactly like the direct uploader's
            // own reuse guard requires.
            if remote.buildUploadState == "AWAITING_UPLOAD",
               remote.buildID == nil,
               remote.correlationStrength == .explicitAuthorizedAdoption {
                return .init(
                    state: .notSatisfied,
                    confidence: .definitive,
                    evidence: remote.evidence,
                    message: "The exact Xcode export reservation is empty and ready for the separately authorized IPA upload."
                )
            }
            return .init(
                state: .unknown,
                confidence: .unknown,
                evidence: remote.evidence,
                message: "Remote Build Upload correlation is ambiguous.",
                recoverySuggestion: "Resolve duplicate, pre-existing, malformed, or unlinked Build Upload state before any upload."
            )
        }
    }

    private func processingObservation(
        _ remote: OfficialRemoteBuildObservation,
        trustedEvidence: [String: JSONValue]
    ) -> ReleaseStepObservation {
        var evidence = trustedEvidence
        evidence.merge(remote.evidence) { _, current in current }
        if let buildID = remote.buildID { evidence[ReleaseEvidenceKey.remoteBuildID] = .string(buildID) }
        evidence["processing_state"] = remote.processingState.map(JSONValue.string) ?? .null
        if evidence["observed_at"] == nil {
            evidence["observed_at"] = .string(remote.observedAt)
        }
        switch remote.state {
        case .valid:
            return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
        case .processing, .absent:
            return .init(
                state: .waiting,
                confidence: .eventuallyConsistent,
                evidence: evidence,
                message: "App Store Connect build processing is not yet definitive.",
                retryAfterSeconds: max(1, remote.retryAfterSeconds ?? 30)
            )
        case .invalid:
            return .init(
                state: .failed,
                confidence: .definitive,
                evidence: evidence,
                message: "App Store Connect marked the build invalid."
            )
        case .unknown:
            return .init(
                state: .unknown,
                confidence: .unknown,
                evidence: evidence,
                recoverySuggestion: "Inspect the raw processing state before continuing."
            )
        }
    }
}

public protocol ASCRemoteBuildObserving: Sendable {
    func observe(
        plan: ReleasePlan,
        context: ReleaseObservationContext,
        authorizedAdoptionBuildUploadID: String?
    ) async throws -> OfficialRemoteBuildObservation
}

public struct ASCClientRemoteBuildObserver: ASCRemoteBuildObserving, Sendable {
    private let client: any BuildUploadAPIClienting
    private let now: @Sendable () -> Date

    public init(
        client: any BuildUploadAPIClienting,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.now = now
    }

    public init(client: ASCClient, now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = ASCBuildUploadAPIClient(client: client)
        self.now = now
    }

    public func observe(
        plan: ReleasePlan,
        context: ReleaseObservationContext,
        authorizedAdoptionBuildUploadID: String?
    ) async throws -> OfficialRemoteBuildObservation {
        let observationDate = now()
        let observedAt = ISO8601DateFormatter().string(from: observationDate)

        // This attempt's own reservation first — a stale sealed id must never
        // stand in for one this attempt made. Otherwise whichever earlier step
        // sealed the upload identity.
        var knownEvidence = context.attemptEvidence
        if knownEvidence[ReleaseEvidenceKey.buildUploadID] == nil {
            knownEvidence = context.sealed.own[ReleaseEvidenceKey.buildUploadID] != nil
                ? context.sealed.own
                : (context.sealed.nearest(ReleaseEvidenceKey.buildUploadID).map { fact in
                    context.sealed.from(fact.sourceStepID)
                } ?? [:])
        }
        if case .string(let knownID)? = knownEvidence[ReleaseEvidenceKey.buildUploadID] {
            let resource = try await client.getBuildUpload(id: knownID)
            return try await observation(
                resource: resource,
                plan: plan,
                observedAt: observedAt,
                correlation: .exactBuildUploadID,
                inheritedEvidence: knownEvidence
            )
        }

        let resources = try await client.listBuildUploads(
            appID: plan.app.id,
            marketingVersion: plan.release.marketingVersion,
            buildNumber: plan.release.build
        )
        let malformed = resources.filter { !hasCompleteIdentity($0) }
        guard malformed.isEmpty else {
            return .init(
                state: .unknown,
                observedAt: observedAt,
                confidence: .unknown,
                evidence: [
                    "malformed_build_upload_ids": .array(malformed.map { .string($0.id) })
                ]
            )
        }

        let matches = resources.filter { matchesIdentity($0, plan: plan) }
        guard matches.count <= 1 else {
            return .init(
                state: .unknown,
                observedAt: observedAt,
                confidence: .unknown,
                evidence: [
                    "matching_build_upload_ids": .array(matches.map { .string($0.id) })
                ]
            )
        }
        if context.attemptID == nil {
            if let adoptedID = authorizedAdoptionBuildUploadID {
                guard let adopted = matches.first(where: { $0.id == adoptedID }) else {
                    return .init(
                        state: .unknown,
                        observedAt: observedAt,
                        confidence: .unknown,
                        evidence: ["authorized_adoption_build_upload_id": .string(adoptedID)]
                    )
                }
                return try await observation(
                    resource: adopted,
                    plan: plan,
                    observedAt: observedAt,
                    correlation: .explicitAuthorizedAdoption,
                    inheritedEvidence: [:]
                )
            }
            guard matches.isEmpty else {
                return .init(
                    state: .unknown,
                    observedAt: observedAt,
                    confidence: .unknown,
                    evidence: [
                        "preexisting_build_upload_ids": .array(matches.map { .string($0.id) })
                    ]
                )
            }
            return .init(
                state: .absent,
                observedAt: observedAt,
                confidence: .definitive
            )
        }

        guard let startedAt = context.attemptStartedAt.flatMap(Self.parseDate) else {
            return .init(
                state: .unknown,
                observedAt: observedAt,
                confidence: .unknown,
                evidence: [ReleaseEvidenceKey.attemptID: context.attemptID.map(JSONValue.string) ?? .null]
            )
        }
        guard matches.isEmpty else {
            return .init(
                state: .unknown,
                observedAt: observedAt,
                confidence: .unknown,
                evidence: [
                    ReleaseEvidenceKey.attemptID: context.attemptID.map(JSONValue.string) ?? .null,
                    "unlinked_matching_build_upload_ids": .array(matches.map { .string($0.id) }),
                    "exact_build_upload_id_required": .bool(true),
                ]
            )
        }
        let reconciliationDeadline = startedAt.addingTimeInterval(5 * 60)
        guard observationDate < reconciliationDeadline else {
            return .init(
                state: .unknown,
                observedAt: observedAt,
                confidence: .unknown,
                evidence: [
                    ReleaseEvidenceKey.attemptID: context.attemptID.map(JSONValue.string) ?? .null,
                    "exact_build_upload_id_required": .bool(true),
                    "reconciliation_deadline": .string(
                        ISO8601DateFormatter().string(from: reconciliationDeadline)
                    ),
                ]
            )
        }
        return .init(
            state: .absent,
            observedAt: observedAt,
            confidence: .eventuallyConsistent,
            retryAfterSeconds: 30,
            evidence: [ReleaseEvidenceKey.attemptID: context.attemptID.map(JSONValue.string) ?? .null]
        )
    }

    private func observation(
        resource: ASCBuildUploadResource,
        plan: ReleasePlan,
        observedAt: String,
        correlation: OfficialUploadCorrelationStrength,
        inheritedEvidence: [String: JSONValue]
    ) async throws -> OfficialRemoteBuildObservation {
        guard matchesIdentity(resource, plan: plan) else {
            return .init(
                state: .unknown,
                buildUploadID: resource.id,
                observedAt: observedAt,
                confidence: .unknown,
                evidence: ["identity_mismatch_build_upload_id": .string(resource.id)]
            )
        }
        let uploadState = resource.attributes?.state?.state
        let buildID = resource.relationships?.build?.data?.id
        let build: ASCBuildResource?
        if let buildID {
            build = try await client.getBuild(id: buildID)
        } else {
            build = nil
        }
        if let build, build.attributes?.version != plan.release.build {
            return .init(
                state: .unknown,
                buildUploadID: resource.id,
                buildID: build.id,
                observedAt: observedAt,
                confidence: .unknown,
                evidence: ["linked_build_number_mismatch": .bool(true)]
            )
        }
        let processingState = build?.attributes?.processingState
        let state: OfficialRemoteBuildObservation.State
        if build?.attributes?.expired == true {
            state = .invalid
        } else { switch uploadState {
        case "FAILED":
            state = .invalid
        case "AWAITING_UPLOAD":
            state = .unknown
        case "PROCESSING":
            state = .processing
        case "COMPLETE":
            switch processingState {
            case "PROCESSING": state = .processing
            case "VALID": state = .valid
            case "FAILED", "INVALID": state = .invalid
            case nil: state = .unknown
            default: state = .unknown
            }
        default:
            state = .unknown
        } }
        var evidence = inheritedEvidence
        evidence[ReleaseEvidenceKey.buildUploadID] = .string(resource.id)
        evidence["build_upload_state"] = uploadState.map(JSONValue.string) ?? .null
        evidence["correlation_strength"] = .string(correlation.rawValue)
        evidence["remote_identity_kind"] = .string("build_upload")
        evidence["expired"] = .bool(build?.attributes?.expired == true)
        evidence["build_audience_type"] = build?.attributes?.buildAudienceType
            .map(JSONValue.string) ?? .null
        return .init(
            state: state,
            buildUploadID: resource.id,
            buildID: buildID,
            buildUploadState: uploadState,
            processingState: processingState,
            createdDate: resource.attributes?.createdDate,
            uploadedDate: resource.attributes?.uploadedDate,
            correlationStrength: correlation,
            observedAt: observedAt,
            confidence: state == .unknown ? .unknown : .definitive,
            retryAfterSeconds: state == .processing ? 30 : nil,
            evidence: evidence
        )
    }

    private func hasCompleteIdentity(_ resource: ASCBuildUploadResource) -> Bool {
        guard let attributes = resource.attributes else { return false }
        return attributes.cfBundleShortVersionString != nil
            && attributes.cfBundleVersion != nil
            && attributes.platform != nil
    }

    private func matchesIdentity(_ resource: ASCBuildUploadResource, plan: ReleasePlan) -> Bool {
        resource.attributes?.cfBundleShortVersionString == plan.release.marketingVersion
            && resource.attributes?.cfBundleVersion == plan.release.build
            && resource.attributes?.platform == "IOS"
    }

    private static func parseDate(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: raw) { return parsed }
        return ISO8601DateFormatter().date(from: raw)
    }
}

/// Apple's official CLI fallback. The direct `buildUploads` REST client can
/// conform to `OfficialBuildUploading` without changing the reconciler.
public struct XcrunAltoolBuildUploader: OfficialBuildUploading, Sendable {
    public let seam: OfficialUploadSeam = .officialCLIPending

    private let runner: any CommandRunning
    private let observer: any ASCRemoteBuildObserving
    private let issuerID: String
    private let keyID: String
    private let workingDirectory: String
    private let environment: [String: String]

    public init(
        runner: any CommandRunning,
        observer: any ASCRemoteBuildObserving,
        issuerID: String,
        keyID: String,
        workingDirectory: String,
        environment: [String: String] = XcodeBuildAdapterConfiguration.defaultEnvironment()
    ) {
        self.runner = runner
        self.observer = observer
        self.issuerID = issuerID
        self.keyID = keyID
        self.workingDirectory = workingDirectory
        self.environment = environment
    }

    public func validate(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        attemptID: String
    ) async -> OfficialUploadValidation {
        do {
            let result = await runner.run(try command(action: "--validate-app", path: fingerprint.path))
            var evidence = result.evidence
            evidence[ReleaseEvidenceKey.attemptID] = .string(attemptID)
            evidence["official_cli_runtime_status"] = .string("live_verification_pending")
            if result.succeeded { return .init(state: .validated, evidence: evidence) }
            if result.terminationReason == .exited {
                return .init(state: .rejected, evidence: evidence, message: "altool validation exited nonzero")
            }
            return .init(
                state: .unknown,
                evidence: evidence,
                message: "altool validation could not establish runtime operability"
            )
        } catch {
            return .init(
                state: .unknown,
                evidence: ["official_cli_runtime_status": .string("live_verification_pending")],
                message: "altool command construction or spawn configuration failed: \(error.localizedDescription)"
            )
        }
    }

    public func upload(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        attemptID: String,
        existingBuildUploadID: String?
    ) async -> OfficialUploadSubmission {
        guard existingBuildUploadID == nil else {
            return .init(
                state: .failed,
                message: "The altool fallback cannot safely reuse an Xcode Build Upload reservation."
            )
        }
        do {
            let result = await runner.run(try command(action: "--upload-app", path: fingerprint.path))
            var evidence = result.evidence
            evidence[ReleaseEvidenceKey.attemptID] = .string(attemptID)
            evidence["official_cli_runtime_status"] = .string("live_verification_pending")
            if result.succeeded {
                // altool stdout is not parsed into a documented Build Upload
                // identifier here. The local attempt UUID and timestamps are
                // not remote identities, so reconciliation remains unknown
                // until an exact Build Upload ID is recovered or authorized.
                return .init(state: .accepted, evidence: evidence)
            }
            if result.terminationReason == .exited {
                return .init(state: .failed, evidence: evidence, message: "altool upload exited nonzero")
            }
            return .init(
                state: .unknown,
                evidence: evidence,
                message: "altool upload timed out, was cancelled, signaled, or exceeded output limits"
            )
        } catch {
            return .init(
                state: .unknown,
                evidence: ["official_cli_runtime_status": .string("live_verification_pending")],
                message: "altool command construction or spawn configuration failed: \(error.localizedDescription)"
            )
        }
    }

    public func observe(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        context: ReleaseObservationContext,
        authorizedAdoptionBuildUploadID: String?
    ) async throws -> OfficialRemoteBuildObservation {
        try await observer.observe(
            plan: plan,
            context: context,
            authorizedAdoptionBuildUploadID: authorizedAdoptionBuildUploadID
        )
    }

    public func command(action: String, path: String) throws -> CommandSpec {
        try CommandSpec(
            executable: .absolutePath("/usr/bin/xcrun"),
            arguments: [
                "altool", action, "-f", path, "-t", "ios",
                "--apiKey", keyID, "--apiIssuer", issuerID,
                "--output-format", "json",
            ],
            environment: environment,
            workingDirectory: workingDirectory,
            outputLimitBytes: 8 * 1_024 * 1_024,
            timeoutSeconds: action == "--upload-app" ? 30 * 60 : 10 * 60
        )
    }
}
