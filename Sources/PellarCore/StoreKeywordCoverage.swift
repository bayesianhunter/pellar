import Foundation

package enum StoreKeywordCoverage {
    static let nameSource = "https://developer.apple.com/help/app-store-connect/reference/app-information/app-information"
    static let keywordSource = "https://developer.apple.com/help/app-store-connect/reference/app-information/platform-version-information"
    static let matching = "Case- and width-insensitive text match. In scripts written with spaces a match cannot start or end inside a word; Han, kana, Hangul, Thai, Lao, Khmer and Myanmar text matches anywhere. Keyword entries split on , and ，. A term of several spaced words with no direct placement is placed across_fields when each word appears in that locale's name, subtitle or keywords. This is textual containment, not Apple's search matching."

    private struct Scope: Hashable, Comparable {
        let genre: String
        let month: String?
        let weekStart: String?

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.genre, lhs.month ?? "", lhs.weekStart ?? "") < (rhs.genre, rhs.month ?? "", rhs.weekStart ?? "")
        }

        var json: [String: JSONValue] {
            ["genre": .string(genre), "month": month.map(JSONValue.string) ?? .null, "weekStart": weekStart.map(JSONValue.string) ?? .null]
        }
    }

    private struct Reading {
        let scope: Scope
        let capturedAt: String
        let discovery: Bool
        let row: PopularitySample.Row
    }

    private enum Placement: String { case name, subtitle, keywords }

    package static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "i\u{0307}", with: "i")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Both values must already be folded.
    package static func contains(_ text: String, _ needle: String) -> Bool {
        guard let first = needle.first, let last = needle.last else { return false }
        var start = text.startIndex
        while start < text.endIndex, let range = text.range(of: needle, range: start..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            if bounded(before, first) && bounded(after, last) { return true }
            start = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func bounded(_ outside: Character?, _ inside: Character) -> Bool {
        func word(_ character: Character) -> Bool { character.isLetter || character.isNumber }
        func unspaced(_ character: Character) -> Bool {
            character.unicodeScalars.contains { scalar in
                [0x0E00...0x0EFF, 0x1000...0x109F, 0x1100...0x11FF, 0x1780...0x17FF, 0x3040...0x30FF, 0x3130...0x318F,
                 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF66...0xFF9F,
                 0xFFA0...0xFFDC, 0x20000...0x3FFFF].contains { $0.contains(Int(scalar.value)) }
            }
        }
        guard let outside, word(outside), word(inside) else { return true }
        return unspaced(outside) || unspaced(inside)
    }

    package static func entries(_ keywords: String?) -> [String] {
        (keywords ?? "").split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    package static func review(market: StoreMarket, history: [(path: String, observation: StoreObservation)]) throws -> JSONValue {
        let listings = history.compactMap { item -> (path: String, at: String, sample: ListingSample)? in
            guard case .listing(let sample) = item.observation.evidence else { return nil }
            return (item.path, item.observation.capturedAt, sample)
        }
        var scopes: [Scope: [(at: String, sample: PopularitySample)]] = [:]
        for item in history {
            guard case .popularity(let sample) = item.observation.evidence else { continue }
            let scope = Scope(genre: sample.query.genre, month: sample.query.month, weekStart: sample.query.weekStart)
            scopes[scope, default: []].append((item.observation.capturedAt, sample))
        }
        let readings = latestReadings(scopes)
        let periods: [JSONValue] = scopes.keys.sorted().map { scope in
            let samples = scopes[scope] ?? []
            var json = scope.json
            json["captures"] = .int(samples.count)
            json["latestCapturedAt"] = samples.last.map { .string($0.at) } ?? .null
            json["returnedTerms"] = .int(Set(samples.flatMap { $0.sample.rows.map { fold($0.searchTerm) } }).count)
            json["resolvesAbsence"] = .bool(samples.contains { resolves($0, in: samples) })
            return .object(json)
        }
        guard let latest = listings.last else {
            return ["status": "no_listing", "matching": .string(matching), "popularityPeriods": .array(periods),
                    "nextChecks": ["Capture the store copy with aso listing for an exact marketing version."]]
        }
        let copy = latest.sample.copy
        // A selected row with no name, subtitle or keywords is no evidence of
        // absence, so it never makes a term uncovered.
        let textless = copy.filter { item in
            [item.name, item.subtitle, item.keywords].allSatisfy { ($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }.map(\.locale)
        let hasText = copy.count > textless.count
        func placements(_ term: String) -> [JSONValue] {
            let needle = fold(term)
            guard !needle.isEmpty else { return [] }
            return copy.flatMap { item -> [JSONValue] in
                var found: [JSONValue] = []
                for (field, text) in [(Placement.name, item.name), (.subtitle, item.subtitle)] {
                    if let text, contains(fold(text), needle) {
                        found.append(["locale": .string(item.locale), "field": .string(field.rawValue), "match": "contained"])
                    }
                }
                let keywords = entries(item.keywords).map(fold)
                if keywords.contains(needle) {
                    found.append(["locale": .string(item.locale), "field": "keywords", "match": "entry"])
                } else if keywords.contains(where: { contains($0, needle) }) {
                    found.append(["locale": .string(item.locale), "field": "keywords", "match": "within_entry"])
                }
                // Apple indexes words across fields, so a phrase whose words are all present is not missing.
                let words = needle.split(whereSeparator: \.isWhitespace).map(String.init)
                if found.isEmpty, words.count > 1 {
                    let texts = [item.name, item.subtitle].compactMap { $0.map(fold) } + keywords
                    if words.allSatisfy({ word in texts.contains { contains($0, word) } }) {
                        found.append(["locale": .string(item.locale), "field": "across_fields", "match": "all_words"])
                    }
                }
                return found
            }
        }
        // A row may carry a rank without a score; it is never read as score 0, and sorts after every scored term.
        let popular: [(term: String, best: Int?, readings: [Reading])] = readings.values.map { item in
            (item.term, item.readings.compactMap(\.row.searchPopularity1to100).max(), item.readings)
        }.sorted { ($0.best ?? 0, $1.term) > ($1.best ?? 0, $0.term) }
        let popularTerms: [JSONValue] = popular.map { item in
            let found = placements(item.term)
            // Custom pages link only whole keyword entries of an approved version. Verify live with distribution --term.
            let candidates = found.compactMap { placement -> JSONValue? in
                guard case .object(let p) = placement, p["field"] == "keywords", p["match"] == "entry" else { return nil }
                return p["locale"]
            }
            return ["term": .string(item.term), "readings": .array(item.readings.map(json)), "placements": .array(found),
                    "customPageCandidateLocales": .array(candidates)]
        }
        let uncovered: [JSONValue] = !hasText ? [] : popular.filter { placements($0.term).isEmpty }.map {
            ["term": .string($0.term), "bestSearchPopularity1to100": $0.best.map(JSONValue.int) ?? .null]
        }

        var keywordLocales: [String: [String]] = [:]
        var spellings: [String: Set<String>] = [:]
        var order: [String] = []
        for item in copy {
            for entry in entries(item.keywords) {
                let key = fold(entry)
                if keywordLocales[key] == nil { order.append(entry) }
                spellings[key, default: []].insert(entry)
                if keywordLocales[key]?.contains(item.locale) != true { keywordLocales[key, default: []].append(item.locale) }
            }
        }
        var statusCounts: [String: Int] = [:]
        let keywordTerms: [JSONValue] = order.map { term in
            let key = fold(term)
            // A negative result needs an exact filter for a spelling actually present in the listing.
            let variants = spellings[key] ?? []
            func filtered(_ sample: PopularitySample) -> Bool { !variants.isDisjoint(with: sample.query.terms) }
            var queries: [JSONValue] = []
            for scope in scopes.keys.sorted() {
                let samples = scopes[scope] ?? []
                let status: String
                if samples.contains(where: { $0.sample.rows.contains { fold($0.searchTerm) == key } }) {
                    status = "returned"
                } else if samples.contains(where: { filtered($0.sample) && resolves($0, in: samples) }) {
                    status = "not_returned"
                } else if samples.contains(where: { filtered($0.sample) }) {
                    status = "unresolved"
                } else { continue }
                var json = scope.json
                json["status"] = .string(status)
                queries.append(.object(json))
            }
            let statuses = Set(queries.compactMap { query -> String? in
                guard case .object(let object) = query, case .string(let value) = object["status"] else { return nil }
                return value
            })
            let status = statuses.contains("returned") ? "returned"
                : statuses.contains("not_returned") ? "queried_not_returned"
                : statuses.contains("unresolved") ? "queried_unresolved" : "not_queried"
            statusCounts[status, default: 0] += 1
            return ["term": .string(term), "locales": .array((keywordLocales[key] ?? []).map(JSONValue.string)),
                    "status": .string(status), "readings": .array((readings[key]?.readings ?? []).map(json)), "queries": .array(queries)]
        }

        var checks: [JSONValue] = []
        if scopes.isEmpty { checks.append("Relative demand unknown. Query aso popularity with the keyword entries as exact terms if Apple Ads access is authorized.") }
        if (statusCounts["not_queried"] ?? 0) > 0 { checks.append("Query not_queried keyword entries with aso popularity using exact --term filters for a published period.") }
        if (statusCounts["queried_unresolved"] ?? 0) > 0 {
            checks.append("For queried_unresolved entries, confirm the period returns rows, for example with a discovery query, and repeat the term query below the row limit.")
        }
        if !uncovered.isEmpty {
            checks.append("Judge relevance before proposing any uncovered term. Apple does not allow other app or company names in keywords.")
        }
        let present = Set(copy.map(\.locale))
        let missing = latest.sample.locales.filter { !present.contains($0) }
        if copy.isEmpty {
            checks.append("No selected locale has a localization in this app info or version. Check the version, app info and --locale choice; coverage is unknown.")
        } else if !hasText {
            checks.append("The selected localizations have no name, subtitle or keywords. Coverage is unknown.")
        } else if !missing.isEmpty || !textless.isEmpty {
            checks.append("Some selected locales have no localization or no text for this version. Their indexed text is unknown.")
        }
        func absent(_ rows: [String]?) -> JSONValue {
            rows.map { rows in .array(latest.sample.locales.filter { !rows.contains($0) }.map(JSONValue.string)) } ?? .null
        }
        if liveState(latest.sample.version.appVersionState, latest.sample.version.appStoreState)
            != liveState(latest.sample.appInfo.state, latest.sample.appInfo.appStoreState) {
            checks.append("The app info and version states differ. Confirm the name and subtitle belong to the listing whose keywords were read.")
        }

        var listing: [String: JSONValue] = [
            "capturedAt": .string(latest.at), "path": .string(latest.path),
            "appInfo": .object(try CanonicalJSON.object(from: latest.sample.appInfo)),
            "version": .object(try CanonicalJSON.object(from: latest.sample.version)),
            "localeSource": .string(latest.sample.localeSource),
            "locales": .array(latest.sample.locales.map(JSONValue.string)), "missingLocales": .array(missing.map(JSONValue.string)),
            "missingAppInfoLocales": absent(latest.sample.appInfoLocales),
            "missingVersionLocales": absent(latest.sample.versionLocales),
            "localesWithoutText": .array(textless.map(JSONValue.string))
        ]
        listing["documentedLocales"] = documented(market.country)
        return [
            "status": hasText ? "observed" : "no_copy", "matching": .string(matching), "listing": .object(listing),
            "fieldUsage": .array(copy.map(usage)), "popularityPeriods": .array(periods),
            "popularTerms": .array(popularTerms), "popularNotInMetadata": .array(uncovered),
            "keywordTerms": .array(keywordTerms),
            "keywordStatusCounts": .object(statusCounts.mapValues(JSONValue.int)),
            "duplicates": .array(duplicates(copy)), "nextChecks": .array(checks),
            "limitations": [
                "Containment is textual. Apple may match words across fields and locales and its indexing is not public.",
                "Popularity is relative within one country, genre and period. Returned terms only; a term never queried stays unknown.",
                "Discovery queries without term filters prove presence, never absence. Empty or at-limit samples leave terms unresolved.",
                "Field counts are raw. Pellar does not judge Apple's length rules.",
                "customPageCandidateLocales lists whole keyword entries of the captured version, which may not be approved. Check each term with custom-product-pages distribution --term."
            ]
        ]
    }

    /// A term query below its row limit proves absence only once the period was published when it ran:
    /// it, or an earlier capture of the same genre and period, returned rows.
    private static func resolves(
        _ item: (at: String, sample: PopularitySample), in samples: [(at: String, sample: PopularitySample)]
    ) -> Bool {
        !item.sample.query.terms.isEmpty && item.sample.rows.count < item.sample.query.limit
            && samples.contains { !$0.sample.rows.isEmpty && $0.at <= item.at }
    }

    /// Normalises the deprecated `appStoreState` the way the release adapter does.
    private static func liveState(_ state: String?, _ appStoreState: String?) -> Bool {
        (state ?? appStoreState.map { $0 == "READY_FOR_SALE" ? "READY_FOR_DISTRIBUTION" : $0 }) == "READY_FOR_DISTRIBUTION"
    }

    /// Keyed by folded term; `term` keeps the first returned spelling.
    private static func latestReadings(_ scopes: [Scope: [(at: String, sample: PopularitySample)]]) -> [String: (term: String, readings: [Reading])] {
        var result: [String: (term: String, readings: [Reading])] = [:]
        for scope in scopes.keys.sorted() {
            var latest: [String: Reading] = [:]
            for (at, sample) in scopes[scope] ?? [] {
                for row in sample.rows { latest[fold(row.searchTerm)] = Reading(scope: scope, capturedAt: at, discovery: sample.query.terms.isEmpty, row: row) }
            }
            for (key, reading) in latest.sorted(by: { $0.key < $1.key }) {
                result[key, default: (reading.row.searchTerm, [])].readings.append(reading)
            }
        }
        return result
    }

    private static func json(_ reading: Reading) -> JSONValue {
        var json = reading.scope.json
        json["capturedAt"] = .string(reading.capturedAt)
        json["query"] = reading.discovery ? "discovery" : "term_filter"
        json["searchPopularity1to100"] = reading.row.searchPopularity1to100.map(JSONValue.int) ?? .null
        json["searchPopularity1to5"] = reading.row.searchPopularity1to5.map(JSONValue.int) ?? .null
        json["searchPopularityInGenre"] = reading.row.searchPopularityInGenre.map(JSONValue.int) ?? .null
        json["rankInGenre"] = reading.row.rankInGenre.map(JSONValue.int) ?? .null
        return .object(json)
    }

    private static func documented(_ country: String) -> JSONValue {
        guard let languages = StorefrontLanguages.languages(country: country) else { return .null }
        return [
            "locales": .array(languages.map { ["locale": .string($0.locale), "documentedName": .string($0.documentedName)] }),
            "sources": [.string(StorefrontLanguages.storefrontSource), .string(StorefrontLanguages.searchSource),
                        .string(StorefrontLanguages.shortcodeSource)]
        ]
    }

    private static func usage(_ copy: ListingSample.Copy) -> JSONValue {
        func field(_ text: String?, limit: Int, unit: String, source: String) -> JSONValue {
            guard let text else { return .null }
            return ["text": .string(text), "characters": .int(text.count), "utf8Bytes": .int(text.utf8.count),
                    "utf16Units": .int(text.utf16.count),
                    "documentedLimit": ["value": .int(limit), "unit": .string(unit), "source": .string(source)]]
        }
        var keywords = field(copy.keywords, limit: 100, unit: "bytes", source: keywordSource)
        if case .object(var object) = keywords {
            object["entries"] = .int(entries(copy.keywords).count)
            keywords = .object(object)
        }
        return ["locale": .string(copy.locale),
                "name": field(copy.name, limit: 30, unit: "characters", source: nameSource),
                "subtitle": field(copy.subtitle, limit: 30, unit: "characters", source: nameSource),
                "keywords": keywords]
    }

    private static func duplicates(_ copy: [ListingSample.Copy]) -> [JSONValue] {
        func segments(_ text: String?) -> [String] {
            (text ?? "").split(whereSeparator: { character in
                !character.unicodeScalars.contains { CharacterSet.letters.union(.decimalDigits).contains($0) }
            }).map(String.init).filter { $0.count >= 2 }
        }
        var candidates: [String] = []
        var seen = Set<String>()
        for item in copy {
            for value in entries(item.keywords) + segments(item.name) + segments(item.subtitle) where seen.insert(fold(value)).inserted {
                candidates.append(value)
            }
        }
        // Name and subtitle repeated across locales (a brand, say) is expected and not reported on its own.
        return candidates.compactMap { candidate -> JSONValue? in
            let needle = fold(candidate)
            var occurrences: [JSONValue] = []
            var keywordCount = 0
            var reported = false
            for item in copy {
                var local = 0
                for (field, text) in [(Placement.name, item.name), (.subtitle, item.subtitle)] {
                    if let text, contains(fold(text), needle) {
                        occurrences.append(["locale": .string(item.locale), "field": .string(field.rawValue), "match": "contained", "count": 1])
                        local += 1
                    }
                }
                let folded = entries(item.keywords).map(fold)
                let exact = folded.filter { $0 == needle }.count
                let within = folded.filter { $0 != needle && contains($0, needle) }.count
                if exact > 0 { occurrences.append(["locale": .string(item.locale), "field": "keywords", "match": "entry", "count": .int(exact)]) }
                if within > 0 { occurrences.append(["locale": .string(item.locale), "field": "keywords", "match": "within_entry", "count": .int(within)]) }
                keywordCount += exact + within
                if local >= 2 { reported = true }
            }
            let total = occurrences.reduce(0) { sum, value in
                guard case .object(let object) = value, case .int(let count)? = object["count"] else { return sum }
                return sum + count
            }
            guard total >= 2, reported || keywordCount > 0 else { return nil }
            return ["term": .string(candidate), "occurrences": .array(occurrences)]
        }
    }
}
