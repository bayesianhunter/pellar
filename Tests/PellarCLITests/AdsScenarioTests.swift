import CryptoKit
import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing
@testable import PellarCLI

private actor AdsServer {
    enum Fault { case uppercasePage, parentDrift, rejectedAfterWrite, pendingAfterWrite, swapCreatives, partialAd,
                 wrongPage, noAssets, adReadback, timeout, readback, wrongMarket, pagination, mixedCurrency, duplicate, wrongParent, empty,
                 tabletEligibleAfterWrite, signIn, throttled, throttledReset, refused, reuse, noMetrics, inactiveReport, missingRows, nullRows, wrongReportID }
    var fault: Fault?
    var roles = ["API Account Manager"]
    var writes: [String] = []
    var requests: [String] = []
    var objects: [String: [AdsFields]] = [:]
    var device: JSONValue = "IPHONE"
    var assetKey = "iphone_6_5"
    func tablet(_ key: String) { device = "IPAD"; assetKey = key }
    /// Device classes Apple lists as eligible, when they differ from the single class with assets.
    var eligible: [JSONValue]?
    var tabletAssets = false
    /// Nil omits the field from the Ads product page.
    var deepLink: JSONValue?
    func setEligible(_ devices: [JSONValue]) { eligible = devices }
    func addTabletAssets() { tabletAssets = true }
    func setDeepLink(_ link: JSONValue?) { deepLink = link }
    /// Once armed, this one path answers 429 after the next PUT until it is cleared.
    var limited: String?
    var limitActive = false
    func limitAfterWrite(_ path: String?) { limited = path; limitActive = false }
    func limit(_ path: String?) { limited = path; limitActive = path != nil }
    /// Runs once around the next request for this path: before Apple handles it, or before its response arrives.
    typealias Interruption = @Sendable () async throws -> Void
    var interruption: (path: String, answered: Bool, action: Interruption)?
    func interrupt(_ path: String, answered: Bool = false, _ action: @escaping Interruption) { interruption = (path, answered, action) }
    func interruption(_ request: URLRequest, answered: Bool) -> Interruption? {
        guard let next = interruption, next.answered == answered, request.url?.path == "/v1/" + next.path,
              request.httpMethod != "PUT" else { return nil }
        interruption = nil
        return next.action
    }
    var laterInterruption: (path: String, action: Interruption)?
    func interruptAfterWrite(_ path: String, _ action: @escaping Interruption) { laterInterruption = (path, action) }
    /// Statuses of the ad group rows that the next listings return together for the same ID.
    var listed: [JSONValue]?
    func list(_ statuses: [JSONValue]?) { listed = statuses }
    /// Fields that replace those of an ad group answer, by request: PUT, POST, GET or LIST. Null stands for a missing field.
    var rewrites: [String: AdsFields] = [:]
    func rewrite(_ request: String, _ fields: AdsFields?) { rewrites[request] = fields }
    func answer(_ request: String, _ resource: String, _ row: AdsFields) -> JSONValue {
        .object(resource == "adgroups" ? row.merging(rewrites[request] ?? [:]) { _, new in new } : row)
    }
    var reads = 0
    let country: JSONValue
    let locale: JSONValue
    init(country: String, locale: String) {
        self.country = .string(country)
        self.locale = .string(locale)
    }
    var jump: (path: String, clock: AdsClock, to: String)?
    func jump(at path: String, _ clock: AdsClock, to time: String) { jump = (path, clock, time) }
    let ids = ["campaigns": 11, "adgroups": 22, "keywords": 33, "creatives": 44, "ads": 55]

    func fail(_ fault: Fault?) { self.fault = fault }
    func role(_ role: String) { roles = [role] }
    func set(_ resource: String, _ key: String, _ value: JSONValue) { objects[resource]?[0][key] = value }
    func setPeerStatus(_ status: JSONValue) { objects["adgroups"]?[1]["status"] = status }
    func shareCreativeWithPeer() { objects["ads"]?[1]["creativeId"] = 44 }
    func restoreCreatives() {
        objects["ads"]?[0]["creativeId"] = 44
        objects["ads"]?[1]["creativeId"] = 45
    }
    func row(_ resource: String) -> AdsFields { objects[resource]?.first ?? [:] }
    func addPausedGroup() {
        let peer: AdsFields = ["id": 23, "name": "Extra group", "status": "PAUSED"]
        objects["adgroups"]!.append(row("adgroups").merging(peer) { _, new in new })
    }
    func addCustomPeer(groupStatus: JSONValue = "ENABLED", reasons: JSONValue = ["PAUSED_BY_USER"]) {
        var group = row("adgroups")
        group["id"] = 23
        group["name"] = "Extra group"
        group["status"] = groupStatus
        objects["adgroups"]!.append(group)
        var creative = row("creatives")
        creative["id"] = 45
        creative["name"] = "Other destination"
        creative["creativeType"] = "CUSTOM_PRODUCT_PAGE"
        creative["destination"] = ["destinationType": "APP_STORE_PRODUCT_PAGE",
                                   "parameters": ["adamId": "88", "productPageId": .string(CPPWire.uuid)]]
        objects["creatives"]!.append(creative)
        var ad = row("ads")
        ad["id"] = 56
        ad["adGroupId"] = 23
        ad["creativeId"] = 45
        ad["status"] = "ENABLED"
        ad["systemStatusReasons"] = reasons
        objects["ads"]!.append(ad)
    }
    /// Apple returns the same reasons in a different order on each read.
    func reasons() -> JSONValue {
        reads += 1
        return reads % 2 == 0 ? ["TAX_VERIFICATION_PENDING", "ORG_NO_PAYMENT_METHOD_ON_FILE"]
            : ["ORG_NO_PAYMENT_METHOD_ON_FILE", "TAX_VERIFICATION_PENDING"]
    }

    func fetch(_ request: URLRequest) throws -> ASCResponse {
        let url = try #require(request.url)
        requests.append("\(request.httpMethod ?? "GET") \(url.path)")
        func respond(_ json: JSONValue) throws -> ASCResponse {
            try .init(statusCode: 200, body: CanonicalJSON.data(for: json))
        }
        if url.host == "appleid.apple.com" {
            #expect(url.path == "/auth/oauth2/token")
            if fault == .signIn { return .init(statusCode: 429, headers: ["Retry-After": "7"], body: Data()) }
            return try respond(["access_token": "SyntheticBearer", "token_type": "Bearer"])
        }
        #expect(url.host == "api.ads.apple.com" && url.scheme == "https")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer SyntheticBearer")
        if url.path == "/v1/acls" {
            #expect(request.value(forHTTPHeaderField: "X-AP-Context") == nil)
            return try respond(["result": ["acls": [["adAccount": ["id": 77], "roles": .array(roles.map(JSONValue.string))]]]])
        }
        #expect(request.value(forHTTPHeaderField: "X-AP-Context") == "adAccountId=77")
        let method = request.httpMethod
        let path = String(url.path.dropFirst(4))
        let resource = String(try #require(path.split(separator: "/").first))
        let body = try request.httpBody.map(CanonicalJSON.value(from:)) ?? .null
        if limitActive, path == limited {
            return try .init(statusCode: 429, headers: ["Retry-After": "7"],
                             body: CanonicalJSON.data(for: ["error": ["code": "RATE_LIMIT_EXCEEDED", "message": "slow down"]] as JSONValue))
        }
        if path == "ad-accounts/77" {
            #expect(method == "GET")
            return try respond(["result": ["id": 77, "orgId": 8, "timezone": "Asia/Tokyo", "currency": "USD",
                "paymentModel": "PAYG", "productFeatures": ["APPSTORE_APP_MANUAL"], "systemStatusReasons": reasons(),
                "delegations": [["resourceType": "CONTENT_PROVIDER", "resourceId": "61"]]]])
        }
        if path == "product-pages/" + CPPWire.uuid {
            #expect(method == "GET")
            var detail: AdsFields = ["id": fault == .wrongPage ? "other" : .string(CPPWire.uuid),
                                     "adamId": 88, "state": "VISIBLE", "name": "Fast notes"]
            detail["deepLink"] = deepLink
            return try respond(["result": .object(detail)])
        }
        if path == "apps/88" {
            if let jump, jump.path == path { jump.clock.set(jump.to) }
            return try respond(["result": ["id": "88", "appName": "Example", "availableStorefronts": [country]]])
        }
        if path.hasSuffix("/query"), fault == .throttled || fault == .throttledReset {
            let headers = fault == .throttled ? ["Retry-After": "7", "RateLimit-Reset": "30"] : ["RateLimit-Reset": "30"]
            return try .init(statusCode: 429, headers: headers, body: CanonicalJSON.data(for: ["error": ["code": "RATE_LIMIT_EXCEEDED", "message": "slow down"]] as JSONValue))
        }
        if path.hasSuffix("/query") {
            #expect(method == "POST")
            let offset = try #require(body[ads: "pagination"][ads: "offset"].adsInt)
            let filters = try #require(body[ads: "filters"].adsArray)
            let report = resource == "reports" || resource == "insights"
            let items: [JSONValue]
            if report {
                #expect(body[ads: "pagination"][ads: "fetchTotalCount"] == .null)
                items = try reports(path, body, filters)
                if path == "reports/apps/searchterms/query" {
                    if fault == .inactiveReport || fault == .missingRows {
                        return try respond(["result": .object([:]), "pagination": [
                            "totalCount": fault == .missingRows ? 1 : 0, "offset": 0, "pageSize": 0]])
                    }
                    if fault == .nullRows {
                        return try respond(["result": ["rows": .null], "pagination": ["totalCount": 0, "offset": 0, "pageSize": 0]])
                    }
                }
            } else if path == "product-pages/locale-details/query" {
                #expect(filters == [["field": "productPageId", "operator": "EQUALS", "value": .string(CPPWire.uuid)]])
                let assets: JSONValue = fault == .noAssets ? [] : [["assetId": "hero"], ["assetId": "details"]]
                var byDevice: AdsFields = [assetKey: ["assets": assets]]
                if tabletAssets { byDevice["ipadPro"] = ["assets": assets] }
                items = [["productPageId": .string(CPPWire.uuid), "adamId": 88,
                          "deviceClasses": tabletAssets ? ["IPHONE", "IPAD"] : [device],
                          "languageCode": locale, "promotionalText": "Quick capture", "assetsByDevice": .object(byDevice)]]
            } else if path == "eligibilities/apps/query" {
                #expect(filters == [["field": "adamId", "operator": "EQUALS", "value": 88]])
                items = (eligible ?? [device]).map {
                    ["adamId": 88, "supplyPlacement": "APPSTORE_SEARCH_RESULTS", "supplySource": "APPSTORE",
                     "countryOrRegion": country, "state": "ELIGIBLE", "deviceClass": $0]
                }
            } else if path == "rejection-reasons/apps/query" {
                #expect(filters == [["field": "adamId", "operator": "EQUALS", "value": 88]])
                if fault == .uppercasePage {
                    items = [
                        ["id": 81, "adamId": 88, "creativeId": 44, "productPageId": .string(CPPWire.uuid.uppercased()),
                         "languageCode": "zh-Hant", "reasonLevel": "CUSTOM_PRODUCT_PAGE_LOCALE"],
                        ["id": 82, "adamId": 88, "creativeId": 44, "productPageId": .string(CPPWire.uuid), "languageCode": "en-GB"],
                        ["id": 83, "adamId": 88, "creativeId": 44, "productPageId": "00000000-1234-4abc-a001-123456789abc"],
                        ["id": 84, "adamId": 88, "creativeId": 44, "productPageId": "invalid"]
                    ]
                } else {
                    items = fault == .empty ? [] : [
                        ["id": 1, "adamId": 88, "creativeId": 44, "countryOrRegion": "CA"],
                        ["id": 2, "adamId": 88, "creativeId": 45, "countryOrRegion": "US"],
                        ["id": 3, "adamId": 88, "creativeId": 44, "supplyPlacement": "APPSTORE_TODAY_TAB"],
                        ["id": 4, "adamId": fault == .wrongParent ? 99 : 88, "creativeId": 44,
                         "countryOrRegion": "US", "reasonCode": "APP_NOT_ELIGIBLE", "comment": "private comment"],
                        ["id": 5, "adamId": 88, "creativeId": 44, "reasonType": "private prose"],
                    ]
                }
            } else {
                #expect(body[ads: "pagination"][ads: "fetchTotalCount"] == true)
                let all = (objects[resource] ?? []).map { fields in
                    var row = fields.filter { !["destination", "bidStrategy"].contains($0.key) }
                    if resource == "ads", fault == .partialAd { row["systemStatusReasons"] = nil }
                    row["systemStatusLimitingReasons"] = reasons()
                    return answer("LIST", resource, row)
                }
                let matches = all.filter { item in filters.allSatisfy { item[ads: $0[ads: "field"].adsString!] == $0[ads: "value"] } }
                items = fault == .duplicate ? matches + matches : matches
            }
            if resource == "adgroups", let listed {
                let rows = listed.map { JSONValue.object(self.row("adgroups").merging(["status": $0]) { _, new in new }) }
                return try respond(["result": .array(rows), "pagination": ["totalCount": .int(rows.count), "offset": 0, "pageSize": .int(rows.count)]])
            }
            let page = Array(items.dropFirst(offset).prefix(1))
            let result: JSONValue = report ? ["rows": .array(page)] : .array(page)
            return try respond(["result": result, "pagination": ["totalCount": .int(items.count),
                "offset": .int(fault == .pagination ? offset + 1 : offset), "pageSize": .int(page.count)]])
        }
        let id = try #require(ids[resource])
        if method == "GET" {
            let selected = try #require(path.split(separator: "/").last.flatMap { Int($0) })
            #expect(path == "\(resource)/\(selected)")
            if fault == .readback || (fault == .adReadback && resource == "ads"), writes.last == "POST " + resource { throw URLError(.timedOut) }
            var row = try #require(objects[resource]?.first { $0["id"] == .int(selected) })
            if var targeting = row["targeting"]?.adsObject {
                targeting["supplySource"] = nil
                row["targeting"] = .object(targeting)
            }
            if fault == .wrongMarket { row["promotedObjectId"] = "99" }
            row["systemStatusLimitingReasons"] = reasons()
            return try respond(["result": answer("GET", resource, row)])
        }
        writes.append("\(method ?? "") \(path)")
        if fault == .refused {
            let error: JSONValue = ["code": "VALIDATION_ERROR", "message": "private response", "details": [
                ["code": "INVALID_FIELD", "message": "private message", "info": ["field": "status", "value": "private value"]],
                ["code": "INVALID_REFERENCE", "info": ["field": "private field"]],
                ["code": "private text", "info": ["field": "name"]]
            ]]
            return try .init(statusCode: 400, body: CanonicalJSON.data(for: ["error": error] as JSONValue))
        }
        let payload = try #require(body.adsObject)
        var row = self.row(resource)
        if method == "POST", fault == .reuse {
            row.merge(payload) { _, new in new }
            return try respond(["result": .object(row)])
        }
        if method == "POST" {
            #expect(path == resource)
            #expect(row.isEmpty)
            #expect(resource == "creatives" || payload["status"] == "PAUSED")
            row = ["id": .int(id), "adAccountId": 77, "deleted": false, "systemStatus": "NOT_RUNNING"]
            if ["adgroups", "ads", "keywords"].contains(resource) { row["campaignId"] = 11 }
            if resource == "ads" { row["systemStatusReasons"] = ["PAUSED_BY_USER"] }
            if resource == "creatives" {
                row["systemStatus"] = "VALID"
                row["eligibility"] = ["status": "ELIGIBLE", "allowedGroups": [
                    ["supplyPlacement": ["APPSTORE_SEARCH_RESULTS"], "countryOrRegion": [country]]
                ]]
            }
            if resource == "adgroups" { #expect(payload["automatedKeywordsOptIn"] == false) }
        } else {
            #expect(method == "PUT" && path == "\(resource)/\(id)")
            #expect(payload.count == 1)
            #expect(["status", "dailyBudget", "bid", "bidStrategy"].contains(payload.keys.first!))
        }
        row.merge(payload) { _, new in new }
        if resource == "campaigns", payload["dailyBudget"]?[ads: "value"][ads: "amount"] == "10" {
            row["dailyBudget"] = ["value": ["amount": "10.00", "currency": "USD"]]
        }
        if resource == "creatives", fault == .uppercasePage {
            row["destination"] = ["destinationType": "APP_STORE_PRODUCT_PAGE",
                                  "parameters": ["adamId": "88", "productPageId": .string(CPPWire.uuid.uppercased())]]
        }
        objects[resource] = [row] + Array((objects[resource] ?? []).dropFirst())
        if method == "PUT", fault == .parentDrift {
            objects["campaigns"]?[0]["status"] = "ENABLED"
            objects["adgroups"]?[0]["status"] = "ENABLED"
        }
        if method == "PUT" {
            limitActive = limited != nil
            if let next = laterInterruption { interrupt(next.path, next.action) }
        }
        if method == "PUT", fault == .tabletEligibleAfterWrite { eligible = ["IPHONE", "IPAD"] }
        if method == "PUT", fault == .rejectedAfterWrite {
            objects["ads"]?[0]["systemStatusReasons"] = ["AD_APPROVAL_REJECTED"]
        }
        if method == "PUT", fault == .pendingAfterWrite {
            objects["creatives"]?[0]["systemStatus"] = "PENDING"
        }
        if method == "PUT", fault == .swapCreatives {
            objects["ads"]?[0]["creativeId"] = 45
            objects["ads"]?[1]["creativeId"] = 44
        }
        if fault == .timeout { throw URLError(.timedOut) }
        if fault == .wrongParent {
            switch resource {
            case "campaigns": row["promotedObjectId"] = "99"
            case "adgroups": row["campaignId"] = 700
            default: row["adGroupId"] = 700
            }
        }
        return try respond(["result": answer(method ?? "", resource, row)])
    }

    func reports(_ path: String, _ body: JSONValue, _ filters: [JSONValue]) throws -> [JSONValue] {
        let time = body[ads: "timeRange"]
        let currency: JSONValue = fault == .mixedCurrency ? "EUR" : "USD"
        let metrics: JSONValue = fault == .inactiveReport
            ? ["localSpend": ["amount": "0", "currency": currency], "tapInstalls": 0]
            : ["localSpend": ["amount": "4.20", "currency": currency], "impressions": 500,
               "taps": 14, "tapInstalls": 3, "totalInstalls": 4, "viewInstalls": 1]
        if path == "insights/apps/searchterm-low-volume/query" {
            #expect(time[ads: "granularity"] == "WEEKLY_SUN_SAT")
            #expect(filters.map { $0[ads: "value"] } == ["88", "US"])
            return [["adAccountId": "77", "promotedObjectId": "88", "week": "2026-12-06", "countryOrRegion": "US",
                     "searchTerm": "rare query", "localSpend": ["amount": "0.04", "currency": "USD"], "impressions": 5]]
        }
        if path == "reports/apps/campaigns/query" {
            #expect(filters == [["field": "id", "operator": "EQUALS", "value": "11"]])
        } else {
            #expect(filters == [["field": "campaignId", "operator": "EQUALS", "value": "11"]])
        }
        if ["reports/apps/searchterms/query", "reports/apps/ads/query"].contains(path) {
            #expect(body[ads: "options"] == .null)
        } else {
            #expect(body[ads: "options"] == ["includeRows": ["EMPTY_METRICS"]])
        }
        #expect(time[ads: "timeZone"] == "ORTZ" && time[ads: "granularity"] == (time[ads: "start"] == time[ads: "end"] ? .null : "DAILY"))
        if fault == .empty { return [] }
        let keyword: JSONValue = ["campaignId": 11, "adAccountId": 77, "adGroupId": 22, "id": 33, "text": "notes", "matchType": "BROAD"]
        switch path {
        case "reports/apps/ads/query":
            let creative: JSONValue = ["id": 44, "creativeType": "CUSTOM_PRODUCT_PAGE",
                                       "destination": ["parameters": ["productPageId": .string(CPPWire.uuid)]]]
            return [["metadata": ["adAccountId": 77, "campaignId": 11, "adGroupId": 22, "id": 55, "creative": creative],
                     "totalMetrics": metrics]]
        case "reports/apps/campaigns/query":
            let meta: JSONValue = ["adAccountId": 77, "id": fault == .wrongReportID ? 12 : 11,
                                   "promotedObjectId": "88", "promotedObjectType": "APPSTORE_APP"]
            return [["metadata": meta, "totalMetrics": metrics]]
        case "reports/apps/keywords/query": return [fault == .noMetrics ? ["metadata": keyword] : ["metadata": keyword, "totalMetrics": metrics]]
        case "reports/apps/searchterms/query":
            return [["metadata": ["adAccountId": 77, "campaignId": 11, "adGroupId": 22, "searchTermSource": "AUTO"],
                     "totalMetrics": ["localSpend": ["amount": "0.00", "currency": "USD"], "taps": 0]],
                    ["metadata": ["adAccountId": 77, "campaignId": 11, "adGroupId": 22, "keyword": keyword,
                                  "searchTermText": "quick notes", "searchTermSource": "TARGETED"], "totalMetrics": metrics]]
        default: throw URLError(.unsupportedURL)
        }
    }
}

private final class AdsClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = GrantWindow.timestamp("2026-12-15T00:00:00Z")!
    func now() -> Date { lock.withLock { date } }
    func set(_ raw: String) { lock.withLock { date = GrantWindow.timestamp(raw)! } }
}

private final class AdsFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Envelope.ErrorPayload?
    var last: Envelope.ErrorPayload? { lock.withLock { error } }
    func record(_ value: Envelope.ErrorPayload?) { lock.withLock { error = value } }
}

