import Foundation

/// One line of an effect ledger (Asset Library, product pages, API mutations
/// and the Beta lanes). Each event hashes its predecessor's hash.
public struct EffectJournalEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case started, intent, progress, completed, unknown, cancelled, finished
        case abortedNoWrite = "aborted_no_write"
        case httpRejected = "http_rejected"
        case orderingNotApplicable = "ordering_not_applicable"
    }
    public let sequence: Int
    public let runID: String
    public let planHash: String
    public let occurredAt: String
    public let kind: Kind
    public let effectID: String?
    public let attemptID: String?
    public let evidence: [String: JSONValue]
    public let previousHash: String?
    public let eventHash: String
    private struct Unsigned: Codable {
        let sequence: Int; let runID: String; let planHash: String; let occurredAt: String
        let kind: Kind; let effectID: String?; let attemptID: String?
        let evidence: [String: JSONValue]; let previousHash: String?
    }
    private var unsigned: Unsigned { .init(sequence: sequence, runID: runID, planHash: planHash,
        occurredAt: occurredAt, kind: kind, effectID: effectID, attemptID: attemptID, evidence: evidence, previousHash: previousHash) }
    public static func make(sequence: Int, runID: String, planHash: String, at: Date,
        kind: Kind, effectID: String? = nil, attemptID: String? = nil,
        evidence: [String: JSONValue] = [:], previousHash: String? = nil) throws -> Self {
        let unsigned = Unsigned(sequence: sequence, runID: runID, planHash: planHash,
            occurredAt: ISO8601DateFormatter().string(from: at), kind: kind, effectID: effectID,
            attemptID: attemptID, evidence: evidence, previousHash: previousHash)
        return .init(sequence: sequence, runID: runID, planHash: planHash, occurredAt: unsigned.occurredAt,
            kind: kind, effectID: effectID, attemptID: attemptID, evidence: evidence,
            previousHash: previousHash, eventHash: try CanonicalJSON.sha256(of: unsigned))
    }
    /// Every ledger except API mutations surfaces this exact message; tests pin it.
    func validateHash() throws {
        guard eventHash == (try CanonicalJSON.sha256(of: unsigned)) else {
            throw OpsError(code: .integrityError, message: "Asset Library journal hash chain was changed.")
        }
    }
}

public protocol EffectLedgerJournal: Sendable {
    var events: [EffectJournalEvent] { get }
}
extension EffectLedgerJournal {
    public var runID: String { events[0].runID }
    public var head: String { events.last!.eventHash }
}

/// A ledger whose plan runs several effects in order. Each effect gets
/// intents until one completes; an `aborted_no_write` closes its attempt.
public protocol SequencedEffectJournal: EffectLedgerJournal {}
extension SequencedEffectJournal {
    public var cancelled: Bool { events.contains { $0.kind == .cancelled } }
    public var finished: Bool { events.last?.kind == .finished }
    public func completed(_ effectID: String) -> EffectJournalEvent? {
        events.last { $0.effectID == effectID && $0.kind == .completed }
    }
    /// The effect's latest intent, unless a closure ended its attempt.
    public func intent(_ effectID: String) -> EffectJournalEvent? {
        guard let intent = events.last(where: { $0.effectID == effectID && $0.kind == .intent }),
              !events.contains(where: { $0.kind == .abortedNoWrite && $0.effectID == effectID
                  && $0.attemptID == intent.attemptID }) else { return nil }
        return intent
    }
    func pendingStatus(_ effectID: String) -> String {
        if intent(effectID) != nil { return "unknown" }
        if ZeroWriteClosure.retryWindow(events, effectID: effectID) == .requiresInspection {
            return OpsErrorCode.rateLimited.rawValue
        }
        return "awaiting_authorization"
    }

    /// Evidence of the current, unclosed attempt only.
    public func evidence(_ effectID: String) -> [String: JSONValue] {
        guard let intent = intent(effectID) else { return [:] }
        var result: [String: JSONValue] = [:]
        for event in events where event.effectID == effectID && event.attemptID == intent.attemptID {
            result.merge(event.evidence) { _, new in new }
        }
        return result
    }
}

