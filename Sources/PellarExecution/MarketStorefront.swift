import Foundation
import NaturalLanguage
import PellarCore

/// The languages of one storefront, from Apple's table and the region's most likely language.
struct StoreLanguages {
    /// Languages other than English, or English where it is the main one or Apple supports no other.
    let local: Set<String>
    /// Apple shows its first listed language unless a request names another.
    let shown: String?
    /// The `lang` value that asks for local store text where Apple shows English.
    let request: String?

    init(_ country: String) {
        // Store listings use two-letter codes, call Filipino Tagalog and Norwegian Bokmål.
        let codes = ["FIL": "TL", "NO": "NB"]
        func code(_ raw: String) -> String { codes[raw.uppercased()] ?? raw.uppercased() }
        let supported = (StorefrontLanguages.languages(country: country) ?? []).map { code(String($0.locale.prefix { $0 != "-" })) }
        let region = Locale.Language(identifier: Locale.Language(identifier: "und-\(country)").maximalIdentifier)
        let likely = region.languageCode.map { code($0.identifier) }.flatMap { $0.count == 2 ? $0 : nil }
        let others = supported.filter { $0 != "EN" }
        shown = supported.first
        if supported.isEmpty || likely == "EN" {
            local = Set([likely].compactMap { $0 })
        } else {
            local = Set(others + [likely].compactMap { $0 } + (others.isEmpty ? ["EN"] : []))
        }
        request = shown == "EN" && likely != "EN" ? (others.first { $0 == likely } ?? others.first)?.lowercased() : nil
    }
}

/// One storefront's charts, listings and lookups, indexed by app ID.
struct Storefront {
    struct Listing {
        let app: MarketApp
        let capturedAt: String
        /// ASO observations carry no languages, genres or release dates.
        let brief: Bool
        var rating: Double? { (app.userRatingCount ?? 0) > 0 ? app.averageUserRating : nil }
        var votes: Int? { app.userRatingCount }
        var updateAge: Int? { age(app.currentVersionReleaseDate) }
        var releaseAge: Int? { age(app.releaseDate) }
        /// Store genres after the primary one.
        var secondaryGenres: Set<String> { Set((app.genreIds ?? []).dropFirst()) }
        var page: String? { app.trackViewUrl.map { String($0.prefix { $0 != "?" }) } }

        private func age(_ raw: String?) -> Int? {
            guard let raw, let now = marketDate(capturedAt), let date = marketDate(raw), date <= now else { return nil }
            return Int(now.timeIntervalSince(date) / 86400)
        }
        func speaks(_ languages: Set<String>) -> Bool? {
            guard let codes = app.languageCodesISO2A, !codes.isEmpty, !languages.isEmpty else { return nil }
            return !languages.isDisjoint(with: codes.map { $0.uppercased() })
        }
        var facts: [String: JSONValue] {
            [
                "name": .string(app.trackName), "url": page.map(JSONValue.string) ?? .null,
                "rating": rating.map(JSONValue.double) ?? .null, "votes": votes.map(JSONValue.int) ?? .null,
                "price": app.price.map(JSONValue.double) ?? .null, "currency": app.currency.map(JSONValue.string) ?? .null,
                "formattedPrice": app.formattedPrice.map(JSONValue.string) ?? .null,
                "updated": app.currentVersionReleaseDate.map(JSONValue.string) ?? .null,
                "updateAgeDays": updateAge.map(JSONValue.int) ?? .null,
                "languages": app.languageCodesISO2A.map { .array($0.map(JSONValue.string)) } ?? .null
            ]
        }
    }
    struct Position: Encodable {
        let genre: String
        let chart: String
        let chartGenreID: Int
        let rank: Int
        let url: String
        let capturedAt: String
    }

