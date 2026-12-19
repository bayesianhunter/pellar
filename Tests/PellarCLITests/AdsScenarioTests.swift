import CryptoKit
import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing
@testable import PellarCLI

private actor AdsServer {
    enum Fault { case timeout, readback, wrongMarket, pagination, mixedCurrency, duplicate, wrongParent, empty,
                 throttled, throttledReset, refused, reuse, noMetrics, inactiveReport, missingRows, nullRows, wrongReportID }
    var fault: Fault?
    var roles = ["API Account Manager"]
    var writes: [String] = []
    var requests: [String] = []
    var objects: [String: [AdsFields]] = [:]
    var reads = 0
    var jump: (path: String, clock: AdsClock, to: String)?
    func jump(at path: String, _ clock: AdsClock, to time: String) { jump = (path, clock, time) }
    let ids = ["campaigns": 11, "adgroups": 22, "keywords": 33, "creatives": 44, "ads": 55]

    func fail(_ fault: Fault?) { self.fault = fault }
    func role(_ role: String) { roles = [role] }
    func set(_ resource: String, _ key: String, _ value: JSONValue) { objects[resource]?[0][key] = value }
    func row(_ resource: String) -> AdsFields { objects[resource]?.first ?? [:] }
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
        if path == "ad-accounts/77" {
            #expect(method == "GET")
            return try respond(["result": ["id": 77, "orgId": 8, "timezone": "Asia/Tokyo", "currency": "USD",
                "paymentModel": "PAYG", "productFeatures": ["APPSTORE_APP_MANUAL"], "systemStatusReasons": reasons(),
                "delegations": [["resourceType": "CONTENT_PROVIDER", "resourceId": "61"]]]])
        }
        if path == "apps/88" {
            if let jump, jump.path == path { jump.clock.set(jump.to) }
            return try respond(["result": ["id": "88", "appName": "Example", "availableStorefronts": ["US"]]])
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
            } else if path == "eligibilities/apps/query" {
                #expect(filters == [["field": "adamId", "operator": "EQUALS", "value": 88]])
                items = [["adamId": 88, "supplyPlacement": "APPSTORE_SEARCH_RESULTS", "supplySource": "APPSTORE",
                          "countryOrRegion": "US", "state": "ELIGIBLE"]]
            } else if path == "rejection-reasons/apps/query" {
                #expect(filters == [["field": "adamId", "operator": "EQUALS", "value": 88]])
                items = fault == .empty ? [] : [
                    ["id": 1, "adamId": 88, "creativeId": 44, "countryOrRegion": "CA"],
                    ["id": 2, "adamId": 88, "creativeId": 45, "countryOrRegion": "US"],
                    ["id": 3, "adamId": 88, "creativeId": 44, "supplyPlacement": "APPSTORE_TODAY_TAB"],
                    ["id": 4, "adamId": fault == .wrongParent ? 99 : 88, "creativeId": 44,
                     "countryOrRegion": "US", "reasonCode": "APP_NOT_ELIGIBLE", "comment": "private comment"],
                    ["id": 5, "adamId": 88, "creativeId": 44, "reasonType": "private prose"],
                ]
            } else {
                #expect(body[ads: "pagination"][ads: "fetchTotalCount"] == true)
                let all = (objects[resource] ?? []).map { fields in
                    var row = fields.filter { !["destination", "bidStrategy"].contains($0.key) }
                    row["systemStatusLimitingReasons"] = reasons()
                    return JSONValue.object(row)
                }
                let matches = all.filter { item in filters.allSatisfy { item[ads: $0[ads: "field"].adsString!] == $0[ads: "value"] } }
                items = fault == .duplicate ? matches + matches : matches
            }
            let page = Array(items.dropFirst(offset).prefix(1))
            let result: JSONValue = report ? ["rows": .array(page)] : .array(page)
            return try respond(["result": result, "pagination": ["totalCount": .int(items.count),
                "offset": .int(fault == .pagination ? offset + 1 : offset), "pageSize": .int(page.count)]])
        }
        let id = try #require(ids[resource])
        if method == "GET" {
            #expect(path == "\(resource)/\(id)")
            if fault == .readback, writes.last == "POST " + resource { throw URLError(.timedOut) }
            var row = try #require(objects[resource]?.first)
            if var targeting = row["targeting"]?.adsObject {
                targeting["supplySource"] = nil
                row["targeting"] = .object(targeting)
            }
            if fault == .wrongMarket { row["promotedObjectId"] = "99" }
            row["systemStatusLimitingReasons"] = reasons()
            return try respond(["result": .object(row)])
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
            if resource == "creatives" {
                row["systemStatus"] = "VALID"
                row["eligibility"] = ["status": "ELIGIBLE", "allowedGroups": [
                    ["supplyPlacement": ["APPSTORE_SEARCH_RESULTS"], "countryOrRegion": ["US"]]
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
        objects[resource] = [row]
        if fault == .timeout { throw URLError(.timedOut) }
        if fault == .wrongParent { row["adGroupId"] = 700 }
        return try respond(["result": .object(row)])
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
        if path == "reports/apps/searchterms/query" {
            #expect(body[ads: "options"] == .null)
        } else {
            #expect(body[ads: "options"] == ["includeRows": ["EMPTY_METRICS"]])
        }
        #expect(time[ads: "timeZone"] == "ORTZ" && time[ads: "granularity"] == (time[ads: "start"] == time[ads: "end"] ? .null : "DAILY"))
        if fault == .empty { return [] }
        let keyword: JSONValue = ["campaignId": 11, "adAccountId": 77, "adGroupId": 22, "id": 33, "text": "notes", "matchType": "BROAD"]
        switch path {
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

private struct AdsHarness {
    let failure = AdsFailure()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let server = AdsServer()
    let clock = AdsClock()
    let selection = ["--ad-account", "77", "--app", "88", "--country", "us"]
    let campaign = ["--campaign", "11"]
    var group: [String] { campaign + ["--group", "22"] }
    var keyword: [String] { group + ["--keyword", "33"] }
    var ad: [String] { group + ["--ad", "55"] }
    let schedule = ["--start", "2026-12-01T00:00:00.000", "--end", "2027-01-01T00:00:00.000"]
    var create: [String] { ["create-campaign", "--name", "Search", "--amount", "10"] + schedule }
    let dates = ["--start", "2026-12-01", "--end", "2026-12-14"]
    func file() -> String { root.appendingPathComponent(UUID().uuidString).path }

    init() throws {
        try SecureLocalFile.writePrivate(Data(P256.Signing.PrivateKey().pemRepresentation.utf8), to: root.appendingPathComponent("private-key.pem").path)
        let ids = "clientId SEARCHADS.test-client teamId SEARCHADS.test-team keyId fixture"
        try SecureLocalFile.writePrivate(Data(ids.utf8), to: root.appendingPathComponent("identifiers.txt").path)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func run(_ args: [String], exit: Int32 = 0) async throws -> JSONValue {
        let out = OutputLines(), err = OutputLines()
        let http = StoreResearchHTTP(fetch: { try await server.fetch($0) }, now: { [clock] in clock.now() })
        let credentials = ["status", "cancel"].contains(args[0]) ? [] : ["--ads-directory", root.path]
        let result = await ASCOverrides.$environment.withValue(["HOME": root.path]) {
            await StoreResearchOverrides.$http.withValue(http) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: ["ads"] + args + credentials + ["--json", "--non-interactive"],
                    channels: .init(out: { out.append($0) }, err: { err.append($0) }))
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
}

@Suite("Apple Ads paid search through the CLI")
struct AdsScenarioTests {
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
        try await h.run(args, exit: 66)
        try await h.run(["cancel", "--plan", args[2]], exit: 66)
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