enum AdsJournalFailure: CaseIterable { case once, landed, always }

/// Fails journal writes once armed, before or after they land.
private final class AdsJournalFiles: ReleaseJournalFileSystem, @unchecked Sendable {
    private let files = LocalReleaseJournalFileSystem(maximumReadBytes: 1024 * 1024, requiresPrivateOwnership: true)
    private let lock = NSLock()
    private var failure: AdsJournalFailure?
    private var unreadable = false
    func fail(_ next: AdsJournalFailure?) { lock.withLock { failure = next } }
    func failReads(_ fail: Bool) { lock.withLock { unreadable = fail } }
    func readIfPresent(at url: URL) throws -> Data? {
        if lock.withLock({ unreadable }) { throw ReleaseJournalError(issues: ["synthetic read failure"]) }
        return try files.readIfPresent(at: url)
    }
    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        let next = lock.withLock {
            defer { if failure != .always { failure = nil } }
            return failure
        }
        if next == nil || next == .landed { try files.compareAndSwap(at: url, expected: expected, replacement: replacement) }
        if next != nil { throw ReleaseJournalError(issues: ["synthetic write failure"]) }
    }
}

private struct AdsHarness {
    let failure = AdsFailure()
    let files = AdsJournalFiles()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let server: AdsServer
    let clock = AdsClock()
    let selection: [String]
    let campaign = ["--campaign", "11"]
    var group: [String] { campaign + ["--group", "22"] }
    var keyword: [String] { group + ["--keyword", "33"] }
    var ad: [String] { group + ["--ad", "55"] }
    let schedule = ["--start", "2026-12-01T00:00:00.000", "--end", "2027-01-01T00:00:00.000"]
    var create: [String] { ["create-campaign", "--name", "Search", "--amount", "10"] + schedule }
    let dates = ["--start", "2026-12-01", "--end", "2026-12-14"]
    func file() -> String { root.appendingPathComponent(UUID().uuidString).path }

    init(country: String = "us", locale: String = "en-US") throws {
        selection = ["--ad-account", "77", "--app", "88", "--country", country]
        server = AdsServer(country: country.uppercased(), locale: locale)
        try SecureLocalFile.writePrivate(Data(P256.Signing.PrivateKey().pemRepresentation.utf8), to: root.appendingPathComponent("private-key.pem").path)
        let ids = "clientId SEARCHADS.test-client teamId SEARCHADS.test-team keyId fixture"
        try SecureLocalFile.writePrivate(Data(ids.utf8), to: root.appendingPathComponent("identifiers.txt").path)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func run(_ args: [String], exit: Int32 = 0) async throws -> JSONValue {
        let out = OutputLines(), err = OutputLines()
        let http = StoreResearchHTTP(fetch: { request in
            try await server.interruption(request, answered: false)?()
            let response = try await server.fetch(request)
            try await server.interruption(request, answered: true)?()
            return response
        }, now: { [clock] in clock.now() })
        let credentials = ["status", "cancel"].contains(args[0]) ? [] : ["--ads-directory", root.path]
        let result = await ASCOverrides.$environment.withValue(["HOME": root.path, "ASC_KEY_KIND": "individual", "ASC_KEY_ID": "SYNTHKEY01"]) {
            await StoreResearchOverrides.$http.withValue(http) {
                await StoreResearchOverrides.$adsJournalFiles.withValue(files) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                        arguments: ["ads"] + args + credentials + ["--json", "--non-interactive"],
                        channels: .init(out: { out.append($0) }, err: { err.append($0) }))
                }
            }
        }
        let envelope = try out.envelope()
        failure.record(envelope.error)
        #expect(envelope.command == "pellar ads " + args[0])
        for secret in ["SyntheticBearer", "SEARCHADS.test-", "PRIVATE KEY"] { #expect(!(out.text + err.text).contains(secret)) }
        try #require(result == exit, "unexpected exit \(result) for \(args[0]) \(String(describing: envelope.error))")
        return envelope.data ?? .null
    }

    @discardableResult
    func plan(_ action: [String], currency: String = "USD", exit: Int32 = 0) async throws -> JSONValue {
        try await run(["plan", "--action"] + action + selection + ["--currency", currency, "--output", file()], exit: exit)
    }

    func grant(_ preview: JSONValue, replace: AdsFields = [:]) throws -> [String] {
        var grant = try #require(preview[ads: "authorizationTemplate"].adsObject)
        grant["authority"] = preview[ads: "plan"][ads: "draft"][ads: "authority"]
        grant["confirmationText"] = "Approve this exact simulated effect"
        grant["authorizedAt"] = "2026-12-15T00:00:00Z"
        grant["expiresAt"] = "2026-12-15T00:15:00Z"
        grant.merge(replace) { _, new in new }
        let path = file()
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: grant), to: path)
        return ["apply", "--plan", try #require(preview[ads: "planPath"].adsString), "--authorization", path]
    }

    @discardableResult
    func complete(_ action: [String], _ authority: String = "create_inactive") async throws -> JSONValue {
        let preview = try await plan(action)
        #expect(preview[ads: "plan"][ads: "draft"][ads: "authority"] == .string(authority))
        let args = try grant(preview)
        let done = try await run(args)
        #expect(done[ads: "status"] == "complete")
        #expect(done[ads: "authorizationTemplate"] == .null)
        #expect(try await run(args) == done)
        return done
    }

    /// An ad group switch whose response was lost, before any readback. The server already shows it enabled.
    func lostSwitch(peer: Bool = false) async throws -> (reconcile: [String], status: [String]) {
        try await pausedAd(page: [])
        if peer { await server.addPausedGroup() }
        let args = try grant(await plan(["enable"] + group))
        await server.fail(.timeout)
        try await run(args, exit: 66)
        await server.fail(nil)
        return (["reconcile", "--plan", args[2]], ["status", "--plan", args[2]])
    }

    func journal(_ run: (reconcile: [String], status: [String])) throws -> (AdsPlan, AdsJournalStore) {
        (try AdsPlan.read(AdsPlan.self, path: run.status[2]), AdsJournalStore(url: URL(fileURLWithPath: run.status[2] + ".jsonl")))
    }

    /// Repeats the last event until unchanged reads are no longer recorded.
    func padJournal(_ run: (reconcile: [String], status: [String])) throws {
        let (plan, store) = try journal(run)
        var journal = try store.load(plan: plan)
        let event = try #require(journal.events.last)
        while journal.events.count < 100 {
            journal = try store.append(plan: plan, expectedHead: journal.head, at: clock.now(), kind: .unknown,
                                       attemptID: event.attemptID, evidence: event.evidence)
        }
    }

    func expectOneSwitch(_ path: String = "adgroups/22") async {
        #expect(await server.writes.filter { $0.hasPrefix("PUT ") } == ["PUT " + path])
    }

    /// Every way to look at an unresolved run repeats Apple's last state and the time of that read.
    func expectEnabled(at time: JSONValue, _ commands: (reconcile: [String], status: [String]),
                       incomplete: Bool = false, _ location: SourceLocation = #_sourceLocation) async throws {
        let state = try await run(commands.status)
        #expect(state[ads: "status"] == "unknown", sourceLocation: location)
        #expect(state[ads: "lastObservedState"][ads: "observedStatus"] == "ENABLED", sourceLocation: location)
        #expect(state[ads: "lastObservedState"][ads: "observedAt"] == time, sourceLocation: location)
        #expect(state[ads: "lastObservedState"][ads: "latestReadIncomplete"] == (incomplete ? true : .null), sourceLocation: location)
        #expect(state[ads: "recovery"].adsString?.contains("delivery immediately") == true, sourceLocation: location)
        try await run(["cancel"] + commands.status.dropFirst(), exit: 66)
        #expect(failure.last?.details?[ads: "observedStatus"] == "ENABLED", sourceLocation: location)
        #expect(failure.last?.message.contains("delivery immediately") == true, sourceLocation: location)
        await server.fail(.signIn)
        try await run(commands.reconcile, exit: 79)
        await server.fail(nil)
        expectDeliveryWarning(at: time, location)
    }

    /// The failing command itself must say that the object may already deliver, not only a later status.
    func expectDeliveryWarning(at time: JSONValue? = nil, _ location: SourceLocation = #_sourceLocation) {
        let error = failure.last
        if let time { #expect(error?.details?[ads: "observedAt"] == time, sourceLocation: location) }
        #expect(error?.code == "rate_limited", sourceLocation: location)
        #expect(error?.details?[ads: "observedStatus"] == "ENABLED", sourceLocation: location)
        #expect(error?.details?[ads: "retryAfterSeconds"] == 7, sourceLocation: location)
        #expect(error?.message.contains("delivery immediately") == true, sourceLocation: location)
        #expect(error?.message.contains("Retry after 7s") == true, sourceLocation: location)
        #expect(error?.message.contains("No observation saved") == false, sourceLocation: location)
    }

    func pausedAd(page: [String]) async throws {
        try await complete(["create-creative", "--name", "Capture"] + page)
        try await complete(create)
        try await complete(["create-group", "--name", "Manual", "--amount", "1"] + campaign + schedule)
        try await complete(["create-ad", "--name", "Capture", "--creative", "44"] + group + page)
    }
}