    let snapshot: MarketSnapshot
    /// Empty when the region's language has no two-letter store code.
    private(set) var languages: Set<String>
    /// `option`, `storefront`, `storefront_or_english` or `unknown`.
    private(set) var languageSource: String
    /// Charted products that declare a local language other than English, of those with known languages.
    private(set) var localized = (declaring: 0, of: 0)
    private let shown: String?
    /// Store text Apple returned when asked for the local language.
    private var pages = [Int: MarketApp]()
    private var pageLanguages = Set<String>()
    let top: Int
    let lookedUp: Bool
    var listings = [Int: Listing]()
    var positions = [Int: [Position]]()
    /// The newest sample of each chart by URL.
    var charts = [String: MarketRecord]()
    /// The newest results of each search by term.
    var searches = [String: MarketRecord]()
    private var checks = [Int: [String]]()
    private var failed = Set<Int>()
    var sellers = [Int: Set<Int>]()
    var titles = [String: Set<Int>]()
    private var searched = Set<Int>()
    /// A run that is still going, or stopped, left this file.
    var unfinished: Bool { snapshot.failures.contains { $0["source"] == "checkpoint" } }

    init(_ snapshot: MarketSnapshot, languages overrides: [String: Set<String>]) {
        self.snapshot = snapshot
        let country = snapshot.country
        let known = StoreLanguages(country)
        languages = overrides[country] ?? known.local
        languageSource = overrides[country] != nil ? "option" : (known.local.isEmpty ? "unknown" : "storefront")
        shown = known.shown
        top = snapshot.recipe["top"]?.adsInt ?? 100
        lookedUp = snapshot.records.contains { $0.source == "match" } || snapshot.failures.contains { $0["source"] == "match" }
        for row in snapshot.records {
            if row.source == "match" {
                for id in row.ids ?? [] { checks[id, default: []].append(row.capturedAt) }
            }
            if row.source == "localMatch" {
                for app in row.apps ?? [] {
                    pages[app.trackId] = app
                    titles[app.trackName.lowercased(), default: []].insert(app.trackId)
                }
                if let language = row.language { pageLanguages.insert(language.uppercased()) }
                continue
            }
            for app in row.apps ?? [] {
                // Several records can hold one app. The newest full one counts.
                let brief = row.source == "asoSearch"
                if let known = listings[app.trackId] {
                    if brief, !known.brief { continue }
                    if brief == known.brief, let old = marketDate(known.capturedAt), let new = marketDate(row.capturedAt), old > new { continue }
                }
                listings[app.trackId] = Listing(app: app, capturedAt: row.capturedAt, brief: brief)
                if let language = row.language {
                    pages[app.trackId] = app
                    pageLanguages.insert(language.uppercased())
                }
                if let artist = app.artistId, artist > 0 { sellers[artist, default: []].insert(app.trackId) }
                titles[app.trackName.lowercased(), default: []].insert(app.trackId)
            }
            if row.chart != nil, Self.newer(row, than: charts[row.url]) { charts[row.url] = row }
            if row.term != nil { searched.formUnion(row.apps?.map(\.trackId) ?? []) }
            if let term = row.term, row.apps != nil, Self.newer(row, than: searches[term]) { searches[term] = row }
        }
        for (url, row) in charts.sorted(by: { $0.key < $1.key }) {
            guard let genre = row.genre, let id = row.id, let kind = MarketDiscovery.chartKinds.first(where: { $0.value.source == row.source })?.key else { continue }
            for item in row.chart ?? [] {
                positions[item.id, default: []].append(Position(genre: genre, chart: kind, chartGenreID: id, rank: item.rank, url: url, capturedAt: row.capturedAt))
            }
        }
        for failure in snapshot.failures where failure["source"] == "match" { failed.formUnion(failure["ids"]?.adsArray?.compactMap(\.adsInt) ?? []) }
        let declared = positions.keys.compactMap { listings[$0]?.speaks(known.local.count > 1 ? known.local.subtracting(["EN"]) : known.local) }
        localized = (declared.filter { $0 }.count, declared.count)
        // Where Apple shows English first, English alone is normal unless most charted products add a local language.
        if languageSource == "storefront", known.shown == "EN", known.local != ["EN"],
           localized.of < 20 || localized.declaring * 2 < localized.of {
            languages.insert("EN")
            languageSource = "storefront_or_english"
        }
    }

