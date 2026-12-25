import Foundation
import PellarCore

package struct GapCriteria {
    package var minRatings = 50
    package var maxRating = 4.0
    package var minHomeRating = 4.2
    package var minHomeRatings = 200
    package var maxHomeRatings: Int?
    package var staleDays = 730
    package init() {}
}

package struct GapFilter {
    package var from: String?
    package var to: String?
    package var genre: String?
    package var kinds = [String]()
    package var apps = [Int]()
    package var insufficient = false
    package var rows = 50
    package init() {}
}

private struct Match: Encodable {
    let kind: String
    let because: [String: JSONValue]
}

private struct Peer: Encodable {
    let id: Int
    let name: String
    let url: String?
    let rating: Double?
    let votes: Int
    let updated: String?
    let weaknesses: [String]
    let sharedGenres: [String]
}

private struct Gap {
    let id: Int
    let screen: String
    let matches: [Match]
    let cautions: [String]
    let positions: [Storefront.Position]
    let peers: [Peer]
    let home: Storefront.Listing?
    let away: Storefront.Listing?
    let status: String

    var bestRank: Int { positions.map(\.rank).min() ?? .max }
    static func before(_ a: Self, _ b: Self) -> Bool {
        let order = ["gap": 0, "insufficient": 1, "unknown": 2, "no_gap": 3]
        return (order[a.screen]!, -a.matches.count, a.bestRank, -(a.home?.votes ?? 0), a.id)
            < (order[b.screen]!, -b.matches.count, b.bestRank, -(b.home?.votes ?? 0), b.id)
    }
}

private struct GapCategory: Encodable {
    let genre: String
    let charted: Int
    let evaluated: Int
    let gaps: Int
    let insufficient: Int
    let unknown: Int
    let kinds: [String: Int]
    let topProducts: [String]
}

