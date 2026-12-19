import Foundation
import PellarCore

package struct AdsExecution {
    let api: AdsInsights
    let plan: AdsPlan
    let store: AdsJournalStore

    package init(api: AdsInsights, plan: AdsPlan, store: AdsJournalStore) throws {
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
        let fresh = try await account.plan(change)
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
        do {
            let path = change.resource.rawValue + (plan.journalResourceID.map { "/" + $0 } ?? "")
            let response = try await api.platform(path, account: change.scope.account,
                                                  method: change.targetID == nil ? "POST" : "PUT", body: plan.desired)
            let result = try account.checked(response[ads: "result"], id: change.targetID)
            guard let id = result[ads: "id"].adsInt, belongs(result, change: change, account: account),
                  !existingID(id, change: change) else { throw AdsAccount.blocked("Unexpected mutation response.") }
            _ = try store.append(plan: plan, expectedHead: intent.head, at: api.http.now(), kind: .progress,
                                 attemptID: attempt, evidence: ["resource_id": .string(String(id))])
            return try await reconcile()
        } catch {
            let latest = try store.load(plan: plan)
            guard latest.status == "unknown" else { return latest }
            var failure = DurableErrorSummary.evidence(for: error)
            if let error = error as? OpsError {
                for key in ["appleErrorCode", "appleErrorDetails", "retryAfterSeconds"] { failure[key] = error.details?[key] }
            }
            _ = try? store.append(plan: plan, expectedHead: latest.head, at: api.http.now(), kind: .unknown,
                                  attemptID: attempt, evidence: failure)
            var details = failure
            details["status"] = "unknown"
            details["runID"] = .string(journal.runID)
            throw OpsError(code: .interactionRequired, message: "Apple Ads write or readback unresolved. Use ads reconcile. Never resend or recreate.", details: details)
        }
    }

    private func existingID(_ id: Int, change: AdsChange) -> Bool {
        change.targetID == nil && plan.draft.context[change.resource.rawValue]?.adsArray?.contains {
            $0[ads: "id"] == .int(id)
        } == true
    }

    private func belongs(_ row: JSONValue, change: AdsChange, account: AdsAccount) -> Bool {
        switch change.resource {
        case .campaigns: account.inMarket(row, single: true)
        case .creatives: account.defaultCreative(row)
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
        let journal = try store.load(plan: plan)
        guard journal.status == "unknown", let attempt = journal.intent?.attemptID,
              let raw = journal.resourceID, StoreMarket.validID(raw), let id = Int(raw) else { return journal }
        let c = plan.draft.change
        let account = try await AdsAccount.open(api, scope: c.scope)
        guard account.currency == c.currency else { throw AdsAccount.blocked("Account currency changed.") }
        if let campaign = c.campaign, c.resource != .campaigns {
            _ = try await account.campaign(campaign)
        }
        let row = try await account.get(c.resource, id: id)
        let volatile: Set<String> = ["systemStatus", "systemStatusReasons", "systemStatusLimitingReasons", "displayStatus", "modificationTime"]
        var expected = plan.draft.before.filter { !volatile.contains($0.key) }
        expected.merge(plan.desired) { _, new in new }
        // GET may omit the implicit APPSTORE source for an App Store search placement.
        if c.resource == .campaigns, row[ads: "targeting"][ads: "supplySource"] == .null,
           var targeting = expected["targeting"]?.adsObject {
            targeting.removeValue(forKey: "supplySource")
            expected["targeting"] = .object(targeting)
        }
        guard belongs(row, change: c, account: account) else { return journal }
        let inheritedChanged = c.resource == .keywords && expected["bid"] == nil && row[ads: "bid"] != .null
        if inheritedChanged || !matches(row, expected: .object(expected)) {
            let mismatch: AdsFields = [
                "reason": "readback_mismatch", "observed_sha256": .string(try CanonicalJSON.sha256(of: row)),
                "observedStatus": row[ads: "status"], "systemStatus": row[ads: "systemStatus"],
                "observedBudget": row[ads: "dailyBudget"], "observedBid": row[ads: "bid"],
                "observedBidStrategy": row[ads: "bidStrategy"]
            ]
            if journal.events.last?.evidence == mismatch { return journal }
            return try store.append(plan: plan, expectedHead: journal.head, at: api.http.now(), kind: .unknown,
                                    attemptID: attempt, evidence: mismatch)
        }
        let evidence: AdsFields = [
            "resource_id": .string(raw), "app_id": .string(plan.journalAppID),
            "configuration_sha256": .string(try CanonicalJSON.sha256(of: plan.desired)),
            "observed_sha256": .string(try CanonicalJSON.sha256(of: row)),
            "status": row[ads: "status"], "systemStatus": row[ads: "systemStatus"],
            "displayStatus": row[ads: "displayStatus"], "systemStatusReasons": row[ads: "systemStatusReasons"],
            "systemStatusLimitingReasons": row[ads: "systemStatusLimitingReasons"]
        ]
        return try store.append(plan: plan, expectedHead: journal.head, at: api.http.now(), kind: .completed,
                                attemptID: attempt, evidence: evidence)
    }
}
