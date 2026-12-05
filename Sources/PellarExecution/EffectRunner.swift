import PellarASC
import PellarCore
import Foundation

protocol LedgerEffect: Equatable {
    var id: String { get }
}
extension AssetLibraryEffect: LedgerEffect {}
extension ProductPageEffect: LedgerEffect {}

struct EffectRunText {
    let preparationChanged: String
    let actionChanged: String
    let completionChanged: String
    let gateFailed: String
    let closureUnrecorded: String
    let reloadAction: String
    let actionFailed: String
    let outcomeUnrecorded: String
    /// Message prefix when a read or local step fails before the first write.
    /// Nil when the lane's ledger accepts no `pre_dispatch_failed` closure, so
    /// such a failure leaves the attempt unknown.
    let preDispatchFailed: String?
}

/// What a lane supplies to `EffectRunner`: its ledger, its grant, and how it
/// prepares, writes and observes one effect.
protocol EffectLane {
    associatedtype Effect: LedgerEffect
    associatedtype Journal: SequencedEffectJournal
    associatedtype Prepared

    var text: EffectRunText { get }
    func now() -> Date
    func sleep() async

    func load() throws -> Journal
    func append(expectedHead: String, kind: EffectJournalEvent.Kind, effectID: String?, attemptID: String?,
        evidence: [String: JSONValue]) throws -> Journal
    func pending(in journal: Journal) -> Effect?

    /// Whether a grant names this effect's action; otherwise the run stops before it.
    func isGranted(_ effect: Effect) -> Bool
    /// The grant's `authorization_id` and `authorization_sha256`, or the reason it does not authorize now.
    func authorize(_ effect: Effect, journal: Journal, requireIntent: Bool) throws -> [String: JSONValue]

    /// The event that resolves an open intent from a fresh read, or nil while it stays unknown.
    func resolveOpenIntent(_ effect: Effect, journal: Journal) async throws -> (kind: EffectJournalEvent.Kind, evidence: [String: JSONValue])?
    /// Every remote read and precondition, before any intent is recorded.
    /// `intentScope` is sealed into the intent; `evidence` starts the attempt's record.
    func prepare(_ effect: Effect, journal: Journal) async throws
        -> (prepared: Prepared, intentScope: [String: JSONValue], evidence: [String: JSONValue])
    func dispatch(_ effect: Effect, _ prepared: Prepared, attempt: EffectAttempt<Self>) async throws
    func observe(_ effect: Effect, evidence: [String: JSONValue], journal: Journal) async throws -> [String: JSONValue]?

    func describeClosedAttempt(_ failure: OpsError) -> (message: String, details: [String: JSONValue])
    /// Lane evidence about a failure after a write may have taken effect.
    func annotateUnknown(_ evidence: inout [String: JSONValue], failure: OpsError, attempt: EffectAttempt<Self>)
    func describeUnknown(_ failure: OpsError, prepared: Prepared, attempt: EffectAttempt<Self>) -> (message: String, details: [String: JSONValue])

    /// Checks that run once every effect is complete, before `finished`.
    func verifyBeforeFinish() async throws
    var finishedEvidence: [String: JSONValue] { get }
}

/// The write loop of the sequenced lanes. Per pending effect: an open intent
/// is only observed, never replayed; otherwise, with a grant, prepare, record
/// intent, gate and send each write, then complete, leave it unknown, or
/// close it when nothing sent can have taken effect.
struct EffectRunner<Lane: EffectLane> {
    let lane: Lane

    private enum Outcome { case completed(Lane.Journal), unresolved(Lane.Journal) }

    func run(from initial: Lane.Journal, observeOnly: Bool) async throws -> Lane.Journal {
        var journal = initial
        while let effect = lane.pending(in: journal) {
            if let intent = journal.intent(effect.id) {
                guard let resolution = try await lane.resolveOpenIntent(effect, journal: journal) else {
                    return try lane.load() // ambiguity never authorizes another write
                }
                journal = try record(effect, attemptID: intent.attemptID!, kind: resolution.kind, evidence: resolution.evidence)
                continue
            }
            guard !observeOnly, lane.isGranted(effect) else { return journal }
            if let wait = try ZeroWriteClosure.remainingWait(journal.events, effectID: effect.id, now: lane.now()) {
                throw ReleaseRateLimit.closedAttemptWait(seconds: wait)
            }
            switch try await attempt(effect, after: journal) {
            case .completed(let next): journal = next
            case .unresolved(let last): return last
            }
        }
        try await lane.verifyBeforeFinish()
        let current = try lane.load()
        guard !current.cancelled, lane.pending(in: current) == nil else {
            throw OpsError(code: .integrityError, message: lane.text.completionChanged)
        }
        return try lane.append(expectedHead: current.head, kind: .finished, effectID: nil, attemptID: nil,
            evidence: lane.finishedEvidence)
    }

