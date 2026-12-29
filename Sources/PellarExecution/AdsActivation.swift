import Foundation
import PellarCore

extension AdsAccount {
    /// A campaign switch cannot enable a paused group. A group switch must
    /// check that group even when its parent is paused. Budget edits cover all groups.
    static func affectedGroups(_ change: AdsChange, context: AdsFields) -> Set<Int> {
        if let group = change.group { return [group] }
        return Set((context["adgroups"]?.adsArray ?? []).compactMap { group in
            if change.action == .enable, group[ads: "status"] != "ENABLED" { return nil }
            return group[ads: "id"].adsInt
        })
    }

    /// A VALID creative can still have a rejected or incompatible ad in a particular group.
    func activationBlocker(_ change: AdsChange, context: AdsFields, directAd: JSONValue? = nil) async throws -> AdsFields? {
        let groups = Self.affectedGroups(change, context: context)
        let ads = (context["ads"]?.adsArray ?? []) + (directAd.map { [$0] } ?? [])
        for var ad in ads {
            guard let group = ad[ads: "adGroupId"].adsInt, groups.contains(group) else { continue }
            guard ad[ads: "status"] == "ENABLED" || ad[ads: "id"].adsInt == change.ad else { continue }
            // A partial listing cannot distinguish a user pause from a rejected ad.
            if ad[ads: "systemStatus"] != "RUNNING",
               ad[ads: "systemStatusReasons"] == .null || ad[ads: "systemStatusReasons"] == [],
               let id = ad[ads: "id"].adsInt {
                let detail = try await get(.ads, id: id)
                guard ["campaignId", "adGroupId", "creativeId", "status"].allSatisfy({ detail[ads: $0] == ad[ads: $0] }) else {
                    return ["issue": "delivery_scope_changed", "adID": .int(id)]
                }
                ad = detail
            }
            let reasons = ad[ads: "systemStatusReasons"]
            let running = ad[ads: "systemStatus"] == "RUNNING" && (reasons == .null || reasons == [])
            let paused = ad[ads: "systemStatus"] == "NOT_RUNNING" && reasons == ["PAUSED_BY_USER"]
            guard running || paused else {
                let codes = reasons.adsArray?.compactMap { value -> JSONValue? in
                    guard let code = value.adsString, code.wholeMatch(of: /[A-Z][A-Z0-9_]{0,79}/) != nil else { return nil }
                    return value
                } ?? []
                return ["issue": "ad_not_ready", "adID": ad[ads: "id"], "adGroupID": ad[ads: "adGroupId"],
                        "blockingReasons": .array(codes)]
            }
        }
        return nil
    }

    /// Eligibility can change while a switch is in flight, and a group without explicit device targeting follows
    /// it. Compare each affected group's effective classes with those in the authorized plan.
    static func deviceDrift(_ plan: AdsPlan, eligibility: JSONValue?) -> AdsFields? {
        let sealed = plan.draft.context
        func eligible(_ rows: JSONValue?) -> Set<String> {
            Set((rows?.adsArray ?? []).filter { $0[ads: "state"] == "ELIGIBLE" }.map { $0[ads: "deviceClass"].adsString ?? "UNSPECIFIED" })
        }
        let authorized = eligible(sealed["eligibility"]), observed = eligible(eligibility)
        let affected = affectedGroups(plan.draft.change, context: sealed)
        for group in sealed["adgroups"]?.adsArray ?? [] {
            guard let id = group[ads: "id"].adsInt, affected.contains(id) else { continue }
            let devices = group[ads: "targeting"][ads: "deviceClass"]
            func effective(_ classes: Set<String>) -> [JSONValue] {
                let included = devices[ads: "include"].adsArray.map { classes.intersection($0.compactMap(\.adsString)) } ?? classes
                return included.subtracting((devices[ads: "exclude"].adsArray ?? []).compactMap(\.adsString)).sorted().map(JSONValue.string)
            }
            if effective(authorized) != effective(observed) {
                return ["issue": "device_scope_changed", "adGroupID": .int(id),
                        "authorizedDevices": .array(effective(authorized)), "observedDevices": .array(effective(observed))]
            }
        }
        return nil
    }

    /// Only the authorized status or amount may change. Compare each parent and child by ID, including
    /// the ad-to-creative mapping. A set of creative IDs cannot detect reassigned creatives.
    static func deliveryDrift(_ plan: AdsPlan, after: AdsFields) -> AdsFields? {
        let change = plan.draft.change
        let before = plan.draft.context
        func matchesField(_ key: String, old: JSONValue, current: JSONValue, target: Bool) -> Bool {
            guard target, let desired = plan.desired[key] else { return old == current }
            // Compare the money numerically (Apple may return 2.00 for 2).
            // Sibling settings in the budget or bidding strategy must stay sealed.
            let money: JSONValue
            switch key {
            case "dailyBudget", "bidStrategy":
                let leaf = key == "dailyBudget" ? "value" : "bid"
                guard var previous = old.adsObject, var observed = current.adsObject,
                      let value = observed.removeValue(forKey: leaf) else { return false }
                previous.removeValue(forKey: leaf)
                guard observed == previous else { return false }
                money = value
            case "bid": money = current
            default: return current == desired
            }
            guard let amount = AdsChange.decimal(change.amount) else { return false }
            return money[ads: "currency"] == .string(change.currency)
                && AdsChange.decimal(money[ads: "amount"].adsString) == amount
        }
        func rows(_ resource: AdsResource, _ context: AdsFields) -> [JSONValue] {
            if resource == .campaigns { return [context["campaign"] ?? .null] }
            return context[resource.rawValue]?.adsArray ?? []
        }
        let fields = ["id", "campaignId", "adGroupId", "creativeId", "targeting", "startTime", "endTime",
                      "bidStrategy", "bid", "dailyBudget", "sharedBudgets", "billingEvent", "pricingModel", "cpaCap",
                      "automatedKeywordsOptIn", "automatedKeywordsRequired", "text", "matchType"]
        for resource in [AdsResource.campaigns, .adgroups, .ads, .keywords] {
            let expected = rows(resource, before)
            let observed = rows(resource, after)
            var issue: AdsFields = ["issue": "delivery_scope_changed", "resource": .string(resource.rawValue)]
            guard expected.count == observed.count else { return issue }
            // Both lists are sorted by unique ID by AdsAccount.list.
            for (old, current) in zip(expected, observed) {
                let target = resource == change.resource && old[ads: "id"].adsInt == change.targetID
                let status: JSONValue = target && change.action == .enable ? "ENABLED" : old[ads: "status"]
                let changed = fields.first { !matchesField($0, old: old[ads: $0], current: current[ads: $0], target: target) }
                if status != current[ads: "status"] || changed != nil {
                    issue["field"] = .string(changed ?? "status")
                    if changed == "creativeId" {
                        issue["expectedCreativeID"] = old[ads: "creativeId"]
                        issue["observedCreativeID"] = current[ads: "creativeId"]
                    }
                    issue["expectedID"] = old[ads: "id"]
                    issue["observedID"] = current[ads: "id"]
                    issue["expectedStatus"] = status
                    issue["actualStatus"] = current[ads: "status"]
                    return issue
                }
            }
        }
        return nil
    }
}
