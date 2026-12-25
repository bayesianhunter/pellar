import ArgumentParser
import Foundation
import PellarCore
import PellarExecution

struct MarketCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "market",
        abstract: "Explore markets without an app ID. Collect public evidence, replay archives and rank opportunities.",
        subcommands: [MarketScan.self, MarketCross.self, MarketResearch.self, MarketReplay.self, MarketReport.self, MarketLeads.self, MarketGaps.self])
    @OptionGroup var global: GlobalOptions
}

private struct CaptureOptions: ParsableArguments {
    @Option(help: "Two-letter storefront country.") var country: String
    @Option(help: "New private snapshot file in an existing directory.") var output: String
    @Option(help: "Reuse successes from the same collection settings and retry missing requests.") var reuse: String?

    func make(_ recipe: [String: JSONValue]) throws -> MarketDiscovery {
        try MarketDiscovery(country: country, output: output, reuse: reuse, recipe: recipe, http: StoreResearchOverrides.http)
    }
}

private func captured(_ command: String, _ data: [String: JSONValue]) {
    ASCCommandSupport.emit(subcommand: "market " + command, data: data, human: [
        "\(data["status"]?.adsString ?? "")  \(data["snapshot"]?.adsString ?? "")",
        "Failures: \(data["failures"]?.adsArray?.count ?? 0). Inspect with market report."
    ])
}

private struct MarketScan: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "scan",
        abstract: "Sample free app charts, optional Apple Ads term ranks and public searches. No project or app required.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var capture: CaptureOptions
    @OptionGroup var ads: AdsCredentials
    @Option(help: "Category. Repeat or omit for all Ads genres.") var genre: [ListedName<MarketGenres>] = []
    @Option(help: "Additional public query, up to 50. With Ads, filters the popularity report to these terms.") var term: [String] = []
    @Option(help: "Automatic searches per genre from ranked terms or chart titles, 0–100.") var depth = 2
    @Option(help: "First automatic seed position, one-based.") var start = 1
    @Option(help: "Results per public query, 5–200.") var limit = 15
    @Flag(help: "Skip charts for explicit queries or Ads research.") var skipCharts = false
    @Option(help: "Exact authorized Apple Ads account from aso accounts. Enables Insights.") var adAccount: Int?
    @Option(help: "UTC Sunday YYYY-MM-DD or month YYYY-MM. Repeat for like periods, up to 52. Requires Ads.") var period: [String] = []
    @Option(help: "Maximum 100-row Ads pages per genre and period, 1–5.") var pages = 1

    func run() async throws {
        let terms = try StoreMarket.terms(term, maximum: 50)
        let authorized = adAccount != nil
        // Without charts or Ads only the given terms are searched. The recipe should not name categories nobody sampled.
        let termsOnly = skipCharts && !authorized
        let genres = genre.isEmpty ? (termsOnly ? [] : PopularityQuery.genres) : genre.map(\.rawValue)
        let depth = termsOnly ? 0 : depth
        guard Set(genres).count == genres.count, genres.allSatisfy({ MarketDiscovery.charts[$0] != nil }),
              (0...100).contains(depth), (1...500).contains(start), (5...200).contains(limit), (1...5).contains(pages),
              depth * genres.count + terms.count <= 200, (depth * genres.count + terms.count) * limit <= 4000,
              !skipCharts || authorized || !terms.isEmpty, (adAccount ?? 1) > 0,
              authorized == !period.isEmpty, authorized || (ads.profile == nil && ads.adsDirectory == nil && pages == 1),
              Set(period).count == period.count, Set(period.map(\.count)).count <= 1, period.count <= 52,
              period.count * genres.count * pages <= 200 else {
            throw OpsError(code: .usageError, message: "Check categories, sampling bounds and Ads periods. Limit to 200 queries, 4,000 app positions and 200 Ads pages.")
        }
        for category in genres {
            for date in period {
                _ = try PopularityQuery(genre: category, month: date.count == 7 ? date : nil,
                    weekStart: date.count == 7 ? nil : date, terms: terms, limit: 100)
            }
        }
        let run = try capture.make([
            "kind": "scan", "genres": .array(genres.map(JSONValue.string)), "terms": .array(terms.map(JSONValue.string)),
            "depth": .int(depth), "start": .int(start), "limit": .int(limit), "charts": .bool(!skipCharts),
            "periods": .array(period.map(JSONValue.string)), "pages": .int(pages), "account": adAccount.map(JSONValue.int) ?? .null
        ])
        let client = authorized ? try await ads.connect() : nil
        try await run.scan(genres: genres, periods: period, terms: terms, depth: depth, start: start,
                           limit: limit, pages: pages, ads: client, account: adAccount, includeCharts: !skipCharts)
        captured("scan", try run.save())
    }
}

