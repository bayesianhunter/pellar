import PellarASC
import PellarCore
import Foundation

extension AppStoreReleaseAdapter {
    /// An existing resource can be set again under the same grant. Bind its ID
    /// and the previous values of fields that still need a change. A partial
    /// PATCH may have satisfied any subset of the originally differing fields.
    func recoveryStillSafe(
        context: ReleaseObservationContext, targets: [String: String], differences: [String: String]
    ) -> Bool {
        guard context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil else { return true }
        guard case .object(let initial)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
            initial["setting_targets"] == .object(targets.mapValues(JSONValue.string)),
            case .object(let old)? = initial["setting_differences"] else { return false }
        return differences.allSatisfy { old[$0.key] == .string($0.value) }
    }

    func pendingSetting(
        context: ReleaseObservationContext, targets: [String: String], differences: [String: String],
        eligible: Bool, evidence: [String: JSONValue] = [:]
    ) -> ReleaseStepObservation {
        var facts = evidence
        facts["setting_targets"] = .object(targets.mapValues(JSONValue.string))
        facts["setting_differences"] = .object(differences.mapValues(JSONValue.string))
        var proof: ReleaseAttemptRecoveryProof?
        if eligible, !targets.isEmpty, let attempt = context.attemptID,
            context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil,
            recoveryStillSafe(context: context, targets: targets, differences: differences) {
            proof = .init(attemptID: attempt, evidence: ["existing_targets": facts["setting_targets"]!])
        }
        return .init(state: .notSatisfied, confidence: .definitive, evidence: facts,
                     recoverySuggestion: "Read the exact target IDs and compare the planned fields with the original observation.",
                     recoveryProof: proof)
    }

    /// Set immediately before each write call and cleared when it returns, so
    /// a failure can tell "nothing sent", "this write failed", and "a read
    /// after an accepted write failed" apart.
    struct AuthoringWrites {
        private(set) var sent = 0
        private(set) var inFlight = false
        mutating func begin() { sent += 1; inFlight = true }
        mutating func landed() { inFlight = false }
    }

    /// Before any write, a throttle or an expired grant is repairable and must
    /// not become a terminal `.failed`. After a write, a failure cannot prove
    /// rejection, and a failed read-back says nothing about the write.
    func authoringFailure(
        _ error: Error, operation: String, writes: AuthoringWrites
    ) -> ReleaseStepApplication {
        guard writes.sent > 0 else { return preflightFailure(error, operation: operation) }
        guard writes.inFlight else {
            // Every write returned; a read after it failed. Apple's read side
            // lags its writes, so even a 404 here says nothing definitive.
            return .init(
                state: .unknown,
                evidence: (error as? OpsError).map { ASCErrorDiagnostics.evidence(for: $0) } ?? [:],
                message: "\(operation): App Store Connect accepted the write, but reading it back failed (\(DurableErrorSummary.message(for: error)))",
                recoverySuggestion: "Reconcile to read the exact App Store state again; the write was accepted and must not be repeated blindly."
            )
        }
        return writeFailure(
            error,
            ambiguousMessage: "\(operation) may or may not have been accepted by App Store Connect.",
            recovery: "Observe the exact App Store state, then resume with the same current authorization; do not repeat the write blindly.",
            firstWrite: writes.sent == 1
        )
    }

    /// Classifies a throw from the reads and authorization checks made before
    /// any write. `.failed` freezes the whole run and strands earlier
    /// irreversible writes, so only a remote fact definitively wrong for this
    /// plan earns it; repairable causes close the attempt as `abortedBeforeWrite`.
    func preflightFailure(
        _ error: Error,
        operation: String
    ) -> ReleaseStepApplication {
        guard let ops = error as? OpsError else {
            return .init(
                state: .abortedBeforeWrite,
                message: "\(operation) preflight failed before any write: \(error)",
                recoverySuggestion: "Observe the exact App Store state, then resume; nothing was sent."
            )
        }
        let safeEvidence = ASCErrorDiagnostics.evidence(for: ops)
        let diagnosticMessage = ASCErrorDiagnostics.message(for: ops)
        switch ops.code {
        case .rateLimited:
            var evidence = safeEvidence
            evidence["error_code"] = .string(ops.code.rawValue)
            let retryAfterSeconds = ReleaseRateLimit.seconds(ops)
            return .init(
                state: .deferred,
                evidence: evidence,
                message: "App Store Connect rate limited \(operation) preflight; nothing was sent. \(diagnosticMessage)",
                retryAfterSeconds: retryAfterSeconds,
                recoverySuggestion: "Wait for the recorded delay, then resume with the same current authorization."
            )
        case .remoteStateError, .integrityError:
            return .init(
                state: .failed,
                evidence: safeEvidence,
                message: "\(operation) is definitively not possible for this plan: \(diagnosticMessage)"
            )
        default:
            // Missing/expired authorization, credentials, transport, internal.
            // All repairable without a new plan.
            return .init(
                state: .abortedBeforeWrite,
                evidence: safeEvidence,
                message: diagnosticMessage,
                recoverySuggestion: "Repair the reported local condition or wait out the remote one, then resume; \(operation) was not sent."
            )
        }
    }

