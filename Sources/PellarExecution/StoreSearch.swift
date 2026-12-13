import Foundation
import PellarCore

extension StoreResearchHTTP {
    private struct SearchResponse: Decodable {
        struct App: Decodable {
            let trackId: Int
            let trackName: String
            let version: String?
            let currentVersionReleaseDate: String?
            let averageUserRating: Double?
            let userRatingCount: Int?
            let sellerName: String?
            let primaryGenreName: String?
            let description: String?
            let screenshotUrls: [String]?
        }
        let resultCount: Int
        let results: [App]
    }

    private func apps(path: String, parameters: [String: String]) async throws -> [StoreSample.Listing] {
        var url = URLComponents(string: "https://itunes.apple.com/\(path)")!
        url.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let target = url.url else { throw OpsError(code: .usageError, message: "Invalid store query.") }
        let response = try await decode(SearchResponse.self, URLRequest(url: target, timeoutInterval: 30), service: "iTunes Search API")
        guard response.resultCount == response.results.count else {
            throw OpsError(code: .remoteStateError, message: "Public results count does not match the returned app list.")
        }
        return try response.results.map {
            try StoreSample.Listing(trackId: $0.trackId, trackName: $0.trackName, version: $0.version,
                currentVersionReleaseDate: $0.currentVersionReleaseDate, averageUserRating: $0.averageUserRating,
                userRatingCount: $0.userRatingCount, sellerName: $0.sellerName, primaryGenreName: $0.primaryGenreName,
                description: $0.description, screenshotUrls: $0.screenshotUrls)
        }
    }

    package func observe(market: StoreMarket, terms: [String], competitors: [String], limit: Int) async throws -> StoreObservation {
        let terms = try StoreMarket.terms(terms, maximum: 5)
        let watched = [market.appID] + competitors.sorted()
        guard !terms.isEmpty, (1...200).contains(limit), watched.count <= 21, watched.allSatisfy(StoreMarket.validID),
              Set(watched).count == watched.count else {
            throw OpsError(code: .usageError, message: "Choose 1–5 search terms, a 1–200 limit and up to 20 distinct numeric competitor IDs.")
        }
        let profiles = try await apps(path: "lookup", parameters: [
            "id": watched.joined(separator: ","), "country": market.country, "entity": "software"
        ])
        var results = [String: [StoreSample.Listing]]()
        for term in terms {
            try await pace()
            results[term] = try await apps(path: "search", parameters: [
                "term": term, "country": market.country, "media": "software", "entity": "software", "limit": String(limit)
            ])
        }
        return try StoreObservation(market: market, at: now(), evidence: .search(
            StoreSample(limit: limit, watched: watched, listings: profiles, results: results)))
    }
}