package extension MarketDiscovery {
    static let gapKinds = ["not_returned", "no_local_language", "listing_not_localized", "low_local_rating"]

    static func gaps(_ paths: [String], languages: [String: Set<String>], criteria: GapCriteria, filter: GapFilter) throws -> [String: JSONValue] {
        guard (2...5).contains(paths.count), (0...5).contains(criteria.maxRating), (0...5).contains(criteria.minHomeRating),
              criteria.minRatings >= 1, criteria.minHomeRatings >= 1, criteria.maxHomeRatings ?? .max >= criteria.minHomeRatings,
              criteria.staleDays >= 1, filter.rows >= 0,
              filter.kinds.allSatisfy(gapKinds.contains) else {
            throw OpsError(code: .usageError, message: "Use 2–5 snapshots, known gap kinds and valid thresholds.",
                           details: ["kinds": .array(gapKinds.map(JSONValue.string))])
        }
        let stores = try paths.map { path in
            let store = try Storefront(MarketSnapshot.read(path), languages: languages)
            guard store.lookedUp else {
                throw OpsError(code: .usageError, message: "Snapshot has no cross-market lookups. Collect it with market cross.",
                               details: ["snapshot": .string(path)])
            }
            return store
        }
        let countries = stores.map(\.snapshot.country)
        let genres = Set(stores.flatMap { $0.positions.values.flatMap { $0.map(\.genre) } })
        guard Set(countries).count == countries.count,
              [filter.from, filter.to].allSatisfy({ $0.map(countries.contains) ?? true }), filter.from == nil || filter.from != filter.to,
              languages.keys.allSatisfy(countries.contains), filter.genre.map(genres.contains) ?? true else {
            throw OpsError(code: .usageError, message: "Use one snapshot per country. --from, --to, --language and --genre must match them.",
                           details: ["countries": .array(countries.map(JSONValue.string)), "genres": .array(genres.sorted().map(JSONValue.string))])
        }
        var directions = [JSONValue]()
        for home in stores where filter.from == nil || home.snapshot.country == filter.from {
            for away in stores where away.snapshot.country != home.snapshot.country && (filter.to == nil || away.snapshot.country == filter.to) {
                directions.append(try direction(from: home, to: away, criteria, filter))
            }
        }
        var thresholds: [String: JSONValue] = [
            "minRatings": .int(criteria.minRatings), "maxRating": .double(criteria.maxRating),
            "minHomeRating": .double(criteria.minHomeRating), "minHomeRatings": .int(criteria.minHomeRatings),
            "maxHomeRatings": criteria.maxHomeRatings.map(JSONValue.int) ?? .null, "staleDays": .int(criteria.staleDays)
        ]
        thresholds["not_returned"] = "Two completed ID lookups in the target storefront without the product."
        thresholds["languages"] = "Apple's languages for the storefront and the region's most likely one, without English unless it is the main or only one. storefront_or_english adds English where Apple shows it first, unless at least half of 20 or more charted products declare another."
        thresholds["no_local_language"] = "Returned there, but its declared languages exclude every target language. Insufficient when the store text there is already in one."
        thresholds["listing_not_localized"] = "Declares a target language, but customers there read another one, detected with at least 0.8 confidence in the first 600 characters. Where Apple shows English first, its answer to a request for the local language is not in it either. Elsewhere the text matches the one at home or is in the wrong Chinese script."
        thresholds["low_local_rating"] = "Declares a target language and rates below maxRating there with at least minRatings votes. With fewer votes it is insufficient on its own and never added to another kind."
        thresholds["weakLocalPeers"] = "Local-language apps on the same chart with the same primary and a shared secondary genre, minRatings votes, and a rating below maxRating or no update for staleDays. Evidence only, never a kind."
        thresholds["unknown"] = "The lookup is incomplete, or no kind matched and the languages or local store text there are unknown."
        thresholds["gap"] = "A matched kind plus minHomeRating and minHomeRatings at home, up to maxHomeRatings. Weaker evidence is insufficient."
        thresholds["order"] = "Screen, number of matched kinds, best chart rank at home, home votes, app ID. Categories by gaps, evaluated products and name."
        return [
            "snapshots": .array(paths.map(JSONValue.string)),
            "markets": .array(stores.map { store in
                let days = store.snapshot.records.compactMap { marketDay($0.capturedAt) }
                return .object([
                    "country": .string(store.snapshot.country), "languages": .array(store.languages.sorted().map(JSONValue.string)),
                    "languageSource": .string(store.languageSource), "localLanguageDeclared": store.localLanguageDeclared,
                    "capturedFrom": days.min().map(JSONValue.string) ?? .null, "capturedTo": days.max().map(JSONValue.string) ?? .null,
                    "chartSamples": .int(store.snapshot.records.filter { $0.chart != nil }.count), "chartedTop": .int(store.top),
                    "listings": .int(store.listings.count), "recipe": .object(store.snapshot.recipe),
                    "unavailable": .array(store.snapshot.records.filter { $0.unavailable != nil }.map { .string($0.url) }),
                    "failures": .array(store.snapshot.failures.map { failure in
                        // ID lists can hold a whole batch. The count is enough here.
                        var short = failure
                        if let ids = failure["ids"]?.adsArray { short["ids"] = .int(ids.count); short["url"] = nil }
                        return .object(short)
                    })
                ])
            }),
            "directions": .array(directions), "criteria": .object(thresholds),
            "limits": [
                "Not returned by ID differs from not published. The developer may use another ID, and storefront data can lag.",
                "Charts end at rank 100. Absence from a chart is not absence from the store, and rank is not demand.",
                "Vote thresholds are absolute. In a small storefront lower minHomeRatings and minRatings, and read the insufficient rows.",
                "Declared languages do not prove a usable localization. Some apps localize only their listing.",
                "Peers share a chart and store genres, not necessarily the same job. Confirm it before calling them alternatives.",
                "No product is not an opportunity. Check habits, regulation, payments, licensing, local services and regional brands.",
                "Ratings are per storefront. Never infer installs or revenue, and never subtract popularity between countries."
            ]
        ]
    }

    private static func direction(from home: Storefront, to away: Storefront, _ rule: GapCriteria, _ filter: GapFilter) throws -> JSONValue {
        // Local-language products with a weakness, grouped by chart and primary genre.
        var peers = [String: [(peer: Peer, secondary: Set<String>)]]()
        for (id, places) in away.positions {
            guard let listing = away.listings[id], listing.speaks(away.languages) == true, let votes = listing.votes, votes >= rule.minRatings else { continue }
            var weaknesses = [String]()
            if let age = listing.updateAge, age >= rule.staleDays { weaknesses.append("stale") }
            if let rating = listing.rating, rating < rule.maxRating { weaknesses.append("low_rating") }
            guard !weaknesses.isEmpty else { continue }
            let peer = Peer(id: id, name: listing.app.trackName, url: listing.page, rating: listing.rating, votes: votes,
                            updated: listing.app.currentVersionReleaseDate, weaknesses: weaknesses,
                            sharedGenres: [])
            for chart in Set(places.map(\.chartGenreID)) { peers["\(chart)|\(listing.app.primaryGenreName ?? "")", default: []].append((peer, listing.secondaryGenres)) }
        }
        var rows = [Gap]()
        for (id, places) in home.positions {
            let charted = places.filter { $0.rank <= home.top || !filter.apps.isEmpty }.sorted { ($0.rank, $0.genre, $0.chart) < ($1.rank, $1.genre, $1.chart) }
            guard !charted.isEmpty, filter.apps.isEmpty || filter.apps.contains(id) else { continue }
            let listing = home.listings[id]
            if let limit = rule.maxHomeRatings, let votes = listing?.votes, votes > limit, filter.apps.isEmpty { continue }
            var nearby = [Int: Peer]()
            for chart in Set(charted.map(\.chartGenreID)) {
                for (peer, secondary) in peers["\(chart)|\(listing?.app.primaryGenreName ?? "")"] ?? [] where peer.id != id {
                    // The primary genre alone is too broad. Without secondary genres on either side it has to do.
                    let own = listing?.secondaryGenres ?? [], shared = own.intersection(secondary)
                    guard !shared.isEmpty || (own.isEmpty && secondary.isEmpty) else { continue }
                    nearby[peer.id] = Peer(id: peer.id, name: peer.name, url: peer.url, rating: peer.rating, votes: peer.votes, updated: peer.updated,
                                           weaknesses: peer.weaknesses, sharedGenres: shared.sorted())
                }
            }
            rows.append(evaluate(id, charted, listing, nearby.values.sorted { ($1.votes, $0.id) < ($0.votes, $1.id) }, home, away, rule))
        }
        rows.sort(by: Gap.before)
        var categories = [GapCategory]()
        for genre in Set(rows.flatMap { $0.positions.map(\.genre) }) where filter.genre == nil || genre == filter.genre {
            let group = rows.filter { $0.positions.contains { $0.genre == genre } }
            let gaps = group.filter { $0.screen == "gap" }
            categories.append(.init(genre: genre, charted: group.count, evaluated: group.filter { $0.screen != "unknown" }.count, gaps: gaps.count,
                insufficient: group.filter { $0.screen == "insufficient" }.count, unknown: group.filter { $0.screen == "unknown" }.count,
                kinds: Dictionary(uniqueKeysWithValues: gapKinds.map { kind in (kind, gaps.filter { $0.matches.contains { $0.kind == kind } }.count) }),
                topProducts: gaps.prefix(3).compactMap { $0.home?.app.trackName }))
        }
        categories.sort { (-$0.gaps, -$0.evaluated, $0.genre) < (-$1.gaps, -$1.evaluated, $1.genre) }
        let selected = rows.filter { row in
            guard filter.apps.isEmpty else { return true }
            return (row.screen == "gap" || (filter.insufficient && row.screen == "insufficient"))
                && (filter.genre == nil || row.positions.contains { $0.genre == filter.genre })
                && (filter.kinds.isEmpty || row.matches.contains { filter.kinds.contains($0.kind) })
        }
        return [
            "from": .string(home.snapshot.country), "to": .string(away.snapshot.country),
            "categories": .array(try categories.map { .object(try CanonicalJSON.object(from: $0)) }),
            "statuses": .object(Dictionary(grouping: rows, by: \.status).mapValues { .int($0.count) }),
            "matching": .int(selected.count),
            "notCharted": .array(filter.apps.filter { home.positions[$0] == nil }.map(JSONValue.int)),
            "products": .array(try selected.prefix(filter.apps.isEmpty ? filter.rows : selected.count).map {
                try describe($0, home, away, full: !filter.apps.isEmpty)
            })
        ]
    }

    private static func evaluate(_ id: Int, _ charted: [Storefront.Position], _ listing: Storefront.Listing?, _ peers: [Peer],
                                 _ home: Storefront, _ away: Storefront, _ rule: GapCriteria) -> Gap {
        let status = away.status(id), local = away.listings[id]
        var matches = [Match](), cautions = [String](), thin = false
        switch status {
        case "not_returned":
            matches.append(.init(kind: status, because: ["completedLookups": 2]))
            if let artist = listing?.app.artistId, let others = away.sellers[artist], !others.isEmpty { cautions.append("seller_present_in_target") }
            if let title = listing?.app.trackName.lowercased(), away.titles[title] != nil { cautions.append("same_title_in_target") }
        case "returned":
            let speaks = local?.speaks(away.languages)
            if speaks == nil { cautions.append("target_languages_unknown") }
            let page = away.page(id)
            if speaks == false {
                matches.append(.init(kind: "no_local_language", because: [
                    "declared": .array((local?.app.languageCodesISO2A ?? []).map(JSONValue.string)),
                    "expected": .array(away.languages.sorted().map(JSONValue.string))]))
                // Some developers forget to declare a language their app and listing already use.
                if page == .local {
                    cautions.append("listing_in_target_language")
                    thin = true
                }
            }
            if page == .unchecked { cautions.append("target_listing_unchecked") }
            if speaks == true, page == .foreign, let text = local?.app.description, let written = Storefront.language(of: text) {
                let same = text == listing?.app.description
                // Without a second request only an unchanged text shows that nobody wrote one for this storefront.
                if same || away.askedForLocalPages || away.wrongScript(written) {
                    matches.append(.init(kind: "listing_not_localized", because: [
                        "declared": .array((local?.app.languageCodesISO2A ?? []).map(JSONValue.string)), "sameDescription": .bool(same),
                        "descriptionLanguage": .string(written)]))
                }
            }
            if let there = local?.votes, let here = listing?.votes, there > 0, there >= here { cautions.append("more_ratings_in_target") }
            if (local?.votes ?? 0) < rule.minRatings { cautions.append("few_local_ratings") }
            // A few votes are only a hint. They never add a kind to a product that already has one.
            let few = (local?.votes ?? 0) < rule.minRatings
            if speaks == true, let rating = local?.rating, rating < rule.maxRating, !few || matches.isEmpty {
                matches.append(.init(kind: "low_local_rating", because: ["rating": .double(rating), "votes": .int(local?.votes ?? 0)]))
                thin = few
            }
            if away.positions[id] != nil { cautions.append("charted_in_target") }
        default: cautions.append("target_" + status)
        }
        if listing == nil { cautions.append("home_listing_missing") }
        if (listing?.votes ?? 0) < rule.minHomeRatings { cautions.append("few_home_ratings") }
        if let checked = away.lastCheck(id), let seen = listing?.capturedAt, marketDay(checked) != marketDay(seen) { cautions.append("different_capture_days") }
        let proven = (listing?.votes ?? 0) >= rule.minHomeRatings && (listing?.rating ?? 0) >= rule.minHomeRating
        let screen: String
        if !["returned", "not_returned"].contains(status) { screen = "unknown" }
        // Without languages or the local store text only half of the kinds could be checked.
        else if matches.isEmpty {
            screen = status == "returned" && (local?.speaks(away.languages) == nil || away.page(id) == .unchecked) ? "unknown" : "no_gap"
        }
        else { screen = proven && !thin ? "gap" : "insufficient" }
        return Gap(id: id, screen: screen, matches: matches, cautions: cautions, positions: charted, peers: Array(peers.prefix(5)),
                   home: listing, away: local, status: status)
    }

    private static func describe(_ gap: Gap, _ home: Storefront, _ away: Storefront, full: Bool) throws -> JSONValue {
        func side(_ store: Storefront, _ listing: Storefront.Listing?) throws -> [String: JSONValue] {
            var fields: [String: JSONValue] = ["country": .string(store.snapshot.country), "status": .string(store.status(gap.id))]
            // The batch URL is long. This single lookup repeats the check.
            fields["checkURL"] = .string(try StoreResearchHTTP.storeURL(path: "lookup", parameters: [
                "country": store.snapshot.country, "entity": "software", "id": String(gap.id)]).absoluteString)
            fields["capturedAt"] = (listing?.capturedAt ?? store.lastCheck(gap.id)).map(JSONValue.string) ?? .null
            guard let listing else { return fields }
            fields.merge(listing.facts) { $1 }
            fields["localName"] = store.localName(gap.id).map(JSONValue.string)
            let app = listing.app
            if full {
                fields["description"] = app.description.map(JSONValue.string) ?? .null
                fields["releaseNotes"] = app.releaseNotes.map(JSONValue.string) ?? .null
                fields["released"] = app.releaseDate.map(JSONValue.string) ?? .null
            }
            return fields
        }
        var target = try side(away, gap.away)
        target["charts"] = .array(try (away.positions[gap.id] ?? []).map { .object(try CanonicalJSON.object(from: $0)) })
        return [
            "app": .int(gap.id), "name": .string(gap.home?.app.trackName ?? ""), "seller": gap.home?.app.sellerName.map(JSONValue.string) ?? .null,
            "primaryGenre": gap.home?.app.primaryGenreName.map(JSONValue.string) ?? .null, "screen": .string(gap.screen),
            "matched": .array(try gap.matches.map { .object(try CanonicalJSON.object(from: $0)) }),
            "cautions": .array(gap.cautions.map(JSONValue.string)),
            "charts": .array(try gap.positions.map { .object(try CanonicalJSON.object(from: $0)) }),
            "home": .object(try side(home, gap.home)), "target": .object(target),
            "weakLocalPeers": .array(try gap.peers.map { .object(try CanonicalJSON.object(from: $0)) })
        ]
    }
}
