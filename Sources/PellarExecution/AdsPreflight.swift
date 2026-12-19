import Foundation
import PellarCore

extension AdsAccount {
    package func plan(_ change: AdsChange) async throws -> AdsPlan {
        try change.validate()
        guard canManage, change.scope == scope, change.currency == currency else {
            throw OpsError(code: .authorizationError, message: "Use the selected account, its exact currency and a verified Apple Ads write role.")
        }
        var context = header
        if change.action != .pause {
            let app = try await eligibility()
            guard account["productFeatures"]?.adsArray?.contains("APPSTORE_APP_MANUAL") == true,
                  account["contentProviders"]?.adsArray?.isEmpty == false, app["available"] == true,
                  app["eligibility"]?.adsArray?.contains(where: { $0[ads: "state"] == "ELIGIBLE" }) == true else {
                throw Self.blocked("Check App Store access, content-provider delegation, storefront availability and placement eligibility with the owner.")
            }
            context.merge(app) { _, new in new }
        }
        if let id = change.campaign {
            context.merge(try await tree(id, single: true)) { _, new in new }
        }
        let before = try baseline(change, context: context)
        if change.targetID == nil { try await checkNew(change, context: context) }
        if change.action != .pause {
            try verifyDelivery(change, context: context)
        }
        if [.enable, .ad, .budget, .groupBid, .keywordBid].contains(change.action) {
            context["linkedCreatives"] = .array(try await verifyCreatives(change, context: context))
        }
        return try AdsPlan.seal(change: change, context: context, before: before, identity: api.identitySHA256, at: api.http.now())
    }

    private func baseline(_ c: AdsChange, context: AdsFields) throws -> AdsFields {
        if let group = c.group {
            guard context["adgroups"]?.adsArray?.contains(where: { $0[ads: "id"] == .int(group) }) == true else {
                throw Self.blocked("Ad group is outside this campaign.")
            }
        }
        guard let id = c.targetID else { return [:] }
        let row = c.resource == .campaigns ? context["campaign"] :
            context[c.resource.rawValue]?.adsArray?.first { $0[ads: "id"] == .int(id) }
        guard let row, let before = row.adsObject, c.keyword == nil && c.ad == nil || row[ads: "adGroupId"].adsInt == c.group,
              ["PAUSED", "ENABLED"].contains(row[ads: "status"]),
              c.action != .enable || row[ads: "status"] == "PAUSED",
              c.action != .pause || row[ads: "status"] == "ENABLED" else {
            throw Self.blocked("Check the exact target, its parents and present status. No redundant transition is allowed.")
        }
        return before
    }

    private func checkNew(_ c: AdsChange, context: AdsFields) async throws {
        let existing: [JSONValue]
        if c.resource == .campaigns || c.resource == .creatives {
            existing = try await list(c.resource, filters: [Self.filter("name", .string(c.name!))])
        } else {
            existing = context[c.resource.rawValue]?.adsArray ?? []
        }
        for row in existing where c.group == nil || row[ads: "adGroupId"].adsInt == c.group {
            let key = c.action == .keyword ? "text" : "name"
            guard let value = row[ads: key].adsString, c.action != .keyword || row[ads: "matchType"].adsString != nil else {
                throw Self.blocked("Incomplete resource listing. Cannot rule out duplicates.")
            }
            if (value.caseInsensitiveCompare(c.text ?? c.name!) == .orderedSame
                && (c.match == nil || row[ads: "matchType"].adsString == c.match))
                || (c.creative != nil && row[ads: "creativeId"].adsInt == c.creative) {
                throw Self.blocked("A matching resource exists. Inspect its exact ID and any outstanding run before proceeding.")
            }
        }
    }

