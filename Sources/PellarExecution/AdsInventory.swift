import Foundation
import PellarCore

package struct AdsAccount {
    package static let defaultAdNotice = "Apple automatically creates a default ad for search results. It can appear active even when the API returns no ads. Enabled parents may serve it when a custom ad is paused or on hold. Do not create a replacement based on an empty list."
    let api: AdsInsights
    let scope: AdsScope
    let account: AdsFields
    let currency: String
    let canManage: Bool
    /// Sees every answer before any check or later page can fail. `requested` is the ID in the request, nil for a listing.
    var observe: ((_ path: String, _ requested: Int?, _ rows: [JSONValue]) -> Void)?

    static func blocked(_ message: String) -> OpsError { .init(code: .remoteStateError, message: message) }

    package static func open(_ api: AdsInsights, scope: AdsScope, writing: Bool = false) async throws -> Self {
        guard let acl = try await api.accounts().first(where: { $0.adAccount.id == scope.account }) else {
            throw OpsError(code: .authorizationError, message: "This Apple Ads identity cannot access the selected account.")
        }
        let roles = ["Admin", "API Account Manager", "API Campaign Manager", "Limited Access: API Read & Write"]
        let canManage = !Set(acl.roles).isDisjoint(with: roles)
        guard !writing || canManage else {
            throw OpsError(code: .authorizationError, message: "No recognized Apple Ads write role for this account. Keep the research profile read-only.")
        }
        let response = try await api.platform("ad-accounts/\(scope.account)", account: scope.account, method: "GET")
        let info = response[ads: "result"]
        guard info[ads: "id"] == .int(scope.account), let currency = info[ads: "currency"].adsString,
              currency.wholeMatch(of: /[A-Z]{3}/) != nil, let zone = info[ads: "timezone"].adsString, !zone.isEmpty else {
            throw blocked("Verify ad account ID, currency and time zone.")
        }
        var fields = unordered(info.adsObject!.filter {
            ["id", "name", "orgId", "currency", "timezone", "paymentModel", "systemStatus", "systemStatusReasons", "productFeatures"].contains($0.key)
        })
        let providers = info[ads: "delegations"].adsArray?.compactMap {
            $0[ads: "resourceType"] == "CONTENT_PROVIDER" ? $0[ads: "resourceId"].adsString : nil
        } ?? []
        fields["contentProviders"] = .array(providers.filter { !$0.isEmpty }.sorted().map(JSONValue.string))
        fields["roles"] = .array(acl.roles.sorted().map(JSONValue.string))
        return Self(api: api, scope: scope, account: fields, currency: currency, canManage: canManage)
    }

    /// Apple returns string sets such as status reasons in varying order between reads;
    /// a sealed plan compares its context exactly, so these are kept sorted.
    static func unordered(_ fields: AdsFields) -> AdsFields {
        fields.mapValues(unordered)
    }

    private static func unordered(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let fields): return .object(unordered(fields))
        case .array(let items):
            let strings = items.compactMap(\.adsString)
            return strings.count == items.count ? .array(strings.sorted().map(JSONValue.string)) : .array(items.map(unordered))
        default: return value
        }
    }

    static func filter(_ field: String, _ value: JSONValue) -> JSONValue {
        ["field": .string(field), "operator": "EQUALS", "value": value]
    }

    func pages(_ path: String, body: AdsFields, report: Bool = false) async throws -> [JSONValue] {
        var rows: [JSONValue] = []
        var count: Int?
        repeat {
            var request = body
            var page: AdsFields = ["offset": .int(rows.count), "pageSize": 100]
            if !report { page["fetchTotalCount"] = true }
            request["pagination"] = .object(page)
            let response = try await api.platform(path + "/query", account: scope.account, method: "POST", body: request)
            let meta = response[ads: "pagination"], result = response[ads: "result"]
            observe?(path, nil, (report ? result[ads: "rows"] : result).adsArray ?? [])
            // Reports with no matching rows can omit the rows key entirely. Require
            // Apple's exact empty page so a truncated or malformed result still fails.
            if report, rows.isEmpty, result == .object([:]), meta[ads: "offset"] == 0,
               meta[ads: "totalCount"] == 0, meta[ads: "pageSize"] == 0 { return [] }
            guard let batch = (report ? result[ads: "rows"] : result).adsArray,
                  let total = meta[ads: "totalCount"].adsInt, (0...50000).contains(total),
                  meta[ads: "offset"] == .int(rows.count), count == nil || total == count,
                  let size = meta[ads: "pageSize"].adsInt, size == 100 || size == batch.count,
                  batch.count <= 100, rows.count + batch.count <= total, total == 0 || !batch.isEmpty,
                  batch.allSatisfy({ $0.adsObject != nil }) else {
                throw Self.blocked("Incomplete or inconsistent Apple Ads pagination. Narrow the selection or refresh.")
            }
            count = total
            rows += batch
        } while rows.count != count
        return rows
    }

    var header: AdsFields {
        ["account": .object(account), "appID": .string(scope.market.appID), "country": .string(scope.market.country),
         "placement": "APPSTORE_SEARCH_RESULTS", "hasWriteRole": .bool(canManage)]
    }

    func eligibility() async throws -> AdsFields {
        let app = try await api.platform("apps/" + scope.market.appID, account: scope.account, method: "GET")[ads: "result"]
        guard app[ads: "id"] == .string(scope.market.appID), let storefronts = app[ads: "availableStorefronts"].adsArray else {
            throw Self.blocked("App ID or available storefronts could not be verified.")
        }
        let rows = try await pages("eligibilities/apps", body: ["filters": [Self.filter("adamId", .int(Int(scope.market.appID)!))]])
        guard rows.allSatisfy({ $0[ads: "adamId"] == .int(Int(scope.market.appID)!) }) else {
            throw Self.blocked("Unrelated app eligibility response.")
        }
        let selected = rows.filter {
            $0[ads: "supplyPlacement"] == "APPSTORE_SEARCH_RESULTS" && $0[ads: "supplySource"] == "APPSTORE"
                && $0[ads: "countryOrRegion"] == .string(scope.market.country)
        }.sorted { ($0[ads: "deviceClass"].adsString ?? "") < ($1[ads: "deviceClass"].adsString ?? "") }
        return ["appName": app[ads: "appName"], "available": .bool(storefronts.contains(.string(scope.market.country))),
                "eligibility": .array(selected)]
    }

    private static let fields: Set<String> = [
        "id", "adAccountId", "campaignId", "adGroupId", "name", "status", "systemStatus", "systemStatusReasons",
        "systemStatusLimitingReasons", "displayStatus", "deleted", "modificationTime", "startTime", "endTime",
        "billingEvent", "promotedObjectType", "promotedObjectId", "dailyBudget", "sharedBudgets", "bidStrategy",
        "targeting", "pricingModel", "automatedKeywordsOptIn", "automatedKeywordsRequired", "cpaCap",
        "text", "matchType", "bid", "creativeId", "creativeType", "destination", "creativeSpec", "eligibility"
    ]

    func checked(_ row: JSONValue, id: Int? = nil) throws -> JSONValue {
        guard let fields = row.adsObject, let actual = fields["id"]?.adsInt, actual > 0, id == nil || actual == id,
              fields["adAccountId"] == .int(scope.account), fields["deleted"] == false else {
            throw Self.blocked("Mismatched, missing or deleted Apple Ads resource.")
        }
        return Self.normalized(fields)
    }

    private static func normalized(_ row: AdsFields) -> JSONValue { .object(unordered(row.filter { fields.contains($0.key) })) }

    /// What a row says about object `id`, or nil if it is about another object. It counts as a read by ID only if the
    /// request named this object and the row confirms its ID, its account and that it was not deleted. The same row in
    /// answer to any other request counts like a listing. An incomplete row counts only if it says ENABLED.
    func answer(_ row: JSONValue, _ resource: AdsResource, id: Int, requested: Int?, at: Date) -> (AdsFields, AdsObservedState.Source)? {
        if let row = try? checked(row, id: id) {
            return (try? AdsObservedState.read(row, resource, at: at)).map { ($0, requested == id ? .byID : .listing) }
        }
        guard row[ads: "id"] == .int(id) || (row[ads: "id"] == .null && requested == id),
              [.null, .int(scope.account)].contains(row[ads: "adAccountId"]),
              row[ads: "deleted"] != true, resource != .creatives, row[ads: "status"] == "ENABLED",
              let fields = row.adsObject else { return nil }
        return (try? AdsObservedState.read(Self.normalized(fields), resource, at: at)).map { (AdsObservedState.incomplete($0), .listing) }
    }

    func get(_ resource: AdsResource, id: Int) async throws -> JSONValue {
        guard id > 0 else { throw OpsError(code: .usageError, message: "Select a positive resource ID.") }
        let response = try await api.platform("\(resource.rawValue)/\(id)", account: scope.account, method: "GET")
        observe?(resource.rawValue, id, [response[ads: "result"]])
        return try checked(response[ads: "result"], id: id)
    }

    func list(_ resource: AdsResource, filters: [JSONValue]) async throws -> [JSONValue] {
        var rows = try await pages(resource.rawValue, body: ["filters": .array(filters)]).map { try checked($0) }
        guard Set(rows.map { $0[ads: "id"].adsInt }).count == rows.count else {
            throw OpsError(code: .remoteStateError, message: "Apple Ads returned the same ID more than once.", details: ["issue": "duplicate_id"])
        }
        // Apple's query examples omit the creative destination and sometimes the group bid.
        for index in rows.indices {
            let row = rows[index]
            if (resource == .creatives && row[ads: "destination"] == .null)
                || (resource == .adgroups && row[ads: "bidStrategy"] == .null) {
                rows[index] = try await get(resource, id: row[ads: "id"].adsInt!)
            }
        }
        guard rows.allSatisfy({ row in filters.allSatisfy { row[ads: $0[ads: "field"].adsString!] == $0[ads: "value"] } }) else {
            throw Self.blocked("Unexpected Apple Ads selection.")
        }
        return rows.sorted { $0[ads: "id"].adsInt! < $1[ads: "id"].adsInt! }
    }

    func inMarket(_ campaign: JSONValue, single: Bool) -> Bool {
        let target = campaign[ads: "targeting"]
        let countries = target[ads: "countryOrRegion"][ads: "include"].adsArray ?? []
        return campaign[ads: "promotedObjectType"] == "APPSTORE_APP"
            && campaign[ads: "promotedObjectId"] == .string(scope.market.appID)
            && target[ads: "supplyPlacement"][ads: "include"] == ["APPSTORE_SEARCH_RESULTS"]
            && (target[ads: "supplySource"] == .null || target[ads: "supplySource"][ads: "include"] == ["APPSTORE"])
            && countries.contains(.string(scope.market.country)) && (!single || countries.count == 1)
    }

    func campaign(_ id: Int, single: Bool = true) async throws -> JSONValue {
        let row = try await get(.campaigns, id: id)
        guard inMarket(row, single: single) else {
            throw Self.blocked("Select this app's search results campaign. Plans and reports require one exact storefront.")
        }
        return row
    }

    func tree(_ id: Int, single: Bool) async throws -> AdsFields {
        let campaign = try await campaign(id, single: single)
        var tree: AdsFields = ["campaign": campaign]
        for resource in [AdsResource.adgroups, .keywords, .ads] {
            let rows = try await list(resource, filters: [Self.filter("campaignId", .int(id))])
            if resource != .adgroups {
                let groups = Set(tree["adgroups"]!.adsArray!.compactMap { $0[ads: "id"].adsInt })
                guard rows.allSatisfy({ groups.contains($0[ads: "adGroupId"].adsInt ?? -1) }) else {
                    throw Self.blocked("Inconsistent group membership. Read the campaign again.")
                }
            }
            tree[resource.rawValue] = .array(rows)
        }
        return tree
    }

    func defaultCreative(_ row: JSONValue) -> Bool {
        row[ads: "creativeType"] == "DEFAULT_PRODUCT_PAGE"
            && row[ads: "destination"][ads: "destinationType"] == "APP_STORE_PRODUCT_PAGE"
            && row[ads: "destination"][ads: "parameters"][ads: "adamId"] == .string(scope.market.appID)
            && row[ads: "destination"][ads: "parameters"][ads: "productPageId"] == .null
    }

    static func pageUUID(_ value: JSONValue) -> String? {
        value.adsString.flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
    }

    func customID(_ row: JSONValue) -> String? {
        let dest = row[ads: "destination"]
        guard row[ads: "creativeType"] == "CUSTOM_PRODUCT_PAGE", dest[ads: "destinationType"] == "APP_STORE_PRODUCT_PAGE",
              dest[ads: "parameters"][ads: "adamId"] == .string(scope.market.appID) else { return nil }
        return Self.pageUUID(dest[ads: "parameters"][ads: "productPageId"])
    }

    /// Only canonicalize the typed destination UUID for comparison. Preserve the response for evidence.
    func comparableCreative(_ row: JSONValue) -> JSONValue {
        guard let page = customID(row), var fields = row.adsObject,
              var destination = fields["destination"]?.adsObject,
              var parameters = destination["parameters"]?.adsObject else { return row }
        parameters["productPageId"] = .string(page)
        destination["parameters"] = .object(parameters)
        fields["destination"] = .object(destination)
        return .object(fields)
    }

    // Apple filters review records by app. Narrow again locally before returning any reason.
    private func creativeReview(_ id: Int) async throws -> AdsFields {
        let creative = try await get(.creatives, id: id)
        let page = customID(creative)
        guard defaultCreative(creative) || page != nil, let app = Int(scope.market.appID) else {
            throw Self.blocked("Choose a product page creative for the selected app.")
        }
        let rows = try await pages("rejection-reasons/apps", body: ["filters": [Self.filter("adamId", .int(app))]])
        var seen = Set<Int>()
        var matches: [JSONValue] = []
        for row in rows {
            guard row[ads: "adamId"] == .int(app), let record = row[ads: "id"].adsInt, record > 0,
                  seen.insert(record).inserted, [.null, .int(scope.account)].contains(row[ads: "adAccountId"]) else {
                throw Self.blocked("Unrelated or duplicate creative review record.")
            }
            guard row[ads: "creativeId"] == .int(id),
                  row[ads: "productPageId"] == .null || (page != nil && Self.pageUUID(row[ads: "productPageId"]) == page),
                  [.null, "APPSTORE"].contains(row[ads: "supplySource"]),
                  [.null, "APPSTORE_SEARCH_RESULTS"].contains(row[ads: "supplyPlacement"]),
                  [.null, .string(scope.market.country)].contains(row[ads: "countryOrRegion"]) else { continue }
            var reason: AdsFields = ["id": .int(record), "countryOrRegion": row[ads: "countryOrRegion"],
                                     "supplyPlacement": row[ads: "supplyPlacement"]]
            if let language = row[ads: "languageCode"].adsString,
               language.wholeMatch(of: /[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*/) != nil {
                reason["languageCode"] = .string(language)
            }
            for field in ["reasonCode", "reasonLevel", "reasonType"] {
                if let code = row[ads: field].adsString, code.wholeMatch(of: /[A-Z][A-Z0-9_.]{0,63}/) != nil {
                    reason[field] = .string(code)
                }
            }
            matches.append(.object(reason))
        }
        return ["creative": creative, "matchingRejections": .array(matches),
                "coverage": "Review records linked to this creative in this market and placement or with unspecified scope. An empty list proves neither eligibility nor ad creation."]
    }

    package func inventory(campaignID: Int?, creativeID: Int?) async throws -> AdsFields {
        var data = header
        if let creativeID {
            data.merge(try await creativeReview(creativeID)) { _, new in new }
        } else if let campaignID {
            data.merge(try await tree(campaignID, single: false)) { _, new in new }
            data["defaultAdNotice"] = .string(Self.defaultAdNotice)
        } else {
            data.merge(try await eligibility()) { _, new in new }
            let rows = try await list(.campaigns, filters: [Self.filter("promotedObjectId", .string(scope.market.appID))])
            data["campaigns"] = .array(rows.filter { inMarket($0, single: false) })
            let creatives = try await list(.creatives, filters: [Self.filter("creativeType", "DEFAULT_PRODUCT_PAGE")])
            data["defaultCreatives"] = .array(creatives.filter(defaultCreative))
        }
        data["observedAt"] = .string(ISO8601DateFormatter().string(from: api.http.now()))
        return data
    }
}
