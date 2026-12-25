import Foundation
import PellarCore

extension StoreResearchHTTP {
    struct SearchResponse: Decodable {
        struct App: Codable, Sendable {
            let artistId: Int?
            let artistName: String?
            let releaseDate: String?
            let releaseNotes: String?
            let trackViewUrl: String?
            let price: Double?
            let currency: String?
            let formattedPrice: String?
            let languageCodesISO2A: [String]?
            let ipadScreenshotUrls: [String]?
            let minimumOsVersion: String?
            let supportedDevices: [String]?
            let trackId: Int
            let trackName: String
            let version: String?
            let currentVersionReleaseDate: String?
            let averageUserRating: Double?
            let userRatingCount: Int?
            let sellerName: String?
            let primaryGenreName: String?
            let genreIds: [String]?
            let description: String?
            let screenshotUrls: [String]?

            /// ASO never reads the first group, so an odd value there must not fail its request.
            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                func optional<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? { (try? fields.decodeIfPresent(type, forKey: key)) ?? nil }
                artistId = optional(Int.self, .artistId)
                artistName = optional(String.self, .artistName)
                releaseDate = optional(String.self, .releaseDate)
                releaseNotes = optional(String.self, .releaseNotes)
                trackViewUrl = optional(String.self, .trackViewUrl)
                price = optional(Double.self, .price)
                currency = optional(String.self, .currency)
                formattedPrice = optional(String.self, .formattedPrice)
                languageCodesISO2A = optional([String].self, .languageCodesISO2A)
                ipadScreenshotUrls = optional([String].self, .ipadScreenshotUrls)
                minimumOsVersion = optional(String.self, .minimumOsVersion)
                supportedDevices = optional([String].self, .supportedDevices)
                genreIds = optional([String].self, .genreIds)
                trackId = try fields.decode(Int.self, forKey: .trackId)
                trackName = try fields.decode(String.self, forKey: .trackName)
                version = try fields.decodeIfPresent(String.self, forKey: .version)
                currentVersionReleaseDate = try fields.decodeIfPresent(String.self, forKey: .currentVersionReleaseDate)
                averageUserRating = try fields.decodeIfPresent(Double.self, forKey: .averageUserRating)
                userRatingCount = try fields.decodeIfPresent(Int.self, forKey: .userRatingCount)
                sellerName = try fields.decodeIfPresent(String.self, forKey: .sellerName)
                primaryGenreName = try fields.decodeIfPresent(String.self, forKey: .primaryGenreName)
                description = try fields.decodeIfPresent(String.self, forKey: .description)
                screenshotUrls = try fields.decodeIfPresent([String].self, forKey: .screenshotUrls)
            }
        }
        let resultCount: Int
        let results: [App]
    }

    static func storeURL(path: String, parameters: [String: String]) throws -> URL {
        var url = URLComponents(string: "https://itunes.apple.com/\(path)")!
        url.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let target = url.url else { throw OpsError(code: .usageError, message: "Invalid store query.") }
        return target
    }

    private func apps(path: String, parameters: [String: String]) async throws -> [StoreSample.Listing] {
        let target = try Self.storeURL(path: path, parameters: parameters)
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