@Suite("Apple Ads paid search through the CLI")
struct AdsScenarioTests {
    @Test("Offline status distinguishes missing, unsafe and invalid plan files without leaking their contents")
    func planFileDiagnostics() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let path = h.file()
        func failure(_ file: String) async throws -> String {
            try await h.run(["status", "--plan", file], exit: 78)
            let error = try #require(h.failure.last)
            #expect(error.code == "configuration_error")
            return error.message
        }
        let missing = try await failure(path)
        #expect(missing.contains("does not exist") && missing.contains(path))
        #expect(missing.contains("--plan") && missing.contains("ads plan") && !missing.contains("schema"))
        #expect(!FileManager.default.fileExists(atPath: path + ".jsonl"))
        let sensitive = try await failure(path + "-eyJtest.payload.signature")
        #expect(sensitive.contains("[redacted]") && !sensitive.contains("eyJtest"))

        try SecureLocalFile.writePrivate(Data(#"{"token":"SyntheticBearer"}"#.utf8), to: path)
        let invalid = try await failure(path)
        #expect(invalid.contains("schema") && invalid.contains("hash"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        let unsafe = try await failure(path)
        #expect(unsafe.contains("0600") && unsafe.contains(path) && !unsafe.contains("schema"))
        let link = h.file()
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        let symlink = try await failure(link)
        #expect(symlink.contains("non-symlink") && symlink.contains(link))
        #expect(await h.server.requests.isEmpty)
    }

    @Test("An unreadable or invalid authorization never suggests replacing the sealed plan")
    func authorizationFileDiagnostics() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let preview = try await h.plan(h.create)
        let count = await h.server.requests.count
        let path = h.file()
        let args = ["apply", "--plan", try #require(preview[ads: "planPath"].adsString), "--authorization", path]
        try await h.run(args, exit: 78)
        let missing = try #require(h.failure.last?.message)
        #expect(missing.contains("--authorization") && missing.contains(path) && !missing.contains("ads plan"))
        try SecureLocalFile.writePrivate(Data("malformed".utf8), to: path)
        try await h.run(args, exit: 78)
        let invalid = try #require(h.failure.last?.message)
        #expect(invalid.contains("authorization contents") && !invalid.contains("malformed"))
        #expect(await h.server.requests.count == count)
        #expect(await h.server.writes.isEmpty)
        #expect(try await h.run(["status", "--plan", args[2]])[ads: "status"] == "awaiting_authorization")
    }

    @Test("A paused group cannot supply or block a campaign's active destination", arguments: [true, false])
    func pausedGroupScope(rejected: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            try await h.pausedAd(page: [])
            await h.server.set("adgroups", "status", "ENABLED")
            await h.server.set("ads", "status", "ENABLED")
            await h.server.addCustomPeer(groupStatus: "PAUSED", reasons: rejected ? ["AD_APPROVAL_REJECTED"] : ["PAUSED_BY_USER"])
            let action = ["enable"] + h.campaign
            try await h.plan(action + ["--page", "page", "--locale", "en-US"], exit: 80)
            let before = try await h.plan(action)
            await h.server.setPeerStatus("ENABLED")
            try await h.run(h.grant(before), exit: 80)
            #expect(await h.server.writes.count == 4)
            await h.server.setPeerStatus("PAUSED")
            let done = try await h.complete(action, "enable_delivery")
            let context = done[ads: "plan"][ads: "draft"][ads: "context"]
            #expect(context[ads: "linkedCreatives"].adsArray?.map { $0[ads: "id"] } == [44])
            #expect(context[ads: "adgroups"].adsArray?.last?[ads: "status"] == "PAUSED")
            #expect(await h.server.writes.filter { $0 == "PUT campaigns/11" }.count == 1)
        }
    }

    @Test("A peer group's destination cannot authorize this ad, group, or keyword")
    func exactAdScope() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            try await h.pausedAd(page: [])
            try await h.complete(["create-keyword", "--text", "notes", "--match", "EXACT", "--amount", "1"] + h.group)
            await h.server.addCustomPeer()
            try await h.plan(["enable"] + h.ad + page, exit: 80)
            try await h.complete(["enable"] + h.ad, "enable_delivery")
            for selection in [h.group, h.keyword] {
                try await h.plan(["enable"] + selection + page, exit: 80)
            }
            try await h.plan(["group-bid", "--amount", "2"] + h.group + page, exit: 80)
            try await h.plan(["keyword-bid", "--amount", "2"] + h.keyword + page, exit: 80)
            #expect(await h.server.writes.count == 6)

