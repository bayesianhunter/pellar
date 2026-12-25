import Foundation
import PellarASC
import PellarCore

struct MarketSnapshot: Codable {
    let schema: String
    let country: String
    let recipe: [String: JSONValue]
    var records = [MarketRecord]()
    var failures = [[String: JSONValue]]()

    static func read(_ path: String) throws -> Self {
        struct Header: Decodable { let schema: String }
        func issue(_ code: OpsErrorCode, _ message: String) -> OpsError { .init(code: code, message: message, details: ["snapshot": .string(path)]) }
        let found: Data?
        do {
            found = try SecureLocalFile.readBoundedRegularFileIfPresent(at: URL(fileURLWithPath: path).standardizedFileURL.path,
                maximumBytes: 128 << 20, requiresPrivateOwnership: true, subject: "Market snapshot")
        } catch { throw issue(.configurationError, "Cannot read the market snapshot. Use a file of yours with mode 0600, up to 128 MiB.") }
        guard let bytes = found else {
            throw issue(.configurationError, "No market snapshot at this path. Check the path. A run in progress writes it after ten successful requests, before a rate limit pause or when it ends.")
        }
        let damaged = issue(.integrityError, "The market snapshot is malformed or was changed. Collect or import it again.")
        guard let header = try? JSONDecoder().decode(Header.self, from: bytes) else { throw damaged }
        guard header.schema == "pellar/market/1" else { throw issue(.configurationError, "Unsupported market snapshot schema. Use the Pellar version that wrote it.") }
        guard let value = try? JSONDecoder().decode(Self.self, from: bytes), value.country.wholeMatch(of: /[A-Z]{2}/) != nil,
              value.records.allSatisfy({ (try? Date.ISO8601FormatStyle().parse($0.capturedAt)) != nil }) else {
            throw damaged
        }
        return value
    }
}

/// One request pace and one rate limit shared by every storefront in a run.
package final class MarketPace {
    fileprivate var started = false
    fileprivate var throttled = false
    fileprivate var waited = 0
    fileprivate var checkpoints = [() -> Void]()
    package init() {}
}

