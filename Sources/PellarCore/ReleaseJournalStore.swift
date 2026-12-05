import CryptoKit
import Darwin
import Foundation
public struct ReleaseJournalStore: Sendable {
    public let url: URL
    private let fileSystem: any ReleaseJournalFileSystem

    public init(
        url: URL,
        fileSystem: any ReleaseJournalFileSystem = LocalReleaseJournalFileSystem()
    ) {
        self.url = url
        self.fileSystem = fileSystem
    }

    /// Separate from the short append lock. The kernel releases this claim on process exit.
    func withExclusiveResume<T>(_ body: () async throws -> T) async throws -> T {
        let path = url.resolvingSymlinksInPath().appendingPathExtension("resume.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw ReleaseJournalError(issues: ["Cannot open the run dispatch lock."]) }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == geteuid() else {
            throw ReleaseJournalError(issues: ["Invalid run dispatch lock."])
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw ReleaseJournalError(issues: ["Another resume is dispatching this run. Inspect run status before retrying."], fault: .conflict)
        }
        // Unlock explicitly: a forked child that has not exec'd yet shares this lock past close(fd).
        defer { flock(fd, LOCK_UN) }
        return try await body()
    }

    @discardableResult
    public func start(plan: ReleasePlan, runID: String, at date: Date) throws -> ReleaseJournal {
        try ReleasePlanFactory.validate(plan)
        let normalizedRunID = runID.lowercased()
        guard runID == normalizedRunID,
            UUID(uuidString: normalizedRunID)?.uuidString.lowercased() == normalizedRunID
        else {
            throw ReleaseJournalError(issues: ["runID must be a canonical lowercase UUID"])
        }
        if let existing = try fileSystem.readIfPresent(at: url) {
            let journal = try Self.decode(existing, boundTo: plan)
            guard journal.runID == normalizedRunID else {
                throw ReleaseJournalError(issues: [
                    "journal is already bound to runID \(journal.runID), not \(normalizedRunID)"
                ])
            }
            try ReleaseRecordArchive.validateCurrent(plan: plan, journal: journal, bytes: existing, original: url)
            try ReleaseRecordArchive.persist(plan: plan, journal: journal, bytes: existing, original: url)
            return journal
        }
        let first = try ReleaseJournalEvent.make(
            sequence: 1,
            runID: normalizedRunID,
            planHash: plan.planHash,
            occurredAt: date,
            kind: .runStarted,
            evidence: ["planHash": .string(plan.planHash)]
        )
        let bytes = try Self.encode([first])
        let candidate = try Self.decode(bytes, boundTo: plan)
        try ReleaseRecordArchive.requireUsableRoot()
        try ReleaseRecordArchive.validateCurrent(plan: plan, journal: candidate, bytes: bytes, original: url)
        try fileSystem.compareAndSwap(at: url, expected: nil, replacement: bytes)
        try ReleaseRecordArchive.persist(plan: plan, journal: candidate, bytes: bytes, original: url)
        return candidate
    }

    public func load(boundTo plan: ReleasePlan) throws -> ReleaseJournal {
        try ReleasePlanFactory.validate(plan)
        guard let bytes = try fileSystem.readIfPresent(at: url) else {
            throw ReleaseJournalError(issues: [
                "journal is missing at \(url.path); create it explicitly before resume"
            ], fault: .input)
        }
        let journal = try Self.decode(bytes, boundTo: plan)
        try ReleaseRecordArchive.validateCurrent(plan: plan, journal: journal, bytes: bytes, original: url)
        return journal
    }

    public func cancelPrepared(plan: ReleasePlan, runID: String, at date: Date) async throws -> ReleaseJournal {
        try await withExclusiveResume {
            let current = try load(boundTo: plan)
            guard current.runID == runID else { throw OpsError(code: .configurationError, message: "The journal no longer contains the selected run.") }
            if current.events.last?.kind == .preparationCancelled {
                // Retry the durable publication if a previous cancellation stopped after the primary commit.
                return try start(plan: plan, runID: current.runID, at: date)
            }
            guard current.events.count == 1, let start = current.events.first, start.kind == .runStarted else {
                throw OpsError(code: .configurationError, message: "Only a prepared run with its original start event alone can be cancelled locally. Inspect this run before continuing.")
            }
            return try append(.init(kind: .preparationCancelled), boundTo: plan, at: date, expectedJournalHead: start.eventHash)
        }
    }

