import Foundation
import PellarCore

typealias MarketApp = StoreResearchHTTP.SearchResponse.App

extension MarketApp {
    /// Saved ASO listings retain the primary name but omit secondary genre IDs.
    var gameGenre: Bool? {
        if let genreIds, !genreIds.isEmpty { return genreIds.contains("6014") }
        return primaryGenreName == "Games" ? true : nil
    }
}

struct MarketDemand: Codable, Sendable {
    let genre: String
    let term: String
    let period: String
    let popularity: Int?
    let rankInGenre: Int?

    init(_ genre: String, _ term: String, _ period: String, _ popularity: Int?, _ rank: Int?) {
        self.genre = genre
        self.term = term
        self.period = period
        self.popularity = popularity
        rankInGenre = rank
    }

    init(_ row: PopularitySample.Row) {
        self.init(row.genre, row.searchTerm, row.month ?? row.week ?? "", row.searchPopularity1to100, row.rankInGenre)
    }
}

struct MarketChartItem: Codable, Sendable {
    let id: Int
    let title: String
    let rank: Int
    let releaseDate: String?
}

struct MarketReview: Codable, Sendable {
    let id: String
    let rating: Int
    let version: String?
    let updated: String
    let title: String?
    let text: String
}

struct MarketPage: Codable, Sendable {
    struct Release: Codable {
        let primarySubtitle: String
        let secondarySubtitle: String?
        let text: String?
    }
    struct Offer: Codable {
        let section: String
        let name: String
        let displayedPrice: String
    }
    let versions: [Release]
    let purchaseLabels: [Offer]
    let subscriptionShelfPresent: Bool
}

struct MarketRecord: Codable, Sendable {
    var source: String
    var capturedAt: String
    var url: String
    var genre: String?
    var term: String?
    var id: Int?
    var limit: Int?
    var page: Int?
    var more: Bool?
    var updated: String?
    var unavailable: String?
    var demand: [MarketDemand]?
    var chart: [MarketChartItem]?
    var apps: [MarketApp]?
    var reviews: [MarketReview]?
    var product: MarketPage?
    var file: String?
    var query: PopularityQuery?
    var ids: [Int]?
    /// The language store text was requested in.
    var language: String?
}

let marketMismatch = OpsError(code: .remoteStateError, message: "Unrecognized or mismatched market evidence.")

