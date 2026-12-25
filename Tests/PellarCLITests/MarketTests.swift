import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarExecution
@testable import PellarCLI

private func runMarket(_ args: [String], exit: Int32 = 0, err: OutputLines = .init(), http: StoreResearchHTTP = .init(fetch: { _ in
    Issue.record("Offline request")
    throw URLError(.badURL)
})) async throws -> JSONValue {
    let out = OutputLines()
    let transport = ScriptedTransport(bodies: [])
    let code = await ASCOverrides.$transport.withValue(transport) {
        await StoreResearchOverrides.$http.withValue(http) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: ["market"] + args + ["--json", "--non-interactive"],
                                channels: .init(out: out.append, err: err.append))
        }
    }
    let result = try out.envelope()
    #expect(transport.requests.isEmpty)
    try #require(code == exit, "\(String(describing: result.error))")
    return result.data ?? .null
}

private func mock(_ body: String) -> ASCResponse { .init(statusCode: 200, body: Data(body.utf8)) }

/// Answers research requests. Each product page is refused `refusals` times first.
private func researchStore(_ requests: OutputLines, refusals: Int, headers: [String: String]) -> StoreResearchHTTP.Fetch {
    { request in
        let url = try #require(request.url), text = url.absoluteString
        requests.append(text)
        let id = try #require(text.firstMatch(of: /id=?(\d+)/)?.1)
        if url.host == "apps.apple.com" {
            if requests.lines.filter({ $0 == text }).count <= refusals { return .init(statusCode: 429, headers: headers) }
            return mock(#"<script id="serialized-server-data">{"data":[{"intent":{"id":"\#(id)","storefront":"nz"},"data":{"shelfMapping":{"mostRecentVersion":{"items":[{"primarySubtitle":"1.2"}]}}}}]}</script>"#)
        }
        if url.path == "/lookup" { return mock(#"{"resultCount":1,"results":[{"trackId":\#(id),"trackName":"Example"}]}"#) }
        return mock(#"{"feed":{"id":{"label":"\#(url)"},"entry":[{"id":{"label":"\#(id)"},"im:rating":{"label":"2"},"updated":{"label":"2024-02-11"},"content":{"label":"sample"}}]}}"#)
    }
}

private let appRows = (1...5).map { id in
    #"{"trackId":\#(id),"trackName":"Example \#(id)","sellerName":"Seller","averageUserRating":3.5,"userRatingCount":70,"currentVersionReleaseDate":"2019-01-01T00:00:00Z","releaseDate":"2024-02-01T00:00:00Z"}"#
}.joined(separator: ",")
private let sampleApps = #"{"resultCount":5,"results":[\#(appRows)]}"#

@Suite("Market discovery")
struct MarketTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test("country-only discovery uses public charts and searches without claiming measured demand")
    func countryOnly() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("sample.json").path
        let result = try await runMarket(["scan", "--country", "NZ", "--output", path], http: .init(fetch: { request in
            let url = try #require(request.url)
            #expect(url.host == "itunes.apple.com" && request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            if url.path.contains("rss") {
                return mock(#"{"feed":{"id":{"label":"\#(url)"},"entry":[{"id":{"attributes":{"im:id":"42"}},"im:name":{"label":"Example | trail map"}}]}}"#)
            }
            #expect(url.path == "/search")
            return mock(sampleApps)
        }))
        #expect(result[ads: "status"] == "captured")
        let data = try await runMarket(["report", "--snapshot", path, "--all-terms"])
        let market = try #require(data[ads: "markets"].adsArray?.first)
        #expect(market[ads: "queries"] == 1)
        let term = try #require(market[ads: "terms"].adsArray?.first)
        #expect(term[ads: "term"] == "trail map")
        #expect(term[ads: "trend"][ads: "popularity"] == .null)
        #expect(term[ads: "screen"] == "insufficient")
    }

    @Test("chart seeds, rate limiting, offline report and partial recovery")
    func recovery() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first").path
        let second = root.appendingPathComponent("second").path
        let args = ["scan", "--country", "nz", "--genre", "SPORTS", "--term", "a+b", "--depth", "1"]
        let partial = try await runMarket(args + ["--output", first], http: .init(fetch: { request in
            let url = try #require(request.url)
            #expect(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == nil)
            if url.path.contains("rss") {
                return mock(#"{"feed":{"id":{"label":"\#(url)"},"entry":[{"id":{"attributes":{"im:id":"42"}},"im:name":{"label":"Example | trail map"}}]}}"#)
            }
            #expect(url.absoluteString.contains("a%2Bb"))
            return .init(statusCode: 429, headers: ["Retry-After": "17"])
        }))
        #expect(partial[ads: "status"] == "partial")
        #expect(partial[ads: "failures"].adsArray?.first?[ads: "retryAfterSeconds"] == 17)
        let complete = try await runMarket(args + ["--output", second, "--reuse", first], http: .init(fetch: { request in
            #expect(request.url?.path == "/search")
            return mock(sampleApps)
        }))
        #expect(complete[ads: "records"] == 3)
        let report = try await runMarket(["report", "--snapshot", second])
        let market = try #require(report[ads: "markets"].adsArray?.first)
        #expect(market[ads: "queries"] == 2 && market[ads: "uniqueApps"] == 5)
        #expect(market[ads: "overlapTopFive"][ads: "1"] == ["a+b", "trail map"])
        #expect(market[ads: "terms"].adsArray?.first?[ads: "screen"] == "insufficient")
        _ = try await runMarket(args + ["--output", first], exit: 64)
        _ = try await runMarket(["report", "--snapshot", first, "--compare", second], exit: 64)
        _ = try await runMarket(args + ["--output", second + ".other", "--reuse", first, "--limit", "20"], exit: 64)
    }

    @Test("replay preserves unknown demand, detects growth and isolates countries")
    func comparison() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ country: String, day: String, score: Int) async throws -> String {
            let base = root.appendingPathComponent(country + day).path
            let query = try PopularityQuery(genre: "SPORTS", month: nil, weekStart: "2024-02-\(day)", terms: [], limit: 100)
            let rows = try JSONDecoder().decode([PopularitySample.Row].self, from: Data("""
            [{"countryOrRegion":"\(country)","genre":"SPORTS","week":"2024-02-\(day)","searchTerm":"trail","rankInGenre":1,"searchPopularity1to100":\(score)},
             {"countryOrRegion":"\(country)","genre":"SPORTS","week":"2024-02-\(day)","searchTerm":"test","searchPopularity1to100":32}]
            """.utf8))
            let sample = try StoreObservation(market: StoreMarket(appID: "1", country: country), at: Date(timeIntervalSince1970: 1_709_300_000),
                                              evidence: .popularity(PopularitySample(query: query, rows: rows, accountID: 22)))
            try CanonicalJSON.data(for: sample).write(to: URL(fileURLWithPath: base + ".aso"))
            try Data(sampleApps.utf8).write(to: URL(fileURLWithPath: base + ".json"))
            let manifest: JSONValue = ["country": .string(country), "capturedAt": .string("2024-02-\(day)T15:00:00Z"), "files": [
                ["kind": "aso", "path": .string(base + ".aso")],
                ["kind": "search", "term": "trail", "limit": 15, "path": .string(base + ".json")],
                ["kind": "search", "term": "unknown", "limit": 15, "path": .string(base + ".json")]
            ]]
            try CanonicalJSON.data(for: manifest).write(to: URL(fileURLWithPath: base + ".manifest"))
            let imported = try await runMarket(["replay", "--manifest", base + ".manifest", "--output", base])
            #expect(imported[ads: "status"] == "captured")
            return base
        }
        let past = try await make("NZ", day: "11", score: 50)
        let now = try await make("NZ", day: "18", score: 60)
        let other = try await make("IE", day: "18", score: 47)
        let report = try await runMarket(["report", "--snapshot", now, "--baseline", past, "--compare", other, "--pair", "trail=trail", "--pair", "trail=missing", "--gaps-only"])
        let pairs = try #require(report[ads: "pairedSupply"].adsArray)
        #expect(pairs[0][ads: "sameDayLimitAndAdequate"] == true)
        #expect(pairs[1][ads: "other"][ads: "supply"] == .null)
        let markets = try #require(report[ads: "markets"].adsArray)
        let row = try #require(markets[0][ads: "terms"].adsArray?.first)
        #expect(markets[1][ads: "terms"] == [])
        #expect(row[ads: "popularityChange"] == 10)
        #expect(row[ads: "signals"].adsArray?.contains("growth_without_more_strong_apps") == true)
        #expect(row[ads: "supply"][ads: "sellerHHI"] == 1)
        #expect(markets[0][ads: "categories"].adsArray?.first?[ads: "demandRows"] == 2)
        let strict = try await runMarket(["report", "--snapshot", now, "--min-ratings", "100", "--gaps-only"])
        #expect(strict[ads: "markets"].adsArray?.first?[ads: "terms"] == [])
    }

    @Test("a short rate limit is waited out once per request, any other stops the run", arguments: [
        (["Retry-After": "12"], 1, ["12", "12"]), (["Retry-After": "60"], 1, ["60", "60"]), (["Retry-After": "0"], 1, ["0", "0"]),
        (["Retry-After": "12"], 2, ["12"]), (["Retry-After": "61"], 1, []), (["Retry-After": "soon"], 1, []), ([:], 1, [])
    ] as [([String: String], Int, [String])])
    func waitsOnce(headers: [String: String], refusals: Int, expected: [String]) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("limited").path
        let requests = OutputLines(), waits = OutputLines(), paces = OutputLines(), notices = OutputLines()
        let http = StoreResearchHTTP(fetch: researchStore(requests, refusals: refusals, headers: headers), pace: { paces.append("pace") }, wait: {
            waits.append(String($0))
            // A process killed during the pause leaves everything read so far.
            let kept = try MarketSnapshot.read(path)
            #expect(kept.records.count == (waits.lines.count == 1 ? 2 : 5) && kept.failures == [["source": "checkpoint", "reason": "unfinished"]])
        })
        let data = try await runMarket(["research", "--country", "NZ", "--app", "42", "--app", "43", "--pages", "1", "--output", path], err: notices, http: http)
        #expect(waits.lines == expected && notices.lines.count == expected.count)
        #expect(notices.lines.allSatisfy { $0.contains("pause of \(expected[0]) s") })
        #expect(paces.lines.count == requests.lines.count - 1)
        let saved = try MarketSnapshot.read(path)
        if expected.count == 2 {
            #expect(data[ads: "status"] == "captured" && saved.records.count == 6 && requests.lines.count == 8)
        } else {
            // The first app keeps its listing and reviews. Nothing else is requested after the refusal.
            #expect(data[ads: "status"] == "partial" && saved.records.map(\.source) == ["lookup", "reviews"])
            #expect(requests.lines.count == 3 + expected.count)
            #expect(saved.failures.allSatisfy { $0["reason"] == "rate_limited" } && saved.failures.first?["source"] == "product")
        }
    }

    @Test("a run pauses for at most ten minutes in all")
    func waitsInAll() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("long").path, waits = OutputLines()
        let apps = (101...112).flatMap { ["--app", String($0)] }
        let http = StoreResearchHTTP(fetch: researchStore(OutputLines(), refusals: 1, headers: ["Retry-After": "60"]), wait: { waits.append(String($0)) })
        let data = try await runMarket(["research", "--country", "NZ", "--pages", "1", "--output", path] + apps, http: http)
        let saved = try MarketSnapshot.read(path)
        #expect(waits.lines.count == 10 && data[ads: "status"] == "partial")
        #expect(saved.records.filter { $0.source == "product" }.count == 10 && saved.records.last?.id == 111)
        #expect(saved.failures.first?["retryAfterSeconds"] == 60 && saved.failures.allSatisfy { $0["reason"] == "rate_limited" })
    }

    @Test("a snapshot that does not exist yet is not reported as a permission problem")
    func missingSnapshot() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = root.appendingPathComponent("shared").path
        try #require(FileManager.default.createFile(atPath: shared, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o644]))
        func message(_ path: String) -> String? {
            do { _ = try MarketSnapshot.read(path) } catch { return (error as? OpsError)?.message }
            return nil
        }
        let absent = try #require(message(root.appendingPathComponent("absent").path)), unsafe = try #require(message(shared))
        #expect(absent.contains("A run in progress writes it") && !absent.contains("0600"))
        #expect(unsafe.contains("0600"))
    }

    @Test("reviews use bounded pages and public version labels, portfolios ignore artist headers")
    func research() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("evidence").path
        let data = try await runMarket(["research", "--country", "NZ", "--app", "42", "--pages", "3", "--output", path],
            http: .init(fetch: { request in
                let url = try #require(request.url)
                #expect(url.scheme == "https" && request.httpMethod == "GET")
                if url.host == "apps.apple.com" {
                    return mock(#"<script id="serialized-server-data">{"data":[{"intent":{"id":"42","storefront":"nz"},"data":{"shelfMapping":{"mostRecentVersion":{"items":[{"primarySubtitle":"1.2"}]},"information":{"items":[{"title":"Purchases","items":[{"$kind":"textPair","leadingText":"Monthly","trailingText":"$1"}]}]}}}}]}</script>"#)
                }
                if url.path == "/lookup" {
                    if url.absoluteString.contains("id=99") {
                        return mock(#"{"resultCount":2,"results":[{"artistId":99},{"trackId":42,"artistId":99,"trackName":"Example"}]}"#)
                    }
                    return mock(#"{"resultCount":1,"results":[{"trackId":42,"trackName":"Example","artistId":99}]}"#)
                }
                let second = url.path.contains("page=2")
                #expect(!url.path.contains("page=3"))
                let link = second ? "" : #"{"attributes":{"rel":"next","href":"https://example.invalid"}}"#
                return mock(#"{"feed":{"id":{"label":"\#(url)"},"link":[\#(link)],"entry":[{"author":{"name":"excluded"},"id":{"label":"\#(second)"},"im:version":{"label":"1.2"},"im:rating":{"label":"2"},"updated":{"label":"2024-02-11"},"content":{"label":"sample"}}]}}"#)
            }))
        #expect(data[ads: "records"] == 5 && data[ads: "status"] == "captured")
        let bytes = try String(contentsOfFile: path, encoding: .utf8)
        #expect(!bytes.contains("excluded") && !bytes.contains("example.invalid"))
        #expect(bytes.contains("Monthly") && bytes.contains("1.2"))
        // The feed offers another page every time, but only the requested number is read.
        let feeds = OutputLines()
        _ = try await runMarket(["research", "--country", "NZ", "--app", "42", "--pages", "2", "--output", path + ".bounded"], http: .init(fetch: { request in
            let url = try #require(request.url)
            guard url.path.contains("customerreviews") else { return .init(statusCode: 404) }
            feeds.append(url.path)
            let entry = #"{"id":{"label":"\#(feeds.lines.count)"},"im:rating":{"label":"2"},"updated":{"label":"2024-02-11"},"content":{"label":"sample"}}"#
            return mock(#"{"feed":{"id":{"label":"\#(url)"},"link":[{"attributes":{"rel":"next","href":"https://example.invalid"}}],"entry":\#(entry)}}"#)
        }))
        // Each of those pages held one review, which Apple sends without its array.
        let kept = try MarketSnapshot.read(path + ".bounded").records.flatMap { $0.reviews ?? [] }.map(\.id)
        #expect(feeds.lines.count == 2 && kept == ["1", "2"])
    }

    @Test("absent reviews, wrong storefront and truncated searches cannot create opportunities")
    func missing() throws {
        var record = MarketRecord(source: "reviews", capturedAt: "2024-02-18T00:00:00Z", url: "https://example.invalid/nz")
        let empty = Data(#"{"feed":{"id":{"label":"https://example.invalid/nz"}}}"#.utf8)
        try record.parseFeed(empty)
        #expect(record.reviews == nil && record.unavailable == "feed_without_entries")
        record.url = "https://example.invalid/ie"
        #expect(throws: OpsError.self) { try record.parseFeed(empty) }
        var sample = MarketRecord(source: "search", capturedAt: record.capturedAt, url: record.url, term: "trail", limit: 15)
        try sample.parseApps(Data(#"{"resultCount":1,"results":[{"trackId":1,"trackName":"Trail"}]}"#.utf8))
        let supply = Supply(sample, term: "trail", minRatings: 50, strongRatings: 1000)
        #expect(!supply.adequate && supply.sellerHHI == nil && supply.votesKnown == 0)
        #expect(supply.top.first?.rating == nil && supply.low == 0)
        #expect(throws: OpsError.self) { try sample.parseApps(Data(#"{"resultCount":5,"results":[]}"#.utf8)) }
    }

    @Test("vote thresholds, hyphenated words, Turkish capitals and odd optional fields")
    func smallStore() throws {
        var sample = MarketRecord(source: "search", capturedAt: "2024-02-18T00:00:00Z", url: "", term: "ışık", limit: 15)
        let rows = [(960, 4.8), (900, 4.7), (90, 3.0), (80, 3.1), (70, 4.0)].enumerated().map { index, app in
            #"{"trackId":\#(index + 1),"trackName":"IŞIK Wi-Fi Ölçer - Kolay","averageUserRating":\#(app.1),"userRatingCount":\#(app.0),"price":"odd","supportedDevices":7}"#
        }
        try sample.parseApps(Data(#"{"resultCount":5,"results":[\#(rows.joined(separator: ","))]}"#.utf8))
        let usual = Supply(sample, term: "ışık", minRatings: 50, strongRatings: 1000)
        #expect(usual.strong == 0 && usual.adequate && usual.low == 2)
        #expect(Supply(sample, term: "ışık", minRatings: 50, strongRatings: 500).strong == 2)
        #expect(usual.top.allSatisfy(\.titleContainsTerm) && usual.titlePhrases == ["IŞIK Wi-Fi Ölçer", "Kolay"])
        // Newcomers count over every result, and a longer list changes no score.
        var long = MarketRecord(source: "search", capturedAt: "2024-02-18T00:00:00Z", url: "", term: "trail", limit: 15)
        let dates = ["2024-01-01", "2023-06-01", "2020-01-01", "2020-01-01", "2020-01-01", "2024-02-01", "2024-02-10"]
        let entries = dates.enumerated().map { #"{"trackId":\#($0 + 1),"trackName":"App","averageUserRating":4.8,"userRatingCount":\#($0 == 1 ? 60 : 3),"releaseDate":"\#($1)T00:00:00Z"}"# }
        try long.parseApps(Data(#"{"resultCount":7,"results":[\#(entries.joined(separator: ","))]}"#.utf8))
        let short = Supply(long, term: "trail", minRatings: 50, strongRatings: 1000), full = Supply(long, term: "trail", minRatings: 50, strongRatings: 1000, rows: 200)
        #expect(short.newcomers == 4 && short.newcomersWithFewRatings == 3 && short.recentIDs == [1])
        // Without dates the count is unknown, and missing votes are not few votes.
        func newcomers(_ app: String) throws -> Supply {
            var record = MarketRecord(source: "search", capturedAt: "2024-02-18T00:00:00Z", url: "", term: "trail", limit: 15)
            try record.parseApps(Data(#"{"resultCount":1,"results":[{"trackId":1,"trackName":"App"\#(app)}]}"#.utf8))
            return Supply(record, term: "trail", minRatings: 50, strongRatings: 1000)
        }
        let undated = try newcomers(""), unrated = try newcomers(#","releaseDate":"2024-02-01T00:00:00Z""#)
        #expect(undated.newcomers == nil && undated.newcomersWithFewRatings == nil)
        #expect(unrated.newcomers == 1 && unrated.newcomersWithFewRatings == 0)
        #expect(short.top.count == 5 && full.top.count == 7 && full.strong == short.strong && full.rated == short.rated && full.sellerHHI == short.sellerHHI)
        #expect(usual.games == 0 && sample.apps?.first?.price == nil && titleParts("Mots-croisés: jeu – fun") == ["Mots-croisés", "jeu", "fun"])
    }

    @Test("live searches show local titles, and a redirect names its target")
    func localSearch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let seen = OutputLines(), path = root.appendingPathComponent("scan").path
        let result = try await runMarket(["scan", "--country", "TH", "--skip-charts", "--term", "trail", "--output", path], http: .init(fetch: { request in
            seen.append(request.url?.query ?? "")
            return mock(#"{"resultCount":1,"results":[{"trackId":1,"trackName":"Trail","genreIds":["6014"]}]}"#)
        }))
        let saved = try MarketSnapshot.read(path)
        #expect(result[ads: "status"] == "captured" && seen.lines.count == 1 && seen.lines[0].contains("lang=th") && saved.records[0].language == "th")
        // Only the given term was searched, so no category is recorded.
        #expect(saved.recipe["genres"] == [] && saved.recipe["depth"] == 0)
        #expect(try !MarketDiscovery.searchURL("JP", "trail", 15, media: true).contains("lang="))
        let report = try await runMarket(["report", "--snapshot", path, "--all-terms"])
        #expect(report[ads: "markets"].adsArray?.first?[ads: "terms"].adsArray?.first?[ads: "cautions"].adsArray?.contains("games_in_top_five") == true)
        _ = try await runMarket(["report", "--snapshot", path, "--rows", "4"], exit: 64)

        let moved = try await runMarket(["scan", "--country", "NZ", "--skip-charts", "--term", "trail", "--output", path + ".moved"], http: .init(fetch: { _ in
            .init(statusCode: 302, headers: ["Location": "https://example.invalid/elsewhere"], body: Data())
        }))
        #expect(moved[ads: "failures"].adsArray?.first?[ads: "redirect"] == "https://example.invalid/elsewhere")
    }

    private func store(_ name: String, country: String = "NZ", _ records: [MarketRecord]) throws -> String {
        let path = root.appendingPathComponent(name).path
        let snapshot = MarketSnapshot(schema: "pellar/market/1", country: country, recipe: [:], records: records)
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: snapshot), at: path, replacingExisting: false)
        return path
    }

    private func search(at date: String = "2024-02-18T00:00:00Z", media: Bool = true) throws -> MarketRecord {
        var row = MarketRecord(source: "search", capturedAt: date, url: try MarketDiscovery.searchURL("NZ", "trail", 15, media: media),
                               term: "trail", limit: 15)
        try row.parseApps(Data(sampleApps.utf8))
        return row
    }

    private func demand(_ source: String, _ period: String) -> MarketRecord {
        .init(source: source, capturedAt: "2024-02-18T00:00:00Z", url: "https://example.invalid/\(source)",
              demand: [MarketDemand("SPORTS", "trail", period, 60, 1)])
    }

    @Test("a query with two demand sources counts once per category")
    func categoryCounts() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try store("two", [search(), demand("ads", "2024-02-18"), demand("other", "2024-02-18")])
        let market = try #require(try await runMarket(["report", "--snapshot", path])[ads: "markets"].adsArray?.first)
        #expect(market[ads: "terms"].adsArray?.count == 2)
        let category = try #require(market[ads: "categories"].adsArray?.first)
        for field in ["demandRows", "sampled", "evaluated", "matches", "supplyLeads"] { #expect(category[ads: field] == 1, "\(field)") }
    }

    @Test("pairs align only with the same media filter and UTC day", arguments: [
        (true, "2024-02-18T23:00:00Z", true), (false, "2024-02-18T23:00:00Z", false),
        (true, "2024-02-19T05:00:00+09:00", true), (true, "2024-02-18T20:00:00-07:00", false)
    ])
    func alignment(media: Bool, date: String, aligned: Bool) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try store("home", [search()])
        let other = try store("other", country: "IE", [search(at: date, media: media)])
        let report = try await runMarket(["report", "--snapshot", home, "--compare", other, "--pair", "trail=trail"])
        #expect(report[ads: "pairedSupply"].adsArray?.first?[ads: "sameDayLimitAndAdequate"] == .bool(aligned))
    }

    @Test("the latest search is chosen by instant, not by timestamp text")
    func latestSearch() throws {
        let older = try search(at: "2024-02-18T09:00:00+09:00"), newer = try search(at: "2024-02-18T05:00:00Z")
        for rows in [[older, newer], [newer, older]] {
            let index = try MarketIndex(MarketSnapshot(schema: "pellar/market/1", country: "NZ", recipe: [:], records: rows))
            #expect(index.searches["trail"]?.capturedAt == newer.capturedAt)
            #expect(index.duplicateSearches == ["trail"])
        }
        #expect(marketDate("2024-02-18T00:00:00.500Z") != marketDate("2024-02-18T00:00:00Z"))
    }

    @Test("weekly and monthly demand cannot share a snapshot")
    func mixedPeriods() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mixed = try store("mixed", [demand("ads", "2024-02-18"), demand("ads", "2024-01")])
        _ = try await runMarket(["report", "--snapshot", mixed], exit: 64)
        var files = [JSONValue]()
        for (month, week) in [("2024-01", nil), (nil, "2024-02-18"), ("2024-02", nil)] as [(String?, String?)] {
            let period = month.map { #""month":"\#($0)""# } ?? #""week":"\#(week ?? "")""#
            let row = try JSONDecoder().decode(PopularitySample.Row.self, from: Data(
                #"{"countryOrRegion":"NZ","genre":"SPORTS",\#(period),"searchTerm":"trail","rankInGenre":1,"searchPopularity1to100":60}"#.utf8))
            let query = try PopularityQuery(genre: "SPORTS", month: month, weekStart: week, terms: [], limit: 10)
            let sample = try StoreObservation(market: StoreMarket(appID: "1", country: "NZ"), at: Date(timeIntervalSince1970: 1_709_300_000),
                                              evidence: .popularity(PopularitySample(query: query, rows: [row], accountID: 22)))
            let path = root.appendingPathComponent(month ?? week ?? "").path
            try CanonicalJSON.data(for: sample).write(to: URL(fileURLWithPath: path))
            files.append(["kind": "aso", "path": .string(path)])
        }
        let (result, output) = try await replay(files)
        #expect(result[ads: "status"] == "partial" && result[ads: "records"] == 2)
        #expect(result[ads: "failures"].adsArray?.map { $0[ads: "reason"] } == ["mixed_period_lengths"])
        let report = try await runMarket(["report", "--snapshot", output, "--all-terms"])
        #expect(report[ads: "markets"].adsArray?.first?[ads: "terms"].adsArray?.first?[ads: "trend"][ads: "period"] == "2024-02")
    }

    @Test("replayed reviews are kept once per app")
    func duplicateReviews() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func page(_ app: Int, _ page: Int, _ ids: [Int]) throws -> JSONValue {
            let entries = ids.map { #"{"id":{"label":"\#($0)"},"im:rating":{"label":"2"},"updated":{"label":"2024-02-11"},"content":{"label":"sample"}}"# }
            let path = root.appendingPathComponent("\(app)-\(page)-\(ids.count)").path
            try Data(#"{"feed":{"id":{"label":"\#(MarketDiscovery.reviewsURL("NZ", app, page))"},"entry":[\#(entries.joined(separator: ","))]}}"#.utf8)
                .write(to: URL(fileURLWithPath: path))
            return ["kind": "reviews", "id": .int(app), "page": .int(page), "path": .string(path)]
        }
        let first = try page(42, 1, [1, 2])
        let (result, output) = try await replay([first, page(42, 2, [2, 3, 4]), first, page(43, 1, [1, 2])])
        #expect(result[ads: "failures"].adsArray?.map { $0[ads: "reason"] } == ["duplicate_reviews"])
        #expect(try MarketSnapshot.read(output).records.map { $0.reviews?.map(\.id) } == [["1", "2"], ["3", "4"], ["1", "2"]])
    }

    private func replay(_ files: [JSONValue]) async throws -> (JSONValue, String) {
        let manifest = root.appendingPathComponent("manifest").path, output = root.appendingPathComponent("replayed").path
        try CanonicalJSON.data(for: ["country": "NZ", "capturedAt": "2024-02-18T00:00:00Z", "files": .array(files)] as JSONValue)
            .write(to: URL(fileURLWithPath: manifest))
        return (try await runMarket(["replay", "--manifest", manifest, "--output", output]), output)
    }

    @Test("replay reads saved ASO searches, charts and product pages and rejects another storefront")
    func importKinds() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func save(_ name: String, _ text: String) throws -> JSONValue {
            let url = root.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return .string(url.path)
        }
        let chart = #"{"feed":{"id":{"label":"\#(MarketDiscovery.chartURL("NZ", 6004))"},"entry":[{"id":{"attributes":{"im:id":"42"}},"im:name":{"label":"Trail"},"im:releaseDate":{"label":"2024-02-01T00:00:00-07:00"}}]}}"#
        func page(_ store: String) -> String {
            #"<script id="serialized-server-data">{"data":[{"intent":{"id":"42","storefront":"\#(store)"},"data":{"shelfMapping":{"mostRecentVersion":{"items":[{"primarySubtitle":"1.2"}]}}}}]}</script>"#
        }
        let games = sampleApps.replacingOccurrences(of: #""trackId":1"#, with: #""trackId":1,"primaryGenreName":"Games","genreIds":["6014"]"#)
        let http = StoreResearchHTTP(fetch: { request in
            request.url?.path == "/search" ? mock(games) : mock(#"{"resultCount":1,"results":[{"trackId":1,"trackName":"Own"}]}"#)
        })
        let market = try StoreMarket(appID: "1", country: "NZ")
        let sample = try await http.observe(market: market, terms: ["trail"], competitors: [], limit: 15)
        let aso = try save("aso", String(decoding: CanonicalJSON.data(for: sample), as: UTF8.self))
        let (result, output) = try await replay([
            ["kind": "aso", "path": aso], ["kind": "chart", "id": 6004, "path": save("chart", chart)],
            ["kind": "product", "id": 42, "path": save("page", page("nz"))], ["kind": "product", "id": 42, "path": save("wrong", page("ie"))],
            ["kind": "chart", "id": 6005, "path": save("other", chart)]
        ])
        #expect(result[ads: "records"] == 3 && result[ads: "failures"].adsArray?.count == 2)
        let records = try MarketSnapshot.read(output).records
        #expect(records.map(\.source) == ["asoSearch", "chart", "product"])
        #expect(records[0].apps?.count == 5 && records[1].genre == "SPORTS" && records[2].product?.versions.first?.primarySubtitle == "1.2")
        let report = try #require(try await runMarket(["report", "--snapshot", output])[ads: "markets"].adsArray?.first)
        #expect(report[ads: "queries"] == 1 && report[ads: "categories"].adsArray?.first { $0[ads: "genre"] == "SPORTS" }?[ads: "recentChartIDs"] == [42])
        #expect(records[0].apps?.first?.genreIds == nil)
        let older = try search(at: "2024-02-17T00:00:00Z")
        let mixed = try store("mixed", [older, records[0]])
        for path in [output, mixed] {
            let data = try await runMarket(["report", "--snapshot", path])
            let term = try #require(data[ads: "markets"].adsArray?.first?[ads: "terms"].adsArray?.first)
            #expect(term[ads: "supply"][ads: "games"] == 1)
            #expect(term[ads: "supply"][ads: "gameGenreUnknown"] == 4)
            #expect(term[ads: "cautions"].adsArray?.contains("games_in_top_five") == true)
        }
    }

    @Test("search leads recognize a game by primary name only when genre IDs are unavailable")
    func gameLeads() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var row = try search()
        let apps = sampleApps
            .replacingOccurrences(of: #""trackId":1"#, with: #""trackId":1,"primaryGenreName":"Games","genreIds":[]"#)
            .replacingOccurrences(of: #""trackId":2"#, with: #""trackId":2,"primaryGenreName":"Games","genreIds":["6004"]"#)
        try row.parseApps(Data(apps.utf8))
        let args = ["leads", "--snapshot", try store("games", [row]), "--kind", "fast_start"]
        for (options, expected) in [([String](), 4), (["--games"], 5), (["--genre", "GAMES"], 1)] {
            let data = try await runMarket(args + options)
            #expect(data[ads: "leads"].adsArray?.first?[ads: "matching"] == .int(expected))
        }
    }

    @Test("new product age allows a full additional year for the established product comparison")
    func ageBounds() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let args = ["leads", "--snapshot", try store("ages", [search()]), "--new-days"]
        for age in [0, Int.max - 364, Int.max] {
            _ = try await runMarket(args + [String(age)], exit: 64)
        }
        let data = try await runMarket(args + [String(Int.max - 365)])
        #expect(data[ads: "coverage"][ads: "newcomers"] == 5)
    }

    @Test("an interrupted scan leaves a checkpoint that --reuse continues")
    func checkpoint() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("live").path, stopped = root.appendingPathComponent("stopped").path
        let terms = (1...22).flatMap { ["--term", String(format: "trail %02d", $0)] }
        let args = ["scan", "--country", "NZ", "--genre", "SPORTS", "--depth", "0", "--skip-charts"] + terms
        // Each request sees the file a killed process would leave behind.
        let done = try await runMarket(args + ["--output", output], http: .init(fetch: { request in
            let term = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "term" }?.value
            let earlier = try #require(term.flatMap { Int($0.suffix(2)) }) - 1
            #expect(try (earlier < 10 ? 0 : MarketSnapshot.read(output).records.count) == earlier / 10 * 10)
            #expect(FileManager.default.fileExists(atPath: output) == (earlier >= 10))
            if earlier == 20 { try FileManager.default.copyItem(atPath: output, toPath: stopped) }
            return mock(sampleApps)
        }))
        #expect(done[ads: "status"] == "captured" && done[ads: "records"] == 22)
        #expect(try MarketSnapshot.read(output).failures.isEmpty)
        let partial = try MarketSnapshot.read(stopped)
        #expect(partial.records.count == 20 && partial.failures == [["source": "checkpoint", "reason": "unfinished"]])
        let requests = OutputLines()
        let resumed = try await runMarket(args + ["--output", stopped + ".next", "--reuse", stopped], http: .init(fetch: { request in
            requests.append(request.url?.absoluteString ?? "")
            return mock(sampleApps)
        }))
        #expect(resumed[ads: "status"] == "captured" && resumed[ads: "records"] == 22)
        #expect(requests.lines.count == 2)
    }

    @Test("a pause in a resumed scan keeps the reused searches that come later")
    func pauseKeepsLaterReused() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        @Sendable func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        let args = ["scan", "--country", "NZ", "--genre", "SPORTS", "--depth", "0", "--skip-charts"]
            + ["one", "two", "three", "empty"].flatMap { ["--term", $0] }
        _ = try await runMarket(args + ["--output", path("first")], http: .init(fetch: { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("term=one") { return .init(statusCode: 503) }
            return mock(url.contains("term=empty") ? #"{"resultCount":0,"results":[]}"# : sampleApps)
        }))
        let tries = OutputLines()
        _ = try await runMarket(args + ["--output", path("second"), "--reuse", path("first")], http: .init(fetch: { _ in
            tries.append("try")
            return tries.lines.count == 1 ? .init(statusCode: 429, headers: ["Retry-After": "5"]) : mock(sampleApps)
        }, wait: { _ in try FileManager.default.copyItem(atPath: path("second"), toPath: path("stopped")) }))
        // Only usable answers are carried along. The empty one is asked for again.
        #expect(try MarketSnapshot.read(path("stopped")).records.compactMap(\.term).sorted() == ["three", "two"])
        #expect(try MarketSnapshot.read(path("second")).records.compactMap(\.term).sorted() == ["empty", "one", "three", "two"])
        let requests = OutputLines()
        let done = try await runMarket(args + ["--output", path("third"), "--reuse", path("stopped")], http: .init(fetch: { request in
            requests.append(request.url?.absoluteString ?? "")
            return mock(sampleApps)
        }))
        #expect(done[ads: "status"] == "captured" && requests.lines.count == 2)
        #expect(requests.text.contains("term=one") && requests.text.contains("term=empty"))
    }

    @Test("a checkpoint never replaces a file that appeared during the run")
    func checkpointCollision() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("taken").path
        let terms = (1...12).flatMap { ["--term", "trail \($0)"] }
        let requests = OutputLines()
        _ = try await runMarket(["scan", "--country", "NZ", "--genre", "SPORTS", "--depth", "0", "--skip-charts", "--output", output] + terms, exit: 78,
                                http: .init(fetch: { _ in
            // Written once, before the checkpoint after the tenth request. Nothing restores it afterwards.
            requests.append("")
            if requests.lines.count == 1 { try Data("other".utf8).write(to: URL(fileURLWithPath: output)) }
            return mock(sampleApps)
        }))
        #expect(try String(contentsOfFile: output, encoding: .utf8) == "other")
    }

    @Test("a chart sampled twice counts once, and a search from another storefront is refused")
    func repeatedChart() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func chart(_ id: Int, _ day: String, _ apps: [Int]) -> MarketRecord {
            .init(source: "chart", capturedAt: "2024-02-\(day)T00:00:00Z", url: MarketDiscovery.chartURL("NZ", id), genre: "NEW_PUBLICATION", id: id,
                  chart: apps.enumerated().map { .init(id: $1, title: "App \($1)", rank: $0 + 1, releaseDate: "2024-02-01T00:00:00Z") })
        }
        // 1 is on both charts of the category. The older sample of the first chart is ignored wherever it stands.
        let rows = [chart(6009, "18", [1, 2]), chart(6021, "18", [1, 3]), chart(6009, "17", [4, 5, 6])]
        for (i, records) in [rows, rows.reversed()].enumerated() {
            let market = try await runMarket(["report", "--snapshot", store("charts\(i)", records)])[ads: "markets"].adsArray?.first
            let category = try #require(market?[ads: "categories"].adsArray?.first)
            #expect(category[ads: "chartRows"] == 4 && category[ads: "recentChartIDs"] == [1, 2, 3])
        }
        // Explicit queries over several categories belong to none of them, and the filter still reaches them.
        let loose = try await runMarket(["report", "--snapshot", store("loose", [search()]), "--genre", "unassigned"])[ads: "markets"].adsArray?.first
        #expect(loose?[ads: "terms"].adsArray?.map { $0[ads: "genre"] } == ["UNASSIGNED"])
        var files = [JSONValue]()
        for code in ["nz", "ie"] {
            let path = root.appendingPathComponent(code).path
            try Data(#"{"resultCount":1,"results":[{"trackId":1,"trackName":"One","trackViewUrl":"https://apps.apple.com/\#(code)/app/id1"}]}"#.utf8)
                .write(to: URL(fileURLWithPath: path))
            files.append(["kind": "search", "term": .string(code), "limit": 15, "path": .string(path)])
        }
        let result = try await replay(files).0
        #expect(result[ads: "records"] == 1 && result[ads: "failures"].adsArray?.map { $0[ads: "file"] } == [.string(root.appendingPathComponent("ie").path)])
    }

    @Test("a missing week or conflicting reading is never imputed")
    func history() throws {
        let end = "2024-02-18"
        let date = try Date.ISO8601FormatStyle().year().month().day().parse(end)
        let rows = (0..<52).map { i in
            MarketDemand("SPORTS", "trail", date.addingTimeInterval(-604800 * Double(i)).formatted(.iso8601.year().month().day()), 80 - i, nil)
        }
        #expect(Trend(rows, end: end).yearMedian == 54.5)
        #expect(Trend(Array(rows.dropLast()), end: end).yearMedian == nil)
        let conflict = Trend(rows + [MarketDemand("SPORTS", "trail", end, 8, nil)], end: end)
        #expect(conflict.popularity == nil && conflict.conflict)
    }
}
