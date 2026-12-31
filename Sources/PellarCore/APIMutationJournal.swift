import Foundation

/// One exact operation, with a permanent single-dispatch intent. A bare intent
/// is already unknown to observers; HTTP success is not business completion.
public struct APIMutationJournal: EffectLedgerJournal {
    package static func validCreatedID(_ id: String) -> Bool {
        id.utf8.count <= 1024 && PhasedReleasePolicyContext.validResourceID(id) && !SecretScanner.containsSecretValue(id)
    }
    public var httpSuccess: EffectJournalEvent? { events.first { $0.kind == .completed } }
    package var createdResourceID: String? {
        guard let evidence = httpSuccess?.evidence,
              case .string(let id)? = evidence["offer_resource_id"] ?? evidence["created_resource_id"] else { return nil }
        return id
    }
    public var businessReadbackVerified: Bool { events.last?.kind == .finished }
    public let events: [EffectJournalEvent]
    public var intent: EffectJournalEvent? { events.first { $0.kind == .intent } }
    public var status: String {
        switch events.last?.kind {
        case .completed, .finished: return "http_succeeded"
        case .httpRejected: return "http_rejected"
        case .cancelled: return "cancelled"
        default: return intent == nil ? "awaiting_authorization" : "unknown"
        }
    }
}

/// Intent is never aborted or retried, including after a crash.
public struct APIMutationJournalStore: Sendable {
    public let url: URL
    private let builder: OpenAPIRequestBuilder
    private let localRecordOnly: Bool
    private let fileSystem: any ReleaseJournalFileSystem
    /// `localRecordOnly` stores read and cancel without re-preparing the request; see `APIMutationPlan.validate`.
    /// Recording intent always requires a fully verifiable operation.
    public init(url: URL, builder: OpenAPIRequestBuilder, localRecordOnly: Bool = false,
                fileSystem: any ReleaseJournalFileSystem = LocalReleaseJournalFileSystem(
                    maximumReadBytes: 1_024 * 1_024, requiresPrivateOwnership: true)) {
        self.url = url; self.builder = builder; self.localRecordOnly = localRecordOnly
        self.fileSystem = fileSystem
    }

    private func file(for plan: APIMutationPlan) -> EffectLedgerFile {
        let invalid = Self.invalid
        let schema = plan.creationReceipt?.schema ?? "pellar/api-mutations/1.0.0"
        return .init(url: url, fileSystem: fileSystem, format: .init(schemaVersion: schema,
            maximumBytes: 1_024 * 1_024, startedEvidenceIsExact: true, scansSecrets: false, requiresCanonicalLines: true),
            errors: .uniform(invalid: invalid,
                missing: .init(code: .configurationError, message: "API mutation journal is missing; start it explicitly."),
                headMoved: Self.conflict, concurrentWrite: Self.conflict, hashMismatch: invalid, readFailure: invalid))
    }

    public func start(plan: APIMutationPlan, at: Date) throws -> APIMutationJournal {
        try plan.validate(builder: builder)
        return try file(for: plan).start(planHash: plan.planHash, runID: UUID().uuidString.lowercased(), at: at) { try decode($0, plan: plan) }
    }

    public func load(plan: APIMutationPlan) throws -> APIMutationJournal {
        try plan.validate(builder: builder, localRecordOnly: localRecordOnly)
        return try file(for: plan).load { try decode($0, plan: plan) }
    }

    /// The only API that records intent. Grant validation and a full-byte CAS
    /// bind the claim to the original run; a persisted intent is never reused.
    @discardableResult
    public func claim(plan: APIMutationPlan, authorization: APIMutationAuthorization, at: Date) throws -> APIMutationJournal {
        try plan.validate(builder: builder)
        let (bytes, journal) = try current(plan: plan)
        guard journal.events.last?.kind == .started, journal.intent == nil else { throw Self.invalid }
        try authorization.validate(plan: plan, runID: journal.runID, at: at)
        let event = try EffectJournalEvent.make(sequence: 2, runID: journal.runID, planHash: plan.planHash,
            at: at, kind: .intent, effectID: plan.draft.input.operationID,
            attemptID: UUID().uuidString.lowercased(),
            evidence: ["authorization_sha256": .string(try CanonicalJSON.sha256(of: authorization))], previousHash: journal.head)
        return try file(for: plan).append(event, to: journal, replacing: bytes) { try decode($0, plan: plan) }
    }