    @discardableResult
    public func append(
        _ append: ReleaseJournalAppend,
        boundTo plan: ReleasePlan,
        at date: Date,
        expectedJournalHead: String? = nil
    ) throws -> ReleaseJournal {
        try self.append([append], boundTo: plan, at: date, expectedJournalHead: expectedJournalHead)
    }

    @discardableResult
    func append(
        _ appends: [ReleaseJournalAppend],
        boundTo plan: ReleasePlan,
        at date: Date,
        expectedJournalHead: String? = nil
    ) throws -> ReleaseJournal {
        guard let previousBytes = try fileSystem.readIfPresent(at: url) else {
            throw ReleaseJournalError(issues: [
                "journal is missing at \(url.path); refusing to reconstruct implicit history"
            ])
        }
        let journal = try Self.decode(previousBytes, boundTo: plan)
        try ReleaseRecordArchive.validateCurrent(plan: plan, journal: journal, bytes: previousBytes, original: url)
        if let expectedJournalHead,
           journal.events.last?.eventHash != expectedJournalHead {
            throw ReleaseJournalError(issues: [
                "journal changed after the caller's validated snapshot; refusing stale append"
            ], fault: .conflict)
        }
        var events = journal.events
        for append in appends {
            let event = try ReleaseJournalEvent.make(
                sequence: events.count + 1,
                runID: journal.runID,
                planHash: journal.planHash,
                occurredAt: date,
                kind: append.kind,
                stepID: append.stepID,
                attemptID: append.attemptID,
                evidence: append.evidence,
                message: append.message,
                retryAfterSeconds: append.retryAfterSeconds,
                recoverySuggestion: append.recoverySuggestion,
                previousEventHash: events.last?.eventHash
            )
            events.append(event)
        }
        let replacement = try Self.encode(events)
        let candidate = try Self.decode(replacement, boundTo: plan)
        // The caller's head and the filesystem CAS both check these exact bytes, so a
        // change before this read or after validation rejects the append.
        try ReleaseRecordArchive.requireUsableRoot()
        try fileSystem.compareAndSwap(at: url, expected: previousBytes, replacement: replacement)
        try ReleaseRecordArchive.persist(plan: plan, journal: candidate, bytes: replacement, original: url)
        return candidate
    }

