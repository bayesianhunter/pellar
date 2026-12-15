import Foundation

package enum StoreAssessment {
    private struct Series: Hashable {
        let term: String
        let limit: Int
    }

    private struct Point {
        let date: String
        let results: [StoreSample.Listing]
        let watched: [String]
    }

    private struct Profile {
        let date: String
        let listing: StoreSample.Listing?
    }

    package static func review(market: StoreMarket, history: [(path: String, observation: StoreObservation)],
                               acquisition: [String: JSONValue]?, top: Int = 10) throws -> [String: JSONValue] {
        var positions: [Series: [Point]] = [:]
        var profiles: [String: [Profile]] = [:]
        var popularity: [JSONValue] = []
        var sources: [JSONValue] = []
        for (path, capture) in history {
            let at = capture.capturedAt
            let source: String
            switch capture.evidence {
            case .search(let sample):
                source = "itunes_search"
                for (term, result) in sample.results {
                    let series = Series(term: term, limit: sample.limit)
                    positions[series, default: []].append(Point(date: at, results: result, watched: sample.watched))
                }
                for id in sample.watched {
                    let listing = sample.listings.first { $0.id == id }
                    profiles[id, default: []].append(Profile(date: at, listing: listing))
                }
            case .popularity(let sample):
                source = "apple_ads_search_term_popularity"
                var json = try sample.summary()
                json["capturedAt"] = .string(at)
                popularity.append(.object(json))
            case .listing:
                source = "app_store_connect_listing"
            }
            sources.append(["path": .string(path), "source": .string(source), "capturedAt": .string(at)])
        }
        let ordered = positions.keys.sorted { $0.term == $1.term ? $0.limit < $1.limit : $0.term < $1.term }
        let series = ordered.compactMap { key -> JSONValue? in
            guard let points = positions[key], let last = points.last else { return nil }
            return visibility(key, points, last, market)
        }
        var checks: [JSONValue] = []
        if positions.isEmpty { checks.append("Capture public search results for relevant terms.") }
        if positions.values.contains(where: { points in
            Set(points.map { $0.date.prefix(10) }).count < 2
        }) {
            checks.append("Repeat the same term, country and limit on a later date before describing a trend.")
        }
        if profiles.values.contains(where: { $0.last?.listing == nil }) {
            checks.append("A watched listing was unavailable in the latest lookup. Verify its store page before inferring a change.")
        }
        if popularity.isEmpty {
            checks.append("Relative demand unknown. Use an authorized Apple Ads popularity query if available.")
        }
        if !history.contains(where: { if case .listing = $0.observation.evidence { return true } else { return false } }) {
            checks.append("Keyword coverage unknown. Capture the exact version's store copy with aso listing.")
        }
        if history.contains(where: {
            guard case .popularity(let sample) = $0.observation.evidence else { return false }
            return sample.rows.isEmpty || sample.rows.count == sample.query.limit || sample.rows.count < sample.query.terms.count
        }) {
            checks.append("Popularity coverage may be incomplete. Check the period, term filters and page limit. Missing demand stays unknown.")
        }
        switch acquisition?["status"] {
        case "observed": break
        case "pending":
            checks.append("Check missing and provisional dates for new DAILY batches. Resume with verified manifests.")
        case "insufficient":
            checks.append("Check no_rows dates and unavailable counts. Report comparableDays with matched days per window and selection bias. Resume if a correction arrives.")
        default:
            checks.append("Add an acquisition comparison for this territory to review download changes.")
        }
        if positions.values.contains(where: { $0.last?.results.contains { $0.id == market.appID } == false }) {
            checks.append("For an unobserved app, check listing availability and compare the intent of returned apps before proposing new copy.")
        }
        checks.append("Review listing changes and concurrent events against the exact acquisition windows. Test one hypothesis with a defined follow-up.")
        return [
            "schemaVersion": "pellar/store-assessment/1.1.0", "market": .object(try CanonicalJSON.object(from: market)),
            "sources": .array(sources), "visibility": .array(series),
            "listings": .array(profiles.keys.sorted().map { profile($0, profiles[$0] ?? [], market) }),
            "popularity": .array(popularity), "acquisition": acquisition.map(JSONValue.object) ?? .null,
            "keywordCoverage": try StoreKeywordCoverage.review(market: market, history: history),
            "competition": try StoreCompetition.review(market: market, history: history, top: top),
            "nextChecks": .array(checks),
            "limitations": [
                "Search API position is a sample, not verified device rank. Missing results and unavailable fields remain unknown.",
                "Apple Ads popularity describes terms within a market and period. It does not identify downloads for an app.",
                "Captures and event windows have independent dates. No causal attribution or automatic store change."
            ]
        ]
    }

    private static func visibility(_ key: Series, _ points: [Point], _ latest: Point, _ market: StoreMarket) -> JSONValue {
        var previous: [String: Int] = [:]
        var priorTime: String?
        let samples: [JSONValue] = points.map { point in
            let ranks = Dictionary(uniqueKeysWithValues: point.results.enumerated().map { ($1.id, $0 + 1) })
            let watched = point.watched.map { id -> JSONValue in
                let rank = ranks[id]
                var change: JSONValue = .null
                if let before = previous[id], let rank, priorTime != point.date { change = .int(rank - before) }
                return ["appID": .string(id), "position": rank.map(JSONValue.int) ?? .null, "positionDelta": change]
            }
            previous = ranks.filter { point.watched.contains($0.key) }
            priorTime = point.date
            return ["capturedAt": .string(point.date), "returned": .int(point.results.count), "watched": .array(watched)]
        }
        let leaders: [JSONValue] = latest.results.prefix(5).enumerated().map { offset, app in
            ["position": .int(offset + 1), "appID": .string(app.id), "name": .string(app.trackName)]
        }
        let position = latest.results.firstIndex { $0.id == market.appID }.map { $0 + 1 }
        return [
            "term": .string(key.term), "limit": .int(key.limit), "samples": .array(samples),
            "latestPosition": position.map(JSONValue.int) ?? .null, "latestLeaders": .array(leaders),
            "status": .string(latest.results.isEmpty ? "empty" : position == nil ? "not_observed" : "observed")
        ]
    }

    private static func profile(_ id: String, _ samples: [Profile], _ market: StoreMarket) -> JSONValue {
        var previous: [String: JSONValue]?
        var priorTime: String?
        let events: [JSONValue] = samples.map { sample in
            let fields = sample.listing?.profile(country: market.country)
            let changes: [JSONValue]?
            if let previous, let fields, priorTime != sample.date {
                changes = fields.keys.sorted().compactMap { field in
                    guard let old = previous[field], let new = fields[field], old != .null, new != .null, old != new else { return nil }
                    return ["field": .string(field), "before": old, "after": new]
                }
            } else { changes = nil }
            previous = fields
            priorTime = sample.date
            return ["capturedAt": .string(sample.date), "available": .bool(fields != nil),
                    "changes": changes.map(JSONValue.array) ?? .null]
        }
        return ["appID": .string(id), "latest": previous.map(JSONValue.object) ?? .null, "history": .array(events)]
    }
}

extension PopularitySample {
    package func summary() throws -> [String: JSONValue] {
        var json = try CanonicalJSON.object(from: self)
        json["atLimit"] = .bool(rows.count == query.limit)
        json["unreturnedTerms"] = .array(query.terms.filter { term in
            !rows.contains { $0.searchTerm == term }
        }.map(JSONValue.string))
        return json
    }
}