    @discardableResult
    public func succeed(plan: APIMutationPlan, expectedHead: String, at: Date,
                        httpStatus: Int, responseSHA256: String, responseBytes: Int, createdResourceID: String? = nil) throws -> APIMutationJournal {
        var evidence: [String: JSONValue] = ["http_status": .int(httpStatus), "response_sha256": .string(responseSHA256), "response_bytes": .int(responseBytes)]
        if let createdResourceID {
            guard let receipt = plan.creationReceipt else { throw Self.invalid }
            evidence[receipt.key] = .string(createdResourceID)
        }
        return try finish(plan: plan, expectedHead: expectedHead, at: at, kind: .completed, evidence: evidence)
    }

    @discardableResult
    public func markUnknown(plan: APIMutationPlan, expectedHead: String, at: Date) throws -> APIMutationJournal {
        try finish(plan: plan, expectedHead: expectedHead, at: at, kind: .unknown, evidence: [:])
    }

    @discardableResult
    public func reject(plan: APIMutationPlan, expectedHead: String, at: Date, httpStatus: Int) throws -> APIMutationJournal {
        try finish(plan: plan, expectedHead: expectedHead, at: at, kind: .httpRejected,
            evidence: ["http_status": .int(httpStatus)])
    }

    @discardableResult
    public func cancel(plan: APIMutationPlan, expectedHead: String, at: Date) throws -> APIMutationJournal {
        let (bytes, journal) = try current(plan: plan)
        guard journal.head == expectedHead else { throw Self.conflict }
        guard journal.events.last?.kind == .started, journal.intent == nil else { throw Self.invalid }
        let event = try EffectJournalEvent.make(sequence: 2, runID: journal.runID, planHash: plan.planHash,
            at: at, kind: .cancelled, previousHash: journal.head)
        return try file(for: plan).append(event, to: journal, replacing: bytes) { try decode($0, plan: plan) }
    }

    /// Append only positive, operation-specific evidence. A failed read leaves the HTTP receipt recoverable.
    public func recordObservation(plan: APIMutationPlan, journal: APIMutationJournal,
                                  facts: [String: JSONValue], at: Date) throws -> APIMutationJournal {
        guard journal.status == "http_succeeded", let expected = plan.verifiedReadbackState,
              facts["state"] == .string(expected),
              plan.draft.input.operationID != "customerReviewResponses_createInstance" || facts["publicationState"] == "PUBLISHED"
        else { return journal }
        let (bytes, current) = try self.current(plan: plan)
        guard current.runID == journal.runID else { throw Self.conflict }
        if current.businessReadbackVerified { return current }
        guard current.head == journal.head, let intent = current.intent else { throw Self.conflict }
        if let receipt = plan.creationReceipt {
            if let id = current.createdResourceID {
                guard facts["resourceID"] == .string(id) else { return current }
            } else if receipt.required {
                return current
            }
        }
        let event = try EffectJournalEvent.make(sequence: current.events.count + 1, runID: current.runID,
            planHash: plan.planHash, at: at, kind: .finished, effectID: intent.effectID, attemptID: intent.attemptID,
            evidence: ["business_state": .string(expected)], previousHash: current.head)
        return try file(for: plan).append(event, to: current, replacing: bytes) { try decode($0, plan: plan) }
    }

    private func finish(plan: APIMutationPlan, expectedHead: String, at: Date,
                        kind: EffectJournalEvent.Kind, evidence: [String: JSONValue]) throws -> APIMutationJournal {
        try plan.validate(builder: builder)
        let (bytes, journal) = try current(plan: plan)
        guard journal.head == expectedHead else { throw Self.conflict }
        guard journal.events.last?.kind == .intent, let intent = journal.intent else { throw Self.invalid }
        let event = try EffectJournalEvent.make(sequence: 3, runID: journal.runID, planHash: plan.planHash,
            at: at, kind: kind, effectID: intent.effectID, attemptID: intent.attemptID,
            evidence: evidence, previousHash: journal.head)
        return try file(for: plan).append(event, to: journal, replacing: bytes) { try decode($0, plan: plan) }
    }
    private func current(plan: APIMutationPlan) throws -> (Data, APIMutationJournal) {
        try plan.validate(builder: builder, localRecordOnly: localRecordOnly)
        return try file(for: plan).current { try decode($0, plan: plan) }
    }