    public static func decode(_ data: Data, boundTo plan: ReleasePlan) throws -> ReleaseJournal {
        try ReleasePlanFactory.validate(plan)
        guard !data.isEmpty else {
            throw ReleaseJournalError(issues: ["journal is empty"])
        }
        guard data.last == 0x0A else {
            throw ReleaseJournalError(issues: [
                "journal is truncated: final event is not newline-terminated; original bytes were preserved"
            ])
        }
        let body = data.dropLast()
        let lines = body.split(separator: 0x0A, omittingEmptySubsequences: false)
        if lines.contains(where: \.isEmpty) {
            throw ReleaseJournalError(issues: ["journal contains an empty or partially written event"])
        }
        var events: [ReleaseJournalEvent] = []
        for (index, line) in lines.enumerated() {
            let bytes = Data(line)
            do {
                guard events.last?.kind != .preparationCancelled else {
                    throw ReleaseJournalError(issues: ["a locally cancelled preparation is terminal"])
                }
                try SecretScanner.rejectSecrets(in: bytes)
                try JournalSchemaShape.rejectUnknownKeys(in: bytes)
                let event = try JSONDecoder().decode(ReleaseJournalEvent.self, from: bytes)
                try event.validate(previous: events.last)
                guard try CanonicalJSON.data(for: event) == bytes else {
                    throw ReleaseJournalError(issues: [
                        "event \(index + 1) is not canonical sorted-key JSON"
                    ])
                }
                events.append(event)
            } catch let error as ReleaseJournalError {
                throw error
            } catch {
                throw ReleaseJournalError(issues: [
                    "journal event \(index + 1) is corrupt: \(error.localizedDescription)"
                ])
            }
        }
        guard let first = events.first else {
            throw ReleaseJournalError(issues: ["journal must contain run_started"])
        }
        guard first.planHash == plan.planHash else {
            throw ReleaseJournalError(issues: [
                "journal planHash \(first.planHash) does not match plan \(plan.planHash)"
            ])
        }
        let stepByID = Dictionary(uniqueKeysWithValues: plan.steps.map { ($0.id, $0) })
        // Derived from the taxonomy: a promotion plan has no step that binds a fingerprint.
        let fingerprintBoundIndex = plan.artifactFingerprintBoundStepIndex
        let stepIndexByID = Dictionary(
            uniqueKeysWithValues: plan.steps.enumerated().map { ($0.element.id, $0.offset) }
        )
        var satisfiedPrefixCount = 0
        var activeAttemptByStep: [String: String] = [:]
        var succeededEvidenceByStep: [String: [String: JSONValue]] = [:]
        var latestEventKindByStep: [String: ReleaseJournalEvent.Kind] = [:]
        var latestEventByStep: [String: ReleaseJournalEvent] = [:]
        var attemptBindings: [String: [String: JSONValue]] = [:]
        var applyStartedStepIDs: [String] = []
        var failedSteps = Set<String>()
        var sealed = ReleaseSealedIdentities()
        for event in events {
            guard event.runID == first.runID, event.planHash == first.planHash else {
                throw ReleaseJournalError(issues: [
                    "event binding changed at sequence \(event.sequence)"
                ])
            }
            if let stepID = event.stepID {
                guard let step = stepByID[stepID] else {
                    throw ReleaseJournalError(issues: [
                        "event references unknown stepID \(stepID) at sequence \(event.sequence)"
                    ])
                }
                if failedSteps.contains(stepID) {
                    throw ReleaseJournalError(issues: [
                        "event appears after terminal step_failed for \(stepID) at sequence \(event.sequence)"
                    ])
                }
                guard let stepIndex = stepIndexByID[stepID],
                    stepIndex <= satisfiedPrefixCount
                else {
                    throw ReleaseJournalError(issues: [
                        "event references step \(stepID) before its predecessors are satisfied"
                    ])
                }
                if let fingerprintBoundIndex, stepIndex >= fingerprintBoundIndex,
                    sealed.artifactFingerprint == nil
                {
                    throw ReleaseJournalError(issues: [
                        "event for \(stepID) requires the validate-artifact fingerprint binding"
                    ])
                }
                if event.kind == .stepSucceeded {
                    let missing = step.requiredEvidence.filter { event.evidence[$0] == nil }
                    if !missing.isEmpty {
                        throw ReleaseJournalError(issues: [
                            "step_succeeded is missing required evidence \(missing.sorted()) at sequence \(event.sequence)"
                        ])
                    }
                    if let trusted = succeededEvidenceByStep[stepID], trusted != event.evidence {
                        // Only readiness may be re-sealed, by naming the seal it replaces,
                        // and only before any later step has started applying.
                        let rejection = step.kind == .checkAppStoreReadiness
                            ? ReadinessReseal.rejection(
                                evidence: event.evidence, trusted: trusted,
                                blockingApplies: applyStartedStepIDs.filter {
                                    (stepIndexByID[$0] ?? 0) > stepIndex
                                }
                            )
                            : "step_succeeded evidence changed for \(stepID) at sequence \(event.sequence)"
                        if let rejection {
                            throw ReleaseJournalError(issues: [
                                "\(rejection) (sequence \(event.sequence))"
                            ])
                        }
                    }
                    try ReleaseSucceededEvidence(event: event, step: step, plan: plan)
                        .validate(sealing: &sealed)
                    succeededEvidenceByStep[stepID] = event.evidence
                    if stepIndex == satisfiedPrefixCount {
                        satisfiedPrefixCount += 1
                    }
                    activeAttemptByStep[stepID] = nil
                }
                if event.kind == .stepFailed {
                    activeAttemptByStep[stepID] = nil
                    failedSteps.insert(stepID)
                }
                if event.kind == .stepWaiting, let attemptID = event.attemptID {
                    guard activeAttemptByStep[stepID] == attemptID else {
                        throw ReleaseJournalError(issues: [
                            "step_waiting does not match the deferred attempt for \(stepID)"
                        ])
                    }
                    activeAttemptByStep[stepID] = nil
                }
                if event.kind == .applyStarted, let attemptID = event.attemptID {
                    if succeededEvidenceByStep[stepID] != nil {
                        throw ReleaseJournalError(issues: [
                            "apply_started cannot follow trusted step_succeeded evidence for \(stepID)"
                        ])
                    }
                    if let prior = attemptBindings[attemptID], prior != event.evidence {
                        throw ReleaseJournalError(issues: ["apply_started changed the original attempt binding"])
                    }
                    if let active = activeAttemptByStep[stepID] {
                        let observation = latestEventByStep[stepID]
                        guard active == attemptID, observation?.kind == .stepObserved,
                            observation?.evidence[ReleaseEvidenceKey.recoveryAttemptID] == .string(attemptID),
                            case .object(let proof)? = observation?.evidence[ReleaseEvidenceKey.recoveryEvidence],
                            !proof.isEmpty
                        else {
                            throw ReleaseJournalError(issues: [
                                "apply_started \(attemptID) conflicts with unresolved attempt \(active) for \(stepID)"
                            ])
                        }
                    }
                    attemptBindings[attemptID] = event.evidence
                    activeAttemptByStep[stepID] = attemptID
                    applyStartedStepIDs.append(stepID)
                }
                if event.kind == .applyAccepted,
                    activeAttemptByStep[stepID] != event.attemptID
                {
                    throw ReleaseJournalError(issues: [
                        "apply_accepted does not match the unresolved attempt for \(stepID)"
                    ])
                }
                if event.kind == .runCancelled, let attemptID = event.attemptID,
                    activeAttemptByStep[stepID] != attemptID
                {
                    throw ReleaseJournalError(issues: [
                        "run_cancelled does not match the unresolved attempt for \(stepID)"
                    ])
                }
                latestEventKindByStep[stepID] = event.kind
                latestEventByStep[stepID] = event
            }
            if event.kind == .runCompleted, !failedSteps.isEmpty {
                throw ReleaseJournalError(issues: [
                    "run_completed cannot follow failed step history \(failedSteps.sorted())"
                ])
            }
            if event.kind == .runCompleted {
                let unsealed = plan.steps.compactMap { step in
                    latestEventKindByStep[step.id] == .stepSucceeded ? nil : step.id
                }
                if !unsealed.isEmpty {
                    throw ReleaseJournalError(issues: [
                        "run_completed requires every step's latest event to reseal success; unsealed \(unsealed)"
                    ])
                }
            }
            if event.kind == .runCompleted, satisfiedPrefixCount != plan.steps.count {
                throw ReleaseJournalError(issues: [
                    "run_completed appears before every planned step is satisfied"
                ])
            }
            if event.kind == .runCompleted, !activeAttemptByStep.isEmpty {
                throw ReleaseJournalError(issues: [
                    "run_completed cannot retain unresolved apply attempts"
                ])
            }
        }
        return try ReleaseJournal(
            events: events,
            artifactFingerprint: sealed.artifactFingerprint
        )
    }

    private static func encode(_ events: [ReleaseJournalEvent]) throws -> Data {
        var bytes = Data()
        for event in events {
            bytes.append(try CanonicalJSON.data(for: event))
            bytes.append(0x0A)
        }
        return bytes
    }
}