package final class MarketDiscovery {
    static let insights = "https://api.ads.apple.com/v1/insights/apps/search-term-popularity/query"
    // A discovery crosswalk only. The chart and Ads taxonomies are different.
    package static let charts = [
        "BUSINESS": [6000], "EDUCATION": [6017], "ENTERTAINMENT": [6016], "FINANCE": [6015],
        "FOOD_DRINK": [6023], "GAMES": [6014], "HEALTH_FITNESS": [6013], "LIFESTYLE": [6012],
        "NEW_PUBLICATION": [6009, 6021], "PHOTO_VIDEO": [6008], "PRODUCTIVITY_UTILITIES": [6007, 6002],
        "SHOPPING": [6024], "SOCIAL_NETWORKING": [6005], "SPORTS": [6004], "TRAVEL": [6003],
        "WEATHER": [6001], "REFERENCE": [6006], "NAVIGATION": [6010], "MUSIC": [6011],
        "BOOKS": [6018], "MEDICAL": [6020], "CATALOGS": [6022], "DEVELOPER_TOOLS": [6026], "GRAPHICS_DESIGN": [6027]
    ]
    package static let chartKinds: [String: (source: String, feed: String)] = [
        "free": ("chart", "topfreeapplications"), "paid": ("paidChart", "toppaidapplications"),
        "grossing": ("grossingChart", "topgrossingapplications")
    ]
    let country: String
    let http: StoreResearchHTTP
    let output: String
    let prior: MarketSnapshot?
    /// Answers of the earlier run that this one has not reached yet. Checkpoints carry them.
    var pending: [MarketRecord]
    var snapshot: MarketSnapshot
    private let pace: MarketPace
    private var unsaved = 0
    private var accountChecked = false
    private var published = false

    package init(country: String, output: String, reuse: String?, recipe: [String: JSONValue], http: StoreResearchHTTP,
                 pace: MarketPace = .init()) throws {
        guard StorefrontLanguages.languages(country: country) != nil, !output.isEmpty else {
            throw OpsError(code: .usageError, message: "Choose the two-letter code of an App Store country, such as GB, and a new private snapshot file.",
                           details: ["country": .string(country)])
        }
        self.country = country.uppercased()
        self.http = http
        self.pace = pace
        self.output = URL(fileURLWithPath: output).standardizedFileURL.path
        let directory = URL(fileURLWithPath: self.output).deletingLastPathComponent().path
        guard FileManager.default.isWritableFile(atPath: directory) else {
            throw OpsError(code: .configurationError, message: "Choose an existing writable directory for the market snapshot.")
        }
        guard !FileManager.default.fileExists(atPath: self.output) else {
            throw OpsError(code: .usageError, message: "Snapshot exists. Use a new path and optionally --reuse the prior snapshot.")
        }
        snapshot = MarketSnapshot(schema: "pellar/market/1", country: self.country, recipe: recipe)
        prior = try reuse.map(MarketSnapshot.read)
        pending = prior?.records.filter { $0.unavailable == nil } ?? []
        if let prior, prior.country != self.country || prior.recipe != recipe {
            throw OpsError(code: .usageError, message: "Reuse requires the same market and collection settings.")
        }
        pace.checkpoints.append { [weak self] in self?.checkpoint() }
    }

    /// False when the snapshot is too large or another writer took the output path first.
    private func publish(_ value: MarketSnapshot) throws -> Bool {
        let bytes = try CanonicalJSON.data(for: value)
        guard bytes.count <= 128 << 20,
              try SecureLocalFile.publishPrivate(bytes, at: output, replacingExisting: published) else { return false }
        published = true
        return true
    }

    /// Paced runs last minutes. Leave a file that --reuse can continue if the process stops.
    /// Best effort: the final save reports any write problem.
    private func checkpoint() {
        guard unsaved > 0 || !published else { return }
        var partial = snapshot
        partial.records += pending
        guard !partial.records.isEmpty else { return }
        unsaved = 0
        partial.failures.append(["source": "checkpoint", "reason": "unfinished"])
        _ = try? publish(partial)
    }

    package func save() throws -> [String: JSONValue] {
        let unavailable = snapshot.records.filter { $0.unavailable != nil }.map { JSONValue.string($0.url) }
        let complete = snapshot.failures.isEmpty && unavailable.isEmpty
        guard try publish(snapshot) else {
            throw OpsError(code: .configurationError, message: "Choose an unused file in an existing directory or reduce the sample below 128 MiB.")
        }
        return ["snapshot": .string(output), "country": .string(country), "records": .int(snapshot.records.count),
                "status": snapshot.records.isEmpty ? "empty" : (complete ? "captured" : "partial"),
                "unavailable": .array(unavailable),
                "failures": .array(snapshot.failures.map(JSONValue.object)),
                "next": ["pellar", "market", "report", "--snapshot", .string(output), "--json"]]
    }

    package static func replay(manifest: String, output: String, http: StoreResearchHTTP) throws -> [String: JSONValue] {
        func read(_ path: String) throws -> Data {
            try SecureLocalFile.readBoundedRegularFile(at: URL(fileURLWithPath: path).standardizedFileURL.path,
                                                      maximumBytes: 8 << 20, subject: "Market import")
        }
        guard let archive = try? JSONDecoder().decode(MarketArchive.self, from: read(manifest)) else {
            throw OpsError(code: .configurationError, message: "Cannot read the manifest. Use a JSON file with country, capturedAt and files, up to 8 MiB.",
                           details: ["manifest": .string(manifest)])
        }
        guard (1...500).contains(archive.files.count), archive.country.wholeMatch(of: /[A-Z]{2}/) != nil else {
            throw OpsError(code: .usageError, message: "Use an uppercase country and 1–500 local files.")
        }
        let run = try Self(country: archive.country, output: output, reuse: nil, recipe: ["manifest": .string(manifest)], http: http)
        var total = 0
        for file in archive.files {
            do {
                guard total < 256 << 20 else { throw marketMismatch }
                let data = try read(file.path)
                total += data.count
                guard total <= 256 << 20 else { throw marketMismatch }
                try run.add(archive.read(file, data: data))
            } catch {
                let reason = (error as? ImportIssue)?.rawValue ?? "unreadable_or_mismatched"
                run.snapshot.failures.append(["file": .string(file.path), "reason": .string(reason)])
            }
        }
        return try run.save()
    }

    private enum ImportIssue: String, Error {
        case mixedPeriods = "mixed_period_lengths"
        case duplicateReviews = "duplicate_reviews"
    }

    /// Adds one imported file or none of it. The first period length per source wins.
    private func add(_ rows: [MarketRecord]) throws {
        var rows = rows
        for i in rows.indices {
            let known = snapshot.records.filter { $0.source == rows[i].source }.reduce(into: rows[i].periodLengths) { $0.formUnion($1.periodLengths) }
            guard known.count <= 1 else { throw ImportIssue.mixedPeriods }
            if let fresh = unseen(rows[i]) {
                guard !fresh.isEmpty else { throw ImportIssue.duplicateReviews }
                rows[i].reviews = fresh
            }
        }
        snapshot.records += rows
    }

    /// Overlapping pages repeat reviews. Keep the first copy of each one per app.
    private func unseen(_ row: MarketRecord) -> [MarketReview]? {
        var seen = Set(snapshot.records.filter { $0.id == row.id }.flatMap { $0.reviews?.map(\.id) ?? [] })
        return row.reviews?.filter { seen.insert($0.id).inserted }
    }

    static func searchURL(_ country: String, _ term: String, _ limit: Int, media: Bool, language: String? = nil) throws -> String {
        var parameters = ["country": country, "term": term, "entity": "software", "limit": String(limit)]
        if media { parameters["media"] = "software" }
        parameters["lang"] = language
        return try StoreResearchHTTP.storeURL(path: "search", parameters: parameters).absoluteString
    }

    static func chartURL(_ country: String, _ genre: Int, _ kind: String = "free") -> String {
        "https://itunes.apple.com/\(country.lowercased())/rss/\(chartKinds[kind]?.feed ?? "")/limit=100/genre=\(genre)/json"
    }

    static func reviewsURL(_ country: String, _ id: Int, _ page: Int) -> String {
        let segment = page == 1 ? "" : "page=\(page)/"
        return "https://itunes.apple.com/\(country.lowercased())/rss/customerreviews/\(segment)id=\(id)/sortBy=mostRecent/json"
    }

    /// The longest rate limit a run waits out, in seconds. Anything longer is left to --reuse.
    static let longestWait = 60
    /// The longest a run waits for rate limits in all, in seconds.
    static let longestTotalWait = 600

    private func get(_ url: String) async throws -> Data {
        guard let target = URL(string: url) else { throw marketMismatch }
        var waited = false
        while true {
            if pace.started { try await http.pace() }
            pace.started = true
            let result = try await http.fetch(URLRequest(url: target, timeoutInterval: 30))
            if result.statusCode == 200 { return result.body }
            let delay = result.headers["Retry-After"].flatMap { ASCClient.retryAfterSeconds(header: $0, now: http.now()) }
            if result.statusCode == 429, !waited, let delay, delay <= Self.longestWait, pace.waited + delay <= Self.longestTotalWait {
                waited = true
                pace.waited += delay
                pace.checkpoints.forEach { $0() }
                OpsContext.current.channels.err("Apple asked for a pause of \(delay) s. The run continues by itself afterwards.")
                try await http.wait(delay)
                continue
            }
            throw OpsError(code: result.statusCode == 429 ? .rateLimited : .transportError, message: "Public market request failed.",
                           details: ["httpStatus": .int(result.statusCode), "retryAfterSeconds": delay.map(JSONValue.int),
                                     "redirect": result.headers["Location"].map { .string(String($0.prefix(300))) }].compactMapValues { $0 })
        }
    }

    @discardableResult
    func capture(_ request: MarketRecord, ads: AdsInsights? = nil, account: Int? = nil) async -> MarketRecord? {
        if let cached = prior?.records.first(where: { $0.unavailable == nil && $0.url == request.url && $0.query == request.query && $0.page == request.page }) {
            snapshot.records.append(cached)
            pending.removeAll { $0.url == cached.url && $0.query == cached.query && $0.page == cached.page }
            return cached
        }
        var row = request
        do {
            if pace.throttled { throw OpsError(code: .rateLimited, message: "Deferred after rate limit.") }
            if let query = row.query, let ads, let account {
                if pace.started { try await http.pace() }
                pace.started = true
                let sample = try await ads.popularityPage(country: country, accountID: account, query: query,
                                                         offset: ((row.page ?? 1) - 1) * query.limit, accountChecked: accountChecked)
                accountChecked = true
                row.demand = sample.rows.map(MarketDemand.init)
                row.more = sample.rows.count == query.limit
            } else {
                let bytes = try await get(row.url)
                switch row.source {
                case "chart", "paidChart", "grossingChart", "reviews": try row.parseFeed(bytes)
                case "product": try row.parseProduct(bytes, country: country)
                default: try row.parseApps(bytes)
                }
            }
            if let fresh = unseen(row) {
                guard !fresh.isEmpty else { throw marketMismatch }
                row.reviews = fresh
            }
            if let query = row.query, let points = row.demand {
                let seen = Set(snapshot.records.filter { $0.query == query }.flatMap { $0.demand?.map(\.term) ?? [] })
                guard seen.isDisjoint(with: points.map(\.term)) else { throw marketMismatch }
            }
            row.capturedAt = http.now().ISO8601Format()
            snapshot.records.append(row)
            unsaved += 1
            if unsaved == 10 { pace.checkpoints.forEach { $0() } }
            return row
        } catch {
            let issue = error as? OpsError
            var failure: [String: JSONValue] = ["url": .string(row.url), "source": .string(row.source),
                "reason": .string(issue?.code.rawValue ?? "transport_or_format_error")]
            if let query = row.query {
                failure["query"] = (try? CanonicalJSON.object(from: query)).map(JSONValue.object)
                failure["page"] = row.page.map(JSONValue.int)
            }
            if issue?.code == .rateLimited { pace.throttled = true }
            failure["ids"] = row.ids.map { .array($0.map(JSONValue.int)) }
            failure["httpStatus"] = issue?.details?["httpStatus"]
            failure["redirect"] = issue?.details?["redirect"]
            failure["retryAfterSeconds"] = issue?.details?["retryAfterSeconds"]
            snapshot.failures.append(failure)
            return nil
        }
    }

    package func scan(genres: [String], periods: [String], terms: [String], depth: Int, start: Int, limit: Int,
                      pages: Int, ads: AdsInsights?, account: Int?, includeCharts: Bool) async throws {
        var candidates = terms
        var origins = [String: String]()
        for genre in genres {
            var seeds = [String]()
            if includeCharts {
                for id in Self.charts[genre] ?? [] {
                    let url = Self.chartURL(country, id)
                    if let chart = await capture(.init(source: "chart", capturedAt: "", url: url, genre: genre, id: id))?.chart {
                        for app in chart {
                            let phrases = titleParts(app.title).filter { $0.count >= 2 && $0.utf8.count <= 256 }
                            if let phrase = phrases.last { seeds.append(phrase) }
                        }
                    }
                }
            }
            if let ads, let account {
                seeds = []
                for period in periods {
                    let month = period.count == 7
                    let query = try PopularityQuery(genre: genre, month: month ? period : nil,
                        weekStart: month ? nil : period, terms: terms, limit: 100)
                    for page in 1...pages {
                        let record = MarketRecord(source: "ads", capturedAt: "", url: Self.insights, genre: genre, page: page, query: query)
                        guard let result = await capture(record, ads: ads, account: account) else { break }
                        if period == periods.max() { seeds += result.demand?.map(\.term) ?? [] }
                        if result.more != true { break }
                    }
                }
            }
            for seed in seeds.dropFirst(start - 1).prefix(depth) {
                candidates.append(seed)
                if origins[seed] == nil { origins[seed] = genre }
            }
        }
        var seen = Set<String>()
        for term in candidates where seen.insert(term).inserted {
            guard (try? StoreMarket.terms([term], maximum: 1)) == [term] else { continue }
            // Ask for the titles customers see. The language changes neither the results nor their order.
            let language = StoreLanguages(country).request
            let url = try Self.searchURL(country, term, limit, media: true, language: language)
            await capture(.init(source: "search", capturedAt: "", url: url, genre: origins[term] ?? (genres.count == 1 ? genres[0] : nil),
                                term: term, limit: limit, language: language))
        }
    }

    package func research(ids: [Int], pages: Int) async throws {
        var developers = Set<Int>()
        for id in ids {
            let url = try StoreResearchHTTP.storeURL(path: "lookup", parameters: ["country": country, "id": String(id), "entity": "software"])
            let app = await capture(.init(source: "lookup", capturedAt: "", url: url.absoluteString, id: id))?.apps?.first
            let base = "https://apps.apple.com/\(country.lowercased())/app/"
            let fallback = base + "id\(id)"
            let pageURL = app?.trackViewUrl.flatMap { value -> String? in
                guard let target = URL(string: value), value.hasPrefix(base), target.lastPathComponent == "id\(id)" else { return nil }
                return String(value.prefix { $0 != "?" })
            } ?? fallback
            if let artist = app?.artistId, artist > 0, developers.insert(artist).inserted {
                let portfolio = try StoreResearchHTTP.storeURL(path: "lookup", parameters: [
                    "country": country, "id": String(artist), "entity": "software", "limit": "50"])
                await capture(.init(source: "portfolio", capturedAt: "", url: portfolio.absoluteString, id: artist, limit: 50))
            }
            for page in 1...pages {
                let request = MarketRecord(source: "reviews", capturedAt: "", url: Self.reviewsURL(country, id, page), id: id, page: page)
                guard let result = await capture(request), let reviews = result.reviews else { break }
                if result.more == false || reviews.isEmpty { break }
            }
            // Product pages are what Apple rate-limits. Read them last so that a stop costs no reviews of this app.
            await capture(.init(source: "product", capturedAt: "", url: pageURL, id: id))
        }
    }
}