    private func decode(_ bytes: Data, plan: APIMutationPlan) throws -> APIMutationJournal {
        try plan.validate(builder: builder, localRecordOnly: localRecordOnly)
        let invalid = Self.invalid
        var intent: EffectJournalEvent?, previousDate: Date?
        let formatter = ISO8601DateFormatter()
        let events = try file(for: plan).decode(bytes, planHash: plan.planHash) { event, prior in
            let index = prior.count, previous = prior.last
            guard Self.validSHA(event.eventHash), let date = formatter.date(from: event.occurredAt),
                  formatter.string(from: date) == event.occurredAt,
                  previousDate.map({ date >= $0 }) ?? true else { throw invalid }
            previousDate = date
            switch event.kind {
            case .started:
                guard index == 0, Self.validSHA(event.planHash), event.effectID == nil, event.attemptID == nil else { throw invalid }
                return false
            case .intent:
                guard index == 1, previous?.kind == .started, intent == nil,
                      event.effectID == plan.draft.input.operationID,
                      event.attemptID.map(canonicalUUID) == true,
                      Set(event.evidence.keys) == ["authorization_sha256"],
                      event.evidence["authorization_sha256"].map(Self.shaValue) == true else { throw invalid }
                intent = event
                return false
            case .completed, .unknown, .httpRejected:
                guard index == 2, previous?.kind == .intent, let intent,
                      event.effectID == intent.effectID, event.attemptID == intent.attemptID else { throw invalid }
                if event.kind == .completed {
                    var keys: Set<String> = ["http_status", "response_sha256", "response_bytes"]
                    if let receipt = plan.creationReceipt, let resource = event.evidence[receipt.key] {
                        guard event.evidence["http_status"] == 201, case .string(let id) = resource,
                              APIMutationJournal.validCreatedID(id) else { throw invalid }
                        keys.insert(receipt.key)
                    }
                    guard Set(event.evidence.keys) == keys,
                          case .int(let status)? = event.evidence["http_status"], (200...299).contains(status),
                          case .int(let count)? = event.evidence["response_bytes"], count >= 0,
                          event.evidence["response_sha256"].map(Self.shaValue) == true else { throw invalid }
                } else if event.kind == .httpRejected {
                    guard Set(event.evidence.keys) == ["http_status"], case .int(let status)? = event.evidence["http_status"],
                          NoEffectHTTPStatus.refused(status) else { throw invalid }
                } else { guard event.evidence.isEmpty else { throw invalid } }
                return event.kind != .completed || plan.verifiedReadbackState == nil
            case .finished:
                if let receipt = plan.creationReceipt, receipt.required,
                   previous?.evidence[receipt.key] == nil { throw invalid }
                guard index == 3, previous?.kind == .completed, let intent, let state = plan.verifiedReadbackState,
                      event.effectID == intent.effectID, event.attemptID == intent.attemptID,
                      event.evidence == ["business_state": .string(state)] else { throw invalid }
                return true
            case .cancelled:
                guard index == 1, previous?.kind == .started, intent == nil,
                      event.effectID == nil, event.attemptID == nil, event.evidence.isEmpty else { throw invalid }
                return true
            default: throw invalid
            }
        }
        return .init(events: events)
    }
    private func canonicalUUID(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString.lowercased() == value }
    private static func validSHA(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func shaValue(_ value: JSONValue) -> Bool { if case .string(let value) = value { return validSHA(value) }; return false }
    private static let invalid = OpsError(code: .integrityError, message: "API mutation journal has an invalid binding, chain or transition.")
    private static let conflict = OpsError(code: .interactionRequired, message: "API mutation journal changed concurrently; reload and observe before continuing.")
}
