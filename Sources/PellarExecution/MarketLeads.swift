import Foundation
import PellarCore

package struct LeadCriteria {
    package var newDays = 180
    package var newRatings = 20
    package var minRatings = 50
    package var maxRating = 4.0
    package var staleDays = 730
    package var minRise = 20
    package init() {}
}

package struct LeadFilter {
    package var kinds = [String]()
    package var genre: String?
    package var maxRatings: Int?
    package var games = false
    package var rows = 20
    package var compare = [String]()
    package init() {}
}

private struct Lead {
    let id: Int
    var because: [String: JSONValue]
    /// Lower comes first. The app ID breaks ties.
    let order: [Double]
    var cautions = [String]()
}

package extension MarketDiscovery {
    static let leadKinds = ["fast_start", "earning_low_rating", "earning_stale", "earning_not_localized", "earning_steady", "recent_low_ratings", "rank_rise"]
    private static let changeKinds: Set<String> = ["recent_low_ratings", "rank_rise"]

    /// Lists products in one country that are worth a closer look, with the evidence for each. It draws no conclusion.
    static func leads(_ paths: [String], baseline: String?, languages: Set<String>, criteria rule: LeadCriteria, filter: LeadFilter) throws -> [String: JSONValue] {
        let (establishedDays, overflow) = rule.newDays.addingReportingOverflow(365)
        guard rule.newDays >= 1, !overflow else {
            throw OpsError(code: .usageError, message: "Use --new-days between 1 and \(Int.max - 365).")
        }
        guard (1...20).contains(paths.count), rule.newRatings >= 1, rule.minRatings >= 1, (0...5).contains(rule.maxRating),
              rule.staleDays >= 1, (1...100).contains(rule.minRise), filter.rows >= 0, filter.maxRatings ?? 1 >= 1,
              filter.kinds.allSatisfy(leadKinds.contains), baseline != nil || changeKinds.isDisjoint(with: filter.kinds) else {
            throw OpsError(code: .usageError, message: "Use 1–20 snapshots, known lead kinds and valid thresholds. Changes need --baseline.",
                           details: ["kinds": .array(leadKinds.map(JSONValue.string))])
        }
        let snapshots = try paths.map(MarketSnapshot.read)
        let country = snapshots[0].country
        var merged = snapshots[0]
        for extra in snapshots.dropFirst() {
            merged.records += extra.records
            merged.failures += extra.failures
        }
        let before = try baseline.map(MarketSnapshot.read)
        let overrides = languages.isEmpty ? [:] : [country: languages]
        let now = Storefront(merged, languages: overrides), old = before.map { Storefront($0, languages: overrides) }
        func days(_ snapshot: MarketSnapshot) -> [Date] { snapshot.records.compactMap { marketDate($0.capturedAt) } }
        let genres = Set(now.positions.values.flatMap { $0.map(\.genre) })
        guard snapshots.allSatisfy({ $0.country == country }), before.map({ $0.country == country }) ?? true,
              filter.genre.map { name in genres.contains(name) || now.listings.keys.contains { now.isIn(name, $0) } } ?? true,
              before.map({ (days($0).max() ?? .distantPast) < (days(merged).min() ?? .distantFuture) }) ?? true else {
            throw OpsError(code: .usageError, message: "Use snapshots of one country, a chart category they contain and a baseline captured earlier.",
                           details: ["genres": .array(genres.sorted().map(JSONValue.string))])
        }

        let others = try filter.compare.map { try Storefront(MarketSnapshot.read($0), languages: [:]) }
        guard Set(others.map(\.snapshot.country) + [country]).count == others.count + 1 else {
            throw OpsError(code: .usageError, message: "Use one --compare snapshot per other country.")
        }
        func isGame(_ id: Int) -> Bool {
            now.listings[id]?.app.gameGenre == true || now.positions[id]?.contains { $0.genre == "GAMES" } == true
        }
        func inScope(_ id: Int) -> Bool {
            if !filter.games, filter.genre != "GAMES", isGame(id) { return false }
            return filter.genre.map { now.isIn($0, id) } ?? true
        }
        /// Evidence from other categories does not count with --genre.
        func places(_ id: Int) -> [Storefront.Position] {
            (now.positions[id] ?? []).filter { filter.genre == nil || $0.genre == filter.genre }
        }
        func earning(_ id: Int) -> [Storefront.Position] { places(id).filter { $0.chart != "free" } }
        func included(_ id: Int) -> Bool {
            if let limit = filter.maxRatings, let votes = now.listings[id]?.votes, votes > limit { return false }
            return inScope(id)
        }
        // Products looked up only for another country's chart say nothing about launches here.
        let newcomers = now.listings.filter { now.isSeen($0.key) && ($0.value.releaseAge ?? .max) <= rule.newDays && (filter.games || filter.genre == "GAMES" || !isGame($0.key)) }
        /// How the other new products did. The product itself is left out.
        func peers(_ ids: some Sequence<Int>, without id: Int) -> [String: JSONValue] {
            let votes = ids.filter { $0 != id }.compactMap { newcomers[$0]?.votes }.sorted()
            return ["newcomers": .int(votes.count), "medianVotes": votes.isEmpty ? .null : .double(Double(votes[(votes.count - 1) / 2] + votes[votes.count / 2]) / 2)]
        }
        // IDs grow with time. A new product below several long-released ones is a relaunch or was prepared for long.
        let established = now.listings.filter { ($0.value.releaseAge ?? 0) > establishedDays }.keys.sorted(by: >)
        let byGenre = Dictionary(grouping: newcomers.keys, by: { newcomers[$0]?.app.primaryGenreName ?? "" })
        var found = [String: [Lead]]()
        for (id, listing) in now.listings where included(id) {
            let votes = listing.votes ?? 0
            if let age = listing.releaseAge, age <= rule.newDays, votes >= rule.newRatings, let rating = listing.rating {
                let pace = Double(votes) / Double(max(age, 1))
                var because: [String: JSONValue] = ["releaseAgeDays": .int(age), "votes": .int(votes), "rating": .double(rating), "votesPerDay": .double((pace * 100).rounded() / 100)]
                because["sameGenre"] = .object(peers(byGenre[listing.app.primaryGenreName ?? ""] ?? [], without: id))
                because["sameSearch"] = .array(now.searches.keys.sorted().compactMap { term in
                    guard let apps = now.searches[term]?.apps, apps.contains(where: { $0.trackId == id }) else { return nil }
                    return .object(peers(apps.map(\.trackId), without: id).merging(["term": .string(term)]) { $1 })
                })
                var cautions = rating < rule.maxRating ? ["low_rating"] : []
                if !now.isSeen(id) { cautions.append("not_charted_here") }
                if established.count >= 5, id < established[4] { cautions.append("older_app_id") }
                found["fast_start", default: []].append(.init(id: id, because: because, order: [-pace, -Double(votes)], cautions: cautions))
            }
            // Paid and top-grossing charts are the only public sign that people here pay.
            if let place = earning(id).min(by: { ($0.rank, $0.chart, $0.chartGenreID) < ($1.rank, $1.chart, $1.chartGenreID) }) {
                let order = [Double(place.rank), -Double(votes)]
                let earning: [String: JSONValue] = ["chart": .string(place.chart), "genre": .string(place.genre), "chartGenreID": .int(place.chartGenreID), "rank": .int(place.rank)]
                var weak = false
                if votes >= rule.minRatings, let rating = listing.rating, rating < rule.maxRating {
                    weak = true
                    found["earning_low_rating", default: []].append(.init(id: id, because: earning.merging(["rating": .double(rating), "votes": .int(votes)]) { $1 }, order: order))
                }
                if votes >= rule.minRatings, let age = listing.updateAge, age >= rule.staleDays {
                    weak = true
                    var lead = Lead(id: id, because: earning.merging(["updateAgeDays": .int(age), "votes": .int(votes)]) { $1 }, order: order)
                    // A replacement by the same developer explains the silence.
                    let newer = (now.sellers[listing.app.artistId ?? 0] ?? []).filter { other in
                        guard other != id, let sibling = now.listings[other], let released = marketDate(sibling.app.releaseDate ?? ""),
                              let own = marketDate(listing.app.releaseDate ?? "") else { return false }
                        return released > own && (sibling.updateAge ?? .max) < rule.staleDays
                    }.sorted()
                    if !newer.isEmpty {
                        lead.cautions.append("seller_has_newer_app")
                        lead.because["sellerNewerApps"] = .array(newer.prefix(5).map { ["app": .int($0), "name": .string(now.listings[$0]?.app.trackName ?? "")] })
                    }
                    found["earning_stale", default: []].append(lead)
                }
                let written = Storefront.language(of: listing.app.description), speaks = listing.speaks(now.languages)
                if speaks == false || now.wrongScript(written) {
                    let page = now.page(id)
                    if page != .local {
                        weak = true
                        found["earning_not_localized", default: []].append(.init(id: id, because: earning.merging([
                            "declared": .array((listing.app.languageCodesISO2A ?? []).map(JSONValue.string)),
                            "descriptionLanguage": written.map(JSONValue.string) ?? .null]) { $1 }, order: [votes < rule.minRatings ? 1 : 0] + order,
                            cautions: (written == nil ? ["listing_language_unclear"] : []) + (page == .unchecked ? ["local_listing_unchecked"] : []) + (votes < rule.minRatings ? ["few_ratings"] : [])))
                    }
                }
                if !weak, votes >= rule.minRatings, let rating = listing.rating {
                    found["earning_steady", default: []].append(.init(id: id, because: earning.merging([
                        "rating": .double(rating), "votes": .int(votes), "releaseAgeDays": listing.releaseAge.map(JSONValue.int) ?? .null]) { $1 }, order: order,
                        cautions: (speaks == nil ? ["languages_unknown"] : []) + (listing.updateAge == nil ? ["update_unknown"] : [])))
                }
            }
            if let earlier = old?.listings[id], let was = earlier.rating, let is_ = listing.rating, let base = earlier.votes, votes - base >= rule.newRatings {
                // The mean of the votes in between. Apple's rounded averages make it useless for small changes to huge totals.
                let fresh = Double(votes - base), recent = (is_ * Double(votes) - was * Double(base)) / fresh
                if Double(votes) * 0.00001 / fresh <= 0.1, (0.9...5.1).contains(recent), recent < rule.maxRating, was - recent >= 0.5 {
                    found["recent_low_ratings", default: []].append(.init(id: id, because: [
                        "newVotes": .int(votes - base), "newVotesRating": .double((min(max(recent, 1), 5) * 100).rounded() / 100),
                        "ratingBefore": .double(was), "votesBefore": .int(base), "since": .string(earlier.capturedAt)], order: [-fresh, recent - was]))
                }
            }
        }
        if let old {
            var rises = [Int: Lead]()
            for (url, chart) in now.charts.sorted(by: { $0.key < $1.key }) {
                guard filter.genre == nil || chart.genre == filter.genre, let earlier = old.charts[url], let items = earlier.chart else { continue }
                let ranks = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.rank) })
                for item in chart.chart ?? [] where included(item.id) {
                    // A product outside the earlier chart was at best one place below its end.
                    let rise = (ranks[item.id] ?? items.count + 1) - item.rank
                    guard rise >= rule.minRise, let place = now.positions[item.id]?.first(where: { $0.url == url }) else { continue }
                    let lead = Lead(id: item.id, because: [
                        "chart": .string(place.chart), "genre": .string(place.genre), "chartGenreID": .int(place.chartGenreID), "rank": .int(item.rank),
                        "rankBefore": ranks[item.id].map(JSONValue.int) ?? .null, "chartSizeBefore": .int(items.count),
                        "since": .string(earlier.capturedAt)], order: [-Double(rise), Double(item.rank)])
                    if let best = rises[item.id], best.order.lexicographicallyPrecedes(lead.order) || best.order == lead.order { continue }
                    rises[item.id] = lead
                }
            }
            found["rank_rise"] = Array(rises.values)
        }

        let wanted = leadKinds.filter { filter.kinds.isEmpty || filter.kinds.contains($0) }
        var membership = [Int: [String]]()
        for kind in leadKinds { for lead in found[kind] ?? [] { membership[lead.id, default: []].append(kind) } }
        func elsewhere(_ id: Int, _ store: Storefront) -> JSONValue {
            let best = store.positions[id]?.min { ($0.rank, $0.url) < ($1.rank, $1.url) }, listing = store.listings[id]
            return ["country": .string(store.snapshot.country), "chart": best.map { .string($0.chart) } ?? .null, "rank": best.map { .int($0.rank) } ?? .null,
                    "votes": listing?.votes.map(JSONValue.int) ?? .null, "rating": listing?.rating.map(JSONValue.double) ?? .null]
        }
        func spread(_ id: Int) -> Int { others.filter { $0.positions[id] != nil }.count }
        func describe(_ lead: Lead, _ kind: String) throws -> JSONValue {
            let places = now.positions[lead.id] ?? []
            var fields: [String: JSONValue] = [
                "app": .int(lead.id), "because": .object(lead.because), "cautions": .array(lead.cautions.map(JSONValue.string)),
                "alsoIn": .array((membership[lead.id] ?? []).filter { $0 != kind }.map(JSONValue.string)),
                "charts": .array(try places.sorted { ($0.rank, $0.url) < ($1.rank, $1.url) }.map { .object(try CanonicalJSON.object(from: $0)) }),
                "searches": .array(now.searches.keys.sorted().compactMap { term in
                    guard let index = now.searches[term]?.apps?.firstIndex(where: { $0.trackId == lead.id }) else { return nil }
                    return ["term": .string(term), "position": .int(index + 1)]
                })
            ]
            guard let listing = now.listings[lead.id] else {
                fields["name"] = .string(places.compactMap { now.charts[$0.url]?.chart?.first { $0.id == lead.id }?.title }.first ?? "")
                fields["cautions"] = ["listing_missing"]
                return .object(fields)
            }
            fields.merge(listing.facts) { $1 }
            fields["localName"] = now.localName(lead.id).map(JSONValue.string)
            if !others.isEmpty { fields["elsewhere"] = .array(others.map { elsewhere(lead.id, $0) }) }
            fields["seller"] = listing.app.sellerName.map(JSONValue.string) ?? .null
            fields["primaryGenre"] = listing.app.primaryGenreName.map(JSONValue.string) ?? .null
            fields["released"] = listing.app.releaseDate.map(JSONValue.string) ?? .null
            fields["capturedAt"] = .string(listing.capturedAt)
            return .object(fields)
        }
        // A kind without its evidence is unchecked. An empty list would read as a finding.
        let shared = old.map { old in now.charts.keys.filter { old.charts[$0] != nil }.count } ?? 0
        let known = old.map { old in now.listings.keys.filter { old.listings[$0] != nil }.count } ?? 0
        let scope = Set(now.listings.keys).union(now.positions.keys).filter(inScope)
        let unfinished = merged.failures.contains { $0["source"] == "checkpoint" }
        func missing(_ kind: String) -> String? {
            if unfinished { return "finished_snapshot" }
            if found[kind]?.isEmpty == false { return nil }
            if old == nil, changeKinds.contains(kind) { return "baseline" }
            if scope.isEmpty { return "products_in_scope" }
            switch kind {
            case "fast_start": return scope.contains { now.listings[$0]?.releaseAge != nil } ? nil : "listings"
            case "rank_rise":
                let compared = now.charts.filter { url, chart in
                    old?.charts[url] != nil && (filter.genre.map { chart.genre == $0 } ?? (filter.games || chart.genre != "GAMES"))
                }
                // On a short chart nothing can rise that far.
                let long = compared.keys.contains { (old?.charts[$0]?.chart?.count ?? 0) >= rule.minRise }
                return compared.isEmpty ? "chart_in_baseline" : (long ? nil : "longer_chart")
            case "recent_low_ratings": return scope.contains { now.listings[$0] != nil && old?.listings[$0] != nil } ? nil : "listings_in_baseline"
            case "earning_not_localized" where now.languages.isEmpty: return "language"
            default:
                return scope.contains { now.listings[$0] != nil && !earning($0).isEmpty } ? nil : "paid_or_grossing_chart"
            }
        }
        let span = days(merged)
        let earners = scope.filter { !earning($0).isEmpty }.compactMap { now.listings[$0] }, judged = earners.filter { ($0.votes ?? 0) >= rule.minRatings }
        return [
            "country": .string(country), "languages": .array(now.languages.sorted().map(JSONValue.string)),
            "languageSource": .string(now.languageSource), "localLanguageDeclared": now.localLanguageDeclared,
            "snapshots": .array(paths.map(JSONValue.string)), "baseline": baseline.map(JSONValue.string) ?? .null,
            "capturedFrom": span.min().map { .string($0.ISO8601Format()) } ?? .null, "capturedTo": span.max().map { .string($0.ISO8601Format()) } ?? .null,
            "coverage": [
                "charts": .object(chartKinds.mapValues { kind in .int(now.charts.values.filter { $0.source == kind.source }.count) }),
                "searches": .int(now.searches.count), "listings": .int(now.listings.count), "newcomers": .int(newcomers.count),
                "listingsWithMinRatings": .int(now.listings.values.filter { ($0.votes ?? 0) >= rule.minRatings }.count),
                "chartedWithoutListing": .int(now.positions.keys.filter { now.listings[$0] == nil }.count),
                "earning": ["listings": .int(earners.count), "withMinRatings": .int(judged.count),
                            "belowMaxRating": .int(judged.filter { ($0.rating ?? 5) < rule.maxRating }.count)],
                "chartsWithBaseline": .int(shared), "listingsWithBaseline": .int(known)
            ],
            "compared": .array(others.map { store in
                ["country": .string(store.snapshot.country), "unfinished": .bool(store.unfinished),
                 "sharedCharts": .int(Set(store.charts.values.map { "\($0.source)\($0.id ?? 0)" }).intersection(now.charts.values.map { "\($0.source)\($0.id ?? 0)" }).count)]
            }),
            "unavailable": .array(merged.records.filter { $0.unavailable != nil }.map { .string($0.url) }), "failures": .int(merged.failures.count),
            "leads": .array(try wanted.map { kind in
                let rows = (found[kind] ?? []).map { (lead: $0, order: [Double(spread($0.id))] + $0.order) }
                    .sorted { $0.order == $1.order ? $0.lead.id < $1.lead.id : $0.order.lexicographicallyPrecedes($1.order) }.map(\.lead)
                return ["kind": .string(kind), "checked": .bool(missing(kind) == nil), "missing": missing(kind).map(JSONValue.string) ?? .null, "matching": .int(rows.count),
                        "products": .array(try rows.prefix(filter.rows).map { try describe($0, kind) })]
            }),
            "criteria": [
                "newDays": .int(rule.newDays), "newRatings": .int(rule.newRatings), "minRatings": .int(rule.minRatings), "maxRating": .double(rule.maxRating),
                "staleDays": .int(rule.staleDays), "minRise": .int(rule.minRise), "maxRatings": filter.maxRatings.map(JSONValue.int) ?? .null,
                "games": .bool(filter.games || filter.genre == "GAMES"),
                "fast_start": "Released within newDays with at least newRatings votes. low_rating marks those below maxRating, not_charted_here those sampled only in another country, and older_app_id those whose ID precedes at least five products released over a year before newDays. By votes per day.",
                "earning_low_rating": "On a paid or top-grossing chart with a rating below maxRating from at least minRatings votes. By best such rank.",
                "earning_stale": "On a paid or top-grossing chart with at least minRatings votes and no update for staleDays. By best such rank.",
                "earning_not_localized": "On a paid or top-grossing chart, without a local language declared or detected in the store text, or with a text in the wrong Chinese script. languageSource storefront_or_english accepts English too, because fewer than half of the charted products declare another local language. Products with fewer than minRatings votes carry few_ratings and come last. By best such rank.",
                "earning_steady": "On a paid or top-grossing chart with at least minRatings votes and none of the three weaknesses above. By best such rank.",
                "compare": "With --compare, products charted in fewer of those countries come first. This means little for a country with few sharedCharts in compared.",
                "recent_low_ratings": "At least newRatings votes since the baseline that average below maxRating and 0.5 or more below the earlier rating. By new votes.",
                "rank_rise": "At least minRise places higher than in the same chart of the baseline, or new to it. By places gained."
            ],
            "limits": [
                "Leads are places to look, not opportunities. Read reviews and search for alternatives before judging one.",
                "Only sampled charts and searches are covered. New products on a chart already did well, so compare them with those in searches.",
                "chartedWithoutListing counts products below the looked-up ranks. Only rank_rise covers them.",
                "Vote thresholds are absolute. When few listings reach minRatings, as in a small storefront, lower newRatings and minRatings.",
                "Votes can follow a prompt, a campaign or an older audience. They are not downloads.",
                "Paid and grossing charts of small storefronts need very few buyers. Compare withMinRatings with listings in coverage.earning.",
                "Usual ratings differ by country. Compare belowMaxRating in coverage.earning before calling one dissatisfied.",
                "Chart ranks carry no amounts. Grossing can include unwanted subscriptions, and advertising income is invisible.",
                "Silence is not neglect. Finished products and content need few updates, and a developer can publish a replacement elsewhere.",
                "A rating change between two captures can also come from removed ratings or a reset."
            ]
        ]
    }
}