    static func newer(_ row: MarketRecord, than known: MarketRecord?) -> Bool {
        guard let known, let old = marketDate(known.capturedAt), let new = marketDate(row.capturedAt) else { return true }
        return new >= old
    }

    /// Charted in the category, or a product known only from searches that the store files there.
    func isIn(_ genre: String, _ id: Int) -> Bool {
        if let places = positions[id] { return places.contains { $0.genre == genre } }
        if genre == "GAMES" { return listings[id]?.app.gameGenre == true }
        return listings[id]?.app.genreIds.map { !Set($0).isDisjoint(with: (MarketDiscovery.charts[genre] ?? []).map(String.init)) } ?? false
    }

    /// Sampled here, not only looked up because another country charts it.
    func isSeen(_ id: Int) -> Bool { positions[id] != nil || searched.contains(id) }

    /// Only two completed answers without the product count as not returned.
    func status(_ id: Int) -> String {
        if listings[id] != nil { return "returned" }
        switch checks[id]?.count ?? 0 {
        case 2...: return "not_returned"
        case 1: return "unconfirmed"
        default: return failed.contains(id) ? "query_failed" : "not_queried"
        }
    }
    func lastCheck(_ id: Int) -> String? { checks[id]?.last }

    var askedForLocalPages: Bool { !pageLanguages.isDisjoint(with: languages) }
    var localLanguageDeclared: JSONValue { ["products": .int(localized.declaring), "of": .int(localized.of)] }

    enum Page { case local, foreign, unclear, unchecked }

    /// Whether customers see store text in a local language.
    func page(_ id: Int) -> Page {
        guard let listing = listings[id], let text = listing.app.description else { return .unchecked }
        let written = Self.language(of: text)
        if isLocal(written) { return .local }
        // Belgium was asked for Dutch. That says nothing about a product declaring only French.
        let seen = pageLanguages.union([shown].compactMap { $0 }).intersection(languages)
        if listing.speaks(languages) == true, listing.speaks(seen) != true { return .unchecked }
        if askedForLocalPages, let page = pages[id] {
            // Without a local text Apple answers with its default one or with another text in the same language.
            let answered = Self.language(of: page.description)
            if isLocal(answered) { return .local }
            let foreign = answered.map { $0 == written || $0 == "EN" || $0.hasPrefix("ZH") } ?? (page.description?.prefix(600) == text.prefix(600))
            if !foreign { return .local }
        } else if shown.map(languages.contains) != true { return .unchecked }
        return written == nil ? .unclear : .foreign
    }

    /// The title in the local language, when Apple returned a different one.
    func localName(_ id: Int) -> String? {
        pages[id].flatMap { $0.trackName == listings[id]?.app.trackName ? nil : $0.trackName }
    }

    /// Declared codes do not separate the two Chinese scripts, but store text does.
    func wrongScript(_ written: String?) -> Bool {
        let expected = ["CN": "ZH-HANS", "TW": "ZH-HANT", "HK": "ZH-HANT", "MO": "ZH-HANT"][snapshot.country]
        return expected != nil && written?.hasPrefix("ZH-") == true && written != expected
    }

    private func isLocal(_ written: String?) -> Bool {
        guard let written, !wrongScript(written) else { return false }
        // The recognizer knows no Malay, Serbian, Bosnian or Slovenian and names a close relative.
        // It reads Serbian in Cyrillic and Macedonian as Bulgarian or Kazakh.
        let relatives = ["ID": ["MS"], "HR": ["SR", "BS", "SL"], "SK": ["SL"], "BG": ["SR", "MK"], "KK": ["SR", "MK"]][written] ?? []
        return languages.contains(String(written.prefix(2))) || !languages.isDisjoint(with: relatives)
    }

    /// The language a listing is written in, or nil when it is unclear. Chinese keeps its script.
    static func language(of text: String?) -> String? {
        guard let text else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first, best.value >= 0.8 else { return nil }
        return best.key.rawValue.hasPrefix("zh") ? best.key.rawValue.uppercased() : best.key.rawValue.prefix(2).uppercased()
    }
}
