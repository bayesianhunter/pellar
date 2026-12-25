import Foundation
import PellarCore

/// Splits a store title at its separators. A hyphen inside a word, as in Wi-Fi, stays.
func titleParts(_ title: String) -> [String] {
    title.split(separator: /[｜|:：–—・【】()（）\/]|\s-|-\s/).map { $0.trimmingCharacters(in: .whitespaces) }
}

/// Turkish pairs I with ı and İ with i.
func folded(_ text: String) -> [String] { ["en", "tr"].map { text.lowercased(with: Locale(identifier: $0)) } }

struct Screen {
    let minDemand: Int
    let minRatings: Int
    let strongRatings: Int
    var rows = 5
    let maxStrong: Int
    let minLow: Int
}

struct Series: Hashable {
    let genre: String
    let term: String
    let source: String
}

struct Trend: Encodable {
    let period: String?
    let popularity: Int?
    let rankInGenre: Int?
    let observedPeriods: Int
    let conflict: Bool
    var fourWeekChange: Int?
    var yearMedian: Double?
    var annualRange: [Int]?
    var peakWeeks: [String]?

    init(_ rows: [MarketDemand], end: String?) {
        let grouped = Dictionary(grouping: rows, by: \.period)
        let scores = grouped.compactMapValues { group -> Int? in
            let values = Set(group.compactMap(\.popularity))
            return values.count == 1 ? values.first : nil
        }
        observedPeriods = scores.count
        period = end
        conflict = grouped.values.contains { Set($0.compactMap(\.popularity)).count > 1 }
        popularity = end.flatMap { scores[$0] }
        rankInGenre = end.flatMap { grouped[$0]?.compactMap(\.rankInGenre).min() }
        guard let end, end.count == 10, let now = try? Date.ISO8601FormatStyle().year().month().day().parse(end),
              let popularity, !conflict else { return }
        let weeks = (0..<52).map { now.addingTimeInterval(-604800 * Double($0)).formatted(.iso8601.year().month().day()) }
        if let prior = scores[weeks[4]] { fourWeekChange = popularity - prior }
        let values = weeks.compactMap { scores[$0] }.sorted()
        if values.count == 52 {
            yearMedian = Double(values[25] + values[26]) / 2
            annualRange = [values[0], values[51]]
            peakWeeks = weeks.filter { scores[$0] == values[51] }
        }
    }
}

struct Supply: Encodable {
    struct Position: Encodable {
        let position: Int
        let app: Int
        let name: String
        let seller: String?
        let rating: Double?
        let votes: Int?
        let released: String?
        let price: String?
        let titleContainsTerm: Bool
    }
    let capturedAt: String
    let sourceURL: String
    let limit: Int?
    let returned: Int
    let top: [Position]
    let strong: Int
    let games: Int
    let gameGenreUnknown: Int
    let strongBroad: Int
    let low: Int
    let rated: Int
    let votesKnown: Int
    let staleIDs: [Int]
    let recentIDs: [Int]
    /// Of all returned products, those released within a year, and those of them known to have fewer than minRatings votes.
    /// Nil when no release date is known.
    let newcomers: Int?
    let newcomersWithFewRatings: Int?
    let updatesKnown: Int
    let launchesKnown: Int
    let genreNames: [String]
    let sellerHHI: Double?
    let sellersKnown: Int
    let outsideTopStrong: Int
    let adequate: Bool
    let titlePhrases: [String]

    /// Same result limit and media filter. Term, country and date are checked by the caller.
    func sameSettings(as other: Supply) -> Bool {
        limit == other.limit && sourceURL.contains("media=software") == other.sourceURL.contains("media=software")
    }