/// The storage every effect ledger shares: canonical JSONL of hash-chained
/// events, replaced whole by compare-and-swap on the locked release-journal
/// filesystem. Each lane supplies its format, its errors and its transitions.
struct EffectLedgerFile: Sendable {
    struct Format: Sendable {
        let schemaVersion: String
        let maximumBytes: Int
        /// Whether `started` may carry nothing but `schema_version`.
        let startedEvidenceIsExact: Bool
        let scansSecrets: Bool
        /// Every line must be non-empty and re-encode to its exact bytes, which
        /// also rejects duplicate or ignored fields.
        let requiresCanonicalLines: Bool
    }

    /// The error each failure site throws. A nil override keeps the underlying error.
    struct Errors: Sendable {
        let missing: OpsError
        let disappeared: OpsError
        let headMoved: OpsError
        let concurrentWrite: OpsError
        let concurrentStart: OpsError?
        let oversized: OpsError
        let framing: OpsError
        let undecodable: OpsError
        let noInitialRun: OpsError
        let brokenChain: OpsError
        let hashMismatch: OpsError?
        let readFailure: OpsError?
        let writeFailure: OpsError?

        /// One message per failure, naming the ledger.
        static func itemized(_ subject: String) -> Self {
            func integrity(_ message: String) -> OpsError { .init(code: .integrityError, message: "\(subject) \(message)") }
            let conflict = OpsError(code: .interactionRequired, message: "\(subject) changed concurrently; reload and observe before continuing.")
            return .init(missing: .init(code: .configurationError, message: "\(subject) is missing; start it explicitly."),
                disappeared: integrity("disappeared; no history was reconstructed."),
                headMoved: conflict, concurrentWrite: conflict, concurrentStart: nil,
                oversized: integrity("exceeds its local size bound."), framing: integrity("is empty, truncated or oversized."),
                undecodable: integrity("could not be decoded."), noInitialRun: integrity("has no canonical initial run."),
                brokenChain: integrity("sequence, run or plan binding is invalid."),
                hashMismatch: nil, readFailure: nil, writeFailure: nil)
        }

        /// One `invalid` error for every malformed ledger or failed write.
        static func uniform(invalid: OpsError, missing: OpsError, headMoved: OpsError, concurrentWrite: OpsError,
            hashMismatch: OpsError?, readFailure: OpsError?) -> Self {
            .init(missing: missing, disappeared: invalid, headMoved: headMoved, concurrentWrite: concurrentWrite,
                concurrentStart: concurrentWrite, oversized: invalid, framing: invalid, undecodable: invalid,
                noInitialRun: invalid, brokenChain: invalid, hashMismatch: hashMismatch,
                readFailure: readFailure, writeFailure: invalid)
        }
    }

    let url: URL
    let fileSystem: any ReleaseJournalFileSystem
    let format: Format
    let errors: Errors

    /// Creates the ledger with its `started` event, or decodes the existing one.
    func start<Journal>(planHash: String, runID: String, at: Date,
        decode: (Data) throws -> Journal) throws -> Journal {
        if let existing = try read() { return try decode(existing) }
        let started = try EffectJournalEvent.make(sequence: 1, runID: runID, planHash: planHash, at: at,
            kind: .started, evidence: ["schema_version": .string(format.schemaVersion)])
        let bytes = try encode([started])
        let journal = try decode(bytes)
        try publish(expected: nil, replacement: bytes)
        return journal
    }

    func load<Journal>(decode: (Data) throws -> Journal) throws -> Journal {
        guard let bytes = try read() else { throw errors.missing }
        return try decode(bytes)
    }

    /// The ledger's bytes and decoded value, for an append that must replace exactly them.
    func current<Journal>(decode: (Data) throws -> Journal) throws -> (bytes: Data, journal: Journal) {
        guard let bytes = try read() else { throw errors.disappeared }
        return (bytes, try decode(bytes))
    }

    func append<Journal: EffectLedgerJournal>(expectedHead: String, planHash: String, at: Date,
        kind: EffectJournalEvent.Kind, effectID: String?, attemptID: String?, evidence: [String: JSONValue],
        decode: (Data) throws -> Journal) throws -> Journal {
        let (bytes, journal) = try current(decode: decode)
        guard journal.head == expectedHead else { throw errors.headMoved }
        let event = try EffectJournalEvent.make(sequence: journal.events.count + 1, runID: journal.runID,
            planHash: planHash, at: at, kind: kind, effectID: effectID, attemptID: attemptID,
            evidence: evidence, previousHash: journal.head)
        return try append(event, to: journal, replacing: bytes, decode: decode)
    }

