import Foundation
import PellarASC
import PellarCore

package struct AdsExecution {
    let asc: ASCClient?
    let api: AdsInsights
    let plan: AdsPlan
    let store: AdsJournalStore

    package init(api: AdsInsights, plan: AdsPlan, store: AdsJournalStore, asc: ASCClient? = nil) throws {
        self.asc = asc
        try plan.validate()
        guard api.identitySHA256 == plan.draft.identitySHA256 else {
            throw OpsError(code: .authorizationError, message: "Select the original Apple Ads OAuth identity for this run.")
        }
        self.api = api
        self.plan = plan
        self.store = store
    }

    package func apply(_ grant: AdsGrant) async throws -> BetaJournal {
        let change = plan.draft.change
        let journal = try store.load(plan: plan)
        guard journal.status == "awaiting_authorization" else { return try await reconcile() }
        try grant.authorize(plan, journal: journal, at: api.http.now())
        let account = try await AdsAccount.open(api, scope: change.scope, writing: true)
        let fresh = try await account.plan(change, asc: asc)
        guard fresh.draft.context == plan.draft.context, fresh.draft.before == plan.draft.before,
              fresh.draft.authority == plan.draft.authority, fresh.desired == plan.desired else {
            throw AdsAccount.blocked("Ads account, eligibility, campaign or target changed. Preview again and obtain new consent.")
        }
        let attempt = UUID().uuidString.lowercased()
        var evidence: AdsFields = ["authorization_id": .string(grant.authorizationID),
                                   "authorization_sha256": .string(try CanonicalJSON.sha256(of: grant)),
                                   "authority": .string(grant.authority)]
        if let id = plan.journalResourceID { evidence["resource_id"] = .string(id) }
        try grant.authorize(plan, journal: journal, at: api.http.now())
        let intent = try store.append(plan: plan, expectedHead: journal.head, at: api.http.now(), kind: .intent,
                                      attemptID: attempt, evidence: evidence)
        do {
            let current = try store.load(plan: plan)
            guard intent.head == current.head else { throw AdsAccount.blocked("Journal changed before dispatch.") }
            try grant.authorize(plan, journal: current, at: api.http.now())
            try Task.checkCancellation()
        } catch {
            evidence["first_write_dispatched"] = false
            _ = try? store.append(plan: plan, expectedHead: intent.head, at: api.http.now(), kind: .abortedNoWrite,
                                  attemptID: attempt, evidence: evidence)
            throw error
        }
        var known = intent
        var read: AdsFields?
        var created: Int?
        var issue: AdsFields = [:]
        do {
            let path = change.resource.rawValue + (plan.journalResourceID.map { "/" + $0 } ?? "")
            let response = try await api.platform(path, account: change.scope.account,
                                                  method: change.targetID == nil ? "POST" : "PUT", body: plan.desired)
            let returned = api.http.now(), raw = response[ads: "result"]
            // The ID identifies an updated object, even under an unexpected parent. A creation has no such proof. Until
            // its response passes the checks below, the ID is only shown and nothing is attributed to this run.
            if let id = change.targetID {
                let seen = Seen()
                if let (answer, source) = account.answer(raw, change.resource, id: id, requested: id, at: returned) { seen.add(answer, source) }
                read = seen.read
            } else if raw[ads: "id"].adsInt != nil || raw[ads: "status"] == "ENABLED" {
                issue = ["issue": "unverified_creation", "observedStatus": raw[ads: "status"]]
                issue["returnedID"] = raw[ads: "id"].adsInt.map { .string(String($0)) }
            }
            let result = try account.checked(raw, id: change.targetID)
            guard let id = result[ads: "id"].adsInt, belongs(result, change: change, account: account),
                  !existingID(id, change: change) else {
                if change.targetID != nil { issue["issue"] = "target_changed" }
                throw AdsAccount.blocked("Unexpected mutation response.")
            }
            let state = try AdsObservedState.read(result, change.resource, at: returned)
            (read, issue) = (state, [:])
            if change.targetID == nil { created = id }
            known = try save(.progress, state.merging(["resource_id": .string(String(id))]) { _, id in id }, after: intent, attempt)
            return try await readback()
        } catch {
            let stop = error as? InterruptedReadback
            let cause = stop?.cause ?? error
            let (latest, state) = record(stop?.read ?? read, created: created, known: stop?.journal ?? known, cause: cause, issue: issue)
            // An append can land and still report a failure.
            guard latest.status == "unknown" else { return latest }
            var details = Self.failure(cause, observed: state).merging(issue) { failure, _ in failure }
            details["status"] = "unknown"
            details["runID"] = .string(journal.runID)
            if let created, latest.resourceID == nil {
                details["reason"] = "resource_id_not_saved"
                details["returnedID"] = .string(String(created))
            }
            let message = latest.resourceID == nil ? AdsObservedState.unidentified(details)
                : details["observedStatus"] == "ENABLED" ? AdsObservedState.warning
                : "Apple Ads write or readback unresolved. Use ads reconcile. Never resend or recreate."
            throw OpsError(code: .interactionRequired, message: message, details: details)
        }
    }

    /// Saves what Apple returned. Later commands know nothing else, so a failed append is checked and repeated once.
    private func save(_ kind: EffectJournalEvent.Kind, _ evidence: AdsFields, after known: BetaJournal, _ attempt: String) throws -> BetaJournal {
        func append(_ head: String) throws -> BetaJournal {
            try store.append(plan: plan, expectedHead: head, at: api.http.now(), kind: kind, attemptID: attempt, evidence: evidence)
        }
        do { return try append(known.head) }
        catch {
            // An append can land and still report a failure.
            let journal = try store.load(plan: plan)
            return journal.head != known.head ? journal : try append(journal.head)
        }
    }

    /// A check that failed after Apple returned the resource. Its state must outlive the failure.
    private struct InterruptedReadback: Error {
        let read: AdsFields
        /// The journal this read started from.
        let journal: BetaJournal
        let cause: Error
    }

    /// Saves a failed check with the read before it. Returns the journal and the last known state, saved or not:
    /// a failure to save must not hide the state from the caller.
    private func record(_ read: AdsFields?, created: Int? = nil, known: BetaJournal, cause: Error, issue: AdsFields = [:]) -> (BetaJournal, AdsFields) {
        let journal = (try? store.load(plan: plan)) ?? known
        guard journal.status == "unknown", let attempt = journal.intent?.attemptID else { return (journal, [:]) }
        let resource = plan.draft.change.resource
        let last = AdsObservedState.last(in: journal, of: resource)
        let evidence = Self.failure(cause, observed: read ?? [:]).merging(issue) { failure, _ in failure }
        let state = AdsObservedState.adding(evidence, to: last)
        // Only its ID can find a creation again. An event without it would look like a lost response.
        if created != nil, journal.resourceID == nil { return (journal, state) }
        if AdsObservedState.repeats(evidence, in: journal) { return (journal, state) }
        guard let saved = try? save(.unknown, evidence, after: journal, attempt) else { return (journal, state) }
        return (saved, AdsObservedState.last(in: saved, of: resource))
    }

    private static func failure(_ error: Error, observed: AdsFields) -> AdsFields {
        var evidence = DurableErrorSummary.evidence(for: error)
        if let error = error as? OpsError {
            for key in ["appleErrorCode", "appleErrorDetails", "retryAfterSeconds", "issue"] { evidence[key] = error.details?[key] }
        }
        guard !observed.isEmpty else { return evidence }
        evidence["reason"] = "readback_interrupted"
        return evidence.merging(observed) { failure, _ in failure }
    }

    private func existingID(_ id: Int, change: AdsChange) -> Bool {
        change.targetID == nil && plan.draft.context[change.resource.rawValue]?.adsArray?.contains {
            $0[ads: "id"] == .int(id)
        } == true
    }

    private func belongs(_ row: JSONValue, change: AdsChange, account: AdsAccount) -> Bool {
        switch change.resource {
        case .campaigns: account.inMarket(row, single: true)
        case .creatives:
            if let binding = change.customPage {
                account.customID(row) == (try? binding.page.publicID(app: change.scope.market.appID))
            } else { account.defaultCreative(row) }
        case .adgroups: row[ads: "campaignId"].adsInt == change.campaign
        case .ads, .keywords:
            row[ads: "campaignId"].adsInt == change.campaign && row[ads: "adGroupId"].adsInt == change.group
        }
    }

    private func matches(_ row: JSONValue, expected: JSONValue) -> Bool {
        if row == expected { return true }
        guard let object = expected.adsObject, row.adsObject != nil else { return false }
        if let amount = AdsChange.decimal(object["amount"]?.adsString), let currency = object["currency"] {
            return row[ads: "currency"] == currency && AdsChange.decimal(row[ads: "amount"].adsString) == amount
        }
        return object.allSatisfy { key, value in
            matches(row[ads: key], expected: value)
        }
    }

    package func reconcile() async throws -> BetaJournal {
        do { return try await readback() }
        catch let stop as InterruptedReadback {
            let (journal, state) = record(stop.read, known: stop.journal, cause: stop.cause)
            guard journal.status == "unknown" else { return journal }
            throw AdsObservedState.reporting(stop.cause, state)
        }
    }

    private func readback() async throws -> BetaJournal {
        let journal = try store.load(plan: plan)
        guard journal.status == "unknown", let attempt = journal.intent?.attemptID,
              let raw = journal.resourceID, StoreMarket.validID(raw), let id = Int(raw) else { return journal }
        let c = plan.draft.change
        var account = try await AdsAccount.open(api, scope: c.scope)
        guard account.currency == c.currency else { throw AdsAccount.blocked("Account currency changed.") }
        // The checks below receive the object more than once. It may have been enabled since the first read.
        let seen = Seen()
        account.observe = { [account] path, requested, rows in
            guard path == c.resource.rawValue else { return }
            for row in rows {
                if let (answer, source) = account.answer(row, c.resource, id: id, requested: requested, at: api.http.now()) { seen.add(answer, source) }
            }
        }
        do {
            let row = try await account.get(c.resource, id: id)
            return try await verify(row, id: id, seen: seen, journal: journal, attempt: attempt, account: account)
        } catch {
            // A failure must not erase what was observed.
            throw seen.read.isEmpty ? error : InterruptedReadback(read: seen.read, journal: journal, cause: error)
        }
    }

    /// What one command knows about the written object.
    private final class Seen {
        /// The first answer, which is compared with the plan.
        private(set) var first: AdsFields = [:]
        private(set) var read: AdsFields = [:]
        var incomplete: Bool { read["latestReadIncomplete"] == true }
        func add(_ answer: AdsFields, _ source: AdsObservedState.Source) {
            read = read.isEmpty && source == .byID ? answer : AdsObservedState.next(answer, source, after: read)
            if first.isEmpty { first = answer }
        }
    }

    /// Compares the written resource with the plan, then what it can deliver.
    private func verify(_ row: JSONValue, id: Int, seen: Seen, journal: BetaJournal, attempt: String,
                        account: AdsAccount) async throws -> BetaJournal {
        let c = plan.draft.change
        func mismatch(_ found: AdsFields = [:]) throws -> BetaJournal {
            // Without its status, the object cannot be compared. Only its parents are known to be wrong.
            let details = seen.incomplete && found["issue"] != "target_changed" ? ["issue": "incomplete_read"] : found
            var evidence = seen.read.merging(details) { original, _ in original }
            evidence["reason"] = "readback_mismatch"
            if AdsObservedState.repeats(evidence, in: journal) { return journal }
            return try save(.unknown, evidence, after: journal, attempt)
        }
        guard belongs(row, change: c, account: account) else { return try mismatch(["issue": "target_changed"]) }
        guard !seen.incomplete else { return try mismatch() }
        if let campaign = c.campaign, c.resource != .campaigns {
            _ = try await account.campaign(campaign)
        }
        let volatile: Set<String> = ["systemStatus", "systemStatusReasons", "systemStatusLimitingReasons", "displayStatus", "modificationTime"]
        var expected = plan.draft.before.filter { !volatile.contains($0.key) }
        expected.merge(plan.desired) { _, new in new }
        // GET may omit the implicit APPSTORE source for an App Store search placement.
        if c.resource == .campaigns, row[ads: "targeting"][ads: "supplySource"] == .null,
           var targeting = expected["targeting"]?.adsObject {
            targeting.removeValue(forKey: "supplySource")
            expected["targeting"] = .object(targeting)
        }
        let inheritedChanged = c.resource == .keywords && expected["bid"] == nil && row[ads: "bid"] != .null
        let comparable = c.resource == .creatives ? account.comparableCreative(row) : row
        let financial = [.budget, .groupBid, .keywordBid].contains(c.action)
        if financial, let status = expected["status"], row[ads: "status"] != status {
            return try mismatch(["issue": "delivery_scope_changed", "resource": .string(c.resource.rawValue),
                                 "field": "status", "expectedStatus": status, "actualStatus": row[ads: "status"]])
        }
        if inheritedChanged || !matches(comparable, expected: .object(expected)) { return try mismatch() }

        return try await verifyScope(row, id: id, seen: seen, financial: financial, journal: journal, attempt: attempt, account: account, mismatch: mismatch)
    }

    /// Checks what the confirmed write can deliver: parents, siblings, devices, page and creatives.
    private func verifyScope(_ row: JSONValue, id: Int, seen: Seen, financial: Bool, journal: BetaJournal, attempt: String,
                             account: AdsAccount, mismatch: (AdsFields) throws -> BetaJournal) async throws -> BetaJournal {
        let c = plan.draft.change
        let delivers = c.action == .enable || financial
        let app = delivers || c.customPage != nil ? try await account.eligibility() : [:]
        var verifiedTree: AdsFields?
        if delivers, let campaign = c.campaign {
            let tree = try await account.tree(campaign, single: true)
            if let issue = AdsAccount.deliveryDrift(plan, after: tree) {
                return try mismatch(issue)
            }
            if let issue = AdsAccount.deviceDrift(plan, eligibility: app["eligibility"]) {
                return try mismatch(issue)
            }
            if c.action == .enable,
               let issue = try await account.activationBlocker(c, context: tree, directAd: c.resource == .ads ? row : nil) {
                return try mismatch(issue)
            }
            verifiedTree = tree
        }
        var evidence: AdsFields = [
            "resource_id": .string(String(id)), "app_id": .string(plan.journalAppID),
            "configuration_sha256": .string(try CanonicalJSON.sha256(of: plan.desired)),
            "observed_sha256": .string(try CanonicalJSON.sha256(of: row)), "observedAt": seen.first["observedAt"] ?? .null,
            "status": row[ads: "status"], "systemStatus": row[ads: "systemStatus"],
            "displayStatus": row[ads: "displayStatus"], "systemStatusReasons": row[ads: "systemStatusReasons"],
            "systemStatusLimitingReasons": row[ads: "systemStatusLimitingReasons"]
        ]
        if let binding = c.customPage {
            // A new creative or ad needs assets for every class eligible now, like the inventory. Once delivery is
            // authorized, a class that became eligible since then matters only to groups that can deliver to it,
            // which deviceDrift has already checked.
            var required = app
            if delivers { required["eligibility"] = plan.draft.context["eligibility"] }
            let page: JSONValue
            do {
                page = try await account.verifyPage(binding, asc: asc, app: required)
            } catch let error as OpsError where error.code == .remoteStateError && error.details == nil {
                return try mismatch(["issue": "page_unverified"])
            }
            guard page == plan.draft.context["customPage"] else { return try mismatch(["issue": "page_changed"]) }
            if let campaign = c.campaign {
                let tree: AdsFields
                if let verifiedTree { tree = verifiedTree }
                else { tree = try await account.tree(campaign, single: true) }
                if c.action == .ad {
                    guard tree["campaign"]?[ads: "status"] == "PAUSED",
                          tree["adgroups"]?.adsArray?.contains(where: {
                              $0[ads: "id"].adsInt == c.group && $0[ads: "status"] == "PAUSED"
                          }) == true,
                          tree["ads"]?.adsArray?.contains(where: {
                              $0[ads: "id"] == .int(id) && $0[ads: "adGroupId"].adsInt == c.group
                                  && $0[ads: "creativeId"].adsInt == c.creative && $0[ads: "status"] == "PAUSED"
                          }) == true else { return try mismatch(["issue": "association_changed"]) }
                }
                verifiedTree = tree
                verifiedTree?["eligibility"] = app["eligibility"]
            }
            evidence["productPageId"] = page[ads: "productPageId"]
            evidence["deliveryVerified"] = false
        }
        if let verifiedTree, c.customPage != nil || c.action == .enable {
            let creatives: [JSONValue]
            let unchanged: Bool
            do {
                creatives = try await account.verifyCreatives(c, context: verifiedTree)
                unchanged = try AdsAccount.creativeGroups(c, context: verifiedTree) == AdsAccount.creativeGroups(c, context: plan.draft.context)
            } catch let error as OpsError where error.code == .remoteStateError && error.details?["httpStatus"] == nil {
                // Preserve a confirmed switch even when the creative no longer qualifies.
                // Only retain structured observations from our local checks.
                if let details = error.details, let issue = details["issue"],
                   ["creative_not_ready", "device_target_mismatch"].contains(issue) {
                    return try mismatch(details)
                }
                return try mismatch(["issue": "linked_creatives_unverified"])
            }
            guard unchanged else { return try mismatch(["issue": "linked_creatives_changed"]) }
            if c.customPage != nil { evidence["creativeIDs"] = .array(creatives.map { $0[ads: "id"] }) }
        }
        guard !seen.incomplete else { return try mismatch([:]) }
        return try store.append(plan: plan, expectedHead: journal.head, at: api.http.now(), kind: .completed,
                                attemptID: attempt, evidence: evidence)
    }
}