private struct MarketCross: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cross",
        abstract: "Sample free, paid and top-grossing charts in 1–5 storefronts and look every charted app up by ID in all of them. No term or app ID required.")
    @OptionGroup var global: GlobalOptions
    @Option(help: "Two-letter storefront country. Repeat for up to 5 countries.") var country: [String]
    @Option(help: "Chart category. Repeat or omit for all except CATALOGS, whose feeds are empty.") var genre: [ListedName<MarketGenres>] = []
    @Option(help: "Chart to sample. Repeat or omit for all.") var chart: [ListedName<MarketCharts>] = []
    @Option(help: "Chart ranks to look up, 1–100.") var top = 50
    @Option(help: "Existing private directory for one new snapshot per country, such as JP.json.") var outputDirectory: String
    @Option(help: "Directory of an earlier run with the same settings. Keeps its successes and retries the rest.") var reuse: String?

    func run() async throws {
        let countries = country.map { $0.uppercased() }
        let genres = genre.isEmpty ? MarketDiscovery.charts.keys.filter { $0 != "CATALOGS" }.sorted() : genre.map(\.rawValue)
        let kinds = chart.isEmpty ? MarketCharts.names : chart.map(\.rawValue)
        let samples = genres.reduce(0) { $0 + (MarketDiscovery.charts[$1]?.count ?? 0) } * kinds.count * countries.count
        guard (1...5).contains(countries.count), Set(countries).count == countries.count,
              Set(genres).count == genres.count, genres.allSatisfy({ MarketDiscovery.charts[$0] != nil }),
              Set(kinds).count == kinds.count, kinds.allSatisfy({ MarketDiscovery.chartKinds[$0] != nil }),
              (1...100).contains(top), samples * top <= 20000 else {
            throw OpsError(code: .usageError, message: "Choose 1–5 distinct countries, known categories and charts and at most 20,000 chart positions.")
        }
        let data = try await MarketDiscovery.cross(countries: countries, genres: genres, charts: kinds, top: top,
                                                   directory: outputDirectory, reuse: reuse, http: StoreResearchOverrides.http)
        var lines = ["\(data["status"]?.adsString ?? "")  \(data["products"]?.adsInt ?? 0) charted products"]
        for market in data["markets"]?.adsArray ?? [] {
            lines.append("\(market[ads: "country"].adsString ?? "")  \(market[ads: "snapshot"].adsString ?? "")  "
                + "\(market[ads: "failures"].adsArray?.count ?? 0) failures")
        }
        ASCCommandSupport.emit(subcommand: "market cross", data: data, human: lines)
    }
}

private struct MarketLeads: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "leads",
        abstract: "List products in one country that merit a closer look, offline: fast starters, earners with and without a weakness, and changes since a baseline.")
    @OptionGroup var global: GlobalOptions
    @Option(help: "Private snapshot from market cross or scan. Repeat to combine up to 20 from one country.") var snapshot: [String]
    @Option(help: "Earlier snapshot of the same country. Enables recent_low_ratings and rank_rise.") var baseline: String?
    @Option(help: "Snapshot of another country with the same charts. Repeat for several. Adds how each lead does there and lists local ones first.") var compare: [String] = []
    @Option(help: "Only show this kind of lead. Repeat for several.") var kind: [ListedName<LeadKinds>] = []
    @Option(help: "Only show products on this chart category.") var genre: ListedName<MarketGenres>?
    @Option(help: "Local two-letter language code. Repeat for several. Defaults to Apple's languages for the storefront.") var language: [String] = []
    @Option(help: "Days since release that make a product new.") var newDays = LeadCriteria().newDays
    @Option(help: "Votes needed by a new product, or added since the baseline.") var newRatings = LeadCriteria().newRatings
    @Option(help: "Votes needed to judge an established product.") var minRatings = LeadCriteria().minRatings
    @Option(help: "Ratings below this are low, 0–5.") var maxRating = LeadCriteria().maxRating
    @Option(help: "Days without an update that make a product stale.") var staleDays = LeadCriteria().staleDays
    @Option(help: "Chart places gained since the baseline, 1–100.") var minRise = LeadCriteria().minRise
    @Option(help: "Skip products with more votes, such as major brands.") var maxRatings: Int?
    @Flag(help: "Include games.") var games = false
    @Option(help: "Products to list per kind. Totals always cover all of them.") var rows = LeadFilter().rows

    func run() throws {
        var criteria = LeadCriteria()
        criteria.newDays = newDays
        criteria.newRatings = newRatings
        criteria.minRatings = minRatings
        criteria.maxRating = maxRating
        criteria.staleDays = staleDays
        criteria.minRise = minRise
        var filter = LeadFilter()
        filter.kinds = kind.map(\.rawValue)
        filter.genre = genre?.rawValue
        filter.compare = compare
        filter.maxRatings = maxRatings
        filter.games = games
        filter.rows = rows
        let codes = language.map { $0.uppercased() }
        guard codes.allSatisfy({ $0.wholeMatch(of: /[A-Z]{2}/) != nil }) else {
            throw OpsError(code: .usageError, message: "Use --language with a two-letter code, such as FR.")
        }
        let data = try MarketDiscovery.leads(snapshot, baseline: baseline, languages: Set(codes), criteria: criteria, filter: filter)
        var lines = ["Places to look, not conclusions. Review evidence, cautions and limits with --json."]
        for group in data["leads"]?.adsArray ?? [] {
            let result = group[ads: "missing"].adsString.map { "not checked, needs " + $0.replacingOccurrences(of: "_", with: " ") }
            lines.append("\(group[ads: "kind"].adsString ?? "")  \(result ?? String(group[ads: "matching"].adsInt ?? 0))")
            for row in group[ads: "products"].adsArray?.prefix(10) ?? [] {
                lines.append("  \(row[ads: "app"].adsInt ?? 0)  \(row[ads: "name"].adsString ?? "")  \(row[ads: "votes"].adsInt ?? 0) votes")
            }
        }
        ASCCommandSupport.emit(subcommand: "market leads", data: data, human: lines)
    }
}