/// Imported timestamps can carry different offsets. Order and group them as instants, never as text.
func marketDate(_ raw: String) -> Date? {
    (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
}

/// The UTC day of a capture.
func marketDay(_ raw: String) -> String? {
    marketDate(raw)?.formatted(.iso8601.year().month().day())
}

extension MarketRecord {
    /// Weekly periods are full dates and monthly ones stop at the month, so their lengths differ.
    var periodLengths: Set<Int> {
        Set((demand?.map(\.period) ?? []).map(\.count) + [query?.month ?? query?.weekStart].compactMap { $0?.count })
    }
}

extension MarketRecord {
    mutating func parseApps(_ bytes: Data) throws {
        var payload = bytes
        if source == "portfolio" {
            let body = try CanonicalJSON.value(from: bytes)
            guard var entries = body[ads: "results"].adsArray, body[ads: "resultCount"].adsInt == entries.count else {
                throw marketMismatch
            }
            // Artist lookup includes an artist header before the software records.
            if let header = entries.first, header[ads: "trackId"] == .null {
                guard header[ads: "artistId"].adsInt == id else { throw marketMismatch }
                entries.removeFirst()
            }
            let apps: JSONValue = ["resultCount": .int(entries.count), "results": .array(entries)]
            payload = try CanonicalJSON.data(for: apps)
        }
        let batch = source == "match" || source == "localMatch"
        if batch { payload = try Self.trimmed(bytes, textOnly: source == "localMatch") }
        let result = try JSONDecoder().decode(StoreResearchHTTP.SearchResponse.self, from: payload)
        let rows = result.results
        guard result.resultCount == rows.count, rows.count <= (limit ?? 200),
              Set(rows.map(\.trackId)).count == rows.count, rows.allSatisfy({
                  $0.trackId > 0 && !$0.trackName.isEmpty && (0...5).contains($0.averageUserRating ?? 0)
                      && ($0.userRatingCount ?? 0) >= 0
              }) else { throw marketMismatch }
        if source == "lookup", rows.map(\.trackId) != [id].compactMap({ $0 }) { throw marketMismatch }
        if source == "portfolio", !rows.allSatisfy({ $0.artistId == id }) { throw marketMismatch }
        if batch {
            // An empty answer to an ID batch is a finding, not missing evidence.
            guard Set(rows.map(\.trackId)).isSubset(of: ids ?? []) else { throw marketMismatch }
        } else if rows.isEmpty { unavailable = "no_products_returned" }
        apps = rows
    }

    /// Batches cover thousands of products. Drop bulky fields that market research can read again.
    private static func trimmed(_ bytes: Data, textOnly: Bool) throws -> Data {
        guard case .object(var body) = try CanonicalJSON.value(from: bytes), let rows = body["results"]?.adsArray else { throw marketMismatch }
        body["results"] = .array(rows.map { row in
            guard case .object(var fields) = row else { return row }
            if textOnly { fields = fields.filter { ["trackId", "trackName", "description"].contains($0.key) } }
            for key in ["screenshotUrls", "ipadScreenshotUrls", "supportedDevices"] { fields[key] = nil }
            for (key, length) in [("description", 600), ("releaseNotes", 300)] {
                if let text = fields[key]?.adsString { fields[key] = .string(String(text.prefix(length))) }
            }
            return .object(fields)
        })
        return try CanonicalJSON.data(for: JSONValue.object(body))
    }

    mutating func parseFeed(_ bytes: Data) throws {
        let feed = try CanonicalJSON.value(from: bytes)[ads: "feed"]
        guard let actual = feed[ads: "id"][ads: "label"].adsString, actual.lowercased() == url.lowercased() else { throw marketMismatch }
        // Apple's feeds were converted from XML. A single entry can arrive without its array.
        let raw = feed[ads: "entry"]
        guard let entries = raw.adsArray ?? raw.adsObject.map({ [.object($0)] }), !entries.isEmpty else {
            unavailable = "feed_without_entries"
            return
        }
        updated = feed[ads: "updated"][ads: "label"].adsString
        if source != "reviews" {
            chart = try entries.enumerated().map { i, row in
                guard let raw = row[ads: "id"][ads: "attributes"][ads: "im:id"].adsString,
                      let id = Int(raw), id > 0, let title = row[ads: "im:name"][ads: "label"].adsString else {
                    throw marketMismatch
                }
                return MarketChartItem(id: id, title: title, rank: i + 1, releaseDate: row[ads: "im:releaseDate"][ads: "label"].adsString)
            }
            guard Set(chart?.map(\.id) ?? []).count == entries.count else { throw marketMismatch }
        } else {
            reviews = try entries.map { row in
                func label(_ key: String) -> String? { row[ads: key][ads: "label"].adsString }
                guard let id = label("id"), let date = label("updated"), let text = label("content"),
                      let rating = Int(label("im:rating") ?? ""), (1...5).contains(rating) else { throw marketMismatch }
                return MarketReview(id: id, rating: rating, version: label("im:version"), updated: date,
                                    title: label("title"), text: text)
            }
            more = feed[ads: "link"].adsArray?.contains { $0[ads: "attributes"][ads: "rel"] == "next" && $0[ads: "attributes"][ads: "href"].adsString?.isEmpty == false }
        }
    }

    // Only read the public product page. Ignore unrelated shelves and action URLs.
    mutating func parseProduct(_ bytes: Data, country: String) throws {
        let html = String(decoding: bytes, as: UTF8.self)
        guard let start = html.range(of: #"id="serialized-server-data">"#)?.upperBound,
              let end = html[start...].range(of: "</script>")?.lowerBound,
              let page = try CanonicalJSON.value(from: Data(html[start..<end].utf8))[ads: "data"].adsArray?.first,
              page[ads: "intent"][ads: "storefront"].adsString?.uppercased() == country,
              page[ads: "intent"][ads: "id"].adsString == id.map(String.init),
              let shelves = page[ads: "data"][ads: "shelfMapping"].adsObject else { throw marketMismatch }
        let version = shelves["mostRecentVersion"] ?? .null
        let details = version[ads: "seeAllAction"][ads: "pageData"][ads: "shelves"].adsArray
        let items = details?.flatMap { $0[ads: "items"].adsArray ?? [] } ?? version[ads: "items"].adsArray ?? []
        let releases = try JSONDecoder().decode([MarketPage.Release].self, from: CanonicalJSON.data(for: items))
        var offers = [MarketPage.Offer]()
        for group in shelves["information"]?[ads: "items"].adsArray ?? [] {
            guard let section = group[ads: "title"].adsString else { continue }
            for item in group[ads: "items"].adsArray ?? [] where item[ads: "$kind"] == "textPair" {
                if let name = item[ads: "leadingText"].adsString, let price = item[ads: "trailingText"].adsString {
                    offers.append(.init(section: section, name: name, displayedPrice: price))
                }
            }
        }
        if releases.isEmpty && offers.isEmpty { unavailable = "no_visible_versions_or_labels" }
        product = .init(versions: releases, purchaseLabels: offers, subscriptionShelfPresent: shelves["subscriptions"] != nil)
    }
}
