import Foundation
import PellarCore

/// What Apple last returned for the object a run changed.
///
/// Once Apple returned ENABLED in a run, every failed command, `ads status` and a failed sign-in repeat it with the
/// time of that answer. Only a later read by ID that says PAUSED ends this. `next` holds that rule for the answers of
/// one command and for the events of the journal. Commands on one run never overlap (`ExclusiveRun`), so the order of
/// the journal is the order of the answers.
package enum AdsObservedState {
    /// `byID` is a complete answer to a request that named the object. Any other answer about it counts like a `listing`.
    enum Source: CaseIterable { case byID, listing }

    static let warning = "Apple Ads reported ENABLED, but a later check failed. Check current delivery immediately, then use ads reconcile. Never resend or recreate."

    /// The object's own state. Drift evidence also names other resources, such as `observedID`.
    private static let keys: Set = ["observedStatus", "systemStatus", "observedBudget", "observedBid", "observedBidStrategy", "observedAt",
                                    "latestReadIncomplete"]

    /// `at` is when Apple returned the row. Later checks and the journal append take their own time.
    static func read(_ row: JSONValue, _ resource: AdsResource, at: Date) throws -> AdsFields {
        var read: AdsFields = [
            "observed_sha256": .string(try CanonicalJSON.sha256(of: row)),
            "observedStatus": row[ads: "status"], "systemStatus": row[ads: "systemStatus"],
            "observedBudget": row[ads: "dailyBudget"], "observedBid": row[ads: "bid"],
            "observedBidStrategy": row[ads: "bidStrategy"],
            "observedAt": .string(ISO8601DateFormatter().string(from: at))]
        // Creatives have no switch of their own.
        if resource == .creatives { read["observedStatus"] = nil }
        return isReadable(read) ? read : incomplete(read)
    }

    static func incomplete(_ state: AdsFields) -> AdsFields { state.merging(["latestReadIncomplete": true]) { _, new in new } }

    /// Apple documents only these two values. Anything else says nothing about delivery.
    private static func isReadable(_ answer: AdsFields) -> Bool {
        answer["observedStatus"].map { ["ENABLED", "PAUSED"].contains($0) } ?? true
    }

    /// What is known after one more answer. A listing can start the warning or mark the state as incomplete, but only a
    /// read by ID settles either: rows of a listing have no order, can repeat an ID and may be older than a read by ID.
    /// All fields come from one answer, so that one time never covers values from two.
    static func next(_ answer: AdsFields, _ source: Source, after state: AdsFields) -> AdsFields {
        guard isReadable(answer) else { return incomplete(state) }
        if source == .byID { return answer }
        guard answer["observedStatus"] == "ENABLED" else { return state }
        return state["latestReadIncomplete"] == true ? incomplete(answer) : answer
    }

    /// Empty until Apple returned the object. `latestReadIncomplete` marks a later answer without a usable
    /// status, or one that did not confirm the object, until a complete read by ID.
    /// `lastIssue` is the code of the newest difference recorded for this status. An interrupted read never clears it.
    package static func last(in journal: BetaJournal, of resource: AdsResource) -> AdsFields {
        guard let attempt = journal.intent?.attemptID else { return [:] }
        return journal.events.reduce(into: [:]) { state, event in
            guard event.attemptID == attempt else { return }
            var read = event.evidence
            // Journals written before 0.71.0 hold only the time of the append, and a null status for creatives.
            read["observedAt"] = read["observedAt"] ?? .string(event.occurredAt)
            if resource == .creatives { read["observedStatus"] = nil }
            state = adding(read, to: state)
        }
    }

    /// The state after an event. Its evidence holds what one command knew, which began with a read by ID.
    static func adding(_ evidence: AdsFields, to state: AdsFields) -> AdsFields {
        guard evidence["observed_sha256"] != nil else { return state }
        var next = next(evidence, .byID, after: state).filter { keys.contains($0.key) }
        if next["observedStatus"] == state["observedStatus"] { next["lastIssue"] = state["lastIssue"] }
        let issue = evidence["issue"]
        if issue != "incomplete_read", issue != nil || evidence["reason"] != "readback_interrupted" { next["lastIssue"] = issue }
        return next
    }

    /// Past this length an unchanged result is not saved again just for its newer times. The journal is limited to 1 MiB,
    /// and a run that is checked for days must still be able to record its outcome.
    private static let fullHistory = 100
    private static let times: Set = ["observedAt", "retryAfterSeconds"]

    /// Whether the last event says exactly this, with the same reason, issue and error. The response to the write is no
    /// such event: a check that failed after it is still news.
    static func repeats(_ evidence: AdsFields, in journal: BetaJournal) -> Bool {
        guard let event = journal.events.last, event.kind == .unknown else { return false }
        let ignored = journal.events.count >= fullHistory ? times : []
        return event.evidence.filter { !ignored.contains($0.key) } == evidence.filter { !ignored.contains($0.key) }
    }

    /// What to do about a creation without a recorded ID. Readback has nothing to ask for.
    static func unidentified(_ evidence: AdsFields) -> String {
        let found = evidence["returnedID"]?.adsString.map {
            "Apple Ads returned ID \($0) for this creation, but the run could not \(evidence["reason"] == "resource_id_not_saved" ? "save" : "verify") it. Keep this ID and check it in Apple Ads with the owner."
        } ?? "The run has no ID for this creation. Check Apple change history with the owner."
        return found + " ads reconcile cannot find it. Never resend or recreate."
            + (evidence["observedStatus"] == "ENABLED" ? " Apple reported ENABLED. Check current delivery immediately." : "")
    }

    /// Adds what an unresolved run recorded to a failed command: the last known state, or a creation that could not be
    /// verified. That one stays apart from the state, because it may be another object.
    package static func reporting(_ error: Error, _ journal: BetaJournal, of resource: AdsResource) -> Error {
        guard journal.status == "unknown" else { return error }
        guard journal.resourceID == nil, let creation = journal.events.last?.evidence, creation["issue"] == "unverified_creation" else {
            return reporting(error, last(in: journal, of: resource))
        }
        var result = error as? OpsError ?? OpsError(code: .internalError, message: error.localizedDescription)
        // The failed apply has already said it.
        guard result.details?["issue"] != creation["issue"] else { return error }
        result.details = (result.details ?? [:]).merging(creation.filter { ["issue", "returnedID", "observedStatus"].contains($0.key) }) { failure, _ in failure }
        result.message = unidentified(creation) + " " + result.message
        return result
    }

    /// Adds the last known state to a failed command. The caller may wait out a rate limit while the object delivers.
    static func reporting(_ error: Error, _ state: AdsFields) -> Error {
        guard !state.isEmpty else { return error }
        var result = error as? OpsError ?? OpsError(code: .internalError, message: error.localizedDescription)
        guard result.details?["observedStatus"] == nil else { return error }
        result.details = (result.details ?? [:]).merging(state) { failure, _ in failure }
        // The failed request saved nothing, but this state was observed.
        result.message = result.message.replacingOccurrences(of: " No observation saved.", with: "")
        if state["observedStatus"] == "ENABLED" { result.message = warning + " " + result.message }
        return result
    }
}