private struct MarketGaps: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "gaps",
        abstract: "Classify supply gaps between storefronts offline, in both directions, from market cross snapshots.")
    @OptionGroup var global: GlobalOptions
    @Option(help: "Private snapshot from market cross. Repeat once per country.") var snapshot: [String]
    @Option(help: "Only show products charted in this country.") var from: String?
    @Option(help: "Only show gaps in this country.") var to: String?
    @Option(help: "Only show this chart category.") var genre: ListedName<MarketGenres>?
    @Option(help: "Only show this gap kind. Repeat for several.") var kind: [ListedName<GapKinds>] = []
    @Option(help: "Show the full evidence for this charted app ID, whatever its result. Repeat for several.") var app: [Int] = []
    @Option(help: "Local language as COUNTRY=CODE, such as CH=FR. Repeat for several. Defaults to Apple's languages for the storefront.") var language: [String] = []
    @Option(help: "Votes needed to judge a rating in the target country.") var minRatings = GapCriteria().minRatings
    @Option(help: "Ratings below this are low in the target country, 0–5.") var maxRating = GapCriteria().maxRating
    @Option(help: "Rating that proves a product at home, 0–5.") var minHomeRating = GapCriteria().minHomeRating
    @Option(help: "Votes that prove a product at home.") var minHomeRatings = GapCriteria().minHomeRatings
    @Option(help: "Skip products with more votes at home, such as major brands.") var maxHomeRatings: Int?
    @Option(help: "Days without an update that make a local product stale.") var staleDays = GapCriteria().staleDays
    @Flag(help: "Also list matches with too few ratings to judge.") var includeInsufficient = false
    @Option(help: "Products to list per direction. Totals always cover all of them.") var rows = 50

    func run() throws {
        var criteria = GapCriteria()
        criteria.minRatings = minRatings
        criteria.maxRating = maxRating
        criteria.minHomeRating = minHomeRating
        criteria.minHomeRatings = minHomeRatings
        criteria.maxHomeRatings = maxHomeRatings
        criteria.staleDays = staleDays
        var filter = GapFilter()
        filter.from = from?.uppercased()
        filter.to = to?.uppercased()
        filter.genre = genre?.rawValue
        filter.kinds = kind.map(\.rawValue)
        filter.apps = app
        filter.insufficient = includeInsufficient
        filter.rows = rows
        var languages = [String: Set<String>]()
        for item in language {
            guard let match = item.uppercased().wholeMatch(of: /([A-Z]{2})=([A-Z]{2})/) else {
                throw OpsError(code: .usageError, message: "Use --language COUNTRY=CODE with two-letter codes, such as CH=FR.")
            }
            languages[String(match.1), default: []].insert(String(match.2))
        }
        let data = try MarketDiscovery.gaps(snapshot, languages: languages, criteria: criteria, filter: filter)
        var lines = ["Screened leads only. Review sources, cautions and limits with --json."]
        for direction in data["directions"]?.adsArray ?? [] {
            lines.append("\(direction[ads: "from"].adsString ?? "") -> \(direction[ads: "to"].adsString ?? "")  \(direction[ads: "matching"].adsInt ?? 0) products")
            for category in direction[ads: "categories"].adsArray ?? [] {
                lines.append("  \(category[ads: "genre"].adsString ?? "")  \(category[ads: "gaps"].adsInt ?? 0) gaps of \(category[ads: "evaluated"].adsInt ?? 0), "
                    + "\(category[ads: "insufficient"].adsInt ?? 0) insufficient, \(category[ads: "unknown"].adsInt ?? 0) unknown")
            }
            for row in direction[ads: "products"].adsArray?.prefix(20) ?? [] {
                let kinds = row[ads: "matched"].adsArray?.compactMap { $0[ads: "kind"].adsString }.joined(separator: ", ") ?? ""
                lines.append("  \(row[ads: "app"].adsInt ?? 0)  \(row[ads: "name"].adsString ?? "")  \(kinds)")
            }
        }
        ASCCommandSupport.emit(subcommand: "market gaps", data: data, human: lines)
    }
}

