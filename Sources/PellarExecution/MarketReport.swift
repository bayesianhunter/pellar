import Foundation
import PellarCore

private struct Category: Encodable {
    let genre: String
    let demandRows: Int
    let sampled: Int
    let evaluated: Int
    let matches: Int
    let supplyLeads: Int
    let bestCandidate: String?
    let chartRows: Int
    let recentChartIDs: [Int]
}

extension MarketDiscovery {
    package static func report(_ path: String, compare: String?, pairs: [String], baseline: String?, genre: String?, terms: [String],
                               minDemand: Int, minRatings: Int, strongRatings: Int, maxStrong: Int, minLow: Int, rows: Int,
                               gapsOnly: Bool, allTerms: Bool, evidence: Bool) throws -> [String: JSONValue] {
        guard (1...100).contains(minDemand), minRatings >= 10, strongRatings >= minRatings, (5...200).contains(rows), (0...5).contains(maxStrong), (1...5).contains(minLow) else {
            throw OpsError(code: .usageError, message: "Invalid demand, ratings or incumbent thresholds.")
        }
        guard genre.map({ Self.charts[$0] != nil || $0 == "UNASSIGNED" }) ?? true else {
            throw OpsError(code: .usageError, message: "Unknown --genre.", details: ["genres": .array((Self.charts.keys + ["UNASSIGNED"]).sorted().map(JSONValue.string))])
        }
        let filter = Screen(minDemand: minDemand, minRatings: minRatings, strongRatings: strongRatings, rows: rows, maxStrong: maxStrong, minLow: minLow)
        let main = try MarketIndex(MarketSnapshot.read(path))
        let prior = try baseline.map { try MarketIndex(MarketSnapshot.read($0)) }
        let other = try compare.map { try MarketIndex(MarketSnapshot.read($0)) }
        guard prior == nil || prior?.snapshot.country == main.snapshot.country,
              other?.snapshot.country != main.snapshot.country else {
            throw OpsError(code: .usageError, message: "Use --baseline for the same country and --compare for another country.")
        }
        guard pairs.isEmpty || other != nil else { throw OpsError(code: .usageError, message: "Pair queries with --compare.") }
        var comparisons = [JSONValue]()
        if let other {
            for pair in pairs {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2, !parts.contains("") else {
                    throw OpsError(code: .usageError, message: "Use --pair HOME=OTHER with two exact public queries.")
                }
                func side(_ index: MarketIndex, _ term: String) throws -> (supply: Supply?, fields: JSONValue) {
                    var fields: [String: JSONValue] = ["country": .string(index.snapshot.country), "term": .string(term)]
                    let supply = index.searches[term].map { Supply($0, term: term, minRatings: minRatings, strongRatings: strongRatings, rows: rows) }
                    fields["supply"] = try supply.map { .object(try CanonicalJSON.object(from: $0)) } ?? .null
                    return (supply, .object(fields))
                }
                let home = try side(main, parts[0]), away = try side(other, parts[1])
                var aligned = false
                if let a = home.supply, let b = away.supply {
                    aligned = a.adequate && b.adequate && a.sameSettings(as: b) && marketDay(a.capturedAt) == marketDay(b.capturedAt)
                }
                comparisons.append(["home": home.fields, "other": away.fields, "sameDayLimitAndAdequate": .bool(aligned)])
            }
        }
        var markets = [JSONValue]()
        for index in [main, other].compactMap({ $0 }) {
            let snapshot = index.snapshot
            let old = snapshot.country == main.snapshot.country ? prior?.opportunities(filter) : nil
            let rows = index.opportunities(filter, prior: old ?? [:]).values.filter {
                (genre == nil || $0.genre == genre) && (terms.isEmpty || terms.contains($0.term))
            }.sorted(by: Opportunity.before)
            let included = rows.filter { (!gapsOnly || $0.screen == "candidate") && (allTerms || $0.supply != nil || !terms.isEmpty) }
            let grouped = Dictionary(grouping: rows, by: \.genre)
            // An archive can hold one chart from several days. The latest counts.
            var latest = [String: MarketRecord]()
            for row in snapshot.records where row.source == "chart" && row.chart != nil && (genre == nil || row.genre == genre) {
                if Storefront.newer(row, than: latest[row.url]) { latest[row.url] = row }
            }
            let charts = latest.values.sorted { $0.url < $1.url }
            let names = Set(grouped.keys).union(charts.compactMap(\.genre))
            var categories = [Category]()
            for name in names {
                let group = grouped[name] ?? []
                let matches = group.filter { $0.screen == "candidate" }
                let lists = charts.filter { $0.genre == name }
                // A query keeps one row per demand source. Count it once per category.
                func queries(_ include: (Opportunity) -> Bool) -> Int { Set(group.filter(include).map(\.term)).count }
                var recent = [Int]()
                for list in lists {
                    guard let at = try? Date.ISO8601FormatStyle().parse(list.capturedAt) else { continue }
                    for app in list.chart ?? [] {
                        if let raw = app.releaseDate, let day = try? Date.ISO8601FormatStyle().parse(raw),
                           (0...15552000).contains(at.timeIntervalSince(day)), !recent.contains(app.id) { recent.append(app.id) }
                    }
                }
                categories.append(.init(genre: name, demandRows: queries { $0.trend.popularity != nil },
                    sampled: queries { $0.supply != nil }, evaluated: queries { ["candidate", "below_filter"].contains($0.screen) },
                    matches: queries { $0.screen == "candidate" }, supplyLeads: queries { $0.signals.contains("few_strong_low_satisfaction") },
                    bestCandidate: matches.first?.term, chartRows: lists.reduce(0) { $0 + ($1.chart?.count ?? 0) },
                    recentChartIDs: recent))
            }
            categories.sort { (-$0.matches, -$0.supplyLeads, -$0.evaluated, -$0.demandRows, -$0.chartRows, $0.genre)
                < (-$1.matches, -$1.supplyLeads, -$1.evaluated, -$1.demandRows, -$1.chartRows, $1.genre) }
            var overlaps = [String: [String]]()
            for term in Set(included.map(\.term)).sorted() {
                for app in (index.searches[term]?.apps ?? []).prefix(5) {
                    overlaps[String(app.trackId), default: []].append(term)
                }
            }
            var result: [String: JSONValue] = [
                "country": .string(snapshot.country), "recipe": .object(snapshot.recipe),
                "failures": .array(snapshot.failures.map(JSONValue.object)),
                "sources": .array(try snapshot.records.map { row in
                    var summary = row
                    summary.apps = nil
                    summary.chart = nil
                    summary.reviews = nil
                    summary.demand = nil
                    summary.product = nil
                    var fields = try CanonicalJSON.object(from: summary)
                    fields["returned"] = (row.apps?.count ?? row.chart?.count ?? row.demand?.count ?? row.reviews?.count).map(JSONValue.int)
                    if let page = row.product {
                        fields["visibleVersions"] = .int(page.versions.count)
                        fields["visiblePriceLabels"] = .int(page.purchaseLabels.count)
                    }
                    return .object(fields)
                }),
                "categories": .array(try categories.map { .object(try CanonicalJSON.object(from: $0)) }),
                "terms": .array(try included.map { .object(try CanonicalJSON.object(from: $0)) }),
                "overlapTopFive": .object(overlaps.filter { $0.value.count > 1 }.mapValues { .array($0.map(JSONValue.string)) }),
                "duplicateSearchesUsingLatest": .array(index.duplicateSearches.sorted().map(JSONValue.string)),
                "queries": .int(index.searches.count), "positions": .int(index.searches.values.reduce(0) { $0 + ($1.apps?.count ?? 0) }),
                "uniqueApps": .int(Set(index.searches.values.flatMap { $0.apps?.map(\.trackId) ?? [] }).count)
            ]
            if evidence { result["evidence"] = .array(try snapshot.records.map { .object(try CanonicalJSON.object(from: $0)) }) }
            markets.append(.object(result))
        }
        return [
            "snapshot": .string(path), "compare": compare.map(JSONValue.string) ?? .null,
            "baseline": baseline.map(JSONValue.string) ?? .null,
            "markets": .array(markets), "pairedSupply": .array(comparisons),
            "criteria": ["minDemand": .int(minDemand), "minRatings": .int(minRatings), "minLow": .int(minLow),
                         "maxStrong": .int(maxStrong), "strongRatings": .int(strongRatings), "strong": "Rating of 4.2 or more from at least strongRatings votes", "low": "0 < rating < 4", "rows": .int(rows),
                         "newcomers": "All returned products released within 365 days, and those of them known to be below minRatings votes. Absent without release dates. Unrelated results count too.",
                         "screen": "Five results with vote counts, at least three sufficiently rated. Rank by screen, supply lead, demand, fewer strong, more low.",
                         "categories": "Matches then supply leads, evaluated terms, demand coverage and free chart size. Unequal samples bias totals."],
            "limits": [
                "Relative demand only. Missing values are unknown. Chart ranks, genre keyword ranks and API positions are different.",
                "Screens are hypotheses. Check brands, unrelated intent, access barriers, review versions and stronger alternatives.",
                "Vote thresholds are absolute. In a small storefront lower strongRatings and minRatings, or its leading apps count as weak.",
                "Compare local intent and capture windows separately. Never subtract cross-country popularity or infer installs or revenue.",
                "Public pages and review feeds can be incomplete. Zero visible labels or versions means unknown availability."
            ]
        ]
    }
}
