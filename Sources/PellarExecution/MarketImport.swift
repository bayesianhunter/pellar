import Foundation
import PellarCore

struct MarketArchive: Decodable {
    let country: String
    let capturedAt: String
    let files: [File]

    struct File: Decodable {
        let kind: String
        let path: String
        let term: String?
        let limit: Int?
        let id: Int?
        let page: Int?
        let capturedAt: String?
    }

    func read(_ file: File, data: Data) throws -> [MarketRecord] {
        let date = file.capturedAt ?? capturedAt
        guard (try? Date.ISO8601FormatStyle().parse(date)) != nil else { throw marketMismatch }
        var row = MarketRecord(source: file.kind, capturedAt: date, url: "", file: file.path)
        switch file.kind {
        case "aso":
            let sample = try JSONDecoder().decode(StoreObservation.self, from: data)
            guard sample.market.country == country, sample.valid(for: sample.market) else { throw marketMismatch }
            row.capturedAt = sample.capturedAt
            switch sample.evidence {
            case .popularity(let popularity):
                row.source = "ads"
                row.url = MarketDiscovery.insights
                row.query = popularity.query
                row.demand = popularity.rows.map(MarketDemand.init)
            case .search(let search):
                return try search.results.keys.sorted().map { term in
                    var copy = row
                    copy.source = "asoSearch"
                    copy.term = term
                    copy.limit = search.limit
                    copy.url = try MarketDiscovery.searchURL(country, term, search.limit, media: true)
                    copy.apps = try JSONDecoder().decode([MarketApp].self, from: CanonicalJSON.data(for: search.results[term]))
                    return copy
                }
            case .listing: throw marketMismatch
            }
        case "search":
            guard let term = file.term, try StoreMarket.terms([term], maximum: 1) == [term],
                  let limit = file.limit, (1...200).contains(limit) else { throw marketMismatch }
            row.term = term
            row.limit = limit
            row.url = try MarketDiscovery.searchURL(country, term, limit, media: false)
            try row.parseApps(data)
            // The response has no country of its own, but its store links do.
            guard row.apps?.allSatisfy({ app in
                guard let store = app.trackViewUrl?.firstMatch(of: /^https:\/\/(?:apps|itunes)\.apple\.com\/([a-z]{2})\//)?.1 else { return true }
                return store == country.lowercased()
            }) == true else { throw marketMismatch }
        case "chart", "reviews", "product":
            guard let id = file.id, id > 0 else { throw marketMismatch }
            row.id = id
            if file.kind == "product" {
                row.url = "https://apps.apple.com/\(country.lowercased())/app/id\(id)"
                try row.parseProduct(data, country: country)
            } else {
                if file.kind == "chart" {
                    row.genre = MarketDiscovery.charts.keys.sorted().first { MarketDiscovery.charts[$0]?.contains(id) == true }
                    row.url = MarketDiscovery.chartURL(country, id)
                } else {
                    row.page = file.page ?? 1
                    row.url = MarketDiscovery.reviewsURL(country, id, file.page ?? 1)
                }
                try row.parseFeed(data)
            }
        default: throw marketMismatch
        }
        return [row]
    }
}