    private func verifyCreatives(_ c: AdsChange, context: AdsFields) async throws -> [JSONValue] {
        var ids = Set<Int>()
        if let creative = c.creative { ids.insert(creative) }
        if c.action != .ad {
            var groups = Set<Int>()
            for ad in context["ads"]?.adsArray ?? [] {
                guard ["ENABLED", "PAUSED"].contains(ad[ads: "status"]) else { throw Self.blocked("Unknown ad status.") }
                guard ad[ads: "status"] == "ENABLED" || ad[ads: "id"].adsInt == c.ad else { continue }
                guard let id = ad[ads: "creativeId"].adsInt, let group = ad[ads: "adGroupId"].adsInt,
                      groups.insert(group).inserted else {
                    throw Self.blocked("Require one known creative per enabled ad and at most one enabled ad per group.")
                }
                ids.insert(id)
            }
        }
        var rows: [JSONValue] = []
        for id in ids.sorted() {
            let row = try await get(.creatives, id: id)
            guard defaultCreative(row) else { throw Self.blocked("Use this app's default product page creative.") }
            if c.action == .enable {
                let eligibility = row[ads: "eligibility"]
                let eligible = eligibility[ads: "allowedGroups"].adsArray?.contains { group in
                    group[ads: "supplyPlacement"].adsArray?.contains("APPSTORE_SEARCH_RESULTS") == true
                        && group[ads: "countryOrRegion"].adsArray?.contains(.string(scope.market.country)) == true
                }
                guard row[ads: "systemStatus"] == "VALID", eligibility[ads: "status"] == "ELIGIBLE", eligible == true else {
                    throw Self.blocked("Verify creative validation, placement and storefront eligibility before enabling delivery.")
                }
            }
            rows.append(row)
        }
        return rows
    }

    private func verifyDelivery(_ c: AdsChange, context: AdsFields) throws {
        if let end = c.end, AdsChange.instant(end)! <= api.http.now() { throw Self.blocked("The proposed schedule has ended.") }
        if c.action == .campaign, account["paymentModel"] != "PAYG" {
            let model = account["paymentModel"]?.adsString ?? "none"
            throw Self.blocked("Campaign creation supports PAYG accounts without invoice or regulatory changes. This account reports payment model \(model). Check its system status and billing setup with the owner.")
        }
        guard let campaign = context["campaign"] else { return }
        func money(_ value: JSONValue) -> Bool {
            value[ads: "currency"] == .string(currency) && (AdsChange.decimal(value[ads: "amount"].adsString) ?? 0) > 0
        }
        func manual(_ row: JSONValue) -> Bool {
            row[ads: "bidStrategy"][ads: "bidStrategyType"] == "MANUAL_CPT"
                && row[ads: "bidStrategy"][ads: "bidStrategyGoal"] == "TAP"
                && ["ENABLED", "PAUSED"].contains(row[ads: "status"])
        }
        guard manual(campaign), campaign[ads: "billingEvent"] == "TAPS", money(campaign[ads: "dailyBudget"][ads: "value"]),
              campaign[ads: "sharedBudgets"] == .null || campaign[ads: "sharedBudgets"] == [],
              let start = campaign[ads: "startTime"].adsString.flatMap(AdsChange.instant),
              let end = campaign[ads: "endTime"].adsString.flatMap(AdsChange.instant), start < end, end > api.http.now() else {
            throw Self.blocked("Require a bounded manual CPT campaign with one active daily budget and no shared orders.")
        }
        if let from = c.start, let to = c.end {
            guard AdsChange.instant(from)! >= start, AdsChange.instant(to)! <= end else {
                throw Self.blocked("Keep the ad group inside its campaign schedule.")
            }
        }
        for row in context["adgroups"]?.adsArray ?? [] {
            guard manual(row), row[ads: "pricingModel"] == "CPT", row[ads: "automatedKeywordsOptIn"] == false,
                  row[ads: "automatedKeywordsRequired"] != true, money(row[ads: "bidStrategy"][ads: "bid"]) else {
                throw Self.blocked("Require manual CPT groups with known bids and Search Match off.")
            }
        }
        for row in context["keywords"]?.adsArray ?? [] {
            guard ["ENABLED", "PAUSED"].contains(row[ads: "status"]), ["EXACT", "BROAD"].contains(row[ads: "matchType"]),
                  row[ads: "text"].adsString != nil, row[ads: "bid"] == .null || money(row[ads: "bid"]) else {
                throw Self.blocked("Require known manual keyword settings and account currency.")
            }
        }
    }
}
