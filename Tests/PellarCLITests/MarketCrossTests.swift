import Foundation
import PellarASC
import PellarCore
import Testing
@testable import PellarExecution
@testable import PellarCLI

private func runCross(_ args: [String], exit: Int32 = 0, http: StoreResearchHTTP = .init(fetch: { _ in
    Issue.record("Offline request")
    throw URLError(.badURL)
})) async throws -> JSONValue {
    let out = OutputLines(), err = OutputLines()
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

/// A synthetic store. Charts and listings differ by country, and each request is recorded.
private struct FakeStore: Sendable {
    struct App: Sendable {
        var languages = ["EN"]
        var rating = 4.8
        var votes = 900
        var updated = "2024-02-01T00:00:00Z"
        var artist = 0
        var name: String?
        var secondary = ["6012"]
        var description: String?
        var released: String?
        var genre = "6004"
    }
    var charts: [String: [Int]]
    var listings: [String: [Int: App]]
    var grossing = [String: [Int]]()
    var paid = [String: [Int]]()
    /// Store text by country and app that Apple returns for the local language.
    var pages = [String: [Int: String]]()
    var now = 1_708_300_800.0
    var deny: @Sendable (_ country: String, _ ids: [Int], _ request: Int) -> ASCResponse? = { _, _, _ in nil }
    let requests = OutputLines()

    var http: StoreResearchHTTP {
        .init(fetch: { request in
            let url = try #require(request.url)
            #expect(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == nil)
            requests.append(url.absoluteString)
            if url.path.contains("/rss/") {
                let country = url.path.split(separator: "/")[0].uppercased()
                let ids = (url.path.contains("toppaid") ? paid : (url.path.contains("topgrossing") ? grossing : charts))[country] ?? []
                let entries = ids.map { #"{"id":{"attributes":{"im:id":"\#($0)"}},"im:name":{"label":"App \#($0)"}}"# }.joined(separator: ",")
                return .init(statusCode: 200, body: Data(#"{"feed":{"id":{"label":"\#(url)"},"entry":[\#(entries)]}}"#.utf8))
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let country = try #require(query.first { $0.name == "country" }?.value)
            let ids = try #require(query.first { $0.name == "id" }?.value).split(separator: ",").compactMap { Int($0) }
            if let refused = deny(country, ids, requests.lines.count) { return refused }
            let translated = query.contains { $0.name == "lang" }
            let rows = ids.compactMap { id -> JSONValue? in
                guard var app = listings[country]?[id] else { return nil }
                if translated, let page = pages[country]?[id] {
                    app.description = page
                    app.name = "Local \(id)"
                }
                return ["trackId": .int(id), "trackName": .string(app.name ?? "App \(id)"), "artistId": .int(app.artist == 0 ? id + 1000 : app.artist),
                        "sellerName": "Seller", "primaryGenreName": "Sports", "averageUserRating": .double(app.rating), "userRatingCount": .int(app.votes),
                        "languageCodesISO2A": .array(app.languages.map(JSONValue.string)), "currentVersionReleaseDate": .string(app.updated),
                        "price": 1.5, "currency": "XTS", "formattedPrice": "1.50", "supportedDevices": ["bulky"],
                        "trackViewUrl": .string("https://apps.apple.com/\(country.lowercased())/app/id\(id)?uo=4"), "genreIds": .array(([app.genre] + app.secondary).map(JSONValue.string)),
                        "description": .string(app.description ?? "sample \(country)"), "releaseDate": app.released.map(JSONValue.string) ?? .null]
            }
            return .init(statusCode: 200, body: try CanonicalJSON.data(for: ["resultCount": .int(rows.count), "results": .array(rows)] as JSONValue))
        }, now: { [now] in Date(timeIntervalSince1970: now) })
    }
}

@Suite("Cross-market gaps")
struct MarketCrossTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func folder(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func collect(_ store: FakeStore, _ countries: [String], to directory: String, extra: [String] = []) async throws -> JSONValue {
        try await runCross(["cross", "--genre", "SPORTS", "--output-directory", directory] + countries.flatMap { ["--country", $0] } + extra, http: store.http)
    }

    private func analyze(_ directory: String, _ countries: [String], _ extra: [String] = []) async throws -> [JSONValue] {
        try await runCross(["gaps"] + countries.flatMap { ["--snapshot", directory + "/\($0).json"] } + extra)[ads: "directions"].adsArray ?? []
    }

    private func product(_ direction: JSONValue, _ id: Int) -> JSONValue? {
        direction[ads: "products"].adsArray?.first { $0[ads: "app"] == .int(id) }
    }

    private func kinds(_ row: JSONValue?) -> [String] { row?[ads: "matched"].adsArray?.compactMap { $0[ads: "kind"].adsString } ?? [] }

    // US chart: 1 missing in JP, 2 without Japanese, 3 rated low in JP, 4 healthy, 5 low with few votes, 6 missing but unproven at home.
    // JP chart: 11 and 12 are stale local products, 13 is active and missing in the US.
    private var sample: FakeStore {
        typealias App = FakeStore.App
        let both = ["EN", "JA"], old = "2020-01-01T00:00:00Z"
        return FakeStore(charts: ["US": [1, 2, 3, 4, 5, 6], "JP": [11, 12, 13]], listings: [
            "US": [1: App(artist: 77), 2: App(), 3: App(languages: both), 4: App(languages: both), 5: App(languages: both), 6: App(votes: 8),
                   11: App(languages: ["JA"], updated: old), 12: App(languages: ["JA"], updated: old)],
            "JP": [2: App(votes: 3), 3: App(languages: both, rating: 2.5, votes: 60), 4: App(languages: both), 5: App(languages: both, rating: 2, votes: 4),
                   11: App(languages: ["JA"], updated: old, artist: 77), 12: App(languages: ["JA"], updated: old), 13: App(languages: ["JA"])]
        ])
    }

    @Test("both directions classify gaps without terms or app IDs")
    func bothDirections() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let out = try folder("out"), store = sample
        let result = try await collect(store, ["us", "JP"], to: out)
        #expect(result[ads: "products"] == 9)
        // The empty paid and grossing charts stay unavailable instead of counting as an empty market.
        #expect(result[ads: "status"] == "partial")
        #expect(result[ads: "markets"].adsArray?.allSatisfy { $0[ads: "failures"] == [] && $0[ads: "unavailable"].adsArray?.count == 2 } == true)
        #expect(result[ads: "next"].adsArray?.prefix(3) == ["pellar", "market", "gaps"])

        let directions = try await analyze(out, ["US", "JP"])
        #expect(directions.map { $0[ads: "from"] } == ["US", "JP"] && directions.map { $0[ads: "to"] } == ["JP", "US"])
        let forward = directions[0]
        #expect(forward[ads: "statuses"] == ["returned": 4, "not_returned": 2])
        #expect(kinds(product(forward, 1)) == ["not_returned"])
        #expect(kinds(product(forward, 2)) == ["no_local_language"])
        #expect(kinds(product(forward, 3)) == ["low_local_rating"])
        #expect([4, 5, 6].allSatisfy { product(forward, $0) == nil })
        let first = try #require(product(forward, 1))
        #expect(first[ads: "home"][ads: "votes"] == 900 && first[ads: "home"][ads: "currency"] == "XTS" && first[ads: "home"][ads: "updateAgeDays"] == 18)
        #expect(first[ads: "home"][ads: "url"] == "https://apps.apple.com/us/app/id1")
        #expect(first[ads: "target"][ads: "checkURL"].adsString?.contains("country=JP") == true)
        #expect(first[ads: "target"][ads: "capturedAt"] == "2024-02-19T00:00:00Z")
        #expect(first[ads: "cautions"].adsArray?.contains("seller_present_in_target") == true)
        #expect(first[ads: "charts"].adsArray?.first?[ads: "rank"] == 1)
        #expect(first[ads: "weakLocalPeers"].adsArray?.map { $0[ads: "id"] } == [11, 12])
        #expect(product(forward, 2)?[ads: "cautions"].adsArray?.contains("few_local_ratings") == true)
        let category = try #require(forward[ads: "categories"].adsArray?.first)
        #expect(category[ads: "genre"] == "SPORTS" && category[ads: "charted"] == 6 && category[ads: "gaps"] == 3 && category[ads: "insufficient"] == 2)
        #expect(category[ads: "kinds"] == ["not_returned": 1, "no_local_language": 1, "listing_not_localized": 0, "low_local_rating": 1])
        // The reverse view uses the other language and finds its own products.
        #expect(kinds(product(directions[1], 13)) == ["not_returned"] && kinds(product(directions[1], 11)) == ["no_local_language"])
        let files = try String(contentsOfFile: out + "/US.json", encoding: .utf8)
        #expect(!files.contains("bulky"))
        #expect(!store.requests.lines.contains { $0.contains("/search") })
    }

    @Test("thresholds, filters and drill-down recompute offline")
    func offline() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let out = try folder("out"), pair = ["US", "JP"]
        _ = try await collect(sample, pair, to: out)
        let one = try await analyze(out, pair, ["--from", "US", "--include-insufficient"])
        #expect(one.count == 1)
        #expect(product(one[0], 5)?[ads: "screen"] == "insufficient" && kinds(product(one[0], 5)).first == "low_local_rating")
        #expect(product(one[0], 6)?[ads: "screen"] == "insufficient")
        #expect(product(one[0], 6)?[ads: "cautions"].adsArray?.contains("few_home_ratings") == true)
        let loose = try await analyze(out, pair, ["--to", "JP", "--min-home-ratings", "5", "--min-ratings", "3"])
        #expect(product(loose[0], 5)?[ads: "screen"] == "gap" && product(loose[0], 6)?[ads: "screen"] == "gap")
        #expect(try await analyze(out, pair, ["--to", "JP", "--max-home-ratings", "500"])[0][ads: "matching"] == 0)
        let only = try await analyze(out, pair, ["--to", "JP", "--kind", "low_local_rating", "--rows", "1"])
        #expect(only[0][ads: "matching"] == 1 && product(only[0], 3) != nil)
        let healthy = try await analyze(out, pair, ["--to", "JP", "--app", "4"])
        #expect(product(healthy[0], 4)?[ads: "screen"] == "no_gap" && product(healthy[0], 4)?[ads: "home"][ads: "description"] == "sample US")
        // Declaring English as a local language removes the language gap.
        let english = try await analyze(out, pair, ["--to", "JP", "--language", "JP=EN", "--language", "JP=JA"])
        #expect(!kinds(product(english[0], 2)).contains("no_local_language"))
        let files = pair.flatMap { ["--snapshot", out + "/\($0).json"] }
        let data = try await runCross(["gaps"] + files + ["--stale-days", "900"])
        #expect(data[ads: "criteria"][ads: "staleDays"] == 900 && data[ads: "criteria"][ads: "not_returned"].adsString != nil)
        for bad in [["--kind", "other"], ["--from", "US", "--to", "US"], ["--from", "KR"], ["--genre", "TYPO"], ["--language", "JAPAN"], ["--language", "KR=KO"]] {
            _ = try await runCross(["gaps"] + files + bad, exit: 64)
        }
        _ = try await runCross(["gaps", "--snapshot", out + "/US.json"], exit: 64)
    }

    @Test("a failed lookup is unknown, and only a repeated empty answer counts as not returned")
    func failures() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var store = sample
        store.deny = { country, ids, _ in country == "JP" && ids.count > 3 ? .init(statusCode: 500) : nil }
        let failed = try folder("failed")
        let result = try await collect(store, ["US", "JP"], to: failed, extra: ["--chart", "free"])
        #expect(result[ads: "status"] == "partial")
        let unknown = try await analyze(failed, ["US", "JP"], ["--to", "JP"])[0]
        #expect(unknown[ads: "statuses"] == ["query_failed": 6] && unknown[ads: "matching"] == 0)
        #expect(unknown[ads: "categories"].adsArray?.first?[ads: "unknown"] == 6 && unknown[ads: "categories"].adsArray?.first?[ads: "evaluated"] == 0)
        // The confirmation pass asks only for the missing IDs. Without it the answer stays open.
        store.deny = { country, ids, _ in country == "JP" && ids == [1, 6] ? .init(statusCode: 503) : nil }
        let open = try folder("open")
        _ = try await collect(store, ["US", "JP"], to: open, extra: ["--chart", "free"])
        let once = try await analyze(open, ["US", "JP"], ["--to", "JP"])[0]
        #expect(once[ads: "statuses"] == ["returned": 4, "unconfirmed": 2] && product(once, 1) == nil)

        // Reuse repeats only the failed confirmation and keeps the earlier answers.
        let done = try folder("done"), resumed = sample
        let recovered = try await collect(resumed, ["US", "JP"], to: done, extra: ["--chart", "free", "--reuse", open])
        #expect(recovered[ads: "status"] == "captured" && resumed.requests.lines.count == 1)
        #expect(try await analyze(done, ["US", "JP"], ["--to", "JP"])[0][ads: "statuses"] == ["returned": 4, "not_returned": 2])
        _ = try await runCross(["cross", "--country", "US", "--country", "JP", "--genre", "SPORTS", "--top", "9", "--chart", "free",
                                "--output-directory", folder("other"), "--reuse", open], exit: 64)
        _ = try await runCross(["cross", "--country", "US", "--country", "JP", "--output-directory", folder("none"), "--reuse", folder("empty")], exit: 64)
    }

    @Test("a repeated rate limit stops every storefront and leaves the rest to reuse")
    func rateLimit() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var store = sample
        store.deny = { _, _, _ in .init(statusCode: 429, headers: ["Retry-After": "17"]) }
        let limited = try folder("limited"), done = try folder("done")
        let result = try await collect(store, ["US", "JP"], to: limited, extra: ["--chart", "free"])
        #expect(store.requests.lines.count == 4)
        let reasons = result[ads: "markets"].adsArray?.flatMap { $0[ads: "failures"].adsArray?.map { $0[ads: "reason"] } ?? [] }
        #expect(reasons == ["rate_limited", "rate_limited"])
        #expect(try await analyze(limited, ["US", "JP"]).allSatisfy { $0[ads: "matching"] == 0 })
        let resumed = sample
        #expect(try await collect(resumed, ["US", "JP"], to: done, extra: ["--chart", "free", "--reuse", limited])[ads: "status"] == "captured")
        #expect(!resumed.requests.lines.contains { $0.contains("/rss/") })
    }

    @Test("a pause in one storefront first saves what every storefront has")
    func pauseSaves() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var store = sample
        store.deny = { _, _, request in request == 3 ? .init(statusCode: 429, headers: ["Retry-After": "17"]) : nil }
        let out = try folder("out"), waits = OutputLines()
        let http = StoreResearchHTTP(fetch: store.http.fetch, wait: { seconds in
            waits.append(String(seconds))
            for country in ["US", "JP"] {
                let kept = try MarketSnapshot.read(out + "/\(country).json")
                #expect(kept.records.map(\.source) == ["chart"])
            }
        }, now: store.http.now)
        let result = try await runCross(["cross", "--genre", "SPORTS", "--chart", "free", "--country", "US", "--country", "JP",
                                         "--output-directory", out], http: http)
        #expect(waits.lines == ["17"] && result[ads: "status"] == "captured")
    }

    @Test("a pause also saves a storefront that only holds reused answers")
    func pauseSavesReused() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try folder("first"), out = try folder("out"), last = try folder("last"), waits = OutputLines()
        _ = try await collect(sample, ["US", "JP"], to: first, extra: ["--chart", "free"])
        try FileManager.default.removeItem(atPath: first + "/JP.json")
        var store = sample
        store.deny = { _, _, request in request == 2 ? .init(statusCode: 429, headers: ["Retry-After": "17"]) : nil }
        let http = StoreResearchHTTP(fetch: store.http.fetch, wait: { _ in
            waits.append("wait")
            for country in ["US", "JP"] { try FileManager.default.copyItem(atPath: out + "/\(country).json", toPath: last + "/\(country).json") }
        }, now: store.http.now)
        _ = try await runCross(["cross", "--genre", "SPORTS", "--chart", "free", "--country", "US", "--country", "JP",
                                "--output-directory", out, "--reuse", first], http: http)
        #expect(waits.lines == ["wait"])
        #expect(try MarketSnapshot.read(last + "/US.json").records.map(\.url) == MarketSnapshot.read(first + "/US.json").records.map(\.url))
        // Continuing from the interrupted folder asks nothing about the reused storefront again.
        let resumed = sample
        #expect(try await collect(resumed, ["US", "JP"], to: folder("done"), extra: ["--chart", "free", "--reuse", last])[ads: "status"] == "captured")
        #expect(!resumed.requests.lines.isEmpty && resumed.requests.lines.allSatisfy { !$0.contains("/us/") && !$0.contains("country=US") })
    }

    @Test("a pause also saves reused answers of storefronts whose turn has not come")
    func pauseSavesLaterReused() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try folder("first"), out = try folder("out"), last = try folder("last"), done = try folder("done"), waits = OutputLines()
        var failing = sample, limited = sample
        failing.deny = { country, _, _ in country == "US" ? .init(statusCode: 503) : nil }
        limited.now += 86_400
        limited.deny = { _, _, request in request == 1 ? .init(statusCode: 429, headers: ["Retry-After": "5"]) : nil }
        _ = try await collect(failing, ["US", "JP"], to: first, extra: ["--chart", "free"])
        let http = StoreResearchHTTP(fetch: limited.http.fetch, wait: { _ in
            waits.append("wait")
            for country in ["US", "JP"] { try FileManager.default.copyItem(atPath: out + "/\(country).json", toPath: last + "/\(country).json") }
        }, now: limited.http.now)
        _ = try await runCross(["cross", "--genre", "SPORTS", "--chart", "free", "--country", "US", "--country", "JP",
                                "--output-directory", out, "--reuse", first], http: http)
        #expect(waits.lines == ["wait"])
        var resumed = sample
        resumed.now += 172_800
        #expect(try await collect(resumed, ["US", "JP"], to: done, extra: ["--chart", "free", "--reuse", last])[ads: "status"] == "captured")
        #expect(!resumed.requests.lines.isEmpty && resumed.requests.lines.allSatisfy { $0.contains("country=US") })
        #expect(try MarketSnapshot.read(last + "/US.json").records.map(\.source) == ["chart"])
        // Every JP answer appears once and keeps its original date, in the interrupted file and in the finished ones.
        let original = try MarketSnapshot.read(first + "/JP.json").records
        #expect(original.map(\.source) == ["chart", "match", "match"])
        for folder in [last, out, done] {
            let records = try MarketSnapshot.read(folder + "/JP.json").records
            #expect(records.map(\.url) == original.map(\.url) && records.map(\.capturedAt) == original.map(\.capturedAt))
        }
    }

    @Test("the checkpoint after ten requests saves every storefront of a resumed run")
    func checkpointSavesAll() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try folder("first"), out = try folder("out"), store = sample, sent = OutputLines()
        let args = ["cross", "--chart", "free", "--country", "US", "--country", "JP", "--output-directory"]
        _ = try await runCross(args + [first], http: .init(fetch: { request in
            if request.url?.path.contains("/us/rss/") == true { return .init(statusCode: 503) }
            return try await store.http.fetch(request)
        }, now: store.http.now))
        let japan = try MarketSnapshot.read(first + "/JP.json").records.map(\.url)
        _ = try await runCross(args + [out, "--reuse", first], http: .init(fetch: { request in
            sent.append("request")
            // A process killed here leaves ten new US answers and everything the first run knew about JP.
            if sent.lines.count == 11 {
                // The run would treat an error thrown here as a failed request.
                let files = ["JP", "US"].map { try? MarketSnapshot.read(out + "/\($0).json").records }
                #expect(files[0]?.map(\.url) == japan && files[1]?.filter { $0.source == "chart" }.count == 10)
            }
            return try await store.http.fetch(request)
        }, now: store.http.now))
        #expect(sent.lines.count > 11 && japan.count > 10)
    }

    @Test("a pause saves reused local store text once")
    func pauseSavesLocalText() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try folder("first"), out = try folder("out"), waits = OutputLines()
        var failing = FakeStore(charts: ["TH": [1], "IN": [1]], listings: ["TH": [1: .init()], "IN": [1: .init()]])
        var limited = FakeStore(charts: failing.charts, listings: failing.listings)
        failing.deny = { _, _, request in request == 6 ? .init(statusCode: 503) : nil }
        limited.deny = { _, _, request in request == 1 ? .init(statusCode: 429, headers: ["Retry-After": "5"]) : nil }
        _ = try await collect(failing, ["TH", "IN"], to: first, extra: ["--chart", "free"])
        let original = try MarketSnapshot.read(first + "/TH.json").records.map(\.source)
        #expect(original == ["chart", "match", "localMatch"])
        let http = StoreResearchHTTP(fetch: limited.http.fetch, wait: { [requests = limited.requests] _ in
            waits.append("wait")
            #expect(requests.text.contains("country=IN") && requests.text.contains("lang="))
            let kept = try MarketSnapshot.read(out + "/TH.json")
            #expect(kept.records.map(\.source) == original)
        }, now: limited.http.now)
        let result = try await runCross(["cross", "--genre", "SPORTS", "--chart", "free", "--country", "TH", "--country", "IN",
                                         "--output-directory", out, "--reuse", first], http: http)
        #expect(waits.lines == ["wait"] && result[ads: "status"] == "captured")
    }

    @Test("several countries compare every ordered pair, and missing languages stay unknown")
    func severalCountries() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var store = sample
        store.charts["KR"] = [21]
        store.listings["KR"] = [21: .init(languages: ["KO"]), 2: .init(languages: [])]
        store.listings["JP"]?[21] = .init(languages: ["KO"])
        let out = try folder("out"), all = ["US", "JP", "KR"]
        _ = try await collect(store, all, to: out)
        let directions = try await analyze(out, all)
        #expect(directions.count == 6)
        let korea = try #require(directions.first { $0[ads: "from"] == "KR" && $0[ads: "to"] == "JP" })
        #expect(kinds(product(korea, 21)) == ["no_local_language"])
        let drill = try await analyze(out, all, ["--from", "US", "--to", "KR", "--app", "2"])
        #expect(product(drill[0], 2)?[ads: "screen"] == "unknown")
        let hidden = try await analyze(out, all, ["--from", "US", "--to", "KR", "--genre", "SPORTS"])
        #expect(hidden[0][ads: "categories"].adsArray?.first?[ads: "unknown"] == 1)
        #expect(product(drill[0], 2)?[ads: "cautions"].adsArray?.contains("target_languages_unknown") == true)
        _ = try await runCross(["cross", "--country", "US", "--country", "us", "--output-directory", out], exit: 64)
        _ = try await runCross(["cross", "--country", "US", "--chart", "other", "--output-directory", out], exit: 64)
    }

    @Test("English counts as local where Apple shows it first and most charted products add no other language")
    func regionLanguages() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        typealias App = FakeStore.App
        // In both stores product 1 only declares English. Thai is common in one chart and Hindi is rare in the other.
        func chart(_ code: String, declaring count: Int) -> [Int: App] {
            Dictionary(uniqueKeysWithValues: (1...24).map { ($0, App(languages: $0 > 24 - count ? ["EN", code] : ["EN"])) })
        }
        let ids = Array(1...24), all = ["US", "TH", "IN", "PH", "CH"]
        let store = FakeStore(charts: ["US": [1, 2, 3], "TH": ids, "IN": ids, "PH": ids, "CH": ids], listings: [
            "US": [1: App(), 2: App(), 3: App()], "TH": chart("TH", declaring: 12), "IN": chart("HI", declaring: 11), "PH": chart("TL", declaring: 1),
            "CH": [1: App(languages: ["EN", "FR"]), 2: App(languages: ["EN", "DE"]), 3: App()]], grossing: ["TH": [1, 24], "IN": [1, 24]])
        let out = try folder("out")
        _ = try await collect(store, all, to: out)
        func missing(_ country: String, _ extra: [String] = []) async throws -> [JSONValue] {
            try await analyze(out, all, ["--from", "US", "--to", country, "--kind", "no_local_language"] + extra)[0][ads: "products"].adsArray?.map { $0[ads: "app"] } ?? []
        }
        #expect(try await missing("TH") == [1, 2, 3])
        #expect(try await missing("IN") == [])
        #expect(try await missing("PH") == [])
        // French alone is enough in Switzerland.
        #expect(try await missing("CH") == [3])
        #expect(try await missing("CH", ["--language", "CH=FR"]) == [2, 3])
        #expect(try await missing("IN", ["--language", "IN=HI"]) == [1, 2, 3])
        let data = try await runCross(["gaps"] + all.flatMap { ["--snapshot", out + "/\($0).json"] })
        #expect(data[ads: "markets"].adsArray?.map { $0[ads: "languageSource"] } == ["storefront", "storefront", "storefront_or_english", "storefront_or_english", "storefront"])
        #expect(data[ads: "markets"].adsArray?[2][ads: "localLanguageDeclared"] == ["products": 11, "of": 24])
        let foreign = "earning_not_localized"
        #expect(try await self.ids(leads(["--snapshot", out + "/TH.json"])[foreign]) == [1])
        #expect(try await self.ids(leads(["--snapshot", out + "/IN.json"])[foreign]) == [])
        #expect(try await self.ids(leads(["--snapshot", out + "/IN.json", "--language", "HI"])[foreign]) == [1])
        _ = try await runCross(["cross", "--country", "UK", "--output-directory", out], exit: 64)
    }

    @Test("store text is asked for in the local language before a page counts as untranslated")
    func localPages() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        typealias App = FakeStore.App
        let both = ["EN", "TH"], english = "Track every walk on a clear map and share the route with your friends."
        let thai = "บันทึกการเดินทุกครั้งบนแผนที่ และแชร์เส้นทางกับเพื่อนของคุณได้ทันที"
        let simplified = "在地图上记录每一次散步，并与朋友分享路线。支持离线使用和数据导出。"
        let home = Dictionary(uniqueKeysWithValues: (1...3).map { ($0, App(languages: both, description: english)) })
        var store = FakeStore(charts: ["US": [1, 2, 3], "TH": Array(1...24)], listings: [
            "US": home, "TH": Dictionary(uniqueKeysWithValues: (1...24).map { ($0, App(languages: $0 == 3 ? ["EN"] : both, description: english)) }),
            "TW": Dictionary(uniqueKeysWithValues: (1...3).map { ($0, App(languages: ["ZH"], description: simplified)) })], grossing: ["TH": [1, 3]])
        // 1 has a Thai page behind Apple's English default, 2 has none, and 3 forgot to declare Thai.
        store.pages["TH"] = [1: thai, 3: thai]
        let out = try folder("out"), pair = ["US", "TH"]
        _ = try await collect(store, pair, to: out)
        #expect(store.requests.lines.filter { $0.contains("lang=") }.count == 1 && store.requests.lines.last?.contains("country=TH") == true)
        let direction = try await analyze(out, pair, ["--to", "TH", "--app", "1", "--app", "2", "--app", "3", "--app", "99"])[0]
        #expect(product(direction, 1)?[ads: "screen"] == "no_gap" && product(direction, 1)?[ads: "target"][ads: "localName"] == "Local 1")
        #expect(kinds(product(direction, 2)) == ["listing_not_localized"] && product(direction, 2)?[ads: "screen"] == "gap")
        #expect(product(direction, 3)?[ads: "screen"] == "insufficient" && direction[ads: "notCharted"] == [99])
        #expect(try await ids(leads(["--snapshot", out + "/TH.json"])["earning_not_localized"]) == [])

        // Without that answer the page stays unknown, and reuse asks only for it.
        let cut = try folder("cut"), rest = try folder("rest")
        store.deny = { _, _, request in request >= 10 ? .init(statusCode: 500, body: Data()) : nil }
        store = FakeStore(charts: store.charts, listings: store.listings, grossing: store.grossing, pages: store.pages, deny: store.deny)
        let partial = try await collect(store, pair, to: cut)
        #expect(partial[ads: "markets"].adsArray?.last?[ads: "failures"].adsArray?.map { $0[ads: "source"] } == ["localMatch"])
        let unchecked = try await analyze(cut, pair, ["--to", "TH", "--app", "2"])[0]
        #expect(product(unchecked, 2)?[ads: "screen"] == "unknown" && product(unchecked, 2)?[ads: "cautions"].adsArray?.contains("target_listing_unchecked") == true)
        let caution = try await leads(["--snapshot", cut + "/TH.json"])["earning_not_localized"]?[ads: "products"].adsArray?.first?[ads: "cautions"]
        #expect(caution == ["local_listing_unchecked"])
        store = FakeStore(charts: store.charts, listings: store.listings, grossing: store.grossing, pages: store.pages)
        _ = try await collect(store, pair, to: rest, extra: ["--reuse", cut])
        #expect(store.requests.lines.filter { $0.contains("/lookup") }.map { $0.contains("lang=th") } == [true])
        // Another English text is no translation either.
        store.pages["TH"]?[2] = "Plan routes, follow your steps and keep every walk with your friends in one place."
        let reworded = try folder("reworded")
        _ = try await collect(store, pair, to: reworded)
        #expect(try await kinds(product(analyze(reworded, pair, ["--to", "TH"])[0], 2)) == ["listing_not_localized"])
        #expect(try await kinds(product(analyze(rest, pair, ["--to", "TH"])[0], 2)) == ["listing_not_localized"])

        // Belgium is asked for Dutch, so a product declaring only French stays unknown.
        store.listings["BE"] = [1: App(languages: ["EN", "FR"], description: english), 2: App(languages: ["EN", "NL"], description: english)]
        let belgium = try folder("belgium")
        _ = try await collect(store, ["US", "BE"], to: belgium)
        let dutch = try await analyze(belgium, ["US", "BE"], ["--to", "BE", "--app", "1", "--app", "2", "--language", "BE=NL", "--language", "BE=FR"])[0]
        #expect(product(dutch, 1)?[ads: "screen"] == "unknown" && kinds(product(dutch, 2)) == ["listing_not_localized"])

        // The recognizer calls Slovenian Croatian or Slovak.
        let slovenian = "Zabeležite vsak sprehod na preglednem zemljevidu in delite pot s svojimi prijatelji. Aplikacija deluje tudi brez povezave."
        store.listings["SI"] = [1: App(languages: ["EN", "SL"], description: slovenian)]
        let slovenia = try folder("slovenia")
        _ = try await collect(store, ["US", "SI"], to: slovenia)
        let slovene = try await analyze(slovenia, ["US", "SI"], ["--to", "SI", "--app", "1", "--language", "SI=SL"])[0]
        #expect(product(slovene, 1)?[ads: "screen"] == "no_gap")

        // It calls Serbian in Cyrillic Bulgarian or Kazakh.
        store.listings["RS"] = [1: App(languages: ["EN", "SR"], description: "Забележите сваку шетњу на прегледној мапи и поделите стазу са својим пријатељима. Апликација ради и без интернет везе.")]
        let serbia = try folder("serbia")
        _ = try await collect(store, ["US", "RS"], to: serbia)
        let serbian = try await analyze(serbia, ["US", "RS"], ["--to", "RS", "--app", "1", "--language", "RS=SR"])[0]
        #expect(product(serbian, 1)?[ads: "screen"] == "no_gap")

        // Declared codes do not tell the Chinese scripts apart.
        let taiwan = try folder("taiwan")
        _ = try await collect(store, ["US", "TW"], to: taiwan)
        let row = try await product(analyze(taiwan, ["US", "TW"], ["--to", "TW"])[0], 1)
        store.grossing["TW"] = [1]
        let sold = try folder("sold")
        _ = try await collect(store, ["TW"], to: sold)
        #expect(try await ids(leads(["--snapshot", sold + "/TW.json"])["earning_not_localized"]) == [1])
        #expect(kinds(row) == ["listing_not_localized"] && row?[ads: "matched"].adsArray?.first?[ads: "because"][ads: "descriptionLanguage"] == "ZH-HANS")
    }

    @Test("an unchanged description reveals a listing that only declares the local language, and peers must share a secondary genre")
    func listingAndPeers() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var store = sample
        let both = ["EN", "JA"]
        let english = "Track every walk on a clear map and share the route with your friends.", japanese = "散歩の記録を地図に残して、友だちとルートを共有できるアプリです。"
        store.listings["US"]?[4] = .init(languages: both, description: english)
        store.listings["JP"]?[4] = .init(languages: both, votes: 2000, description: english)
        // The same English text is already right for the US, whichever chart found the product.
        store.charts["JP"]?.append(4)
        store.listings["US"]?[13] = .init(languages: both, rating: 2, votes: 5, description: japanese)
        store.listings["JP"]?[13] = .init(languages: both, description: japanese)
        store.listings["US"]?[1] = .init(secondary: ["6005"])
        // The developer forgot to declare Japanese, but the listing there is already written in it.
        store.listings["JP"]?[2] = .init(description: japanese)
        let out = try folder("out")
        _ = try await collect(store, ["US", "JP"], to: out)
        let forward = try await analyze(out, ["US", "JP"], ["--to", "JP"])[0]
        #expect(kinds(product(forward, 4)) == ["listing_not_localized"])
        #expect(product(forward, 4)?[ads: "matched"].adsArray?.first?[ads: "because"][ads: "descriptionLanguage"] == "EN")
        #expect(product(forward, 4)?[ads: "cautions"].adsArray?.contains("more_ratings_in_target") == true)
        let reverse = try await analyze(out, ["US", "JP"], ["--to", "US"])[0]
        #expect(kinds(product(reverse, 13)) == ["listing_not_localized"] && product(reverse, 4) == nil)
        #expect(kinds(product(forward, 1)) == ["not_returned"] && product(forward, 1)?[ads: "weakLocalPeers"] == [])
        #expect(product(forward, 3)?[ads: "weakLocalPeers"].adsArray?.first?[ads: "sharedGenres"] == ["6012"])
        let undeclared = try await analyze(out, ["US", "JP"], ["--to", "JP", "--app", "2"])[0]
        #expect(product(forward, 2) == nil && product(undeclared, 2)?[ads: "screen"] == "insufficient")
        #expect(product(undeclared, 2)?[ads: "cautions"].adsArray?.contains("listing_in_target_language") == true)
    }

    private func leads(_ args: [String]) async throws -> [String: JSONValue] {
        let data = try await runCross(["leads"] + args)
        return Dictionary(uniqueKeysWithValues: data[ads: "leads"].adsArray?.map { ($0[ads: "kind"].adsString ?? "", $0) } ?? [])
    }

    private func ids(_ group: JSONValue?) -> [JSONValue] { group?[ads: "products"].adsArray?.map { $0[ads: "app"] } ?? [] }

    @Test("leads list fast starters and neglected earners in one country with their evidence")
    func leads() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        typealias App = FakeStore.App
        let ja = ["JA"], old = "2020-01-01T00:00:00Z", fresh = "2024-01-30T00:00:00Z"
        let english = "Track every walk on a clear map and share the route with your friends.", japanese = "散歩の記録を地図に残して、友だちとルートを共有できるアプリです。"
        // 1–3 are new, 1 took off. 4 is a new game. 5 earns with a low rating, 6 and 7 without updates, 8 and 9 without declaring Japanese.
        // 10 is as neglected as 6 but only on the free chart. 12 leads the chart on too few votes to say much.
        let store = FakeStore(charts: ["JP": [1, 2, 3, 4, 10]], listings: ["JP": [
            1: App(languages: ja, votes: 400, released: fresh), 2: App(languages: ja, votes: 2, released: fresh), 3: App(languages: ja, votes: 4, released: fresh),
            4: App(languages: ja, votes: 9000, released: fresh, genre: "6014"), 5: App(languages: ja, rating: 2.4, votes: 80, released: old),
            6: App(languages: ja, updated: old, artist: 77, released: old), 7: App(languages: ja, updated: old, released: old),
            8: App(description: english, released: old), 9: App(description: japanese, released: old),
            10: App(languages: ja, updated: old, released: old), 11: App(languages: ja, artist: 77, released: "2023-01-01T00:00:00Z"),
            12: App(votes: 3, description: english, released: old)
        ]], grossing: ["JP": [12, 5, 7, 6, 8, 9, 11]])
        let out = try folder("out"), file = out + "/JP.json"
        let result = try await collect(store, ["JP"], to: out)
        #expect(result[ads: "next"].adsArray?.compactMap(\.adsString) == ["pellar", "market", "leads", "--snapshot", file, "--json"])
        #expect(store.requests.lines.contains { $0.contains("/jp/rss/topgrossingapplications/limit=100/genre=6004/json") })

        let found = try await leads(["--snapshot", file])
        #expect(ids(found["fast_start"]) == [1])
        let start = found["fast_start"]?[ads: "products"].adsArray?.first?[ads: "because"]
        #expect(start?[ads: "releaseAgeDays"] == 20 && start?[ads: "votesPerDay"] == 20 && start?[ads: "sameGenre"] == ["newcomers": 2, "medianVotes": 3])
        #expect(ids(found["earning_low_rating"]) == [5] && ids(found["earning_stale"]) == [7, 6] && ids(found["earning_not_localized"]) == [8, 12])
        let replaced = found["earning_stale"]?[ads: "products"].adsArray?.last
        #expect(replaced?[ads: "cautions"] == ["seller_has_newer_app"] && replaced?[ads: "because"][ads: "sellerNewerApps"].adsArray?.first?[ads: "app"] == 11)
        #expect(replaced?[ads: "because"][ads: "chart"] == "grossing" && replaced?[ads: "because"][ads: "rank"] == 4)
        // Without a baseline a change is unchecked, not absent.
        #expect(found["rank_rise"]?[ads: "missing"] == "baseline" && found["recent_low_ratings"]?[ads: "checked"] == false)
        #expect(found["earning_stale"]?[ads: "checked"] == true && found["earning_stale"]?[ads: "missing"] == .null)
        // Free charts say nothing about earning, so an empty list there is no finding either.
        let free = try folder("free")
        _ = try await collect(store, ["JP"], to: free, extra: ["--chart", "free"])
        let unpaid = try await leads(["--snapshot", free + "/JP.json"])
        for kind in ["earning_low_rating", "earning_stale", "earning_not_localized"] {
            #expect(unpaid[kind]?[ads: "checked"] == false && unpaid[kind]?[ads: "missing"] == "paid_or_grossing_chart")
        }
        #expect(unpaid["fast_start"]?[ads: "checked"] == true)
        // A brief ASO observation is newer but knows no languages or release dates. It never hides the full listing.
        var brief = MarketRecord(source: "asoSearch", capturedAt: "2024-02-20T00:00:00Z", url: "", term: "walk", limit: 5)
        try brief.parseApps(Data(#"{"resultCount":1,"results":[{"trackId":7,"trackName":"App 7","userRatingCount":950}]}"#.utf8))
        let observed = root.appendingPathComponent("observed").path
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: MarketSnapshot(schema: "pellar/market/1", country: "JP", recipe: [:], records: [brief])),
                                           at: observed, replacingExisting: false)
        #expect(try await leads(["--snapshot", observed])["fast_start"]?[ads: "missing"] == "listings")
        for order in [[file, observed], [observed, file]] {
            #expect(ids(try await leads(order.flatMap { ["--snapshot", $0] })["earning_stale"]) == [7, 6])
        }

        #expect(ids(try await leads(["--snapshot", file, "--games"])["fast_start"]) == [4, 1])
        #expect(ids(try await leads(["--snapshot", file, "--max-ratings", "300"])["fast_start"]) == [])
        let one = try await leads(["--snapshot", file, "--kind", "earning_stale", "--rows", "1"])
        #expect(one.count == 1 && one["earning_stale"]?[ads: "matching"] == 2 && ids(one["earning_stale"]) == [7])
        for bad in [["--kind", "other"], ["--kind", "rank_rise"], ["--genre", "TYPO"], ["--language", "JAPAN"], ["--min-rise", "0"], ["--baseline", file]] {
            _ = try await runCross(["leads", "--snapshot", file] + bad, exit: 64)
        }
    }

    @Test("another country's snapshots separate local leads from worldwide ones")
    func compare() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        typealias App = FakeStore.App
        let day = "2024-02-01T00:00:00Z", old = "2020-01-01T00:00:00Z"
        // 1 sells in both countries and 2 only in Japan. 3 is new and disliked, 4 charts only in the US, 5 has an old ID.
        let shared: [Int: App] = [1: App(released: old), 2: App(votes: 60, released: old), 3003: App(rating: 3, votes: 40, released: day),
                                  4004: App(votes: 50, released: day), 5: App(votes: 30, released: day)]
        let long = Dictionary(uniqueKeysWithValues: (1001...1005).map { ($0, App(released: old)) })
        let listings = shared.merging(long) { $1 }.mapValues { app in
            var app = app
            app.languages = ["EN", "JA"]
            return app
        }
        let store = FakeStore(charts: ["US": [4004, 1], "JP": [3003, 5] + Array(1001...1005)], listings: ["US": listings, "JP": listings],
                              grossing: ["US": [1], "JP": [1, 2]])
        let out = try folder("out")
        _ = try await collect(store, ["JP", "US"], to: out)
        let file = out + "/JP.json", alone = try await leads(["--snapshot", file])
        #expect(ids(alone["earning_steady"]) == [1, 2])
        let start = alone["fast_start"]?[ads: "products"].adsArray ?? []
        #expect(start.map { $0[ads: "app"] } == [4004, 3003, 5])
        #expect(start.map { $0[ads: "cautions"] } == [["not_charted_here"], ["low_rating"], ["older_app_id"]])
        // The product nobody sampled here is no newcomer to compare with.
        #expect(start.first?[ads: "because"][ads: "sameGenre"][ads: "newcomers"] == 2)
        let data = try await runCross(["leads", "--snapshot", file, "--compare", out + "/US.json"])
        let both = Dictionary(uniqueKeysWithValues: data[ads: "leads"].adsArray?.map { ($0[ads: "kind"].adsString ?? "", $0) } ?? [])
        #expect(ids(both["earning_steady"]) == [2, 1] && ids(both["fast_start"]) == [3003, 5, 4004])
        #expect(both["earning_steady"]?[ads: "products"].adsArray?.last?[ads: "elsewhere"]
            == [["country": "US", "chart": "grossing", "rank": 1, "votes": 900, "rating": 4.8]])
        #expect(data[ads: "compared"] == [["country": "US", "sharedCharts": 2, "unfinished": false]])
        #expect(data[ads: "coverage"][ads: "earning"] == ["listings": 2, "withMinRatings": 2, "belowMaxRating": 0])
        _ = try await runCross(["leads", "--snapshot", file, "--compare", file], exit: 64)

        // A file from a run that is still going lists what it has and checks nothing.
        var partial = try MarketSnapshot.read(file)
        partial.failures.append(["source": "checkpoint", "reason": "unfinished"])
        let early = root.appendingPathComponent("early").path
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: partial), at: early, replacingExisting: false)
        let running = try await leads(["--snapshot", early])
        #expect(running.values.allSatisfy { $0[ads: "missing"] == "finished_snapshot" && $0[ads: "checked"] == false } && ids(running["earning_steady"]) == [1, 2])
    }

    @Test("a baseline reveals falling ratings and rising ranks")
    func changes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        typealias App = FakeStore.App
        let filler = Array(100..<130)
        var store = FakeStore(charts: ["JP": [1, 2, 3] + filler + [4]], listings: ["JP": [
            1: App(rating: 4.5, votes: 100), 2: App(rating: 2, votes: 100), 3: App(rating: 4.5, votes: 100), 4: App(), 5: App()]])
        let before = try folder("before"), after = try folder("after")
        _ = try await collect(store, ["JP"], to: before)
        store.now += 14 * 86400
        // 1 gets fifty one-star votes, 2 stays as bad as it was, 3 gets too few new votes. 4 climbs and 5 is new to the chart.
        store.charts["JP"] = [5, 4, 1, 2, 3] + filler
        store.listings["JP"]?[1] = App(rating: 500.0 / 150, votes: 150)
        store.listings["JP"]?[2] = App(rating: 2, votes: 200)
        store.listings["JP"]?[3] = App(rating: 4.2, votes: 110)
        _ = try await collect(store, ["JP"], to: after)

        let pair = ["--snapshot", after + "/JP.json", "--baseline", before + "/JP.json"]
        let found = try await leads(pair)
        #expect(ids(found["recent_low_ratings"]) == [1])
        let fall = found["recent_low_ratings"]?[ads: "products"].adsArray?.first?[ads: "because"]
        #expect(fall?[ads: "newVotes"] == 50 && fall?[ads: "newVotesRating"] == 1 && fall?[ads: "ratingBefore"] == 4.5 && fall?[ads: "since"] == "2024-02-19T00:00:00Z")
        #expect(ids(found["rank_rise"]) == [5, 4])
        let rise = found["rank_rise"]?[ads: "products"].adsArray
        #expect(rise?.first?[ads: "because"][ads: "rankBefore"] == .null && rise?.last?[ads: "because"][ads: "rankBefore"] == 34)
        #expect(ids(try await leads(pair + ["--min-rise", "33"])["rank_rise"]) == [5])
        // A baseline that shares no chart or listing cannot show a change.
        let apart = root.appendingPathComponent("apart").path
        let other = MarketRecord(source: "chart", capturedAt: "2024-02-01T00:00:00Z", url: MarketDiscovery.chartURL("JP", 6001), genre: "WEATHER", id: 6001,
                                 chart: [.init(id: 900, title: "Rain", rank: 1, releaseDate: nil)])
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: MarketSnapshot(schema: "pellar/market/1", country: "JP", recipe: [:], records: [other])),
                                           at: apart, replacingExisting: false)
        let blind = try await leads(["--snapshot", after + "/JP.json", "--baseline", apart])
        #expect(blind["rank_rise"]?[ads: "missing"] == "chart_in_baseline" && blind["recent_low_ratings"]?[ads: "missing"] == "listings_in_baseline")
        // The baseline has to be the earlier capture of the same country.
        _ = try await runCross(["leads", "--snapshot", before + "/JP.json", "--baseline", after + "/JP.json"], exit: 64)
    }

    @Test("a category or a games-only sample without evidence is unchecked")
    func leadScope() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        func snapshot(_ name: String, _ day: String, _ charts: [(source: String, genre: String, id: Int, apps: [Int])]) throws -> String {
            let stamp = "2024-02-\(day)T00:00:00Z"
            var match = MarketRecord(source: "match", capturedAt: stamp, url: "", ids: [1, 2])
            try match.parseApps(Data(#"{"resultCount":2,"results":[{"trackId":1,"trackName":"One","releaseDate":"2020-01-01T00:00:00Z"},{"trackId":2,"trackName":"Two","releaseDate":"2020-01-01T00:00:00Z"}]}"#.utf8))
            let rows = charts.map { chart in
                MarketRecord(source: chart.source, capturedAt: stamp, url: "\(chart.source)-\(chart.id)", genre: chart.genre, id: chart.id,
                             chart: chart.apps.enumerated().map { .init(id: $1, title: "App \($1)", rank: $0 + 1, releaseDate: nil) })
            }
            let path = try folder("in") + "/" + name
            try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: MarketSnapshot(schema: "pellar/market/1", country: "JP", recipe: [:], records: rows + [match])),
                                               at: path, replacingExisting: false)
            return path
        }
        let now = try snapshot("now", "18", [("chart", "MUSIC", 6011, [1]), ("paidChart", "SPORTS", 6004, [2])])
        let before = try snapshot("before", "01", [("paidChart", "SPORTS", 6004, [2])])
        let pair = ["--snapshot", now, "--baseline", before]
        // Sports has a paid chart and a baseline. Neither says anything about music.
        let music = try await leads(pair + ["--genre", "MUSIC"]), sports = try await leads(pair + ["--genre", "SPORTS"])
        #expect(music["rank_rise"]?[ads: "missing"] == "chart_in_baseline" && music["earning_stale"]?[ads: "missing"] == "paid_or_grossing_chart")
        #expect(["earning_stale", "recent_low_ratings"].allSatisfy { sports[$0]?[ads: "checked"] == true })
        // Nothing can climb 20 places on a chart with one product.
        #expect(sports["rank_rise"]?[ads: "missing"] == "longer_chart")
        #expect(try await leads(pair + ["--genre", "SPORTS", "--min-rise", "1"])["rank_rise"]?[ads: "checked"] == true)

        // Each category cites only its own chart, and a product known from a search counts in its store genre.
        let both = try snapshot("both", "19", [("chart", "MUSIC", 6011, [2]), ("grossingChart", "SPORTS", 6004, [2])])
        #expect(try await leads(["--snapshot", both, "--genre", "SPORTS"])["earning_stale"]?[ads: "checked"] == true)
        #expect(try await leads(["--snapshot", both, "--genre", "MUSIC"])["earning_stale"]?[ads: "missing"] == "paid_or_grossing_chart")
        var search = MarketRecord(source: "search", capturedAt: "2024-02-19T00:00:00Z", url: "", term: "tempo")
        try search.parseApps(Data(#"{"resultCount":1,"results":[{"trackId":3,"trackName":"Three","releaseDate":"2024-02-01T00:00:00Z","averageUserRating":5,"userRatingCount":40,"genreIds":["6011"]}]}"#.utf8))
        let found = root.appendingPathComponent("in/search").path
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: MarketSnapshot(schema: "pellar/market/1", country: "JP", recipe: [:], records: [search])), at: found, replacingExisting: false)
        #expect(try await ids(leads(["--snapshot", both, "--snapshot", found, "--genre", "MUSIC"])["fast_start"]) == [3])
        #expect(try await ids(leads(["--snapshot", both, "--snapshot", found, "--genre", "SPORTS"])["fast_start"]) == [])

        let store = FakeStore(charts: ["JP": [1]], listings: ["JP": [1: .init(genre: "6014")]], grossing: ["JP": [1]]), out = try folder("games")
        let result = try await runCross(["cross", "--country", "JP", "--genre", "GAMES", "--output-directory", out], http: store.http)
        #expect(result[ads: "next"].adsArray?.compactMap(\.adsString) == ["pellar", "market", "leads", "--snapshot", out + "/JP.json", "--genre", "GAMES", "--json"])
        let hidden = try await leads(["--snapshot", out + "/JP.json"])
        #expect(hidden["fast_start"]?[ads: "missing"] == "products_in_scope" && hidden["earning_stale"]?[ads: "missing"] == "products_in_scope")
        #expect(try await leads(["--snapshot", out + "/JP.json", "--genre", "GAMES"])["earning_stale"]?[ads: "checked"] == true)
    }

    @Test("single-market reports ignore cross lookups and paid charts")
    func report() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let out = try folder("out")
        var store = sample
        store.paid["US"] = [1, 2, 3]
        store.grossing["US"] = [4, 5]
        _ = try await collect(store, ["US", "JP"], to: out)
        let market = try #require(try await runCross(["report", "--snapshot", out + "/US.json"])[ads: "markets"].adsArray?.first)
        #expect(market[ads: "queries"] == 0 && market[ads: "categories"].adsArray?.first?[ads: "chartRows"] == 6)
        let plain = root.appendingPathComponent("plain").path
        let snapshot = MarketSnapshot(schema: "pellar/market/1", country: "JP", recipe: [:])
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: snapshot), at: plain, replacingExisting: false)
        _ = try await runCross(["gaps", "--snapshot", out + "/US.json", "--snapshot", plain], exit: 64)
        _ = try await runCross(["report", "--snapshot", out + "/US.json", "--genre", "TYPO"], exit: 64)
    }

    @Test("unusable snapshots and manifests name the problem instead of an internal error")
    func inputErrors() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        func save(_ name: String, _ text: String, mode: Int = 0o600) throws -> String {
            let path = try folder("in") + "/" + name
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
            return path
        }
        let valid = #"{"schema":"pellar/market/1","country":"JP","recipe":{},"records":[],"failures":[]}"#
        for (path, code) in [
            (root.path + "/absent", 78), (try save("shared", valid, mode: 0o644), 78), (try save("next", #"{"schema":"pellar/market/2"}"#), 78),
            (try save("broken", "{"), 81), (try save("partial", #"{"schema":"pellar/market/1","country":"JP"}"#), 81),
            (try save("country", valid.replacingOccurrences(of: "JP", with: "Japan")), 81), (try save("valid", valid), 0)
        ] as [(String, Int32)] {
            _ = try await runCross(["leads", "--snapshot", path], exit: code)
            _ = try await runCross(["report", "--snapshot", path], exit: code)
        }
        for path in [root.path + "/absent", try save("manifest", "{")] {
            _ = try await runCross(["replay", "--manifest", path, "--output", root.path + "/out"], exit: 78)
        }
    }

    @Test("every live request after the first waits for the shared pace")
    func pacing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = sample, waits = OutputLines()
        let paced = StoreResearchHTTP(fetch: store.http.fetch, pace: { waits.append("wait") }, now: store.http.now)
        _ = try await runCross(["cross", "--genre", "SPORTS", "--country", "US", "--country", "JP", "--output-directory", folder("out")], http: paced)
        #expect(store.requests.lines.count > 6 && waits.lines.count == store.requests.lines.count - 1)
    }
}
