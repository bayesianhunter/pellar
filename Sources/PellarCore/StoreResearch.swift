import Foundation

package struct StoreMarket: Codable, Equatable, Sendable {
    package let appID: String
    package let country: String

    package init(appID: String, country: String) throws {
        guard Self.validID(appID), country.wholeMatch(of: /[A-Za-z]{2}/) != nil else {
            throw OpsError(code: .usageError, message: "Supply a positive numeric app ID and two-letter store country.")
        }
        self.appID = appID
        self.country = country.uppercased()
    }

    package static func validID(_ value: String) -> Bool {
        guard let id = Int(value), id > 0 else { return false }
        return String(id) == value
    }

    package static func terms(_ terms: [String], maximum: Int) throws -> [String] {
        let values = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard values.count <= maximum, Set(values).count == values.count,
              values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw OpsError(code: .usageError, message: "Supply at most \(maximum) distinct nonempty search terms of up to 256 UTF-8 bytes.")
        }
        return values.sorted()
    }
}

package struct StoreSample: Codable, Sendable {
    package struct Listing: Codable, Sendable {
        package let trackId: Int
        package let trackName: String
        package let version: String?
        package let currentVersionReleaseDate: String?
        package let averageUserRating: Double?
        package let userRatingCount: Int?
        package let sellerName: String?
        package let primaryGenreName: String?
        let descriptionLead: String?
        let descriptionSHA256: String?
        let screenshotURLCount: Int?
        let orderedScreenshotURLsSHA256: String?

        package init(trackId: Int, trackName: String, version: String?, currentVersionReleaseDate: String?,
                     averageUserRating: Double?, userRatingCount: Int?, sellerName: String?, primaryGenreName: String?,
                     description: String?, screenshotUrls: [String]?) throws {
            self.trackId = trackId
            self.trackName = trackName
            self.version = version
            self.currentVersionReleaseDate = currentVersionReleaseDate
            self.averageUserRating = averageUserRating
            self.userRatingCount = userRatingCount
            self.sellerName = sellerName
            self.primaryGenreName = primaryGenreName
            descriptionLead = description.map { String($0.prefix(220)) }
            descriptionSHA256 = try description.map { try CanonicalJSON.sha256(of: $0) }
            let urls = screenshotUrls.flatMap { $0.isEmpty ? nil : $0 }
            screenshotURLCount = urls?.count
            orderedScreenshotURLsSHA256 = try urls.map { try CanonicalJSON.sha256(of: $0) }
        }

        var id: String { String(trackId) }

        func profile(country: String) -> [String: JSONValue] {
            let value: [String: JSONValue] = [
                "appID": .string(id), "name": .string(trackName),
                "storePage": .string("https://apps.apple.com/\(country.lowercased())/app/id\(id)"),
                "version": version.map(JSONValue.string) ?? .null,
                "versionReleaseDate": currentVersionReleaseDate.map(JSONValue.string) ?? .null,
                "rating": averageUserRating.map(JSONValue.double) ?? .null,
                "ratingCount": userRatingCount.map(JSONValue.int) ?? .null,
                "seller": sellerName.map(JSONValue.string) ?? .null,
                "genre": primaryGenreName.map(JSONValue.string) ?? .null,
                "descriptionLead": descriptionLead.map(JSONValue.string) ?? .null,
                "descriptionSHA256": descriptionSHA256.map(JSONValue.string) ?? .null,
                "screenshotURLCount": screenshotURLCount.map(JSONValue.int) ?? .null,
                "orderedScreenshotURLsSHA256": orderedScreenshotURLsSHA256.map(JSONValue.string) ?? .null
            ]
            return value
        }
    }

    package let limit: Int
    package let watched: [String]
    package let listings: [Listing]
    package let results: [String: [Listing]]

    package init(limit: Int, watched: [String], listings: [Listing], results: [String: [Listing]]) {
        self.limit = limit
        self.watched = watched
        self.listings = listings
        self.results = results
    }

    func valid(for market: StoreMarket) -> Bool {
        func valid(_ apps: [Listing]) -> Bool {
            Set(apps.map(\.trackId)).count == apps.count && apps.allSatisfy {
                $0.trackId > 0 && !$0.trackName.isEmpty && (0...5).contains($0.averageUserRating ?? 0) && ($0.userRatingCount ?? 0) >= 0
            }
        }
        return (1...200).contains(limit) && watched.contains(market.appID) && watched.count <= 21
            && watched.allSatisfy(StoreMarket.validID) && Set(watched).count == watched.count
            && valid(listings) && Set(listings.map(\.id)).isSubset(of: watched)
            && !results.isEmpty && (try? StoreMarket.terms(Array(results.keys), maximum: 5)) == results.keys.sorted()
            && results.values.allSatisfy { $0.count <= limit && valid($0) }
    }
}