            // Both destinations remain present, but their group associations change.
            await h.server.set("adgroups", "status", "ENABLED")
            let preview = try await h.plan(["enable"] + h.campaign + page)
            await h.server.fail(.swapCreatives)
            let done = try await h.run(h.grant(preview))
            #expect(done[ads: "status"] == "unknown")
            #expect(done[ads: "lastEvent"][ads: "evidence"][ads: "issue"] == "delivery_scope_changed")
        }
    }

    @Test("A budget edit cannot move the custom page to another ad group")
    func budgetReadback() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            try await h.pausedAd(page: [])
            await h.server.addCustomPeer()
            for key in ["campaigns", "adgroups", "ads"] { await h.server.set(key, "status", "ENABLED") }
            let page = ["--page", "page", "--locale", "en-US"]
            let args = try h.grant(await h.plan(["budget", "--amount", "15"] + h.campaign + page))
            await h.server.fail(.swapCreatives)
            let done = try await h.run(args)
            let evidence = done[ads: "lastEvent"][ads: "evidence"]
            #expect(done[ads: "status"] == "unknown")
            #expect(evidence[ads: "issue"] == "delivery_scope_changed")
            #expect(evidence[ads: "expectedCreativeID"] == 44)
            #expect(evidence[ads: "observedCreativeID"] == 45)
            #expect(try await h.run(args) == done)
            await h.server.restoreCreatives()
            await h.server.set("campaigns", "dailyBudget", ["value": ["amount": "15.00", "currency": "USD"]])
            #expect(try await h.run(["reconcile", "--plan", args[2]])[ads: "status"] == "complete")
            #expect(await h.server.writes.filter { $0 == "PUT campaigns/11" }.count == 1)
        }
    }

    @Test("Bid readback detects parent activation and never retries a dispatched edit", arguments: [true, false])
    func bidReadback(keyword: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            try await h.pausedAd(page: page)
            try await h.complete(["create-keyword", "--text", "notes", "--match", "EXACT", "--amount", "1"] + h.group)
            for key in ["ads", "keywords"] { await h.server.set(key, "status", "ENABLED") }
            let action = keyword ? ["keyword-bid"] + h.keyword : ["group-bid"] + h.group
            let args = try h.grant(await h.plan(action + ["--amount", "2"] + page))
            await h.server.fail(.parentDrift)
            let done = try await h.run(args)
            let evidence = done[ads: "lastEvent"][ads: "evidence"]
            #expect(done[ads: "status"] == "unknown")
            #expect(evidence[ads: "issue"] == "delivery_scope_changed")
            #expect(evidence[ads: "expectedStatus"] == "PAUSED")
            #expect(evidence[ads: "actualStatus"] == "ENABLED")
            #expect(done[ads: "recovery"].adsString?.contains("immediately") == true)
            let reconcile = ["reconcile", "--plan", args[2]]
            await h.server.set("campaigns", "status", "PAUSED")
            #expect(try await h.run(reconcile)[ads: "status"] == "unknown")
            await h.server.set("adgroups", "status", "PAUSED")
            #expect(try await h.run(reconcile)[ads: "status"] == "complete")
            #expect(await h.server.writes.filter { $0.hasPrefix("PUT ") }.count == 1)
        }
    }

    @Test("Readback detects parent changes and post-dispatch rejections without replay", arguments: [true, false])
    func activationDrift(parents: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            try await h.pausedAd(page: page)
            let args = try h.grant(await h.plan(["enable"] + h.ad + page))
            await h.server.fail(parents ? .parentDrift : .rejectedAfterWrite)
            let done = try await h.run(args)
            let evidence = done[ads: "lastEvent"][ads: "evidence"]
            #expect(done[ads: "status"] == "unknown")
            #expect(evidence[ads: "reason"] == "readback_mismatch")
            #expect(evidence[ads: "issue"] == (parents ? "delivery_scope_changed" : "ad_not_ready"))
            #expect(done[ads: "recovery"].adsString?.contains("immediately") == true)
            let reconcile = ["reconcile", "--plan", args[2]]
            #expect(try await h.run(reconcile) == done)
            await h.server.fail(nil)
            await h.server.set("campaigns", "status", "PAUSED")
            await h.server.set("adgroups", "status", "PAUSED")
            await h.server.set("ads", "systemStatusReasons", ["PAUSED_BY_USER"])
            #expect(try await h.run(reconcile)[ads: "status"] == "complete")
            #expect(await h.server.writes.filter { $0 == "PUT ads/55" }.count == 1)
        }
    }

    @Test("A phone-only CPP cannot serve an iPad target at any delivery level")
    func deviceTargeting() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            try await h.complete(["create-creative", "--name", "Capture"] + page)
            try await h.complete(h.create)
            try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
            let bind = ["create-ad", "--name", "Capture", "--creative", "44"] + h.group + page
            let tablet: JSONValue = ["deviceClass": ["include": ["IPAD"]]]
            let phone: JSONValue = ["deviceClass": ["include": ["IPHONE"]]]
            await h.server.set("adgroups", "targeting", tablet)
            try await h.plan(bind, exit: 80)
            await h.server.set("adgroups", "targeting", phone)
            try await h.complete(bind)
            let enabled = try await h.plan(["enable"] + h.ad + page)
            await h.server.set("adgroups", "targeting", tablet)
            try await h.run(h.grant(enabled), exit: 80)
            try await h.plan(["enable"] + h.ad + page, exit: 80)
            await h.server.set("ads", "status", "ENABLED")
            try await h.plan(["enable"] + h.group + page, exit: 80)
            await h.server.set("adgroups", "status", "ENABLED")
            try await h.plan(["enable"] + h.campaign + page, exit: 80)
            #expect(h.failure.last?.details?[ads: "issue"] == "device_target_mismatch")
            try await h.plan(["budget", "--amount", "12"] + h.campaign + page, exit: 80)
            await h.server.set("adgroups", "targeting", ["deviceClass": ["include": ["IPHONE", "IPAD"]]])
            try await h.plan(["enable"] + h.campaign + page, exit: 80)
            #expect(await h.server.writes.count == 4)
        }
    }

    @Test("Check every affected group sharing a custom creative, excluding paused peers on campaign activation")
    func sharedCreativeTargets() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            try await h.pausedAd(page: page)
            await h.server.set("ads", "status", "ENABLED")
            await h.server.set("adgroups", "status", "ENABLED")
            await h.server.set("adgroups", "targeting", ["deviceClass": ["include": ["IPAD"]]])
            await h.server.addCustomPeer()
            await h.server.shareCreativeWithPeer()
            await h.server.set("adgroups", "targeting", ["deviceClass": ["include": ["IPHONE"]]])
            try await h.plan(["enable"] + h.campaign + page, exit: 80)
            #expect(h.failure.last?.details?[ads: "adGroupID"] == 23)
            await h.server.setPeerStatus("PAUSED")
            try await h.complete(["enable"] + h.campaign + page, "enable_delivery")
        }
    }

    @Test("iPad Pro assets work for inspection, binding and delivery without accepting unrelated keys")
    func tabletAssets() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            for bad in ["ipadPrototype", "iphone_6_5"] {
                await h.server.tablet(bad)
                try await h.run(["inventory"] + h.selection + page, exit: 80)
            }
            await h.server.tablet("ipadPro")
            let inventory = try await h.run(["inventory"] + h.selection + page)
            #expect(inventory[ads: "customPage"][ads: "assetsByDevice"][ads: "ipadPro"] == ["hero", "details"])
            try await h.pausedAd(page: page)
            await h.server.set("adgroups", "targeting", ["deviceClass": ["include": ["IPAD"]]])
            try await h.complete(["enable"] + h.ad + page, "enable_delivery")
        }
    }

    @Test("After enabling, preserve observed delivery and a pending creative until read-only recovery")
    func creativeReadback() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            try await h.pausedAd(page: page)
            for target in [h.ad, h.group] { try await h.complete(["enable"] + target + page, "enable_delivery") }
            let args = try h.grant(await h.plan(["enable"] + h.campaign + page))
            await h.server.fail(.pendingAfterWrite)
            let done = try await h.run(args)
            let evidence = done[ads: "lastEvent"][ads: "evidence"]
            #expect(done[ads: "status"] == "unknown")
            #expect(evidence[ads: "observedStatus"] == "ENABLED")
            #expect(evidence[ads: "issue"] == "creative_not_ready")
            #expect(evidence[ads: "creativeID"] == 44)
            #expect(evidence[ads: "creativeStatus"] == "PENDING")
            #expect(done[ads: "recovery"].adsString?.contains("immediately") == true)
            let reconcile = ["reconcile", "--plan", args[2]]
            #expect(try await h.run(["status", "--plan", args[2]]) == done)
            #expect(try await h.run(reconcile) == done)
            await h.server.set("creatives", "systemStatus", "VALID")
            let eligibility = try #require(await h.server.row("creatives")["eligibility"])
            await h.server.set("creatives", "eligibility", ["status": "INELIGIBLE"])
            let blocked = try await h.run(reconcile)
            #expect(blocked[ads: "lastEvent"][ads: "evidence"][ads: "creativeEligibility"] == "INELIGIBLE")
            #expect(blocked[ads: "recovery"].adsString?.contains("immediately") == true)
            await h.server.set("creatives", "eligibility", eligibility)
            #expect(try await h.run(reconcile)[ads: "status"] == "complete")
            #expect(await h.server.writes.filter { $0 == "PUT campaigns/11" }.count == 1)
        }
    }

    @Test("A read that fails after enabling keeps the confirmed switch and the prompt to check delivery",
          arguments: ["campaigns/11", "adgroups/query", "eligibilities/apps/query", "product-pages/" + CPPWire.uuid,
                      "product-pages/locale-details/query", "creatives/44"])
    func interruptedReadback(path: String) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            try await h.pausedAd(page: page)
            for target in [h.ad, h.group] { try await h.complete(["enable"] + target + page, "enable_delivery") }
            let args = try h.grant(await h.plan(["enable"] + h.campaign + page))
            await h.server.limitAfterWrite(path)
            try await h.run(args, exit: 66)
            #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
            #expect(h.failure.last?.message.contains("delivery immediately") == true)
            func preserved(_ state: JSONValue) {
                let evidence = state[ads: "lastEvent"][ads: "evidence"]
                #expect(state[ads: "status"] == "unknown")
                #expect(evidence[ads: "reason"] == "readback_interrupted")
                #expect(evidence[ads: "observedStatus"] == "ENABLED")
                #expect(evidence[ads: "httpStatus"] == 429)
                #expect(evidence[ads: "retryAfterSeconds"] == 7)
                #expect(state[ads: "recovery"].adsString?.contains("delivery immediately") == true)
                #expect(state[ads: "recovery"].adsString?.contains("ads reconcile") == true)
            }
            let status = ["status", "--plan", args[2]], reconcile = ["reconcile", "--plan", args[2]]
            let first = try await h.run(status)
            preserved(first)
            // Still throttled: the read fails again, but the evidence stays and the journal does not grow.
            try await h.run(reconcile, exit: 79)
            h.expectDeliveryWarning()
            #expect(try await h.run(status) == first)
            await h.server.limitAfterWrite(nil)
            #expect(try await h.run(reconcile)[ads: "status"] == "complete")
            #expect(await h.server.writes.filter { $0 == "PUT campaigns/11" }.count == 1)
        }
    }

    @Test("A switch whose response or process was lost is still reported as enabled", arguments: [false, true])
    func interruptedProcess(responseLost: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.pausedAd(page: [])
        let args = try h.grant(await h.plan(["enable"] + h.campaign))
        let status = ["status", "--plan", args[2]], reconcile = ["reconcile", "--plan", args[2]]
        await h.server.limitAfterWrite("adgroups/query")
        if responseLost { await h.server.fail(.timeout) }
        try await h.run(args, exit: 66)
        await h.server.fail(nil)
        if responseLost {
            // Nothing was observed yet. The first readback sees the switch, then a later check is throttled.
            #expect(try await h.run(status)[ads: "lastEvent"][ads: "evidence"][ads: "observedStatus"] == .null)
            try await h.run(reconcile, exit: 79)
            h.expectDeliveryWarning()
            #expect(try await h.run(status)[ads: "lastEvent"][ads: "evidence"][ads: "reason"] == "readback_interrupted")
        } else {
            // The process stopped right after recording Apple's response.
            let url = URL(fileURLWithPath: args[2] + ".jsonl")
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").dropLast()
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
            #expect(try await h.run(status)[ads: "lastEvent"][ads: "kind"] == "progress")
        }
        var first = try await h.run(status)
        #expect(first[ads: "status"] == "unknown")
        #expect(first[ads: "lastEvent"][ads: "evidence"][ads: "observedStatus"] == "ENABLED")
        #expect(first[ads: "recovery"].adsString?.contains("delivery immediately") == true)
        try await h.run(reconcile, exit: 79)
        h.expectDeliveryWarning()
        if !responseLost {
            first = try await h.run(status)
            #expect(first[ads: "lastEvent"][ads: "evidence"][ads: "reason"] == "readback_interrupted")
        }
        // Even the sign-in before any Ads read can be throttled.
        await h.server.fail(.signIn)
        try await h.run(reconcile, exit: 79)
        h.expectDeliveryWarning()
        await h.server.fail(nil)
        #expect(try await h.run(status) == first)
        await h.server.limitAfterWrite(nil)
        #expect(try await h.run(reconcile)[ads: "status"] == "complete")
        #expect(await h.server.writes.filter { $0 == "PUT campaigns/11" }.count == 1)
    }

    @Test("An enabled object that moved out of the authorized market or parent is reported, not ignored", arguments: [false, true])
    func enabledElsewhere(group: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.pausedAd(page: [])
        let args = try h.grant(await h.plan(["enable"] + (group ? h.group : h.campaign)))
        await h.server.fail(.timeout)
        try await h.run(args, exit: 66)
        await h.server.fail(nil)
        await h.server.set("campaigns", "promotedObjectId", "99")
        let reconcile = ["reconcile", "--plan", args[2]]
        if group {
            // The parent is refused, but the group itself was read as enabled.
            try await h.run(reconcile, exit: 80)
            #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
            #expect(h.failure.last?.message.contains("delivery immediately") == true)
        } else {
            #expect(try await h.run(reconcile)[ads: "lastEvent"][ads: "evidence"][ads: "issue"] == "target_changed")
        }
        let state = try await h.run(["status", "--plan", args[2]])
        #expect(state[ads: "status"] == "unknown")
        #expect(state[ads: "lastEvent"][ads: "evidence"][ads: "observedStatus"] == "ENABLED")
        #expect(state[ads: "recovery"].adsString?.contains("delivery immediately") == true)
        await h.server.set("campaigns", "promotedObjectId", "88")
        #expect(try await h.run(reconcile)[ads: "status"] == "complete")
    }

    @Test("Only one online command works on a run, and a refused one still reports an enabled ad", arguments: [false, true])
    func exclusiveRun(longJournal: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch()
        await h.server.limit("eligibilities/apps/query")
        try await h.run(run.reconcile, exit: 79)
        if longJournal { try h.padJournal(run) }
        await h.server.limit(nil)
        // The first command has read PAUSED. Before it ends, the switch lands and a second command arrives.
        await h.server.set("adgroups", "status", "PAUSED")
        await h.server.interrupt("campaigns/11") {
            await h.server.set("adgroups", "status", "ENABLED")
            let requests = await h.server.requests.count
            try await h.run(run.reconcile, exit: 66)
            #expect(h.failure.last?.message.contains("Another command is using this ads run") == true)
            #expect(h.failure.last?.message.contains("delivery immediately") == true)
            #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
            #expect(await h.server.requests.count == requests)
            #expect(try await h.run(run.status)[ads: "lastObservedState"][ads: "observedStatus"] == "ENABLED")
            h.clock.set("2026-12-15T00:00:05Z")
        }
        let first = try await h.run(run.reconcile)
        #expect(first[ads: "status"] == "unknown")
        #expect(first[ads: "lastObservedState"][ads: "observedStatus"] == "PAUSED")
        #expect(first[ads: "lastObservedState"][ads: "observedAt"] == "2026-12-15T00:00:00Z")
        // The claim ends with the command, also after a failure.
        await h.server.limit("eligibilities/apps/query")
        try await h.run(run.reconcile, exit: 79)
        h.expectDeliveryWarning(at: "2026-12-15T00:00:05Z")
        await h.server.limit(nil)
        try await h.expectEnabled(at: "2026-12-15T00:00:05Z", run)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("No second apply or reconcile starts while a switch is being sent", arguments: [false, true])
    func exclusiveDispatch(pause: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.pausedAd(page: [])
        if pause { await h.server.set("adgroups", "status", "ENABLED") }
        let args = try h.grant(await h.plan([pause ? "pause" : "enable"] + h.group))
        // The parent is the first read by ID after the write.
        await h.server.interruptAfterWrite("adgroups/22") {
            let requests = await h.server.requests.count
            try await h.run(["reconcile", "--plan", args[2]], exit: 66)
            #expect(h.failure.last?.details?[ads: "observedStatus"] == (pause ? "PAUSED" : "ENABLED"))
            #expect(h.failure.last?.message.contains("delivery immediately") == !pause)
            try await h.run(args, exit: 66)
            #expect(h.failure.last?.message.contains("Another command is using this ads run") == true)
            #expect(await h.server.requests.count == requests)
        }
        // Before the intent is recorded, a second grant for the same run cannot start either.
        await h.server.interrupt("ad-accounts/77") {
            try await h.run(args, exit: 66)
            #expect(h.failure.last?.message.contains("sent nothing") == true)
            #expect(h.failure.last?.details?[ads: "observedStatus"] == nil)
        }
        #expect(try await h.run(args)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("A creation in progress is not mistaken for one whose ID was lost")
    func exclusiveCreation() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let args = try h.grant(await h.plan(h.create)), reconcile = ["reconcile", "--plan", args[2]]
        await h.server.interrupt("campaigns") {
            for command in [reconcile, args] {
                try await h.run(command, exit: 66)
                #expect(h.failure.last?.message.contains("Another command is using this ads run") == true)
            }
        }
        #expect(try await h.run(args)[ads: "status"] == "complete")
        #expect(await h.server.writes == ["POST campaigns"])
        // A wrong path leaves no lock behind.
        let missing = h.file()
        try await h.run(["reconcile", "--plan", missing], exit: 78)
        #expect(!FileManager.default.fileExists(atPath: missing + ".jsonl.resume.lock"))
    }

    @Test("An unusable run lock stops the command and still reports an enabled ad")
    func unusableLock() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch()
        await h.server.limit("campaigns/11")
        try await h.run(run.reconcile, exit: 79)
        await h.server.limit(nil)
        let lock = run.status[2] + ".jsonl.resume.lock"
        try FileManager.default.removeItem(atPath: lock)
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
        let requests = await h.server.requests.count
        try await h.run(run.reconcile, exit: 78)
        #expect(h.failure.last?.message.contains(lock) == true)
        #expect(h.failure.last?.message.contains("delivery immediately") == true)
        #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
        #expect(await h.server.requests.count == requests)
        try FileManager.default.removeItem(atPath: lock)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
    }

    enum SecondAnswer: CaseIterable { case campaign, throttledCampaign, throttledGroupPage, invalidGroupPage, keyword, createdAd }

    @Test("An object enabled while its own readback runs is reported from the newest answer", arguments: SecondAnswer.allCases)
    func enabledDuringReadback(_ target: SecondAnswer) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            var action = ["budget", "--amount", "12"] + h.campaign, resource = "campaigns", before = "eligibilities/apps/query"
            if target == .createdAd {
                try await h.complete(["create-creative", "--name", "Capture"] + page)
                try await h.complete(h.create)
                try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
                action = ["create-ad", "--name", "Capture", "--creative", "44"] + h.group + page
                (resource, before) = ("ads", "product-pages/" + CPPWire.uuid)
            } else {
                try await h.pausedAd(page: [])
                await h.server.addPausedGroup()
                if target == .throttledGroupPage || target == .invalidGroupPage {
                    (action, resource) = (["group-bid", "--amount", "2"] + h.group, "adgroups")
                }
                if target == .keyword {
                    try await h.complete(["create-keyword", "--text", "notes", "--match", "EXACT", "--amount", "0.90"] + h.group)
                    (action, resource) = (["keyword-bid", "--amount", "2"] + h.keyword, "keywords")
                }
            }
            let args = try h.grant(await h.plan(action)), writes = await h.server.writes.count
            await h.server.fail(target == .createdAd ? .adReadback : .timeout)
            try await h.run(args, exit: 66)
            await h.server.fail(nil)
            let run = (reconcile: ["reconcile", "--plan", args[2]], status: ["status", "--plan", args[2]])
            await h.server.interrupt(before) { [resource] in
                await h.server.set(resource, "status", "ENABLED")
                h.clock.set("2026-12-15T00:00:05Z")
                if target == .throttledCampaign { await h.server.limit("keywords/query") }
                if target == .keyword { await h.server.set("keywords", "bid", .null) }
                if target == .invalidGroupPage { await h.server.interrupt("adgroups/query") { await h.server.fail(.pagination) } }
                if target == .throttledGroupPage {
                    // The first page holds the group. The second one is throttled.
                    await h.server.interrupt("adgroups/query") {
                        await h.server.interrupt("adgroups/query") { await h.server.limit("adgroups/query") }
                    }
                }
            }
            let throttled = target == .throttledCampaign || target == .throttledGroupPage
            let result = try await h.run(run.reconcile, exit: throttled ? 79 : target == .invalidGroupPage ? 80 : 0)
            if throttled { h.expectDeliveryWarning(at: "2026-12-15T00:00:05Z") }
            else if target == .invalidGroupPage {
                #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
                #expect(h.failure.last?.message.contains("delivery immediately") == true)
            } else {
                // All fields come from the newest answer.
                #expect(result[ads: "lastObservedState"][ads: "observedBid"] == .null)
                #expect(result[ads: "lastEvent"][ads: "evidence"][ads: "observedStatus"] == "ENABLED")
                #expect(result[ads: "lastObservedState"][ads: "lastIssue"] == (target == .createdAd ? "association_changed" : "delivery_scope_changed"))
            }
            await h.server.limit(nil)
            await h.server.fail(nil)
            h.clock.set("2026-12-15T00:00:25Z")
            try await h.expectEnabled(at: "2026-12-15T00:00:05Z", run)
            await h.server.set(resource, "status", "PAUSED")
            if target == .keyword { await h.server.set("keywords", "bid", ["amount": "2", "currency": "USD"]) }
            #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
            #expect(await h.server.writes.count == writes + 1)
        }
    }

    @Test("A later complete read replaces an enabled state, also when the clock went back", arguments: ["2026-12-15T00:01:00Z", "2026-12-14T23:59:00Z"])
    func laterRead(time: String) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch()
        await h.server.limit("campaigns/11")
        try await h.run(run.reconcile, exit: 79)
        h.expectDeliveryWarning(at: "2026-12-15T00:00:00Z")
        await h.server.limit(nil)
        h.clock.set(time)
        await h.server.set("adgroups", "status", "PAUSED")
        let paused = try await h.run(run.reconcile)
        #expect(paused[ads: "lastObservedState"][ads: "observedStatus"] == "PAUSED")
        #expect(paused[ads: "lastObservedState"][ads: "observedAt"] == .string(time))
        await h.server.fail(.signIn)
        try await h.run(run.reconcile, exit: 79)
        #expect(h.failure.last?.details?[ads: "observedStatus"] == "PAUSED")
        #expect(h.failure.last?.message.contains("delivery immediately") == false)
        await h.server.fail(nil)
        await h.server.set("adgroups", "status", "ENABLED")
        await h.server.limit("campaigns/11")
        try await h.run(run.reconcile, exit: 79)
        h.expectDeliveryWarning(at: .string(time))
        await h.expectOneSwitch()
    }

    @Test("A switch that Apple confirms under another parent is recorded and reported", arguments: ["campaigns/11", "adgroups/22", "ads/55"])
    func enabledUnderAnotherParent(path: String) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.pausedAd(page: [])
        let args = try h.grant(await h.plan(["enable"] + (path.hasPrefix("ads/") ? h.ad : path.hasPrefix("adgroups") ? h.group : h.campaign)))
        let run = (reconcile: ["reconcile", "--plan", args[2]], status: ["status", "--plan", args[2]])
        await h.server.fail(.wrongParent)
        try await h.run(args, exit: 66)
        #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
        #expect(h.failure.last?.details?[ads: "issue"] == "target_changed")
        #expect(h.failure.last?.message.contains("delivery immediately") == true)
        await h.server.fail(nil)
        let event = try await h.run(run.status)[ads: "lastEvent"]
        #expect(event[ads: "kind"] == "unknown")
        #expect(event[ads: "evidence"][ads: "issue"] == "target_changed")
        #expect(event[ads: "evidence"][ads: "observedStatus"] == "ENABLED")
        h.clock.set("2026-12-15T00:00:25Z")
        try await h.expectEnabled(at: "2026-12-15T00:00:00Z", run)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch(path)
    }

    @Test("A listing never ends the delivery warning, whatever rows it returns and in which order", arguments: [
        ["ENABLED", "PAUSED"], ["PAUSED", "ENABLED"], ["PAUSED", "PAUSED"], ["PAUSED"]] as [[JSONValue]])
    func contradictoryListing(statuses: [JSONValue]) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch(), duplicate = statuses.count > 1
        await h.server.interrupt("adgroups/query") {
            h.clock.set("2026-12-15T00:00:05Z")
            await h.server.list(statuses)
        }
        let result = try await h.run(run.reconcile, exit: duplicate ? 80 : 0)
        if duplicate {
            #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
            #expect(h.failure.last?.message.contains("delivery immediately") == true)
        } else { #expect(result[ads: "status"] == "unknown") }
        let state = try await h.run(run.status)[ads: "lastObservedState"]
        #expect(state[ads: "lastIssue"] == (duplicate ? "duplicate_id" : "delivery_scope_changed"))
        // The time is that of the answer that said ENABLED.
        try await h.expectEnabled(at: statuses.contains("ENABLED") ? "2026-12-15T00:00:05Z" : "2026-12-15T00:00:00Z", run)
        // A read by ID settles it, in either direction.
        await h.server.list(nil)
        await h.server.set("adgroups", "status", "PAUSED")
        #expect(try await h.run(run.reconcile)[ads: "lastObservedState"][ads: "observedStatus"] == "PAUSED")
        await h.server.set("adgroups", "status", "ENABLED")
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    enum LaterAnswer: CaseIterable { case groupByID, keywordListing, adByID }

    @Test("A later answer without a usable status is an incomplete read, not a delivery change",
          arguments: LaterAnswer.allCases, [.null, "", "UNKNOWN"] as [JSONValue])
    func incompleteLaterAnswer(_ target: LaterAnswer, status: JSONValue) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.pausedAd(page: [])
        var (action, resource, path) = (h.group, "adgroups", "adgroups/22")
        if target == .adByID {
            (action, resource, path) = (h.ad, "ads", "ads/55")
            // A listing without reasons makes the activation check read the ad by ID.
            await h.server.fail(.partialAd)
        } else if target == .keywordListing {
            try await h.complete(["create-keyword", "--text", "notes", "--match", "EXACT", "--amount", "0.90"] + h.group)
            (action, resource, path) = (h.keyword, "keywords", "keywords/33")
        }
        let args = try h.grant(await h.plan(["enable"] + action))
        let run = (reconcile: ["reconcile", "--plan", args[2]], status: ["status", "--plan", args[2]])
        await h.server.limitAfterWrite("eligibilities/apps/query")
        try await h.run(args, exit: 66)
        await h.server.limitAfterWrite(nil)
        h.clock.set("2026-12-15T00:00:05Z")
        await h.server.interrupt(resource + "/query", answered: target != .keywordListing) { [resource] in
            h.clock.set("2026-12-15T00:00:25Z")
            await h.server.set(resource, "status", status)
        }
        let partial = try await h.run(run.reconcile)
        #expect(partial[ads: "status"] == "unknown")
        #expect(partial[ads: "lastEvent"][ads: "evidence"][ads: "issue"] == "incomplete_read")
        #expect(partial[ads: "lastEvent"][ads: "evidence"][ads: "actualStatus"] == .null)
        await h.server.set(resource, "status", "ENABLED")
        let fault = await h.server.fault
        // The listing before a later read by ID still said ENABLED.
        try await h.expectEnabled(at: target == .keywordListing ? "2026-12-15T00:00:05Z" : "2026-12-15T00:00:25Z", run, incomplete: true)
        #expect(h.failure.last?.details?[ads: "latestReadIncomplete"] == true)
        await h.server.fail(fault)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch(path)
    }

    @Test("The ID of a creation survives a failed journal write or is returned for manual verification",
          arguments: [false, true], AdsJournalFailure.allCases)
    func creationID(ad: Bool, failure: AdsJournalFailure) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        if ad {
            try await h.complete(["create-creative", "--name", "Capture"])
            try await h.complete(h.create)
            try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
        }
        let resource = ad ? "ads" : "creatives", id: JSONValue = ad ? "55" : "44"
        let args = try h.grant(await h.plan(ad ? ["create-ad", "--name", "Capture", "--creative", "44"] + h.group
            : ["create-creative", "--name", "Capture"]))
        let run = (reconcile: ["reconcile", "--plan", args[2]], status: ["status", "--plan", args[2]])
        await h.server.interrupt(resource, answered: true) { h.files.fail(failure) }
        if failure == .always {
            try await h.run(args, exit: 66)
            let error = try #require(h.failure.last)
            #expect(error.details?[ads: "returnedID"] == id && error.details?[ads: "reason"] == "resource_id_not_saved")
            #expect(error.message.contains(id.adsString!) && error.message.contains("could not save"))
            #expect(!error.message.contains("Use ads reconcile"))
            h.files.fail(nil)
            // The ID alone proves nothing, and nothing is adopted or sent again.
            let requests = await h.server.requests.count
            #expect(try await h.run(args)[ads: "status"] == "unknown")
            let state = try await h.run(run.reconcile)
            #expect(state[ads: "status"] == "unknown" && state[ads: "resourceID"] == .null)
            #expect(state[ads: "recovery"].adsString?.contains("returnedID") == true)
            #expect(await h.server.requests.count == requests)
        } else {
            let done = try await h.run(args)
            #expect(done[ads: "status"] == "complete" && done[ads: "resourceID"] == id)
            #expect(try h.journal(run).1.load(plan: h.journal(run).0).events.map(\.kind) == [.started, .intent, .progress, .completed])
        }
        #expect(await h.server.writes.filter { $0 == "POST " + resource }.count == 1)
    }

    @Test("A creation that cannot be verified as the new object is shown with its ID by every command, never adopted", arguments: [
        ["campaignId": 700], ["campaignId": 700, "status": "ENABLED"], ["deleted": .null], ["adAccountId": 78],
        ["id": .null, "status": "ENABLED"], ["id": .null]] as [[String: JSONValue]])
    func unverifiedCreation(answer: [String: JSONValue]) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.complete(["create-creative", "--name", "Capture"])
        try await h.complete(h.create)
        let args = try h.grant(await h.plan(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule))
        let run = (reconcile: ["reconcile", "--plan", args[2]], status: ["status", "--plan", args[2]])
        let enabled = answer["status"] != nil, id: JSONValue? = answer["id"] == nil ? "22" : nil
        await h.server.rewrite("POST", answer)
        try await h.run(args, exit: 66)
        let requests = await h.server.requests.count
        func expectReported(_ location: SourceLocation = #_sourceLocation) throws {
            let error = try #require(h.failure.last, sourceLocation: location)
            #expect((error.details?[ads: "returnedID"] ?? .null) == id ?? .null, sourceLocation: location)
            #expect(error.message.contains("ID 22 for this creation, but the run could not verify it") == (id != nil), sourceLocation: location)
            #expect(error.message.contains("delivery immediately") == enabled, sourceLocation: location)
            #expect(!error.message.contains("Use ads reconcile") && !error.message.contains("Reconcile unknown"), sourceLocation: location)
            if id != nil || enabled { #expect(error.details?[ads: "issue"] == "unverified_creation", sourceLocation: location) }
            if enabled { #expect(error.details?[ads: "observedStatus"] == "ENABLED", sourceLocation: location) }
        }
        try expectReported()
        for command in [run.status, run.reconcile] {
            let state = try await h.run(command), recovery = try #require(state[ads: "recovery"].adsString)
            #expect(state[ads: "status"] == "unknown" && state[ads: "resourceID"] == .null && state[ads: "lastObservedState"] == .null)
            #expect(state[ads: "lastEvent"][ads: "evidence"][ads: "returnedID"] == id ?? .null)
            #expect(recovery.contains("returnedID") && recovery.contains("delivery immediately") == enabled)
        }
        try await h.run(["cancel", "--plan", args[2]], exit: 66)
        try expectReported()
        let lock = args[2] + ".jsonl.resume.lock"
        try FileManager.default.removeItem(atPath: lock)
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
        try await h.run(run.reconcile, exit: 78)
        #expect((h.failure.last?.details?[ads: "returnedID"] ?? .null) == id ?? .null)
        #expect(h.failure.last?.message.contains("delivery immediately") == enabled)
        #expect(await h.server.requests.count == requests)
        #expect(await h.server.writes.filter { $0 == "POST adgroups" }.count == 1)
    }

    @Test("ENABLED for the written ID counts even if Apple omits the ID, account or deletion field, but cannot be settled by such an answer",
          arguments: ["PUT", "GET"], ["id", "deleted", "adAccountId"])
    func partlyIdentified(request: String, field: String) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.pausedAd(page: [])
        let args = try h.grant(await h.plan(["enable"] + h.group))
        let run = (reconcile: ["reconcile", "--plan", args[2]], status: ["status", "--plan", args[2]])
        if request == "PUT" { await h.server.rewrite("PUT", [field: .null]) } else { await h.server.fail(.timeout) }
        try await h.run(args, exit: 66)
        await h.server.fail(nil)
        if request == "GET" {
            await h.server.rewrite("GET", [field: .null])
            try await h.run(run.reconcile, exit: 80)
            #expect(h.failure.last?.message.contains("delivery immediately") == true)
        }
        try await h.expectEnabled(at: "2026-12-15T00:00:00Z", run, incomplete: true)
        await h.server.rewrite("GET", [field: .null, "status": "PAUSED"])
        try await h.run(run.reconcile, exit: 80)
        await h.server.rewrite("GET", nil)
        try await h.expectEnabled(at: "2026-12-15T00:00:00Z", run, incomplete: true)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("An answer to a request for another object never ends the delivery warning", arguments: [false, true], [
        ["id": 22, "status": "PAUSED"], ["id": 22, "status": "PAUSED", "deleted": .null], ["id": 22, "status": .null],
        ["id": 24, "status": "PAUSED"], ["id": 22, "status": "ENABLED"]] as [[String: JSONValue]])
    func siblingAnswer(apply: Bool, answer: [String: JSONValue]) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        var run = (reconcile: [String](), status: [String]()), command = [String]()
        if apply {
            try await h.pausedAd(page: [])
            await h.server.addPausedGroup()
            command = try h.grant(await h.plan(["enable"] + h.group))
            run = (["reconcile", "--plan", command[2]], ["status", "--plan", command[2]])
        } else {
            run = try await h.lostSwitch(peer: true)
            command = run.reconcile
        }
        let armed: @Sendable () async throws -> Void = {
            h.clock.set("2026-12-15T00:00:05Z")
            await h.server.rewrite("GET", answer)
        }
        // Planning and the check before dispatch read this group too.
        if apply { await h.server.interruptAfterWrite("adgroups/23", armed) } else { await h.server.interrupt("adgroups/23", armed) }
        try await h.run(command, exit: apply ? 66 : 80)
        await h.server.rewrite("GET", nil)
        // Only an answer that says ENABLED is news.
        let time: JSONValue = answer["status"] == "ENABLED" ? "2026-12-15T00:00:05Z" : "2026-12-15T00:00:00Z"
        #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
        #expect(h.failure.last?.details?[ads: "observedAt"] == time)
        #expect(h.failure.last?.message.contains("delivery immediately") == true)
        try await h.expectEnabled(at: time, run, incomplete: answer["status"] == .null)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("ENABLED for the written object starts the warning even in an answer to a request for another object")
    func siblingAnswerStartsWarning() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.pausedAd(page: [])
        await h.server.addPausedGroup()
        let args = try h.grant(await h.plan(["group-bid", "--amount", "2"] + h.group))
        let run = (reconcile: ["reconcile", "--plan", args[2]], status: ["status", "--plan", args[2]])
        await h.server.fail(.timeout)
        try await h.run(args, exit: 66)
        await h.server.fail(nil)
        await h.server.interrupt("adgroups/23") {
            h.clock.set("2026-12-15T00:00:05Z")
            await h.server.rewrite("GET", ["id": 22, "status": "ENABLED"])
        }
        try await h.run(run.reconcile, exit: 80)
        await h.server.rewrite("GET", nil)
        try await h.expectEnabled(at: "2026-12-15T00:00:05Z", run)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    enum Stop { case throttled, duplicate, timeout, unconfirmed }

    @Test("A changed reason for a failed check is recorded although the state did not change", arguments: [false, true])
    func changedReason(longJournal: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch(), (plan, store) = try h.journal(run)
        var second = 0, reasons: [JSONValue] = ["PAUSED_BY_USER", "NO_ACTIVE_KEYWORDS"]
        func stop(_ reason: Stop) async throws -> (added: Int, evidence: AdsFields, lastIssue: JSONValue) {
            // Same second in a short journal. In a long one the time does not count.
            if longJournal { second += 8 }
            h.clock.set(String(format: "2026-12-15T00:%02d:%02dZ", second / 60, second % 60))
            let count = try store.load(plan: plan).events.count
            switch reason {
            case .throttled: await h.server.limit("campaigns/11")
            // Complete rows, so that the state is the same as in the read by ID.
            case .duplicate: await h.server.list(["ENABLED", "ENABLED"])
            case .timeout: await h.server.interrupt("campaigns/11") { throw URLError(.timedOut) }
            case .unconfirmed:
                // Apple returns the reasons in another order each time.
                reasons.reverse()
                await h.server.rewrite("GET", ["deleted": .null, "systemStatusReasons": .array(reasons)])
            }
            try await h.run(run.reconcile, exit: reason == .throttled ? 79 : reason == .timeout ? 75 : 80)
            #expect(h.failure.last?.message.contains("delivery immediately") == true)
            await h.server.limit(nil)
            await h.server.list(nil)
            await h.server.rewrite("GET", nil)
            let events = try store.load(plan: plan).events
            let state = try await h.run(run.status)[ads: "lastObservedState"]
            #expect(state[ads: "observedStatus"] == "ENABLED")
            return (events.count - count, try #require(events.last).evidence, state[ads: "lastIssue"])
        }
        _ = try await stop(.throttled)
        if longJournal { try h.padJournal(run) }
        // Every change between two reasons, in both directions, and every repetition.
        for reason in [Stop.throttled, .duplicate, .duplicate, .timeout, .timeout, .throttled, .timeout, .duplicate, .throttled, .throttled,
                       .unconfirmed, .unconfirmed, .duplicate, .unconfirmed, .unconfirmed, .throttled] {
            let before = try #require(try store.load(plan: plan).events.last).evidence
            let after = try await stop(reason)
            let code: JSONValue? = switch reason {
            case .throttled: "rate_limited"
            case .duplicate, .unconfirmed: "remote_state_error"
            case .timeout: "transport_error"
            }
            let issue: JSONValue? = reason == .duplicate ? "duplicate_id" : nil
            #expect(after.added == (before["error_code"] == code && before["issue"] == issue ? 0 : 1), "\(reason)")
            #expect(after.evidence["error_code"] == code, "\(reason)")
            #expect(after.evidence["issue"] == issue, "\(reason)")
            // An interrupted read never clears the last difference.
            if after.evidence["issue"] != nil || before["issue"] != nil { #expect(after.lastIssue == "duplicate_id", "\(reason)") }
        }
        try await h.expectEnabled(at: try #require(store.load(plan: plan).events.last?.evidence["observedAt"]), run)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("A journal that cannot record the intent stops the command before anything is sent")
    func unrecordedIntent() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let args = try h.grant(await h.plan(["create-creative", "--name", "Capture"]))
        h.files.fail(.always)
        try await h.run(args, exit: 81)
        #expect(h.failure.last?.message.contains("Cannot lock") == false)
        #expect(await h.server.writes.isEmpty)
        h.files.fail(nil)
        #expect(try await h.run(args)[ads: "status"] == "complete")
    }

    @Test("An enabled object is still reported when the journal fails during a command", arguments: ["read", "once", "landed"])
    func journalFailure(_ kind: String) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch()
        if kind == "read" {
            await h.server.limit("campaigns/11")
            try await h.run(run.reconcile, exit: 79)
            await h.server.limit("ad-accounts/77")
            await h.server.interrupt("acls") { h.files.failReads(true) }
        } else {
            await h.server.limit("campaigns/11")
            await h.server.interrupt("campaigns/11") { h.files.fail(kind == "once" ? .once : .landed) }
        }
        try await h.run(run.reconcile, exit: 79)
        h.expectDeliveryWarning(at: "2026-12-15T00:00:00Z")
        h.files.failReads(false)
        await h.server.limit(nil)
        let events = try h.journal(run).1.load(plan: h.journal(run).0).events
        #expect(events.count { $0.evidence["reason"] == "readback_interrupted" } == 1)
        try await h.expectEnabled(at: "2026-12-15T00:00:00Z", run)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("A read without a usable status keeps the last known one and says that it was incomplete", arguments: [.null, "", "UNKNOWN"] as [JSONValue])
    func incompleteRead(status: JSONValue) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch()
        await h.server.limit("eligibilities/apps/query")
        try await h.run(run.reconcile, exit: 79)
        h.clock.set("2026-12-15T00:00:25Z")
        // Even a throttled parent does not matter: there is nothing to compare.
        await h.server.limit("campaigns/11")
        await h.server.set("adgroups", "status", status)
        let partial = try await h.run(run.reconcile)
        await h.server.set("adgroups", "status", "ENABLED")
        #expect(partial[ads: "lastEvent"][ads: "evidence"][ads: "issue"] == "incomplete_read")
        #expect(partial[ads: "lastObservedState"][ads: "observedStatus"] == "ENABLED")
        await h.server.limit(nil)
        try await h.expectEnabled(at: "2026-12-15T00:00:00Z", run, incomplete: true)
        #expect(h.failure.last?.details?[ads: "latestReadIncomplete"] == true)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("The observation time is when Apple returned the object, not when a later check failed", arguments: [false, true])
    func observationTime(apply: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        var run: (reconcile: [String], status: [String])
        let late: AdsServer.Interruption = { h.clock.set("2026-12-15T00:00:25Z") }
        if apply {
            try await h.pausedAd(page: [])
            let args = try h.grant(await h.plan(["enable"] + h.group))
            run = (["reconcile", "--plan", args[2]], ["status", "--plan", args[2]])
            await h.server.limitAfterWrite("campaigns/11")
            // Dispatch already read the parent. Only the readback reads it by ID after the group.
            await h.server.interruptAfterWrite("campaigns/11", late)
            try await h.run(args, exit: 66)
            #expect(h.failure.last?.details?[ads: "observedAt"] == "2026-12-15T00:00:00Z")
        } else {
            run = try await h.lostSwitch()
            await h.server.limit("eligibilities/apps/query")
            await h.server.interrupt("eligibilities/apps/query", late)
            try await h.run(run.reconcile, exit: 79)
            h.expectDeliveryWarning(at: "2026-12-15T00:00:00Z")
        }
        await h.server.limitAfterWrite(nil)
        let event = try await h.run(run.status)[ads: "lastEvent"]
        #expect(event[ads: "occurredAt"] == "2026-12-15T00:00:25Z")
        #expect(event[ads: "evidence"][ads: "observedAt"] == "2026-12-15T00:00:00Z")
        try await h.expectEnabled(at: "2026-12-15T00:00:00Z", run)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("A journal that became unreadable or complete during a read does not hide the result", arguments: [false, true])
    func journalChangedDuringRead(completed: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch()
        let journal = URL(fileURLWithPath: run.status[2] + ".jsonl"), saved = try Data(contentsOf: journal)
        await h.server.interrupt("campaigns/11") {
            if completed {
                // As if this command's own append had landed without an answer.
                let copy = h.file()
                try SecureLocalFile.writePrivate(Data(contentsOf: URL(fileURLWithPath: run.status[2])), to: copy)
                try SecureLocalFile.writePrivate(saved, to: copy + ".jsonl")
                #expect(try await h.run(["reconcile", "--plan", copy])[ads: "status"] == "complete")
                try Data(contentsOf: URL(fileURLWithPath: copy + ".jsonl")).write(to: journal)
            } else { try Data("unreadable".utf8).write(to: journal) }
            await h.server.limit("campaigns/11")
        }
        let result = try await h.run(run.reconcile, exit: completed ? 0 : 79)
        if completed { #expect(result[ads: "status"] == "complete") }
        else {
            h.expectDeliveryWarning(at: "2026-12-15T00:00:00Z")
            try saved.write(to: journal)
            await h.server.limit(nil)
            #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        }
        await h.expectOneSwitch()
    }

    @Test("An App Store Connect failure after an ad was read as enabled still reports it")
    func offlineAfterRead() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let wire = CPPWire()
        try await ASCOverrides.$transport.withValue(wire) {
            let page = ["--page", "page", "--locale", "en-US"]
            try await h.pausedAd(page: page)
            let args = try h.grant(await h.plan(["enable"] + h.ad + page))
            await h.server.fail(.timeout)
            try await h.run(args, exit: 66)
            await h.server.fail(nil)
            await wire.setOffline(true)
            let run = (reconcile: ["reconcile", "--plan", args[2]], status: ["status", "--plan", args[2]])
            // The transport's own error type must not drop the observation.
            try await h.run(run.reconcile, exit: 70)
            #expect(h.failure.last?.details?[ads: "observedStatus"] == "ENABLED")
            #expect(h.failure.last?.message.contains("delivery immediately") == true)
            await wire.setOffline(false)
            try await h.expectEnabled(at: "2026-12-15T00:00:00Z", run)
            #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
            await h.expectOneSwitch("ads/55")
        }
    }

    @Test("A long run keeps recording changes but not every unchanged read")
    func longRun() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let run = try await h.lostSwitch()
        await h.server.limit("eligibilities/apps/query")
        try await h.run(run.reconcile, exit: 79)
        let (plan, store) = try h.journal(run)
        let count = try store.load(plan: plan).events.count
        // Each read is kept with its time at first.
        h.clock.set("2026-12-15T00:00:01Z")
        try await h.run(run.reconcile, exit: 79)
        #expect(try store.load(plan: plan).events.count == count + 1)
        try h.padJournal(run)
        for second in 2...4 {
            h.clock.set("2026-12-15T00:00:0\(second)Z")
            try await h.run(run.reconcile, exit: 79)
            h.expectDeliveryWarning(at: .string("2026-12-15T00:00:0\(second)Z"))
        }
        #expect(try store.load(plan: plan).events.count == 100)
        // Later commands show the recorded time.
        try await h.expectEnabled(at: "2026-12-15T00:00:01Z", run)
        await h.server.set("adgroups", "status", "PAUSED")
        try await h.run(run.reconcile)
        #expect(try store.load(plan: plan).events.count == 101)
        #expect(try await h.run(run.status)[ads: "lastObservedState"][ads: "observedStatus"] == "PAUSED")
        await h.server.set("adgroups", "status", "ENABLED")
        await h.server.limit(nil)
        #expect(try await h.run(run.reconcile)[ads: "status"] == "complete")
        await h.expectOneSwitch()
    }

    @Test("A creative or paused ad does not complete once the page lacks assets for the eligible devices", arguments: [false, true])
    func creationEligibility(ad: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            var action = ["create-creative", "--name", "Capture"] + page
            if ad {
                try await h.complete(action)
                try await h.complete(h.create)
                try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
                action = ["create-ad", "--name", "Capture", "--creative", "44"] + h.group + page
            }
            let args = try h.grant(await h.plan(action)), writes = await h.server.writes.count
            await h.server.fail(ad ? .adReadback : .readback)
            try await h.run(args, exit: 66)
            await h.server.fail(nil)
            await h.server.setEligible(["IPAD"])
            let reconcile = ["reconcile", "--plan", args[2]]
            // The inventory refuses this page now, so the recorded creation must not claim to be complete.
            try await h.run(["inventory"] + h.selection + page, exit: 80)
            let stale = try await h.run(reconcile)
            #expect(stale[ads: "status"] == "unknown")
            #expect(stale[ads: "lastEvent"][ads: "evidence"][ads: "issue"] == "page_unverified")
            #expect(stale[ads: "lastObservedState"][ads: "observedStatus"] == (ad ? "PAUSED" : .null))
            #expect(stale[ads: "lastObservedState"][ads: "latestReadIncomplete"] == .null)
            await h.server.setEligible(["IPHONE"])
            #expect(try await h.run(reconcile)[ads: "status"] == "complete")
            #expect(await h.server.writes.count == writes + 1)
        }
    }

    @Test("Devices that become eligible during activation are reported unless the group excludes them",
          arguments: [(true, false, true), (true, true, true), (true, true, false), (false, false, false), (false, true, false)])
    func deviceExpansion(custom: Bool, explicit: Bool, tabletAssets: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = custom ? ["--page", "page", "--locale", "en-US"] : []
            if tabletAssets { await h.server.addTabletAssets() }
            try await h.pausedAd(page: page)
            for key in ["ads", "adgroups"] { await h.server.set(key, "status", "ENABLED") }
            if explicit { await h.server.set("adgroups", "targeting", ["deviceClass": ["include": ["IPHONE"]]]) }
            let args = try h.grant(await h.plan(["enable"] + h.campaign + page))
            await h.server.fail(.tabletEligibleAfterWrite)
            let done = try await h.run(args)
            if explicit { #expect(done[ads: "status"] == "complete") }
            else {
                let evidence = done[ads: "lastEvent"][ads: "evidence"]
                #expect(done[ads: "status"] == "unknown")
                #expect(evidence[ads: "issue"] == "device_scope_changed")
                #expect(evidence[ads: "adGroupID"] == 22)
                #expect(evidence[ads: "authorizedDevices"] == ["IPHONE"])
                #expect(evidence[ads: "observedDevices"] == ["IPAD", "IPHONE"])
                #expect(evidence[ads: "observedStatus"] == "ENABLED")
                #expect(done[ads: "recovery"].adsString?.contains("immediately") == true)
                await h.server.fail(.signIn)
                try await h.run(["reconcile", "--plan", args[2]], exit: 79)
                h.expectDeliveryWarning()
                // Only the object's own state and its time, not another resource named by the recorded issue.
                #expect(h.failure.last?.details?[ads: "observedAt"] == done[ads: "lastEvent"][ads: "occurredAt"])
                #expect(h.failure.last?.details?[ads: "observedAt"].adsString != nil)
                #expect(h.failure.last?.details?[ads: "observedDevices"] == .null)
                await h.server.fail(nil)
                // A later throttled read has not checked the devices again, so the finding stays visible.
                h.clock.set("2026-12-15T00:01:00Z")
                await h.server.limit("eligibilities/apps/query")
                try await h.run(["reconcile", "--plan", args[2]], exit: 79)
                h.expectDeliveryWarning(at: "2026-12-15T00:01:00Z")
                #expect(h.failure.last?.details?[ads: "lastIssue"] == "device_scope_changed")
                let throttled = try await h.run(["status", "--plan", args[2]])
                #expect(throttled[ads: "lastEvent"][ads: "evidence"][ads: "reason"] == "readback_interrupted")
                #expect(throttled[ads: "lastObservedState"][ads: "lastIssue"] == "device_scope_changed")
                await h.server.limit(nil)
                await h.server.setEligible(["IPHONE"])
                #expect(try await h.run(["reconcile", "--plan", args[2]])[ads: "status"] == "complete")
            }
            #expect(await h.server.writes.filter { $0.hasPrefix("PUT ") }.count == 1)
        }
    }

    /// Nil means the service did not return the field.
    @Test("Both deep links are sealed, and only an explicit conflict blocks activation", arguments: [
        ("app://workout", "app://workout", "configured", "configured", "match"),
        ("app://workout", "app://paywall", "configured", "configured", "conflict"),
        ("app://workout", "", "configured", "none", "conflict"),
        (.null, "app://paywall", "none", "configured", "conflict"),
        (.null, "", "none", "none", "match"),
        (.null, .string("https://apps.apple.com/us/app/fast-notes/id88?ppid=" + CPPWire.uuid.uppercased()), "none", "product_page", "match"),
        ("app://workout", .string("https://apps.apple.com/app/id88?ppid=" + CPPWire.uuid), "configured", "product_page", "unverified"),
        ("app://workout", nil, "configured", "not_returned", "unverified"),
        (nil, "app://paywall", "not_returned", "configured", "unverified"),
        (nil, nil, "not_returned", "not_returned", "unverified")
    ] as [(JSONValue?, JSONValue?, JSONValue, JSONValue, JSONValue)])
    func deepLinks(asc: JSONValue?, ads: JSONValue?, ascState: JSONValue, adsState: JSONValue, comparison: JSONValue) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let wire = CPPWire()
        await wire.setDeepLink(asc)
        await h.server.setDeepLink(ads)
        try await ASCOverrides.$transport.withValue(wire) {
            let page = ["--page", "page", "--locale", "en-US"]
            let inventory = try await h.run(["inventory"] + h.selection + page), links = inventory[ads: "customPage"][ads: "deepLink"]
            // Sealed and compared exactly, so it must hold no display text.
            #expect(Set(links.adsObject?.keys.map { $0 } ?? []) == ["appStoreConnect", "appleAds", "comparison"])
            #expect(inventory[ads: "deepLinkNotice"].adsString?.contains(
                comparison == "conflict" ? "blocked" : comparison == "unverified" ? "Test where" : ascState == "none" ? "Neither" : "same") == true)
            #expect(links[ads: "appStoreConnect"][ads: "state"] == ascState)
            #expect(links[ads: "appleAds"][ads: "state"] == adsState)
            #expect(links[ads: "comparison"] == comparison)
            if ascState == "configured" { #expect(links[ads: "appStoreConnect"][ads: "url"] == asc) }
            if adsState == "configured" { #expect(links[ads: "appleAds"][ads: "url"] == ads) }
            // A paused creative and ad can still be prepared. The preview shows what was sealed.
            try await h.pausedAd(page: page)
            let action = ["enable"] + h.ad + page
            guard comparison != "conflict" else {
                try await h.plan(action, exit: 80)
                #expect(h.failure.last?.details?[ads: "issue"] == "deep_link_conflict")
                #expect(h.failure.last?.details?[ads: "deepLink"] == links)
                #expect(await h.server.writes.count == 4)
                return
            }
            let preview = try await h.plan(action)
            #expect(preview[ads: "plan"][ads: "draft"][ads: "context"][ads: "customPage"][ads: "deepLink"] == links)
            #expect(preview[ads: "deepLink"] == links)
            #expect(preview[ads: "deepLinkNotice"] == inventory[ads: "deepLinkNotice"])
            await h.server.setDeepLink("app://changed")
            try await h.run(h.grant(preview), exit: 80)
            #expect(await h.server.writes.count == 4)
            await h.server.setDeepLink(ads)
            #expect(try await h.run(h.grant(preview))[ads: "status"] == "complete")
        }
    }

    @Test("A pending 1.0.0 activation that sealed a paused group's creative still reconciles", arguments: [false, true])
    func defaultPlanRecovery(reassigned: Bool) async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.pausedAd(page: [])
        await h.server.set("ads", "status", "ENABLED")
        let preview = try await h.plan(["enable"] + h.campaign)
        let current = try AdsPlan.read(AdsPlan.self, path: #require(preview[ads: "planPath"].adsString)).draft
        #expect(current.schemaVersion == "pellar/ads-plan/1.0.0")
        #expect(current.context["linkedCreatives"] == [])
        // 0.70.0 sealed the creative of every enabled ad, including ads in paused groups.
        var context = current.context
        context["linkedCreatives"] = [.object(await h.server.row("creatives"))]
        let sealed = try AdsPlan.seal(change: current.change, context: context, before: current.before,
                                      identity: current.identitySHA256, at: h.clock.now())
        let path = h.file()
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: sealed), to: path)
        let store = AdsJournalStore(url: URL(fileURLWithPath: path + ".jsonl"))
        let journal = try store.start(plan: sealed, at: h.clock.now())
        let grant: AdsFields = ["authorization_id": .string(UUID().uuidString.lowercased()),
                                "authorization_sha256": .string(String(repeating: "a", count: 64)), "resource_id": "11"]
        try store.append(plan: sealed, expectedHead: journal.head, at: h.clock.now(), kind: .intent,
                         attemptID: UUID().uuidString.lowercased(), evidence: grant)
        // The switch landed and nothing else changed before the process stopped.
        await h.server.set("campaigns", "status", "ENABLED")
        if reassigned { await h.server.set("ads", "creativeId", 45) }
        let done = try await h.run(["reconcile", "--plan", path])
        #expect(done[ads: "status"] == (reassigned ? "unknown" : "complete"))
        if reassigned {
            #expect(done[ads: "lastEvent"][ads: "evidence"][ads: "issue"] == "delivery_scope_changed")
            #expect(done[ads: "lastEvent"][ads: "evidence"][ads: "expectedCreativeID"] == 44)
        }
        #expect(await h.server.writes.count == 4)
    }

    @Test("An eligible creative cannot override an ad-level blocker")
    func adReviewGate() async throws {
        let h = try AdsHarness(country: "HK", locale: "zh-Hant")
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire(locale: "zh-Hant")) {
            let page = ["--page", "page", "--locale", "zh-Hant"]
            try await h.pausedAd(page: page)
            let action = ["enable"] + h.ad + page
            await h.server.set("ads", "systemStatusReasons", ["PAUSED_BY_USER"])
            let preview = try await h.plan(action)
            #expect(preview[ads: "storefrontLanguage"][ads: "supported"] == true)
            for reason in ["AD_APPROVAL_REJECTED", "AD_APPROVAL_PENDING", "PRODUCT_PAGE_INSUFFICIENT_ASSETS",
                           "PRODUCT_PAGE_INCOMPATIBLE", "PRODUCT_PAGE_HIDDEN", "CREATIVE_PENDING", "NEW_REASON"] {
                await h.server.set("ads", "systemStatusReasons", [.string(reason)])
                try await h.plan(action, exit: 80)
                #expect(h.failure.last?.details?[ads: "blockingReasons"] == [.string(reason)])
            }
            try await h.run(h.grant(preview), exit: 80)
            await h.server.fail(.partialAd)
            await h.server.set("ads", "systemStatusReasons", ["AD_APPROVAL_REJECTED"])
            try await h.plan(action, exit: 80)
            #expect(await h.server.requests.last == "GET /v1/ads/55")
            #expect(h.failure.last?.details?[ads: "blockingReasons"] == ["AD_APPROVAL_REJECTED"])
            await h.server.set("ads", "systemStatusReasons", .null)
            try await h.plan(action, exit: 80)
            await h.server.set("ads", "systemStatusReasons", ["PAUSED_BY_USER"])
            try await h.plan(action)
            await h.server.fail(nil)
            await h.server.set("ads", "systemStatusReasons", ["AD_APPROVAL_REJECTED"])
            await h.server.set("ads", "status", "ENABLED")
            try await h.plan(["enable"] + h.group + page, exit: 80)
            await h.server.set("adgroups", "status", "ENABLED")
            try await h.plan(["enable"] + h.campaign + page, exit: 80)
            #expect(await h.server.writes.count == 4)
            try await h.complete(["pause"] + h.ad, "pause_delivery")
        }
    }

    @Test("A language mismatch stays inspectable but cannot be enabled")
    func storefrontLanguage() async throws {
        let h = try AdsHarness(country: "HK", locale: "zh-Hans")
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire(locale: "zh-Hans")) {
            let page = ["--page", "page", "--locale", "zh-Hans"]
            let inventory = try await h.run(["inventory"] + h.selection + page)
            let language = inventory[ads: "storefrontLanguage"]
            #expect(language[ads: "supported"] == false)
            #expect(language[ads: "supportedLocales"] == ["zh-Hant", "en-GB"])
            let preview = try await h.plan(["create-creative", "--name", "New"] + page)
            #expect(preview[ads: "storefrontLanguage"] == language)
            try await h.pausedAd(page: page)
            try await h.plan(["enable"] + h.ad + page, exit: 80)
            #expect(h.failure.last?.details?[ads: "storefrontLanguage"] == language)
            #expect(await h.server.writes.count == 4)
        }
    }

    @Test("UUID casing is immaterial only for the destination and localized rejection evidence")
    func destinationIdentity() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await ASCOverrides.$transport.withValue(CPPWire()) {
            let page = ["--page", "page", "--locale", "en-US"]
            await h.server.fail(.uppercasePage)
            let done = try await h.complete(["create-creative", "--name", "Capture"] + page)
            #expect(done[ads: "lastEvent"][ads: "evidence"][ads: "productPageId"] == .string(CPPWire.uuid))
            let inventory = try await h.run(["inventory"] + h.selection + page)
            #expect(inventory[ads: "matchingCreatives"].adsArray?.first?[ads: "id"] == 44)
            let review = try await h.run(["inventory", "--creative", "44"] + h.selection)
            let rows = try #require(review[ads: "matchingRejections"].adsArray)
            #expect(rows.map { $0[ads: "id"] } == [81, 82])
            #expect(rows.map { $0[ads: "languageCode"] } == ["zh-Hant", "en-GB"])
            #expect(await h.server.writes == ["POST creatives"])
        }
    }

    @Test("CPP destination, approval, paused binding, separate activation and attribution")
    func customPage() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let wire = CPPWire()
        try await ASCOverrides.$transport.withValue(wire) {
            let page = ["--page", "page", "--locale", "en-US"]
            let create = ["create-creative", "--name", "Capture"] + page
            let originalURL = await wire.pageURL
            await wire.setURL(nil)
            try await h.plan(create, exit: 80)
            try await h.run(["inventory"] + h.selection + page, exit: 80)
            await wire.setURL(originalURL)
            await wire.set(state: "ACCEPTED")
            try await h.plan(create, exit: 80)
            await wire.set(visible: false)
            try await h.plan(create, exit: 64)
            await wire.set(owner: "89")
            try await h.plan(create, exit: 80)
            await wire.set()
            for fault in [AdsServer.Fault.wrongPage, .noAssets] {
                await h.server.fail(fault)
                try await h.plan(create, exit: 80)
            }
            await h.server.fail(nil)
            let preview = try await h.plan(create)
            #expect(preview[ads: "after"][ads: "destination"][ads: "parameters"] == ["adamId": "88", "productPageId": .string(CPPWire.uuid)])
            await wire.set(visible: false)
            try await h.run(h.grant(preview), exit: 80)
            #expect(await h.server.writes.isEmpty)
            await wire.set()
            try await h.run(["cancel", "--plan", preview[ads: "planPath"].adsString!])
            try await h.complete(create)
            let inventory = try await h.run(["inventory"] + page + h.selection)
            #expect(inventory[ads: "matchingCreatives"].adsArray?.first?[ads: "id"] == 44)
            try await h.complete(h.create)
            try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
            let bind = ["create-ad", "--name", "Capture", "--creative", "44"] + h.group
            try await h.plan(bind, exit: 80)
            await h.server.set("creatives", "systemStatus", "PENDING")
            try await h.plan(bind + page, exit: 80)
            await h.server.set("creatives", "systemStatus", "VALID")
            await h.server.set("adgroups", "status", "ENABLED")
            try await h.plan(bind + page, exit: 80)
            await h.server.set("adgroups", "status", "PAUSED")
            let pending = try await h.plan(bind + page)
            await h.server.fail(.adReadback)
            let args = try h.grant(pending)
            try await h.run(args, exit: 66)
            await h.server.fail(nil)
            let recovered = try await h.run(["reconcile", "--plan", args[2]])
            #expect(recovered[ads: "status"] == "complete")
            #expect(try await h.run(args) == recovered)
            #expect(await h.server.row("ads")["status"] == "PAUSED")
            try await h.plan(bind + page, exit: 80)
            try await h.plan(["enable"] + h.ad, exit: 80)
            try await h.complete(["enable"] + h.ad + page, "enable_delivery")
            #expect(await h.server.row("campaigns")["status"] == "PAUSED")
            #expect(await h.server.row("adgroups")["status"] == "PAUSED")
            #expect(await h.server.writes.filter { $0 == "POST ads" }.count == 1)
            let report = try await h.run(["report", "--include-ads"] + h.selection + h.campaign + h.dates)
            let row = try #require(report[ads: "ads"].adsArray?.first)
            #expect(row[ads: "productPageId"] == .string(CPPWire.uuid) && row[ads: "adId"] == 55)
            #expect(row[ads: "totalMetrics"][ads: "taps"] == 14)
            #expect(await wire.writes.isEmpty)
        }
    }

    @Test("creative review reads are optional, scoped to the default page, and do not expose review text")
    func creativeReview() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let args = ["inventory", "--creative", "44"] + h.selection
        try await h.run(args + h.campaign, exit: 64)
        try await h.run(["inventory", "--creative", "0"] + h.selection, exit: 64)
        #expect(await h.server.requests.isEmpty)
        try await h.complete(["create-creative", "--name", "Default"])
        await h.server.role("API Read Only")
        await h.server.set("creatives", "eligibility", .null)
        let info = try await h.run(args)
        #expect(info[ads: "creative"][ads: "systemStatus"] == "VALID")
        #expect(info[ads: "creative"][ads: "eligibility"] == .null)
        #expect(info[ads: "matchingRejections"] == [
            ["id": 4, "countryOrRegion": "US", "supplyPlacement": .null, "reasonCode": "APP_NOT_ELIGIBLE"],
            ["id": 5, "countryOrRegion": .null, "supplyPlacement": .null]
        ])
        await h.server.fail(.empty)
        #expect(try await h.run(args)[ads: "matchingRejections"] == [])
        await h.server.fail(.wrongParent)
        try await h.run(args, exit: 80)
        await h.server.set("creatives", "destination", ["parameters": ["adamId": "99"]])
        try await h.run(args, exit: 80)
        #expect(await h.server.requests.last == "GET /v1/creatives/44")
        #expect(await h.server.writes == ["POST creatives"])
    }

    @Test("empty ad lists warn about automatic delivery and a rejected ad creation is never replayed")
    func defaultAd() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.complete(h.create)
        try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
        let inventory = try await h.run(["inventory"] + h.selection + h.campaign)
        #expect(inventory[ads: "ads"] == [])
        #expect(inventory[ads: "defaultAdNotice"].adsString?.contains("default ad") == true)
        let enable = try await h.plan(["enable"] + h.group)
        #expect(enable[ads: "defaultAdNotice"] == inventory[ads: "defaultAdNotice"])
        try await h.run(["cancel", "--plan", enable[ads: "planPath"].adsString!])
        try await h.complete(["create-creative", "--name", "Default"])
        let action = ["create-ad", "--name", "Example", "--creative", "44"] + h.group
        let plan = try await h.plan(action)
        #expect(plan[ads: "after"][ads: "status"] == "PAUSED")
        await h.server.fail(.refused)
        let args = try h.grant(plan)
        try await h.run(args, exit: 66)
        let codes: JSONValue = [["code": "INVALID_FIELD", "field": "status"], ["code": "INVALID_REFERENCE"]]
        #expect(h.failure.last?.details?[ads: "appleErrorDetails"] == codes)
        let state = try await h.run(["reconcile", "--plan", args[2]])
        #expect(state[ads: "status"] == "unknown" && state[ads: "resourceID"] == .null)
        #expect(state[ads: "lastEvent"][ads: "evidence"][ads: "appleErrorDetails"] == codes)
        let journal = try String(contentsOfFile: args[2] + ".jsonl", encoding: .utf8)
        #expect(!journal.contains("private "))
        #expect(try await h.run(args) == state)
        #expect(await h.server.writes == ["POST campaigns", "POST adgroups", "POST creatives", "POST ads"])
    }

    @Test("a paused parent must stay unchanged for an authorized child switch and a new grant is needed to switch back")
    func childStatus() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.complete(h.create)
        try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
        try await h.complete(["create-keyword", "--text", "notes", "--match", "EXACT", "--amount", "0.60"] + h.group)
        let pending = try await h.plan(["enable"] + h.keyword)
        await h.server.set("campaigns", "status", "ENABLED")
        try await h.run(h.grant(pending), exit: 80)
        #expect(await h.server.writes.count == 3)
        try await h.run(["cancel", "--plan", pending[ads: "planPath"].adsString!])
        await h.server.set("campaigns", "status", "PAUSED")
        for child in [h.keyword, h.group] {
            let on = try await h.complete(["enable"] + child, "enable_delivery")
            #expect(on[ads: "lastEvent"][ads: "evidence"][ads: "status"] == "ENABLED")
            #expect(on[ads: "lastEvent"][ads: "evidence"][ads: "systemStatus"] == "NOT_RUNNING")
            let off = try await h.plan(["pause"] + child)
            try await h.run(h.grant(off, replace: ["authority": "enable_delivery"]), exit: 77)
            let stopped = try await h.run(h.grant(off))
            #expect(stopped[ads: "lastEvent"][ads: "evidence"][ads: "status"] == "PAUSED")
            #expect(await h.server.row("campaigns")["status"] == "PAUSED")
        }
        #expect(await h.server.writes == ["POST campaigns", "POST adgroups", "POST keywords",
                                          "PUT keywords/33", "PUT keywords/33", "PUT adgroups/22", "PUT adgroups/22"])
    }

    @Test("paused reports keep explicit zeros, absent counts and empty search terms distinct")
    func inactiveReport() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.complete(h.create)
        let args = ["report"] + h.selection + h.campaign
        await h.server.fail(.inactiveReport)
        for dates in [h.dates, ["--start", "2026-12-14", "--end", "2026-12-14"]] {
            let report = try await h.run(args + dates)
            let row = try #require(report[ads: "campaigns"].adsArray?.first)
            let metrics = row[ads: "totalMetrics"]
            #expect(metrics[ads: "localSpend"] == ["amount": "0", "currency": "USD"])
            #expect(metrics[ads: "tapInstalls"] == 0)
            #expect(metrics[ads: "impressions"] == .null && metrics[ads: "taps"] == .null)
            #expect(metrics[ads: "computed"][ads: "perTapInstall"] == .null)
            let keyword = try #require(report[ads: "keywords"].adsArray?.first)
            #expect(keyword[ads: "keywordId"] == 33 && keyword[ads: "matchType"] == "BROAD")
            #expect(keyword[ads: "totalMetrics"] == metrics)
            #expect(report[ads: "searchterms"] == [])
        }
        for fault in [AdsServer.Fault.missingRows, .nullRows, .wrongReportID] {
            await h.server.fail(fault)
            let path = h.file()
            try await h.run(args + h.dates + ["--output", path], exit: 80)
            #expect(!FileManager.default.fileExists(atPath: path))
        }
        #expect(await h.server.writes == ["POST campaigns"])
    }

    @Test("paused setup, independent activation, drift, spend review, controls and attribution")
    func lifecycle() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let discovered = try await h.run(["inventory"] + h.selection)
        #expect(discovered[ads: "campaigns"] == [] && discovered[ads: "available"] == true)
        let initial = try await h.complete(h.create)
        #expect(initial[ads: "budget"][ads: "fullMonthAfter"] == ["amount": "304", "currency": "USD"])
        try await h.plan(h.create, exit: 80)
        try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
        let keyword = ["create-keyword", "--text", "notes", "--match", "BROAD", "--amount", "0.60"] + h.group
        try await h.complete(keyword)
        try await h.plan(keyword, exit: 80)
        try await h.complete(["create-creative", "--name", "Default"])
        let reusable = try await h.run(["inventory"] + h.selection)
        #expect(reusable[ads: "defaultCreatives"].adsArray?.first?[ads: "id"] == 44)
        try await h.complete(["create-ad", "--name", "Example", "--creative", "44"] + h.group)
        let tree = try await h.run(["inventory"] + h.selection + h.campaign)
        #expect(tree[ads: "keywords"].adsArray?.first?[ads: "status"] == "PAUSED")
        #expect(tree[ads: "adgroups"].adsArray?.first?[ads: "automatedKeywordsOptIn"] == false)
        #expect(tree[ads: "ads"].adsArray?.first?[ads: "creativeId"] == 44)
        try await h.complete(["enable"] + h.keyword, "enable_delivery")
        await h.server.set("creatives", "systemStatus", "PENDING")
        try await h.plan(["enable"] + h.ad, exit: 80)
        await h.server.set("creatives", "systemStatus", "VALID")
        let eligibility = await h.server.row("creatives")["eligibility"]!
        await h.server.set("creatives", "eligibility", ["status": "INELIGIBLE"])
        try await h.plan(["enable"] + h.ad, exit: 80)
        await h.server.set("creatives", "eligibility", eligibility)
        try await h.complete(["enable"] + h.ad, "enable_delivery")
        try await h.complete(["enable"] + h.group, "enable_delivery")
        let start = try await h.plan(["enable"] + h.campaign)
        try await h.run(h.grant(start, replace: ["authority": "increase_spend"]), exit: 77)
        await h.server.set("keywords", "bid", ["amount": "0.70", "currency": "USD"])
        try await h.run(h.grant(start), exit: 80)
        #expect(await h.server.row("campaigns")["status"] == "PAUSED")
        let enabled = try await h.complete(["enable"] + h.campaign, "enable_delivery")
        #expect(enabled[ads: "lastEvent"][ads: "evidence"][ads: "systemStatus"] == "NOT_RUNNING")
        let budget = try await h.complete(["budget", "--amount", "12.01"] + h.campaign, "increase_spend")
        #expect(budget[ads: "budget"][ads: "fullMonthAfter"][ads: "amount"] == "365.104")
        try await h.complete(["group-bid", "--amount", "0.90"] + h.group, "decrease_spend")
        try await h.complete(["keyword-bid", "--amount", "1"] + h.keyword, "increase_spend")
        try await h.complete(["pause"] + h.campaign, "pause_delivery")
        #expect(await h.server.writes.count == 13)
        await h.server.role("API Account Read Only")
        let reportArgs = ["report"] + h.selection + h.campaign + h.dates
        let path = h.file()
        let report = try await h.run(reportArgs + ["--output", path])
        #expect(report[ads: "timeRange"][ads: "timeZone"] == "ORTZ")
        #expect(report[ads: "account"][ads: "timezone"] == "Asia/Tokyo")
        #expect(report[ads: "keywords"].adsArray?.first?[ads: "keywordId"] == 33)
        let terms = try #require(report[ads: "searchterms"].adsArray)
        try #require(terms.count == 2)
        #expect(terms[0][ads: "keywordText"] == "notes")
        #expect(terms[0][ads: "searchTermText"] == "quick notes")
        let costs = terms[0][ads: "totalMetrics"][ads: "computed"]
        #expect(costs[ads: "perTap"][ads: "amount"] == "0.3")
        #expect(costs[ads: "perTapInstall"][ads: "amount"] == "1.4")
        #expect(costs[ads: "perTotalInstall"][ads: "amount"] == "1.05")
        #expect(terms[1][ads: "searchTermText"] == .null && terms[1][ads: "keywordText"] == .null)
        #expect(terms[1][ads: "totalMetrics"][ads: "tapInstalls"] == .null)
        #expect(terms[1][ads: "totalMetrics"][ads: "computed"][ads: "perTap"] == .null)
        #expect(try CanonicalJSON.value(from: Data(contentsOf: URL(fileURLWithPath: path))) == report)
        let weekly = try await h.run(["weekly-terms"] + h.selection + h.dates)
        #expect(weekly[ads: "timeZone"] == "UTC" && weekly[ads: "rows"].adsArray?.first?[ads: "searchTerm"] == "rare query")
        await h.server.fail(.empty)
        #expect(try await h.run(reportArgs)[ads: "campaigns"] == [])
        await h.server.fail(.mixedCurrency)
        try await h.run(reportArgs, exit: 80)
        await h.server.fail(.wrongMarket)
        try await h.run(reportArgs, exit: 80)
        await h.server.fail(.pagination)
        try await h.run(reportArgs, exit: 80)
        await h.server.fail(.duplicate)
        try await h.run(["inventory"] + h.selection, exit: 80)
        #expect(await h.server.writes.count == 13)
    }

    @Test("API Campaign Manager can plan and apply a separately authorized paused campaign")
    func campaignManager() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        await h.server.role("API Campaign Manager")
        let inventory = try await h.run(["inventory"] + h.selection)
        #expect(inventory[ads: "account"][ads: "roles"] == ["API Campaign Manager"])
        #expect(inventory[ads: "hasWriteRole"] == true)
        try await h.complete(h.create)
        #expect(await h.server.row("campaigns")["status"] == "PAUSED")
        #expect(await h.server.writes == ["POST campaigns"])
    }

    @Test("read-only and changed roles, mismatched grants, tampering and budget boundaries prevent writes")
    func gates() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let preview = try await h.plan(h.create)
        for role in ["API Read Only", "API Account Read Only", "Limited Access: API Read Only",
                     "API Campaign Manager Read Only", "Unknown"] {
            await h.server.role(role)
            let inventory = try await h.run(["inventory"] + h.selection)
            #expect(inventory[ads: "hasWriteRole"] == false)
            for args in [["plan", "--action"] + h.create + h.selection + ["--currency", "USD", "--output", h.file()], try h.grant(preview)] {
                let before = await h.server.requests.count
                try await h.run(args, exit: 77)
                #expect(await h.server.requests.dropFirst(before) == ["POST /auth/oauth2/token", "GET /v1/acls"])
            }
        }
        await h.server.role("API Account Manager")
        for fields: AdsFields in [["authority": "enable_delivery"], ["confirmationText": " "], ["planHash": "unrelated"],
                                  ["runID": "another"], ["schemaVersion": "other"], ["expiresAt": "2026-12-15T00:15:01Z"],
                                  ["authorizedAt": "2026-12-15T00:01:00Z"], ["expiresAt": "2026-12-15T00:00:00Z"]] {
            try await h.run(h.grant(preview, replace: fields), exit: 77)
        }
        try await h.run(h.grant(preview, replace: ["extra": true]), exit: 78)
        for raw in ["0", "0.00", "-1", "00.5", "1.001", "1e4", "1000000000", "nan"] {
            try await h.plan(["budget", "--campaign", "11", "--amount=\(raw)"], exit: 64)
        }
        try await h.plan(h.create, currency: "EUR", exit: 77)
        try await h.plan(h.create + ["--group", "22"], exit: 64)
        try await h.plan(["enable", "--campaign", "11", "--amount", "9"], exit: 64)
        try await h.plan(["create-keyword", "--text", "x", "--amount", "1", "--match", "PHRASE"] + h.group, exit: 64)
        let path = try #require(preview[ads: "planPath"].adsString)
        let authorized = try h.grant(preview)
        try await h.run(["cancel", "--plan", path])
        #expect(try await h.run(authorized)[ads: "status"] == "cancelled")
        let content = try String(contentsOfFile: path, encoding: .utf8)
        try SecureLocalFile.writePrivate(Data(content.replacingOccurrences(of: "PAUSED", with: "ENABLED").utf8), to: path)
        try await h.run(h.grant(preview), exit: 78)
        #expect(await h.server.writes.isEmpty)
    }

    @Test("rate limits carry Apple's retry delay and a refused or reused write keeps the run unknown without adoption or resend")
    func refusals() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let reportArgs = ["report"] + h.selection + h.campaign + ["--start", "2026-12-14", "--end", "2026-12-14"]
        try await h.complete(h.create)
        #expect(try await h.run(reportArgs)[ads: "timeRange"][ads: "granularity"] == .null)
        await h.server.fail(.noMetrics)
        try await h.run(reportArgs, exit: 80)
        await h.server.fail(.throttled)
        try await h.run(reportArgs, exit: 79)
        #expect(h.failure.last?.details?[ads: "retryAfterSeconds"] == 7)
        #expect(h.failure.last?.details?[ads: "appleErrorCode"] == "RATE_LIMIT_EXCEEDED")
        #expect(h.failure.last?.message.contains("slow down") == false)
        await h.server.fail(.throttledReset)
        try await h.run(["inventory"] + h.selection, exit: 79)
        #expect(h.failure.last?.details?[ads: "retryAfterSeconds"] == 30)
        await h.server.fail(nil)
        try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
        let reused = try await h.plan(["create-group", "--name", "Second", "--amount", "1"] + h.campaign + h.schedule)
        await h.server.fail(.reuse)
        try await h.run(h.grant(reused), exit: 66)
        let adopted = try await h.run(["status", "--plan", reused[ads: "planPath"].adsString!])
        #expect(adopted[ads: "status"] == "unknown" && adopted[ads: "resourceID"] == .null)
        let bid = try await h.plan(["group-bid", "--amount", "2"] + h.group)
        await h.server.fail(.refused)
        let apply = try h.grant(bid)
        try await h.run(apply, exit: 66)
        let refused = try await h.run(["status", "--plan", apply[2]])
        #expect(refused[ads: "status"] == "unknown" && refused[ads: "resourceID"] == "22")
        #expect(refused[ads: "lastEvent"][ads: "evidence"][ads: "httpStatus"] == 400)
        #expect(refused[ads: "lastEvent"][ads: "evidence"][ads: "appleErrorCode"] == "VALIDATION_ERROR")
        #expect(try await h.run(apply)[ads: "status"] == "unknown")
        #expect(await h.server.writes == ["POST campaigns", "POST adgroups", "POST adgroups", "PUT adgroups/22"])
    }

    @Test("a grant dated before its plan, or reaching its expiry, cannot dispatch; one second earlier it can")
    func grantWindow() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let preview = try await h.plan(h.create)
        try await h.run(h.grant(preview, replace: ["authorizedAt": "2026-12-14T23:59:59Z", "expiresAt": "2026-12-15T00:10:00Z"]), exit: 77)
        let grant = try h.grant(preview)
        h.clock.set("2026-12-15T00:15:00Z")
        try await h.run(grant, exit: 77)
        #expect(await h.server.writes.isEmpty)
        h.clock.set("2026-12-14T23:59:59Z")
        try await h.run(grant, exit: 77)
        h.clock.set("2026-12-15T00:14:59Z")
        await h.server.jump(at: "apps/88", h.clock, to: "2026-12-15T00:15:00Z")
        try await h.run(grant, exit: 77)
        let expired = try await h.run(["status", "--plan", grant[2]])
        #expect(expired[ads: "status"] == "awaiting_authorization" && expired[ads: "lastEvent"][ads: "kind"] == "started")
        await h.server.jump(at: "none", h.clock, to: "")
        h.clock.set("2026-12-15T00:14:59Z")
        #expect(try await h.run(grant)[ads: "status"] == "complete")
        #expect(await h.server.writes == ["POST campaigns"])
    }

    @Test("a substituted identity, mismatched parent, shared budget or expired schedule cannot authorize delivery")
    func scope() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        try await h.complete(h.create)
        let pause = ["pause"] + h.campaign
        try await h.plan(pause, exit: 80)
        try await h.plan(["create-group", "--name", "Outside", "--amount", "1"] + h.campaign +
            ["--start", "2026-11-01T00:00:00.000", "--end", "2027-02-01T00:00:00.000"], exit: 80)
        try await h.complete(["create-group", "--name", "Manual", "--amount", "1"] + h.campaign + h.schedule)
        let keyword = ["create-keyword", "--text", "notes", "--match", "EXACT", "--amount", "0.90"]
        try await h.plan(keyword + h.campaign + ["--group", "81"], exit: 80)
        let preview = try await h.plan(keyword + h.group)
        await h.server.fail(.wrongParent)
        try await h.run(h.grant(preview), exit: 66)
        let unresolved = try await h.run(["status", "--plan", preview[ads: "planPath"].adsString!])
        #expect(unresolved[ads: "status"] == "unknown" && unresolved[ads: "resourceID"] == .null)
        await h.server.fail(nil)
        let enable = ["enable"] + h.campaign
        await h.server.set("campaigns", "sharedBudgets", [["budgetId": 21]])
        try await h.plan(enable, exit: 80)
        await h.server.set("campaigns", "sharedBudgets", [])
        let fresh = try await h.plan(enable)
        await h.server.set("campaigns", "endTime", "2026-12-02T00:00:00.000")
        try await h.run(h.grant(fresh), exit: 80)
        try SecureLocalFile.writePrivate(Data(P256.Signing.PrivateKey().pemRepresentation.utf8),
            to: h.root.appendingPathComponent("private-key.pem").path)
        try await h.run(h.grant(fresh), exit: 77)
        #expect(await h.server.writes.count == 3)
    }

    @Test("lost create response stays unknown with no inference, retry or replacement")
    func ambiguousCreation() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let preview = try await h.plan(h.create)
        let args = try h.grant(preview)
        await h.server.fail(.timeout)
        for command in [args, ["cancel", "--plan", args[2]]] {
            try await h.run(command, exit: 66)
            // Without an ID there is nothing to read.
            let message = try #require(h.failure.last?.message)
            #expect(message.contains("ads reconcile cannot find") && !message.contains("Use ads reconcile") && !message.contains("Reconcile unknown"))
        }
        let pending = try await h.run(args)
        #expect(pending[ads: "status"] == "unknown" && pending[ads: "resourceID"] == .null)
        #expect(pending[ads: "authorizationTemplate"] == .null)
        try await h.plan(h.create, exit: 80)
        let observed = try await h.run(["reconcile", "--plan", args[2]])
        #expect(observed == pending)
        #expect(await h.server.writes == ["POST campaigns"])
    }

    @Test("recover delayed create readback and timeout after update using recorded IDs only")
    func interrupted() async throws {
        let h = try AdsHarness()
        defer { h.cleanup() }
        let args = try h.grant(await h.plan(h.create))
        await h.server.fail(.readback)
        try await h.run(args, exit: 66)
        let status = try await h.run(["status", "--plan", args[2]])
        #expect(status[ads: "resourceID"] == "11" && status[ads: "status"] == "unknown")
        await h.server.fail(nil)
        let result = try await h.run(["reconcile", "--plan", args[2]])
        #expect(result[ads: "status"] == "complete")
        let update = try await h.plan(["budget", "--amount", "9"] + h.campaign)
        let grant = try h.grant(update)
        await h.server.fail(.timeout)
        try await h.run(grant, exit: 66)
        let original = await h.server.row("campaigns")["dailyBudget"]!
        await h.server.set("campaigns", "dailyBudget", ["value": ["amount": "12", "currency": "USD"]])
        let reconcile = ["reconcile", "--plan", grant[2]]
        let mismatch = try await h.run(reconcile)
        #expect(mismatch[ads: "status"] == "unknown")
        #expect(mismatch[ads: "lastEvent"][ads: "evidence"][ads: "observedBudget"][ads: "value"][ads: "amount"] == "12")
        #expect(try await h.run(reconcile) == mismatch)
        await h.server.set("campaigns", "dailyBudget", original)
        #expect(try await h.run(reconcile)[ads: "status"] == "complete")
        #expect(await h.server.writes == ["POST campaigns", "PUT campaigns/11"])
    }
}