private struct MarketResearch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "research",
        abstract: "Read public listings, developer portfolios, versions, purchase labels and recent reviews.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var capture: CaptureOptions
    @Option(help: "Public competitor ID. Repeat up to 20 times.") var app: [Int]
    @Option(help: "Recent review pages per app, 1–10.") var pages = 1

    func run() async throws {
        guard (1...20).contains(app.count), app.allSatisfy({ $0 > 0 }), Set(app).count == app.count,
              (1...10).contains(pages) else { throw OpsError(code: .usageError, message: "Choose 1–20 distinct IDs and 1–10 pages.") }
        let run = try capture.make(["kind": "research", "apps": .array(app.map(JSONValue.int)), "pages": .int(pages)])
        try await run.research(ids: app, pages: pages)
        captured("research", try run.save())
    }
}

private struct MarketReplay: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "replay",
        abstract: "Import saved public responses or ASO observations offline. See the discovery reference for manifest fields.")
    @OptionGroup var global: GlobalOptions
    @Option(help: "Local JSON manifest with country, capturedAt and files.") var manifest: String
    @Option(help: "New private snapshot file.") var output: String

    func run() throws {
        captured("replay", try MarketDiscovery.replay(manifest: manifest, output: output, http: StoreResearchOverrides.http))
    }
}

private struct MarketReport: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "report", abstract: "Rank sampled categories and queries offline, inspect gaps and compare markets.")
    @OptionGroup var global: GlobalOptions
    @Option(help: "Private snapshot.") var snapshot: String
    @Option(help: "Second storefront snapshot for a side-by-side comparison.") var compare: String?
    @Option(help: "Pair exact local queries as HOME=OTHER with --compare. Repeat for multiple intents.") var pair: [String] = []
    @Option(help: "Earlier same-store snapshot for growth and exposure checks.") var baseline: String?
    @Option(help: "Only show this genre.") var genre: String?
    @Option(help: "Filter by exact query. Repeat for local variants.") var term: [String] = []
    @Option(help: "Relative demand cutoff, 1–100.") var minDemand = 55
    @Option(help: "Minimum votes for a low-rated app, 10 or more.") var minRatings = 50
    @Option(help: "Votes that make a well-rated app a strong incumbent. Lower it in a small storefront.") var strongRatings = 1000
    @Option(help: "Maximum strong incumbents among five, 0–5.") var maxStrong = 1
    @Option(help: "Results to list per query, 5–200. Scores always use the first five.") var rows = 5
    @Option(help: "Minimum low-rated apps among five, 1–5.") var minLow = 2
    @Flag(help: "Only include terms passing the full screen.") var gapsOnly = false
    @Flag(help: "Show all demand rows, including unsearched terms.") var allTerms = false
    @Flag(help: "Include underlying records with listings, chart ranks, weekly values and review texts.") var evidence = false

    func run() throws {
        let data = try MarketDiscovery.report(snapshot, compare: compare, pairs: pair, baseline: baseline, genre: genre?.uppercased(),
            terms: term, minDemand: minDemand, minRatings: minRatings, strongRatings: strongRatings, maxStrong: maxStrong, minLow: minLow, rows: rows,
            gapsOnly: gapsOnly, allTerms: allTerms, evidence: evidence)
        var lines = ["Sampled opportunities only. Review coverage, ambiguity and source dates with --json."]
        for market in data["markets"]?.adsArray ?? [] {
            lines.append(market[ads: "country"].adsString ?? "")
            for category in market[ads: "categories"].adsArray ?? [] {
                lines.append("\(category[ads: "genre"].adsString ?? "")  \(category[ads: "matches"].adsInt ?? 0) matches")
            }
            for row in market[ads: "terms"].adsArray?.prefix(20) ?? [] {
                lines.append("\(row[ads: "term"].adsString ?? "")  \(row[ads: "screen"].adsString ?? "")")
            }
        }
        ASCCommandSupport.emit(subcommand: "market report", data: data, human: lines)
    }
}