    init(_ sample: MarketRecord, term: String, minRatings: Int, strongRatings: Int, rows: Int = 5) {
        let apps = sample.apps ?? []
        let five = apps.prefix(5)
        // Further searches need explicit selection. Never treat title fragments as measured demand.
        var phrases = Set<String>()
        for app in apps {
            for phrase in titleParts(app.trackName).flatMap({ $0.split(separator: /[,、]/).map { $0.trimmingCharacters(in: .whitespaces) } }) {
                if (2...48).contains(phrase.count), phrase != term, phrase != app.trackName {
                    phrases.insert(phrase)
                }
            }
        }
        titlePhrases = Array(phrases.sorted().prefix(20))
        capturedAt = sample.capturedAt
        sourceURL = sample.url
        limit = sample.limit
        returned = apps.count
        // Every score below uses the first five.
        top = apps.prefix(rows).enumerated().map { index, app in
            Position(position: index + 1, app: app.trackId, name: app.trackName, seller: app.sellerName,
                     rating: app.averageUserRating, votes: app.userRatingCount,
                     released: app.releaseDate, price: app.formattedPrice,
                     titleContainsTerm: zip(folded(app.trackName), folded(term)).contains { $0.contains($1) })
        }
        func strongApp(_ app: MarketApp) -> Bool {
            (app.userRatingCount ?? 0) >= strongRatings && (app.averageUserRating ?? 0) >= 4.2
        }
        strong = five.filter(strongApp).count
        let gameGenres = five.compactMap(\.gameGenre)
        games = gameGenres.filter { $0 }.count
        gameGenreUnknown = five.count - gameGenres.count
        outsideTopStrong = apps.dropFirst(5).filter(strongApp).count
        strongBroad = five.filter { ($0.userRatingCount ?? 0) >= strongRatings / 2 && ($0.averageUserRating ?? 0) >= 4 }.count
        low = five.filter { ($0.userRatingCount ?? 0) >= minRatings && ($0.averageUserRating ?? 5) < 4 && ($0.averageUserRating ?? 0) > 0 }.count
        votesKnown = five.filter { $0.userRatingCount != nil }.count
        rated = five.filter { ($0.userRatingCount ?? 0) >= minRatings && ($0.averageUserRating ?? 0) > 0 }.count
        adequate = five.count == 5 && votesKnown == 5 && rated >= 3
            && five.allSatisfy { ($0.userRatingCount ?? 0) < strongRatings || ($0.averageUserRating ?? 0) > 0 }
        genreNames = Set(five.compactMap(\.primaryGenreName)).sorted()
        let sellers = five.compactMap(\.sellerName).filter { !$0.isEmpty }
        sellersKnown = sellers.count
        if sellers.count == five.count && !five.isEmpty {
            sellerHHI = Dictionary(grouping: sellers, by: { $0 }).values.reduce(0.0) { sum, group in
                sum + pow(Double(group.count) / Double(five.count), 2)
            }
        } else { sellerHHI = nil }
        func age(_ raw: String?) -> Double? {
            guard let raw, let date = try? Date.ISO8601FormatStyle().parse(raw),
                  let at = try? Date.ISO8601FormatStyle().parse(sample.capturedAt), date <= at else { return nil }
            return at.timeIntervalSince(date) / 86400
        }
        updatesKnown = five.compactMap { age($0.currentVersionReleaseDate) }.count
        launchesKnown = five.compactMap { age($0.releaseDate) }.count
        staleIDs = five.filter { (age($0.currentVersionReleaseDate) ?? 0) >= 730 }.map(\.trackId)
        recentIDs = five.filter { (age($0.releaseDate) ?? .infinity) <= 180 }.map(\.trackId)
        let young = apps.filter { (age($0.releaseDate) ?? .infinity) <= 365 }
        let dated = apps.isEmpty || apps.contains { age($0.releaseDate) != nil }
        newcomers = dated ? young.count : nil
        newcomersWithFewRatings = dated ? young.filter { $0.userRatingCount.map { $0 < minRatings } == true }.count : nil
    }
}

struct Opportunity: Encodable {
    let genre: String
    let term: String
    let demandSource: String
    let demandURLs: [String]
    let trend: Trend
    let supply: Supply?
    let screen: String
    var signals = [String]()
    var cautions = [String]()
    var priorPeriod: String?
    var popularityChange: Int?
    var strongChange: Int?
    var newToTop: [Int]?