    /// Appends to the attempt only while the reloaded ledger still has it open.
    func record(_ effect: Lane.Effect, attemptID: String, kind: EffectJournalEvent.Kind,
        evidence: [String: JSONValue]) throws -> Lane.Journal {
        let current = try lane.load()
        guard !current.cancelled, !current.finished, lane.pending(in: current) == effect,
              current.intent(effect.id)?.attemptID == attemptID else {
            throw OpsError(code: .interactionRequired, message: lane.text.actionChanged)
        }
        return try lane.append(expectedHead: current.head, kind: kind, effectID: effect.id, attemptID: attemptID, evidence: evidence)
    }

    private func attempt(_ effect: Lane.Effect, after journal: Lane.Journal) async throws -> Outcome {
        let (prepared, intentScope, evidence) = try await lane.prepare(effect, journal: journal)
        let current = try lane.load()
        guard current.head == journal.head else {
            throw OpsError(code: .interactionRequired, message: lane.text.preparationChanged)
        }
        let grant = try lane.authorize(effect, journal: current, requireIntent: false)
        let attemptID = UUID().uuidString.lowercased()
        let intent = try lane.append(expectedHead: journal.head, kind: .intent, effectID: effect.id, attemptID: attemptID,
            evidence: intentScope.merging(grant) { _, granted in granted })
        let attempt = EffectAttempt(runner: self, effect: effect, id: attemptID, grant: grant, journal: intent, evidence: evidence)
        do {
            try await lane.dispatch(effect, prepared, attempt: attempt)
            attempt.evidence["write_attempt_count"] = .int(attempt.writes)
            var matched: [String: JSONValue]?
            for iteration in 0..<10 {
                matched = try await lane.observe(effect, evidence: attempt.evidence, journal: attempt.journal)
                if matched != nil { break }
                if iteration < 9 { await lane.sleep() }
            }
            if let matched { return .completed(try attempt.record(.completed, evidence: matched)) }
            attempt.evidence["recovery"] = .string("observe_exact_recorded_ids")
            return .unresolved(try attempt.record(.unknown, evidence: attempt.evidence))
        } catch {
            if let (failure, closure) = attempt.zeroWriteClosure(after: error) {
                throw try close(attempt, failure: failure, closure: closure)
            }
            throw try leaveUnknown(attempt, prepared: prepared, error: error)
        }
    }

    /// Closes on the head this attempt last wrote, so it can never close over
    /// another writer's events; the ledger admits only pre-dispatch progress in between.
    private func close(_ attempt: EffectAttempt<Lane>, failure: OpsError, closure: [String: JSONValue]) throws -> OpsError {
        do {
            _ = try lane.append(expectedHead: attempt.journal.head, kind: .abortedNoWrite, effectID: attempt.effect.id,
                attemptID: attempt.id, evidence: closure)
        } catch let recording {
            let mapped = (recording as? OpsError) ?? OpsError(code: .integrityError, message: lane.text.closureUnrecorded)
            return OpsError(code: mapped.code, message: mapped.message,
                details: ["recovery_evidence": .object(closure), "nextAction": .string(lane.text.reloadAction)])
        }
        var (message, details) = lane.describeClosedAttempt(failure)
        details["recovery_evidence"] = .object(closure)
        if ZeroWriteClosure.retryWindow(closure) == .requiresInspection {
            message += " " + ZeroWriteClosure.missingDeadline.message
            details["nextAction"] = ZeroWriteClosure.inspectionAction
        } else {
            details["nextAction"] = .string("review_exact_next_action_and_authorize")
        }
        return OpsError(code: failure.code, message: message, details: details)
    }

