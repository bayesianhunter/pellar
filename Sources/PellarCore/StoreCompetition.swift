import Foundation

package enum StoreCompetition {
    package static func review(market: StoreMarket, history: [(path: String, observation: StoreObservation)], top: Int) throws -> JSONValue {
        guard (1...200).contains(top) else {
            throw OpsError(code: .usageError, message: "Choose --top from 1 to 200.")
        }
        var latest: [String: (path: String, at: String, sample: StoreSample)] = [:]
        for item in history {
            guard case .search(let sample) = item.observation.evidence else { continue }
            for term in sample.results.keys { latest[term] = (item.path, item.observation.capturedAt, sample) }
        }
        struct Appearance {
            let term: String
            let position: Int
        }
        var appearances: [String: [Appearance]] = [:]
        // Terms are visited alphabetically, so the summary keeps each app's most recent capture.
        var names: [String: (listing: StoreSample.Listing, at: String)] = [:]
        var watched = Set<String>()
        let terms: [JSONValue] = latest.keys.sorted().map { term in
            let capture = latest[term]!
            let results = capture.sample.results[term] ?? []
            watched.formUnion(capture.sample.watched)
            let needle = StoreKeywordCoverage.fold(term)
            let rows: [JSONValue] = results.prefix(top).enumerated().map { offset, app in
                appearances[app.id, default: []].append(Appearance(term: term, position: offset + 1))
                if names[app.id].map({ $0.at <= capture.at }) ?? true { names[app.id] = (app, capture.at) }
                return [
                    "position": .int(offset + 1), "appID": .string(app.id), "name": .string(app.trackName),
                    "seller": app.sellerName.map(JSONValue.string) ?? .null,
                    "ratingCount": app.userRatingCount.map(JSONValue.int) ?? .null,
                    "averageRating": app.averageUserRating.map(JSONValue.double) ?? .null,
                    "genre": app.primaryGenreName.map(JSONValue.string) ?? .null,
                    "nameContainsTerm": .bool(StoreKeywordCoverage.contains(StoreKeywordCoverage.fold(app.trackName), needle)),
                    "subtitleContainsTerm": .null,
                    "target": .bool(app.id == market.appID), "watched": .bool(capture.sample.watched.contains(app.id))
                ]
            }
            return [
                "term": .string(term), "capturedAt": .string(capture.at), "path": .string(capture.path),
                "limit": .int(capture.sample.limit), "returned": .int(results.count), "shown": .int(rows.count),
                "targetPosition": results.firstIndex { $0.id == market.appID }.map { .int($0 + 1) } ?? .null,
                "targetStatus": .string(results.firstIndex { $0.id == market.appID }.map { $0 < top ? "shown" : "returned_beyond_top" } ?? "not_returned"),
                "results": .array(rows)
            ]
        }
        let overlap: [JSONValue] = appearances.filter { id, list in
            list.count >= 2 || id == market.appID || watched.contains(id)
        }.sorted { lhs, rhs in
            let left = (-lhs.value.count, lhs.value.map(\.position).min() ?? 0, lhs.key)
            let right = (-rhs.value.count, rhs.value.map(\.position).min() ?? 0, rhs.key)
            return left < right
        }.map { id, list in
            [
                "appID": .string(id), "name": names[id].map { .string($0.listing.trackName) } ?? .null,
                "seller": names[id]?.listing.sellerName.map(JSONValue.string) ?? .null,
                "termCount": .int(list.count), "target": .bool(id == market.appID),
                "terms": .array(list.map { ["term": .string($0.term), "position": .int($0.position)] })
            ]
        }
        let dates = latest.values.map(\.at).sorted()
        return [
            "status": latest.isEmpty ? "no_search_samples" : "observed", "top": .int(top),
            "sampledTerms": .int(latest.count),
            "captureRange": dates.isEmpty ? .null : ["earliest": .string(dates.first!), "latest": .string(dates.last!)],
            "terms": .array(terms), "overlap": .array(overlap),
            "limitations": [
                "Each term uses its latest saved Search API sample. Positions describe that response only, not device rank.",
                "Subtitles are absent from the Search API, so subtitleContainsTerm is null. Name containment uses the same textual rule as keyword coverage.",
                "Overlap counts only sampled terms and the top results shown. Captures on different dates are not one ranking.",
                "No difficulty, volume or download estimate is derived from these facts."
            ]
        ]
    }
}