    /// `firstWrite`: the failing request was this invocation's first write,
    /// so an answer proving it took no effect also proves the invocation wrote
    /// nothing.
    func writeFailure(
        _ error: Error,
        ambiguousMessage: String,
        recovery: String,
        firstWrite: Bool
    ) -> ReleaseStepApplication {
        let safeEvidence = (error as? OpsError).map { ASCErrorDiagnostics.evidence(for: $0) } ?? [:]
        let diagnosticSuffix: String
        if case .array(let rows)? = safeEvidence["ascDiagnostics"] {
            let codes = rows.compactMap { value -> String? in
                guard case .object(let row) = value, case .string(let code)? = row["code"] else { return nil }
                return code
            }
            diagnosticSuffix = codes.isEmpty ? "" : " Apple error codes: \(Set(codes).sorted().joined(separator: ", "))."
        } else { diagnosticSuffix = "" }
        if let ops = error as? OpsError, ops.code == .rateLimited {
            var evidence = safeEvidence
            evidence["error_code"] = .string(ops.code.rawValue)
            let retryAfterSeconds = ReleaseRateLimit.seconds(ops)
            if !firstWrite {
                evidence["accepted_write_before_failure"] = .bool(true)
                evidence["retryAfterSeconds"] = .int(retryAfterSeconds)
                return .init(state: .unknown, evidence: evidence,
                    message: "App Store Connect rate limited a later write after accepting an earlier one. \(diagnosticSuffix)",
                    recoverySuggestion: "Wait for the recorded delay, then reconcile the exact state of this attempt before any further write.")
            }
            return .init(
                state: .deferred,
                evidence: evidence,
                message: "App Store Connect rate limited the write before accepting it. \(ASCErrorDiagnostics.message(for: ops))\(diagnosticSuffix)",
                retryAfterSeconds: retryAfterSeconds,
                recoverySuggestion: "Wait for the recorded delay, observe the exact App Store state, then retry only with the same current authorization."
            )
        }
        if let ops = error as? OpsError, let rejection = ASCWriteRejection(ops) {
            let repair: String
            switch rejection {
            case .refused:
                return .init(
                    state: .failed,
                    evidence: safeEvidence,
                    message: "App Store Connect definitively rejected the write: \(ASCErrorDiagnostics.message(for: ops))\(diagnosticSuffix)"
                )
            case .other:
                return .init(
                    state: .unknown,
                    evidence: safeEvidence,
                    message: "App Store Connect refused the write (HTTP \(rejection.status)); it took no effect. \(ASCErrorDiagnostics.message(for: ops))\(diagnosticSuffix)",
                    recoverySuggestion: "Inspect the reported error, then reconcile; this refusal is not known to be final."
                )
            case .credentials: repair = ASCWriteRejection.credentialRecovery
            case .conflict(let codes): repair = ASCWriteRejection.conflictRepair(codes: codes)
            }
            // A repairable refusal is never terminal.
            return .init(
                state: firstWrite ? .abortedBeforeWrite : .unknown,
                evidence: safeEvidence,
                message: "App Store Connect refused the write (HTTP \(rejection.status)); it took no effect. \(ASCErrorDiagnostics.message(for: ops))\(diagnosticSuffix)",
                recoverySuggestion: firstWrite
                    ? repair
                    : "\(repair) Earlier writes of this attempt were accepted; resume reconciles them first."
            )
        }
        // Keep the ambiguous outcome; raw details can reflect review credentials.
        let diagnosis: String
        if let ops = error as? OpsError {
            diagnosis = [ops.code.rawValue, ASCErrorDiagnostics.message(for: ops)]
                .filter { !$0.isEmpty }
                .joined(separator: ": ")
        } else {
            diagnosis = String(describing: error)
        }
        return .init(
            state: .unknown,
            evidence: safeEvidence,
            message: "\(ambiguousMessage) Underlying failure: \(diagnosis)\(diagnosticSuffix)",
            recoverySuggestion: recovery
        )
    }
}
