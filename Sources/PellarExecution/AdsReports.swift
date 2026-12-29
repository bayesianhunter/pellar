import Foundation
import PellarCore

extension AdsAccount {
    private func range(_ start: String, _ end: String, weekly: Bool) throws -> JSONValue {
        let now = api.http.now()
        guard let first = AdsChange.instant(start + "T00:00:00.000"),
              let last = AdsChange.instant(end + "T00:00:00.000"), first <= last,
              last.timeIntervalSince(first) < (weekly ? 28 : 90) * 86400,
              !weekly || (now.timeIntervalSince(first) < 456 * 86400 && first <= now) else {
            throw OpsError(code: .usageError, message: weekly
                ? "Select up to 28 inclusive UTC days starting in the last 65 weeks."
                : "Select up to 90 inclusive ORTZ days in YYYY-MM-DD format.")
        }
        if weekly { return ["start": .string(start), "end": .string(end), "granularity": "WEEKLY_SUN_SAT"] }
        // Apple documents an omitted granularity as a single day; DAILY covers up to 90 days.
        var time: AdsFields = ["start": .string(start), "end": .string(end), "timeZone": "ORTZ"]
        if first < last { time["granularity"] = "DAILY" }
        return .object(time)
    }

    private func metrics(_ value: JSONValue) throws -> JSONValue {
        guard var fields = value.adsObject else { throw Self.blocked("Apple Ads report row without metrics.") }
        for key in ["localSpend", "cpt", "cpm", "tapInstallCPI", "totalAvgCPI"] where value[ads: key] != .null {
            guard value[ads: key][ads: "currency"] == .string(currency),
                  AdsChange.decimal(value[ads: key][ads: "amount"].adsString) != nil else {
                throw Self.blocked("Invalid amount or mixed currency in Apple Ads report.")
            }
        }
        let spend = AdsChange.decimal(value[ads: "localSpend"][ads: "amount"].adsString)
        for key in ["impressions", "taps", "tapInstalls", "viewInstalls", "totalInstalls"] {
            if value[ads: key] != .null, (value[ads: key].adsInt ?? -1) < 0 {
                throw Self.blocked("Invalid Apple Ads count.")
            }
            fields[key] = value[ads: key]
        }
        func cost(_ key: String) -> JSONValue {
            guard let spend, let count = value[ads: key].adsInt, count > 0 else { return .null }
            var raw = spend / Decimal(count), rounded = Decimal()
            NSDecimalRound(&rounded, &raw, 6, .plain)
            return ["currency": .string(currency), "amount": .string(rounded.description)]
        }
        fields["localSpend"] = value[ads: "localSpend"]
        fields["computed"] = ["perTap": cost("taps"), "perTapInstall": cost("tapInstalls"), "perTotalInstall": cost("totalInstalls")]
        return .object(fields)
    }