    init(key: Series, urls: [String], trend: Trend, supply: Supply?, filter: Screen, prior: Opportunity?) {
        genre = key.genre
        term = key.term
        demandSource = key.source
        demandURLs = urls
        self.trend = trend
        self.supply = supply
        guard let supply else { screen = "not_sampled"; return }
        if supply.genreNames.count > 1 { cautions.append("mixed_categories") }
        if supply.games > 0, key.genre != "GAMES" { cautions.append("games_in_top_five") }
        if supply.top.prefix(5).contains(where: { zip(folded($0.name), folded(key.term)).contains { $0.hasPrefix($1) } }) { cautions.append("possible_brand") }
        if supply.rated < 5 { cautions.append("sparse_ratings") }
        if supply.outsideTopStrong > 0 { cautions.append("strong_beyond_top_five") }
        if supply.returned == supply.limit { cautions.append("sample_capped") }
        if trend.conflict { cautions.append("conflicting_popularity") }
        if !supply.staleIDs.isEmpty { signals.append("stale_updates") }
        if !supply.recentIDs.isEmpty { signals.append("recent_launch_visible") }
        if supply.low >= filter.minLow { signals.append("low_satisfaction") }
        if let prior, let old = prior.supply, old.sameSettings(as: supply), old.returned >= 5, supply.returned >= 5,
           let before = marketDay(old.capturedAt), let after = marketDay(supply.capturedAt), before < after {
            let previous = Set(old.top.prefix(5).map(\.app))
            newToTop = supply.top.prefix(5).map(\.app).filter { !previous.contains($0) }
            if let earlier = prior.trend.period, let current = trend.period, earlier.count == current.count, earlier < current,
               let now = trend.popularity, let then = prior.trend.popularity, supply.adequate, old.adequate,
               !trend.conflict, !prior.trend.conflict {
                priorPeriod = earlier
                popularityChange = now - then
                strongChange = supply.strong - old.strong
                if now - then >= 5 && supply.strong <= old.strong { signals.append("growth_without_more_strong_apps") }
            }
        }
        if supply.adequate && supply.low >= filter.minLow && supply.strong <= filter.maxStrong {
            signals.append("few_strong_low_satisfaction")
        }
        guard supply.adequate, let score = trend.popularity, !trend.conflict else { screen = "insufficient"; return }
        if score >= filter.minDemand && supply.strong <= filter.maxStrong {
            signals.append("high_demand_few_strong")
            screen = supply.low >= filter.minLow ? "candidate" : "below_filter"
        } else { screen = "below_filter" }
    }

    static func before(_ a: Self, _ b: Self) -> Bool {
        let order = ["candidate": 0, "below_filter": 1, "insufficient": 2, "not_sampled": 3]
        if a.screen != b.screen { return order[a.screen, default: 4] < order[b.screen, default: 4] }
        let lead = "few_strong_low_satisfaction"
        if a.signals.contains(lead) != b.signals.contains(lead) { return a.signals.contains(lead) }
        if a.trend.popularity != b.trend.popularity { return (a.trend.popularity ?? -1) > (b.trend.popularity ?? -1) }
        if a.supply?.strong != b.supply?.strong { return (a.supply?.strong ?? 6) < (b.supply?.strong ?? 6) }
        if a.supply?.low != b.supply?.low { return (a.supply?.low ?? -1) > (b.supply?.low ?? -1) }
        return (a.term, a.genre, a.demandSource) < (b.term, b.genre, b.demandSource)
    }
}

struct MarketIndex {
    let snapshot: MarketSnapshot
    var series = [Series: [MarketDemand]]()
    var searches = [String: MarketRecord]()
    var urls = [Series: Set<String>]()
    var latest = [String: String]()
    var duplicateSearches = [String]()

    init(_ snapshot: MarketSnapshot) throws {
        self.snapshot = snapshot
        var lengths = [String: Int]()
        if let requested = snapshot.recipe["periods"]?.adsArray?.compactMap(\.adsString).max() { latest["ads"] = requested }
        for row in snapshot.records {
            if let term = row.term, row.apps != nil {
                if let existing = searches[term] {
                    duplicateSearches.append(term)
                    if let kept = marketDate(existing.capturedAt), let next = marketDate(row.capturedAt), kept > next { continue }
                }
                searches[term] = row
            }
            for length in row.periodLengths {
                guard lengths[row.source, default: length] == length else {
                    throw OpsError(code: .usageError, message: "Snapshot mixes weekly and monthly periods. Import each into its own snapshot.",
                                   details: ["source": .string(row.source)])
                }
                lengths[row.source] = length
            }
            for item in row.demand ?? [] {
                let key = Series(genre: item.genre, term: item.term, source: row.source)
                series[key, default: []].append(item)
                urls[key, default: []].insert(row.url)
                latest[row.source] = max(latest[row.source] ?? "", item.period)
            }
            if let query = row.query {
                let end = query.month ?? query.weekStart ?? ""
                latest[row.source] = max(latest[row.source] ?? "", end)
            }
        }
        let known = Set(series.keys.map(\.term))
        for (term, row) in searches where !known.contains(term) {
            series[Series(genre: row.genre ?? "UNASSIGNED", term: term, source: "unknown")] = []
        }
    }

    func opportunities(_ filter: Screen, prior: [Series: Opportunity] = [:]) -> [Series: Opportunity] {
        var output = [Series: Opportunity]()
        for (key, points) in series {
            let trend = Trend(points, end: latest[key.source])
            let supply = searches[key.term].map { Supply($0, term: key.term, minRatings: filter.minRatings, strongRatings: filter.strongRatings, rows: filter.rows) }
            output[key] = Opportunity(key: key, urls: urls[key]?.sorted() ?? [], trend: trend, supply: supply, filter: filter, prior: prior[key])
        }
        return output
    }
}