    private func leaveUnknown(_ attempt: EffectAttempt<Lane>, prepared: Lane.Prepared, error: Error) throws -> OpsError {
        let failure = (error as? OpsError) ?? OpsError(code: .integrityError, message: lane.text.actionFailed)
        lane.annotateUnknown(&attempt.evidence, failure: failure, attempt: attempt)
        attempt.evidence["write_attempt_count"] = .int(attempt.writes)
        attempt.evidence["recovery"] = .string("observe_exact_recorded_ids_no_replay")
        // A changed or cancelled ledger is never overwritten; the evidence goes back to the caller instead.
        do { _ = try attempt.record(.unknown, evidence: attempt.evidence) }
        catch let recording {
            let mapped = (recording as? OpsError) ?? OpsError(code: .integrityError, message: lane.text.outcomeUnrecorded)
            return OpsError(code: mapped.code, message: mapped.message, details: ["recovery_evidence": .object(attempt.evidence)])
        }
        var (message, details) = lane.describeUnknown(failure, prepared: prepared, attempt: attempt)
        details["recovery_evidence"] = .object(attempt.evidence)
        details["nextAction"] = .string("reconcile_observe_only")
        return OpsError(code: failure.code, message: message, details: details)
    }
}

/// One attempt while its lane dispatches: the evidence gathered so far, the
/// ledger as this attempt last wrote it, and what was sent or refused.
final class EffectAttempt<Lane: EffectLane> {
    let effect: Lane.Effect
    let id: String
    var evidence: [String: JSONValue]
    private(set) var journal: Lane.Journal
    private(set) var writes = 0
    /// The latest write ASC refused with proof it took no effect.
    private(set) var rejectedWrite: OpsError?
    private var gateRejection: OpsError?
    private let grant: [String: JSONValue]
    private let runner: EffectRunner<Lane>

    fileprivate init(runner: EffectRunner<Lane>, effect: Lane.Effect, id: String, grant: [String: JSONValue],
        journal: Lane.Journal, evidence: [String: JSONValue]) {
        self.runner = runner; self.effect = effect; self.id = id; self.grant = grant
        self.journal = journal; self.evidence = evidence
    }

    /// Re-checks the grant against a fresh ledger read before a write; a long
    /// preparation or an earlier write may have outlived it.
    func gate() throws {
        do { _ = try runner.lane.authorize(effect, journal: runner.lane.load(), requireIntent: true) }
        catch {
            if writes == 0 {
                gateRejection = (error as? OpsError) ?? OpsError(code: .integrityError, message: runner.lane.text.gateFailed)
            }
            throw error
        }
    }

    func send<T>(_ write: () async throws -> T) async throws -> T {
        writes += 1
        do { return try await write() }
        catch {
            if let rejection = ASCWriteRejection.noEffect(error) { rejectedWrite = rejection }
            throw error
        }
    }

    @discardableResult
    func record(_ kind: EffectJournalEvent.Kind, evidence: [String: JSONValue]) throws -> Lane.Journal {
        journal = try runner.record(effect, attemptID: id, kind: kind, evidence: evidence)
        return journal
    }

    func recordProgress() throws { try record(.progress, evidence: evidence) }

    /// The `aborted_no_write` evidence when nothing sent can have taken
    /// effect: no write left, or the only one sent was refused. Nil otherwise.
    fileprivate func zeroWriteClosure(after error: Error) -> (OpsError, [String: JSONValue])? {
        var closure = grant
        closure["write_attempt_count"] = .int(writes)
        closure["first_write_dispatched"] = .bool(writes != 0)
        if writes == 0, let gateRejection {
            closure["reason"] = "first_write_gate_rejected"
            closure["gate_error_code"] = .string(gateRejection.code.rawValue)
            return (gateRejection, closure)
        }
        if writes == 0, let prefix = runner.lane.text.preDispatchFailed {
            let failure = (error as? OpsError) ?? OpsError(code: .transportError, message: prefix + error.localizedDescription)
            closure["reason"] = "pre_dispatch_failed"
            closure["error_code"] = .string(failure.code.rawValue)
            return (failure, closure)
        }
        if writes == 1, let rejectedWrite {
            closure["reason"] = "first_write_rejected"
            closure["error_code"] = .string(rejectedWrite.code.rawValue)
            closure["http_status"] = rejectedWrite.details?["httpStatus"]
            if let seconds = ReleaseRateLimit.delay(rejectedWrite) {
                closure.merge(RetryDeadline(seconds: seconds, after: runner.lane.now()).evidence(.iso)) { _, new in new }
            }
            return (rejectedWrite, closure)
        }
        return nil
    }
}