    package func report(campaignID: Int, start: String, end: String, includeAds: Bool = false) async throws -> AdsFields {
        let time = try range(start, end, weekly: false)
        let selected = try await campaign(campaignID)
        var data = header
        data["source"] = "apple_ads_attribution"
        data["campaign"] = selected
        data["timeRange"] = time
        data["coverage"] = "Campaign totals across historical targeting. Country is the current target. Campaign and keyword rows can include inactive entities. Low-volume terms may be hidden or grouped. Missing metrics are unknown."
        for entity in ["campaigns", "keywords", "searchterms"] + (includeAds ? ["ads"] : []) {
            // Campaign rows filter on their own ID. Child reports require the parent campaignId.
            let field = entity == "campaigns" ? "id" : "campaignId"
            var request: AdsFields = ["timeRange": time, "filters": [Self.filter(field, .string(String(campaignID)))]]
            if entity != "searchterms" && entity != "ads" { request["options"] = ["includeRows": ["EMPTY_METRICS"]] }
            let rows = try await pages("reports/apps/" + entity, body: request, report: true)
            var ids = Set<Int>()
            var output: [JSONValue] = []
            for row in rows {
                let meta = row[ads: "metadata"]
                let id = meta[ads: "id"].adsInt
                let parent = entity == "campaigns" ? id : meta[ads: "campaignId"].adsInt
                guard meta[ads: "adAccountId"] == .int(scope.account), parent == campaignID,
                      entity == "campaigns" || (meta[ads: "adGroupId"].adsInt ?? 0) > 0,
                      entity == "searchterms" || ((id ?? 0) > 0 && ids.insert(id!).inserted) else {
                    throw Self.blocked("Apple Ads report contains an unexpected identity or duplicate entity.")
                }
                if entity == "campaigns" {
                    guard meta[ads: "promotedObjectId"] == .string(scope.market.appID),
                          meta[ads: "promotedObjectType"] == "APPSTORE_APP" else { throw Self.blocked("Wrong promoted app.") }
                }
                if entity == "ads" {
                    let creative = meta[ads: "creative"]
                    let destination = creative[ads: "destination"][ads: "parameters"]
                    guard [.null, .string(scope.market.appID)].contains(destination[ads: "adamId"]) else {
                        throw Self.blocked("Wrong app in the ad report destination.")
                    }
                    output.append(["adId": meta[ads: "id"], "adGroupId": meta[ads: "adGroupId"],
                                   "creativeId": creative[ads: "id"], "creativeType": creative[ads: "creativeType"],
                                   "productPageId": Self.pageUUID(destination[ads: "productPageId"]).map(JSONValue.string) ?? destination[ads: "productPageId"],
                                   "totalMetrics": try metrics(row[ads: "totalMetrics"])])
                    continue
                }
                let keyword = entity == "keywords" ? meta : meta[ads: "keyword"]
                if entity == "searchterms", keyword != .null {
                    for key in ["campaignId", "adAccountId", "adGroupId"] where keyword[ads: key] != .null {
                        guard keyword[ads: key] == meta[ads: key] else { throw Self.blocked("Search term keyword belongs to another scope.") }
                    }
                }
                let result: JSONValue = [
                    "adGroupId": meta[ads: "adGroupId"], "keywordId": keyword[ads: "id"],
                    "keywordText": keyword[ads: "text"], "matchType": keyword[ads: "matchType"],
                    "searchTermText": meta[ads: "searchTermText"], "searchTermSource": meta[ads: "searchTermSource"],
                    "totalMetrics": try metrics(row[ads: "totalMetrics"])
                ]
                output.append(result)
            }
            func spend(_ row: JSONValue) -> Decimal {
                AdsChange.decimal(row[ads: "totalMetrics"][ads: "localSpend"][ads: "amount"].adsString) ?? -1
            }
            data[entity] = .array(output.sorted { spend($0) > spend($1) })
        }
        data["observedAt"] = .string(ISO8601DateFormatter().string(from: api.http.now()))
        return data
    }

    package func weeklyTerms(start: String, end: String) async throws -> AdsFields {
        let time = try range(start, end, weekly: true)
        let app = JSONValue.string(scope.market.appID), country = JSONValue.string(scope.market.country)
        let rows = try await pages("insights/apps/searchterm-low-volume", body: [
            "fields": ["taps", "ttr", "tapInstalls", "tapInstallRate", "cpt", "tapInstallCPI"],
            "filters": [Self.filter("promotedObjectId", app), Self.filter("countryOrRegion", country)], "timeRange": time
        ], report: true)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var data = header
        data["source"] = "apple_ads_low_volume"
        data["coverage"] = "App and storefront across campaigns. Whole UTC weeks selected by Sunday. Never add these to standard rows."
        data["timeRange"] = time
        data["timeZone"] = "UTC"
        data["rows"] = .array(try rows.map { row in
            guard row[ads: "promotedObjectId"] == app, row[ads: "countryOrRegion"] == country,
                  [.string(String(scope.account)), JSONValue.int(scope.account)].contains(row[ads: "adAccountId"]),
                  let week = row[ads: "week"].adsString, week >= start, week <= end,
                  let date = AdsChange.instant(week + "T00:00:00.000"), calendar.component(.weekday, from: date) == 1,
                  row[ads: "searchTerm"].adsString != nil else { throw Self.blocked("Unrelated low-volume term or week.") }
            return try metrics(row)
        })
        data["observedAt"] = .string(ISO8601DateFormatter().string(from: api.http.now()))
        return data
    }
}
