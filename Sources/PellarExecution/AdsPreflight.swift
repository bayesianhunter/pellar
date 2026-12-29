import Foundation
import PellarASC
import PellarCore

extension AdsAccount {
    package func plan(_ change: AdsChange, asc: ASCClient? = nil) async throws -> AdsPlan {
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
        if let binding = change.customPage {
            if change.action == .enable {
                let language = Self.storefrontLanguage(binding.page.locale, country: scope.market.country)
                guard language[ads: "supported"] == true else {
                    throw OpsError(code: .remoteStateError, message: "Select a supported approved localization before enabling.",
                                   details: ["storefrontLanguage": language])
                }
            }
            let page = try await verifyPage(binding, asc: asc, app: context)
            context["customPage"] = page
            if change.action == .enable, page[ads: "deepLink"][ads: "comparison"] == "conflict" {
                throw OpsError(code: .remoteStateError,
                    message: "App Store Connect and Apple Ads report different deep links for this page. Resolve the in-app destination before enabling.",
                    details: ["issue": "deep_link_conflict", "deepLink": page[ads: "deepLink"]])
            }
            if change.action == .ad {
                guard context["campaign"]?[ads: "status"] == "PAUSED",
                      context["adgroups"]?.adsArray?.contains(where: {
                          $0[ads: "id"].adsInt == change.group && $0[ads: "status"] == "PAUSED"
                      }) == true else { throw Self.blocked("Require paused campaign and group for a custom page association.") }
            }
        }
        let before = try baseline(change, context: context)
        if change.targetID == nil { try await checkNew(change, context: context) }
        if change.action != .pause {
            try verifyDelivery(change, context: context)
        }
        if change.action == .enable, let issue = try await activationBlocker(change, context: context) {
            throw OpsError(code: .remoteStateError, message: "Resolve the ad review or delivery blocker before enabling. Check the ad and its creative.",
                           details: issue)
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

    /// The creatives this change can deliver, each with its affected groups. Derive both sides of a comparison
    /// here: plans sealed by 0.70.0 list creatives of paused groups in `linkedCreatives` too.
    static func creativeGroups(_ c: AdsChange, context: AdsFields) throws -> [Int: Set<Int>] {
        var groupsByCreative: [Int: Set<Int>] = [:]
        if let creative = c.creative, let group = c.group { groupsByCreative[creative] = [group] }
        if c.action != .ad {
            let affected = affectedGroups(c, context: context)
            var groups = Set<Int>()
            for ad in context["ads"]?.adsArray ?? [] {
                guard ["ENABLED", "PAUSED"].contains(ad[ads: "status"]) else { throw blocked("Unknown ad status.") }
                guard ad[ads: "status"] == "ENABLED" || ad[ads: "id"].adsInt == c.ad else { continue }
                guard let id = ad[ads: "creativeId"].adsInt, let group = ad[ads: "adGroupId"].adsInt,
                      groups.insert(group).inserted else {
                    throw blocked("Require one known creative per enabled ad and at most one enabled ad per group.")
                }
                guard affected.contains(group) else { continue }
                if let selected = c.ad, ad[ads: "id"].adsInt != selected { continue }
                groupsByCreative[id, default: []].insert(group)
            }
        }
        return groupsByCreative
    }

    func verifyCreatives(_ c: AdsChange, context: AdsFields) async throws -> [JSONValue] {
        let groupsByCreative = try Self.creativeGroups(c, context: context)
        var rows: [JSONValue] = []
        let expected = try c.customPage?.page.publicID(app: scope.market.appID)
        var customGroups = Set<Int>()
        for id in groupsByCreative.keys.sorted() {
            let row = try await get(.creatives, id: id)
            if let page = customID(row) {
                guard page == expected else { throw Self.blocked("Verify the exact CPP using --page and --locale for this action.") }
                customGroups.formUnion(groupsByCreative[id] ?? [])
            } else if !defaultCreative(row) { throw Self.blocked("Wrong app or unsupported creative destination.") }
            if c.action == .enable || customID(row) != nil {
                let eligibility = row[ads: "eligibility"]
                let eligible = eligibility[ads: "allowedGroups"].adsArray?.contains { group in
                    group[ads: "supplyPlacement"].adsArray?.contains("APPSTORE_SEARCH_RESULTS") == true
                        && group[ads: "countryOrRegion"].adsArray?.contains(.string(scope.market.country)) == true
                }
                guard row[ads: "systemStatus"] == "VALID", eligibility[ads: "status"] == "ELIGIBLE", eligible == true else {
                    throw OpsError(code: .remoteStateError,
                        message: "Verify creative validation, placement and storefront eligibility before enabling delivery.",
                        details: ["issue": "creative_not_ready", "creativeID": .int(id),
                                  "creativeStatus": StoreResearchHTTP.symbol(row[ads: "systemStatus"]).map(JSONValue.string) ?? .null,
                                  "creativeEligibility": StoreResearchHTTP.symbol(eligibility[ads: "status"]).map(JSONValue.string) ?? .null])
                }
            }
            rows.append(comparableCreative(row))
        }
        if expected != nil {
            guard !customGroups.isEmpty else { throw Self.blocked("No matching custom creative in the selected delivery scope.") }
            try Self.verifyDeviceTargets(customGroups, context: context)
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