package struct PopularityQuery: Codable, Equatable, Sendable {
    package let genre: String
    package let month: String?
    package let weekStart: String?
    package let terms: [String]
    package let limit: Int
    package let start: String
    package let end: String

    package init(genre: String, month: String?, weekStart: String?, terms: [String], limit: Int) throws {
        let invalid = OpsError(code: .usageError, message: "Choose one month (YYYY-MM) or Sunday week start (YYYY-MM-DD), an Apple Ads genre and a limit of 1–200.")
        let genres = ["BUSINESS", "EDUCATION", "ENTERTAINMENT", "FINANCE", "FOOD_DRINK", "GAMES", "HEALTH_FITNESS",
                      "LIFESTYLE", "NEW_PUBLICATION", "PHOTO_VIDEO", "PRODUCTIVITY_UTILITIES", "SHOPPING",
                      "SOCIAL_NETWORKING", "SPORTS", "TRAVEL"]
        guard genres.contains(genre), (1...200).contains(limit) else { throw invalid }
        self.genre = genre
        self.month = month
        self.weekStart = weekStart
        self.terms = try StoreMarket.terms(terms, maximum: 50)
        self.limit = limit
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        if let month, weekStart == nil, let date = AcquisitionScope.parse(month + "-01"),
           let range = calendar.range(of: .day, in: .month, for: date) {
            start = month + "-01"
            end = AcquisitionScope.shift(date, range.count - 1)
        } else if let weekStart, month == nil, let date = AcquisitionScope.parse(weekStart),
                  calendar.component(.weekday, from: date) == 1 {
            start = weekStart
            end = AcquisitionScope.shift(date, 6)
        } else { throw invalid }
    }

    package func body(country: String) -> JSONValue {
        var filters: [JSONValue] = [
            ["field": "countryOrRegion", "operator": "EQUALS", "value": .string(country)],
            ["field": "genre", "operator": "EQUALS", "value": .string(genre)]
        ]
        if !terms.isEmpty {
            filters.append(["field": "searchTerm", "operator": "IN", "value": .array(terms.map(JSONValue.string))])
        }
        return [
            "filters": .array(filters), "fields": ["rankInGenre", "searchPopularityInGenre", "searchPopularity1to100", "searchPopularity1to5"],
            "timeRange": ["start": .string(start), "end": .string(end), "granularity": month == nil ? "WEEKLY_SUN_SAT" : "MONTHLY"],
            "sorting": [["field": "rankInGenre", "order": "ASC"]],
            "pagination": ["offset": 0, "pageSize": .int(limit)]
        ]
    }
}

package struct PopularitySample: Codable, Sendable {
    package struct Row: Codable, Sendable {
        package let countryOrRegion: String
        package let genre: String
        package let month: String?
        package let week: String?
        package let searchTerm: String
        package let rankInGenre: Int?
        package let searchPopularityInGenre: Int?
        package let searchPopularity1to100: Int?
        package let searchPopularity1to5: Int?
    }

    package let query: PopularityQuery
    package let rows: [Row]
    package let accountID: Int

    package init(query: PopularityQuery, rows: [Row], accountID: Int) {
        self.query = query
        self.rows = rows
        self.accountID = accountID
    }

    func valid(for market: StoreMarket) -> Bool {
        guard accountID > 0, rows.count <= query.limit, Set(rows.map(\.searchTerm)).count == rows.count,
              (try? PopularityQuery(genre: query.genre, month: query.month, weekStart: query.weekStart,
                                    terms: query.terms, limit: query.limit)) == query else { return false }
        return rows.allSatisfy { row in
            row.countryOrRegion == market.country && row.genre == query.genre
                && row.week == query.weekStart && row.month == query.month
                && !row.searchTerm.isEmpty && row.searchTerm.rangeOfCharacter(from: .controlCharacters) == nil
                && (query.terms.isEmpty || query.terms.contains(row.searchTerm))
                && (row.rankInGenre ?? 1) > 0 && (1...100).contains(row.searchPopularity1to100 ?? 1)
                && (1...5).contains(row.searchPopularity1to5 ?? 1)
        }
    }
}

package struct StoreObservation: Codable, Sendable {
    package enum Evidence: Codable, Sendable {
        case search(StoreSample)
        case popularity(PopularitySample)
    }
    static let schema = "pellar/store-observation/1.0.0"
    package let schemaVersion: String
    package let market: StoreMarket
    package let capturedAt: String
    package let evidence: Evidence

    package init(market: StoreMarket, at date: Date, evidence: Evidence) throws {
        self.schemaVersion = Self.schema
        self.market = market
        self.capturedAt = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
        self.evidence = evidence
        guard valid(for: market) else {
            throw OpsError(code: .remoteStateError, message: "Store evidence conflicts with the requested market, period, IDs or query. No observation saved.")
        }
    }

    package func valid(for expected: StoreMarket) -> Bool {
        guard schemaVersion == Self.schema, market == expected,
              (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(capturedAt)) != nil else { return false }
        switch evidence {
        case .search(let sample): return sample.valid(for: market)
        case .popularity(let sample): return sample.valid(for: market)
        }
    }
}