    /// Validates the extended ledger before it replaces `bytes`.
    func append<Journal: EffectLedgerJournal>(_ event: EffectJournalEvent, to journal: Journal, replacing bytes: Data,
        decode: (Data) throws -> Journal) throws -> Journal {
        let replacement = try encode(journal.events + [event])
        let updated = try decode(replacement)
        try publish(expected: bytes, replacement: replacement)
        return updated
    }

    /// Decodes the lines and checks the chain: one canonical run, consecutive
    /// sequence, one plan, each event linked to and hashing over its
    /// predecessor. `transition` applies the lane's rules to each event given
    /// those before it, and returns whether the event ends the run.
    func decode(_ bytes: Data, planHash: String,
        transition: (_ event: EffectJournalEvent, _ prior: ArraySlice<EffectJournalEvent>) throws -> Bool) throws -> [EffectJournalEvent] {
        guard !bytes.isEmpty, bytes.count <= format.maximumBytes, bytes.last == 0x0a else { throw errors.framing }
        let events: [EffectJournalEvent]
        do { events = try lines(of: bytes).map(decodeLine) } catch { throw errors.undecodable }
        let schema: [String: JSONValue] = ["schema_version": .string(format.schemaVersion)]
        guard let first = events.first, first.kind == .started,
              format.startedEvidenceIsExact ? first.evidence == schema : first.evidence["schema_version"] == schema["schema_version"],
              UUID(uuidString: first.runID)?.uuidString.lowercased() == first.runID else { throw errors.noInitialRun }
        var previous: EffectJournalEvent?
        var terminal = false
        for (index, event) in events.enumerated() {
            do { try event.validateHash() } catch { throw errors.hashMismatch ?? error }
            guard !terminal, event.sequence == index + 1, event.planHash == planHash,
                  event.runID == first.runID, event.previousHash == previous?.eventHash,
                  ISO8601DateFormatter().date(from: event.occurredAt) != nil else { throw errors.brokenChain }
            terminal = try transition(event, events.prefix(index))
            previous = event
        }
        return events
    }

    private static let eventKeys: Set<String> = ["sequence", "runID", "planHash", "occurredAt", "kind", "effectID",
        "attemptID", "evidence", "previousHash", "eventHash"]

    private func lines(of bytes: Data) throws -> [Data] {
        guard format.requiresCanonicalLines else { return bytes.split(separator: 0x0a).map { Data($0) } }
        let lines = bytes.split(separator: 0x0a, omittingEmptySubsequences: false).dropLast()
        guard lines.allSatisfy({ !$0.isEmpty }) else { throw errors.undecodable }
        return lines.map { Data($0) }
    }

    private func decodeLine(_ line: Data) throws -> EffectJournalEvent {
        if format.scansSecrets { try SecretScanner.rejectSecrets(in: line) }
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              Set(object.keys).isSubset(of: Self.eventKeys) else { throw errors.undecodable }
        let event = try JSONDecoder().decode(EffectJournalEvent.self, from: line)
        if format.requiresCanonicalLines, line != (try CanonicalJSON.data(for: event)) { throw errors.undecodable }
        return event
    }

    private func encode(_ events: [EffectJournalEvent]) throws -> Data {
        var bytes = Data()
        for event in events { bytes.append(try CanonicalJSON.data(for: event)); bytes.append(0x0a) }
        guard bytes.count <= format.maximumBytes else { throw errors.oversized }
        return bytes
    }

    private func read() throws -> Data? {
        do { return try fileSystem.readIfPresent(at: url) }
        catch { throw errors.readFailure ?? error }
    }

    private func publish(expected: Data?, replacement: Data) throws {
        do { try fileSystem.compareAndSwap(at: url, expected: expected, replacement: replacement) }
        catch let error as ReleaseJournalError where error.fault == .conflict {
            throw (expected == nil ? errors.concurrentStart : errors.concurrentWrite) ?? error
        } catch { throw errors.writeFailure ?? error }
    }
}
