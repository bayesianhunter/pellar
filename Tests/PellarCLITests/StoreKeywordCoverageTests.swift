import CryptoKit
import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing
@testable import PellarCLI

private extension JSONValue {
    subscript(_ field: String) -> JSONValue {
        guard case .object(let obj) = self, let value = obj[field] else { Issue.record("Missing \(field)"); return .null }
        return value
    }
    subscript(_ index: Int) -> JSONValue {
        guard case .array(let values) = self, values.indices.contains(index) else { Issue.record("Missing \(index)"); return .null }
        return values[index]
    }
    var items: [JSONValue] {
        guard case .array(let values) = self else { return [] }
        return values
    }
    func entry(_ field: String, _ value: String) -> JSONValue {
        items.first { $0[field] == .string(value) } ?? .null
    }
}

private func listingTransport(infos: Int = 1, name: String = "RunPal - Lift Log", subtitle: String = "Ｇｙｍ timer & coach",
                              keywords: String = "run,lift，swim, gym ,run,Timer,Dive", british: Bool = false,
                              infoState: String = #""state":"READY_FOR_DISTRIBUTION","appStoreState":"READY_FOR_SALE""#,
                              versionState: String = "READY_FOR_DISTRIBUTION", germanName: String = "Ignored") -> ScriptedTransport {
    let rows = (1...infos).map { #"{"type":"appInfos","id":"info-\#($0)","attributes":{\#(infoState)}}"# }
    return ScriptedTransport(bodies: [
        #"{"data":[\#(rows.joined(separator: ","))]}"#,
        #"{"data":[{"type":"appStoreVersions","id":"version-1","attributes":{"platform":"IOS","versionString":"2.0","appVersionState":"\#(versionState)"}}]}"#,
        #"{"data":[{"type":"appInfoLocalizations","id":"l-1","attributes":{"locale":"en-US","name":"\#(name)","subtitle":"\#(subtitle)"}},{"type":"appInfoLocalizations","id":"l-2","attributes":{"locale":"de-DE","name":"\#(germanName)"}}]}"#,
        #"{"data":[{"type":"appStoreVersionLocalizations","id":"v-1","attributes":{"locale":"en-US","keywords":"\#(keywords)","description":"Private draft"}}\#(british ? #",{"type":"appStoreVersionLocalizations","id":"v-2","attributes":{"locale":"en-GB","keywords":"RUN,walk"}}"# : "")]}"#,
    ])
}

@Suite("Keyword coverage and competition evidence")
struct StoreKeywordCoverageTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var market: [String] { ["--app", "123", "--country", "aa", "--history", root.path] }
    var listing: [String] { ["listing"] + market + ["--marketing-version", "2.0", "--locale", "en-US", "--locale", "fr-FR"] }

    private func run(_ args: [String], transport: ScriptedTransport = ScriptedTransport(bodies: []),
                     http: StoreResearchHTTP? = nil, exit: Int32 = 0) async throws -> JSONValue {
        let out = OutputLines(), err = OutputLines()
        let code = await ASCOverrides.$transport.withValue(transport) {
            await StoreResearchOverrides.$http.withValue(http ?? .init(fetch: { _ in
                Issue.record("Unexpected HTTP request"); throw URLError(.badURL)
            }, now: { Date(timeIntervalSince1970: 500) })) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: ["aso"] + args + ["--json", "--non-interactive"],
                    channels: .init(out: { out.append($0) }, err: { err.append($0) }))
            }
        }
        let envelope = try out.envelope()
        #expect(transport.requests.allSatisfy { $0.method == "GET" })
        try #require(code == exit, "\(String(describing: envelope.error))")
        return envelope.data ?? envelope.error?.details ?? .null
    }

    private func popularity(_ terms: [String], rows: [(String, Int?)], genre: String = "SPORTS", month: String? = "2024-02",
                            week: String? = nil, limit: Int = 50, at time: Double) throws {
        let query = try PopularityQuery(genre: genre, month: month, weekStart: week, terms: terms, limit: limit)
        let json = rows.map { term, score in
            #"{"countryOrRegion":"AA","genre":"\#(genre)","month":\#(month.map { "\"\($0)\"" } ?? "null"),"week":\#(week.map { "\"\($0)\"" } ?? "null"),"searchTerm":"\#(term)",\#(score.map { "\"searchPopularity1to100\":\($0)," } ?? "")"rankInGenre":3}"#
        }
        let decoded = try JSONDecoder().decode([PopularitySample.Row].self, from: Data("[\(json.joined(separator: ","))]".utf8))
        let market = try StoreMarket(appID: "123", country: "AA")
        let observation = try StoreObservation(market: market, at: Date(timeIntervalSince1970: time),
            evidence: .popularity(PopularitySample(query: query, rows: decoded, accountID: 22)))
        _ = try StoreHistory(market: market, root: root.path).save(observation)
    }

    @Test("keyword entries separate returned, unreturned, unresolved and never-queried popularity by genre and period")
    func coverage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try popularity(["lift", "run", "swim"], rows: [("run", 66)], at: 100)
        try popularity(["gym"], rows: [], month: nil, week: "2024-02-04", at: 110)
        try popularity([], rows: [("yoga", 80), ("run", 60)], limit: 2, at: 120)
        try popularity(["lift", "swim"], rows: [("lift", 40)], month: "2024-03", limit: 1, at: 130)
        try popularity(["Dive"], rows: [], at: 140)
        try popularity(["swim"], rows: [("swim", 20)], genre: "HEALTH_FITNESS", at: 150)
        let data = try await run(listing, transport: listingTransport())
        #expect(data["source"] == "app_store_connect_listing" && data["sample"]["localeSource"] == "requested")
        #expect(data["sample"]["copy"].items.count == 1)
        let coverage = data["keywordCoverage"]
        #expect(coverage["listing"]["missingLocales"] == ["fr-FR"])
        #expect(coverage["listing"]["documentedLocales"] == .null)
        let terms = coverage["keywordTerms"]
        #expect(terms.items.map { $0["term"] } == ["run", "lift", "swim", "gym", "Timer", "Dive"])
        #expect(terms.entry("term", "run")["locales"] == ["en-US"])
        #expect(terms.entry("term", "run")["status"] == "returned")
        #expect(terms.entry("term", "run")["readings"][0]["searchPopularity1to100"] == 60)
        #expect(terms.entry("term", "run")["readings"][0]["query"] == "discovery")
        #expect(terms.entry("term", "lift")["status"] == "returned")
        #expect(terms.entry("term", "swim")["status"] == "returned")
        #expect(terms.entry("term", "swim")["queries"].items.map { $0["status"] } == ["returned", "not_returned", "unresolved"])
        #expect(terms.entry("term", "swim")["queries"][0]["genre"] == "HEALTH_FITNESS")
        #expect(terms.entry("term", "Dive")["status"] == "queried_not_returned")
        #expect(terms.entry("term", "gym")["status"] == "queried_unresolved")
        #expect(terms.entry("term", "Timer")["status"] == "not_queried")
        #expect(coverage["popularNotInMetadata"] == [["term": "yoga", "bestSearchPopularity1to100": 80]])
        #expect(coverage["popularityPeriods"].items.map { $0["resolvesAbsence"] } == [true, false, true, false])
        #expect(coverage["popularTerms"].entry("term", "run")["placements"] == [["locale": "en-US", "field": "keywords", "match": "entry"]])
        #expect(coverage["popularTerms"].entry("term", "lift")["placements"][0] == ["locale": "en-US", "field": "name", "match": "contained"])
        #expect(coverage["popularTerms"].entry("term", "run")["customPageCandidateLocales"] == ["en-US"])
        #expect(coverage["popularTerms"].entry("term", "lift")["customPageCandidateLocales"] == ["en-US"])
        #expect(coverage["popularTerms"].entry("term", "yoga")["customPageCandidateLocales"] == [])
        let duplicates = coverage["duplicates"]
        #expect(duplicates.entry("term", "run")["occurrences"] == [["locale": "en-US", "field": "keywords", "match": "entry", "count": 2]])
        #expect(duplicates.entry("term", "gym")["occurrences"].items.count == 2)
        #expect(duplicates.entry("term", "swim") == .null)
        let usage = coverage["fieldUsage"][0]
        #expect(usage["keywords"]["entries"] == 7 && usage["keywords"]["documentedLimit"]["unit"] == "bytes")
        #expect(usage["subtitle"]["characters"] == 17 && usage["subtitle"]["utf8Bytes"] == 23)
        #expect(try CanonicalJSON.string(for: coverage["nextChecks"]).contains("not_queried"))

        let review = try await run(["assess"] + market)
        #expect(review["schemaVersion"] == "pellar/store-assessment/1.1.0")
        #expect(review["keywordCoverage"] == coverage)
        #expect(review["sources"].items.contains { $0["source"] == "app_store_connect_listing" })
        #expect(review["competition"]["status"] == "no_search_samples")
    }

    @Test("listing reads only an exact version and a chosen app info, and needs explicit locales outside Apple's table")
    func listingScope() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await run(Array(listing.prefix(while: { $0 != "--locale" })), exit: 64)
        let ambiguous = try await run(listing, transport: listingTransport(infos: 2), exit: 64)
        #expect(ambiguous["appInfos"].items.map { $0["role"] } == ["live", "live"])
        _ = try await run(listing, transport: ScriptedTransport(bodies: [#"{"data":[]}"#]), exit: 80)
        _ = try await run(listing + ["--locale", "en-us"], exit: 64)
        let wire = listingTransport(infos: 2)
        let chosen = try await run(listing + ["--app-info", "info-2"], transport: wire)
        #expect(wire.requests.map(\.path) == ["/v1/apps/123/appInfos", "/v1/apps/123/appStoreVersions",
                                             "/v1/appInfos/info-2/appInfoLocalizations", "/v1/appStoreVersions/version-1/appStoreVersionLocalizations"])
        #expect(wire.requests[1].query["filter[versionString]"] == "2.0" && wire.requests[1].query["filter[platform]"] == "IOS")
        #expect(chosen["sample"]["appInfo"]["id"] == "info-2" && chosen["sample"]["version"]["appVersionState"] == "READY_FOR_DISTRIBUTION")
        #expect(!(try CanonicalJSON.string(for: chosen)).contains("Private draft"))
        #expect(chosen["keywordCoverage"]["keywordStatusCounts"]["not_queried"] == 6)
        #expect(try CanonicalJSON.string(for: chosen["keywordCoverage"]["nextChecks"]).contains("Relative demand unknown"))
        let tooMany = ScriptedTransport(bodies: [
            #"{"data":[{"type":"appInfos","id":"info-1"}]}"#,
            #"{"data":[{"type":"appStoreVersions","id":"a","attributes":{"versionString":"2.0"}},{"type":"appStoreVersions","id":"b","attributes":{"versionString":"2.0"}}]}"#
        ])
        _ = try await run(listing, transport: tooMany, exit: 80)
    }

    @Test(arguments: [#""MAC_OS""#, "null"])
    func versionPlatformMustMatchBeforeReadingCopy(_ platform: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = ScriptedTransport(bodies: [
            #"{"data":[{"type":"appInfos","id":"info-1"}]}"#,
            #"{"data":[{"type":"appStoreVersions","id":"v","attributes":{"versionString":"2.0","platform":\#(platform)}}]}"#
        ])
        _ = try await run(listing + ["--platform", "IOS"], transport: wire, exit: 80)
        #expect(wire.requests.count == 2)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("locale selection ignores case and a term shared by locales is one keyword term")
    func locales() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let args = ["listing"] + market + ["--marketing-version", "2.0", "--locale", "en-us", "--locale", "en-GB"]
        let data = try await run(args, transport: listingTransport(british: true))
        #expect(data["sample"]["copy"].items.map { $0["locale"] } == ["en-GB", "en-us"])
        let terms = data["keywordCoverage"]["keywordTerms"]
        #expect(terms.items.count == 7)
        #expect(terms[0]["term"] == "RUN" && terms[0]["locales"] == ["en-GB", "en-us"])
        #expect(data["keywordCoverage"]["listing"]["missingLocales"] == [])
        #expect(data["keywordCoverage"]["listing"]["missingAppInfoLocales"] == ["en-GB"])
        #expect(data["keywordCoverage"]["listing"]["missingVersionLocales"] == [])
    }

    @Test func exactQueryMayMatchAnySpellingInTheListing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let args = ["listing"] + market + ["--marketing-version", "2.0", "--locale", "en-US", "--locale", "en-GB"]
        let wire = listingTransport(keywords: "run,ｗａｌｋ", british: true)
        try popularity(["Run"], rows: [], at: 100)
        let initial = try await run(args, transport: wire)
        let terms = initial["keywordCoverage"]["keywordTerms"]
        #expect(terms[0]["term"] == "RUN" && terms[0]["status"] == "not_queried")
        try popularity(["run"], rows: [], at: 200)
        let early = try await run(["assess"] + market)
        #expect(early["keywordCoverage"]["keywordTerms"][0]["status"] == "queried_unresolved")
        try popularity([], rows: [("lift", 50)], at: 300)
        try popularity(["run", "ｗａｌｋ"], rows: [], at: 400)
        let published = try await run(["assess"] + market)
        let coverage = published["keywordCoverage"]
        #expect(coverage["keywordStatusCounts"] == ["queried_not_returned": 2])
        #expect(coverage["keywordTerms"][0]["locales"] == ["en-GB", "en-US"])
        #expect(coverage["keywordTerms"][0]["queries"][0]["status"] == "not_returned")
        try popularity(["Run"], rows: [("Run", 55)], at: 600)
        let returned = try await run(["assess"] + market)
        #expect(returned["keywordCoverage"]["keywordTerms"][0]["status"] == "returned")
    }

    /// A query that ran before Apple published the period says nothing about absence.
    @Test("an empty term query resolves absence only after the period has returned rows")
    func publicationOrder() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try popularity(["gym"], rows: [], at: 100)
        try popularity([], rows: [("yoga", 80)], limit: 5, at: 200)
        let early = try await run(listing, transport: listingTransport())
        #expect(early["keywordCoverage"]["keywordTerms"].entry("term", "gym")["status"] == "queried_unresolved")
        #expect(early["keywordCoverage"]["popularityPeriods"][0]["resolvesAbsence"] == false)
        try popularity(["gym"], rows: [], at: 300)
        let review = try await run(["assess"] + market)
        #expect(review["keywordCoverage"]["keywordTerms"].entry("term", "gym")["status"] == "queried_not_returned")
        #expect(review["keywordCoverage"]["popularityPeriods"][0]["resolvesAbsence"] == true)
    }

    @Test("a listing is checked against live states, including the deprecated app info state")
    func stateMismatch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        func flagged(_ data: JSONValue) throws -> Bool {
            try CanonicalJSON.string(for: data["keywordCoverage"]["nextChecks"]).contains("states differ")
        }
        let legacy = try await run(listing, transport: listingTransport(infoState: #""appStoreState":"READY_FOR_SALE""#))
        #expect(try !flagged(legacy))
        let draft = try await run(listing, transport: listingTransport(versionState: "PREPARE_FOR_SUBMISSION"))
        #expect(try flagged(draft))
    }

    @Test("no selected localization infers no uncovered terms, and names shared across locales are not duplicates")
    func copyEdges() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try popularity([], rows: [("run", 66), ("yoga", 50)], at: 100)
        let none = try await run(["listing"] + market + ["--marketing-version", "2.0", "--locale", "fr-FR"], transport: listingTransport())
        #expect(none["keywordCoverage"]["status"] == "no_copy")
        #expect(none["keywordCoverage"]["popularNotInMetadata"] == [])
        let args = ["listing"] + market + ["--marketing-version", "2.0", "--locale", "en-US", "--locale", "de-DE"]
        let shared = try await run(args, transport: listingTransport(germanName: "RunPal Deutsch"))
        let duplicates = shared["keywordCoverage"]["duplicates"]
        #expect(duplicates.entry("term", "RunPal") == .null)
        #expect(duplicates.entry("term", "lift")["occurrences"].items.map { $0["match"] } == ["contained", "entry"])

        // A rank without a score is never score 0, and sorts after scored terms.
        try popularity([], rows: [("walk", nil)], at: 110)
        let ranked = try await run(listing, transport: listingTransport())
        #expect(ranked["keywordCoverage"]["popularNotInMetadata"] == [
            ["term": "yoga", "bestSearchPopularity1to100": 50], ["term": "walk", "bestSearchPopularity1to100": .null]])

        // A selected row with no text proves nothing about absence.
        let empty = ScriptedTransport(bodies: [
            #"{"data":[{"type":"appInfos","id":"info-1","attributes":{"state":"READY_FOR_DISTRIBUTION"}}]}"#,
            #"{"data":[{"type":"appStoreVersions","id":"version-1","attributes":{"platform":"IOS","versionString":"2.0","appVersionState":"READY_FOR_DISTRIBUTION"}}]}"#,
            #"{"data":[{"type":"appInfoLocalizations","id":"l-1","attributes":{"locale":"en-US"}}]}"#,
            #"{"data":[{"type":"appStoreVersionLocalizations","id":"v-1","attributes":{"locale":"en-US"}}]}"#,
        ])
        let blank = try await run(["listing"] + market + ["--marketing-version", "2.0", "--locale", "en-US"], transport: empty)
        #expect(blank["keywordCoverage"]["status"] == "no_copy")
        #expect(blank["keywordCoverage"]["popularNotInMetadata"] == [])
        #expect(blank["keywordCoverage"]["listing"]["localesWithoutText"] == ["en-US"])
    }

    @Test("an unreadable history fails before the listing capture is saved")
    func unreadableHistoryFailsFirst() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try popularity(["run"], rows: [("run", 66)], at: 100)
        let folder = try #require(try FileManager.default.subpathsOfDirectory(atPath: root.path).first { $0.hasSuffix(".json") })
        let directory = root.appendingPathComponent(folder).deletingLastPathComponent()
        try SecureLocalFile.writePrivate(Data("{}".utf8), to: directory.appendingPathComponent("bad.json").path)
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).count
        _ = try await run(listing, transport: listingTransport(), exit: 81)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == before)
    }

    @Test func unlistableHistoryCannotBeTreatedAsEmpty() async throws {
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        try popularity(["run"], rows: [("run", 66)], at: 100)
        let path = root.appendingPathComponent("123/AA").path
        let before = try files.contentsOfDirectory(atPath: path)
        try files.setAttributes([.posixPermissions: 0o300], ofItemAtPath: path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
        guard !files.isReadableFile(atPath: path) else { return }
        _ = try await run(listing, transport: listingTransport(), exit: 78)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        #expect(try files.contentsOfDirectory(atPath: path) == before)
    }

    @Test("only whole keyword entries are custom page candidates")
    func customPageCandidates() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try popularity([], rows: [("drills", 50), ("swim drills", 40)], at: 100)
        let coverage = try await run(listing, transport: listingTransport(keywords: "swim drills,run"))["keywordCoverage"]
        #expect(coverage["popularTerms"].entry("term", "drills")["placements"] == [["locale": "en-US", "field": "keywords", "match": "within_entry"]])
        #expect(coverage["popularTerms"].entry("term", "drills")["customPageCandidateLocales"] == [])
        #expect(coverage["popularTerms"].entry("term", "swim drills")["customPageCandidateLocales"] == ["en-US"])
    }

    @Test("a phrase whose words are spread over name, subtitle and keywords is placed, not missing")
    func phraseAcrossFields() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try popularity([], rows: [("lift log", 90), ("swim coach", 70), ("lift", 40)], at: 100)
        let data = try await run(listing, transport: listingTransport())
        let coverage = data["keywordCoverage"]
        #expect(coverage["popularTerms"].entry("term", "lift log")["placements"] == [
            ["locale": "en-US", "field": "name", "match": "contained"]])
        #expect(coverage["popularTerms"].entry("term", "swim coach")["placements"] == [
            ["locale": "en-US", "field": "across_fields", "match": "all_words"]])
        #expect(coverage["popularNotInMetadata"] == [])
        try popularity([], rows: [("yoga coach", 60)], at: 110)
        let partial = try await run(listing, transport: listingTransport())
        #expect(partial["keywordCoverage"]["popularNotInMetadata"] == [["term": "yoga coach", "bestSearchPopularity1to100": 60]])
    }

    @Test("only an exact filter proves an entry was queried")
    func filterSpelling() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try popularity(["dive", "i", "run"], rows: [("run", 60)], at: 100)
        let data = try await run(listing, transport: listingTransport(keywords: "Dive,İ,RUN"))
        let entries = data["keywordCoverage"]["keywordTerms"]
        #expect(entries.entry("term", "Dive")["status"] == "not_queried")
        #expect(entries.entry("term", "İ")["status"] == "not_queried")
        #expect(entries.entry("term", "RUN")["status"] == "returned")
    }

    @Test("word boundaries apply to spaced scripts but not to Han, kana or Hangul text")
    func matching() {
        func found(_ text: String, _ term: String) -> Bool {
            StoreKeywordCoverage.contains(StoreKeywordCoverage.fold(text), StoreKeywordCoverage.fold(term))
        }
        #expect(found("Sample! - 力量与计划", "力量") && found("Apple Watch 计时", "watch"))
        #expect(found("ＲＵＮ club", "run") && found("トレーニング記録", "記録"))
        #expect(found("사진편집기", "사진") && found("사진을 편집", "사진"))
        #expect(found("İstanbul", "istanbul") && found("I\u{307}zmir", "izmir"))
        #expect(!found("résumé", "resume"))
        #expect(!found("Smart Notes", "art") && !found("RunPal", "run") && !found("Daily Planner", "ai"))
    }

    @Test("Apple's storefront table maps every documented language to an App Store Connect locale")
    func storefronts() throws {
        #expect(StorefrontLanguages.languages(country: "cn")?.map(\.locale) == ["zh-Hans", "en-GB"])
        #expect(StorefrontLanguages.languages(country: "JP")?.map(\.locale) == ["ja", "en-US"])
        #expect(StorefrontLanguages.languages(country: "US")?.map(\.locale).contains("es-MX") == true)
        #expect(StorefrontLanguages.languages(country: "AA") == nil)
        #expect(StorefrontLanguages.storefronts.count == 175)
        for (country, row) in StorefrontLanguages.storefronts {
            let expected = row.alpha3 == "XKS" ? "XK" : Locale(identifier: "und_" + row.alpha3).region?.identifier
            #expect(expected == country, "\(row.alpha3)")
            #expect(StorefrontLanguages.languages(country: country)?.count == row.languages.count, "\(country)")
        }
    }

    @Test("competition lists top result facts and overlap without subtitles or scores")
    func competition() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let http = StoreResearchHTTP(fetch: { request in
            let url = try #require(request.url)
            if url.path == "/lookup" {
                return ASCResponse(statusCode: 200, body: Data(#"{"resultCount":1,"results":[{"trackId":123,"trackName":"Mine"}]}"#.utf8))
            }
            let term = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "term" }?.value
            let apps = term == "lift"
                ? #"{"trackId":7,"trackName":"Big LIFT","sellerName":"Seven","userRatingCount":12,"averageUserRating":4.5},{"trackId":123,"trackName":"Mine"}"#
                : #"{"trackId":8,"trackName":"Other"},{"trackId":7,"trackName":"Big LIFT","sellerName":"Seven"}"#
            return ASCResponse(statusCode: 200, body: Data(#"{"resultCount":2,"results":[\#(apps)]}"#.utf8))
        }, now: { Date(timeIntervalSince1970: 100) })
        _ = try await run(["observe"] + market + ["--term", "lift", "--term", "run", "--limit", "5"], http: http)
        let data = try await run(["competition"] + market + ["--top", "1"])
        #expect(data["status"] == "observed" && data["sampledTerms"] == 2)
        let lift = data["terms"].entry("term", "lift")
        #expect(lift["returned"] == 2 && lift["shown"] == 1 && lift["limit"] == 5 && lift["targetPosition"] == 2)
        #expect(lift["targetStatus"] == "returned_beyond_top")
        #expect(data["terms"].entry("term", "run")["targetStatus"] == "not_returned")
        #expect(lift["results"][0]["nameContainsTerm"] == true && lift["results"][0]["subtitleContainsTerm"] == .null)
        #expect(lift["results"][0]["ratingCount"] == 12 && lift["results"][0]["seller"] == "Seven")
        #expect(data["terms"].entry("term", "run")["results"][0]["ratingCount"] == .null)
        #expect(data["overlap"].items.isEmpty)
        var previous = data
        for _ in 0..<2 {
            let command = previous["continuations"]["assess"].items.compactMap { value -> String? in
                guard case .string(let argument) = value else { return nil }
                return argument
            }
            try #require(command.starts(with: ["pellar", "aso", "assess"]) && command.last == "--json")
            previous = try await run(Array(command.dropFirst(2).dropLast()))
            #expect(previous["competition"]["top"] == 1)
            #expect(previous["competition"]["terms"] == data["terms"])
        }
        let wider = try await run(["competition"] + market + ["--top", "2"])
        #expect(wider["terms"].entry("term", "lift")["targetStatus"] == "shown")
        #expect(wider["overlap"][0]["appID"] == "7" && wider["overlap"][0]["termCount"] == 2)
        #expect(wider["overlap"].items.contains { $0["appID"] == "123" && $0["target"] == true })
        _ = try await run(["competition"] + market + ["--top", "0"], exit: 64)
        let review = try await run(["assess"] + market + ["--top", "2"])
        #expect(review["competition"] == wider.removing(["market", "continuations"]))
        #expect(review["keywordCoverage"]["status"] == "no_listing")
    }

    @Test("overlap names an app as its most recent capture does, whatever the term order")
    func overlapUsesNewestCapture() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        func http(name: String, at time: Double) -> StoreResearchHTTP {
            StoreResearchHTTP(fetch: { request in
                if request.url?.path == "/lookup" {
                    return ASCResponse(statusCode: 200, body: Data(#"{"resultCount":1,"results":[{"trackId":123,"trackName":"Mine"}]}"#.utf8))
                }
                return ASCResponse(statusCode: 200, body: Data(#"{"resultCount":1,"results":[{"trackId":7,"trackName":"\#(name)","sellerName":"\#(name) Inc"}]}"#.utf8))
            }, now: { Date(timeIntervalSince1970: time) })
        }
        _ = try await run(["observe"] + market + ["--term", "z"], http: http(name: "Old", at: 100))
        _ = try await run(["observe"] + market + ["--term", "a"], http: http(name: "New", at: 200))
        let data = try await run(["competition"] + market + ["--top", "1"])
        let app = data["overlap"].entry("appID", "7")
        #expect(app["name"] == "New" && app["seller"] == "New Inc")
        #expect(data["terms"].entry("term", "z")["results"][0]["name"] == "Old")
    }

    @Test("flat and supported wrapped observations coexist without accepting mixed evidence")
    func formats() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try popularity(["run"], rows: [("run", 66)], at: 100)
        let data = try await run(listing, transport: listingTransport())
        guard case .string(let path) = data["artifacts"]["observationPath"] else { Issue.record("missing path"); return }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        let saved = try CanonicalJSON.value(from: Data(contentsOf: URL(fileURLWithPath: path)))
        #expect(saved["schemaVersion"] == "pellar/store-observation/1.1.0")
        #expect(saved["evidence"]["listing"] == data["sample"])
        let other = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first { !path.hasSuffix($0) })
        let popular = try CanonicalJSON.value(from: Data(contentsOf: directory.appendingPathComponent(other)))
        #expect(popular["evidence"]["popularity"]["rows"][0]["searchTerm"] == "run")

        func write(_ value: JSONValue) throws -> URL {
            let bytes = try CanonicalJSON.data(for: value)
            let url = directory.appendingPathComponent(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() + ".json")
            try SecureLocalFile.writePrivate(bytes, to: url.path)
            return url
        }
        func nested(_ value: JSONValue, kind: String, version: String) -> JSONValue {
            guard case .object(var object) = value else { return value }
            object["schemaVersion"] = .string(version)
            object["evidence"] = [kind: ["_0": value["evidence"][kind]]]
            return .object(object)
        }
        let legacy = try write(nested(popular, kind: "popularity", version: "pellar/store-observation/1.0.0"))
        let review = try await run(["assess"] + market)
        #expect(review["sources"].items.count == 3)
        try FileManager.default.removeItem(at: legacy)

        let wrapped = nested(saved, kind: "listing", version: "pellar/store-observation/1.1.0")
        let oldListing = try write(wrapped)
        let bytes = try Data(contentsOf: oldListing)
        let combined = try await run(["assess"] + market)
        #expect(combined["sources"].items.count == 3)
        try FileManager.default.removeItem(atPath: path)
        let wrappedOnly = try await run(["assess"] + market)
        #expect(wrappedOnly["keywordCoverage"]["keywordTerms"] == data["keywordCoverage"]["keywordTerms"])
        #expect(try Data(contentsOf: oldListing) == bytes)
        try FileManager.default.removeItem(at: oldListing)

        guard case .object(var flat) = saved, case .object(var mixed) = popular,
              case .object(var sample) = popular["evidence"]["popularity"] else { return }
        flat["schemaVersion"] = "pellar/store-observation/1.0.0"
        // A flat sample that also carries `_0`, and a known kind beside an unknown one.
        sample["_0"] = .object(sample)
        mixed["evidence"] = ["popularity": .object(sample)]
        var sibling = mixed
        var both = flat
        guard case .object(var listingSample) = saved["evidence"]["listing"] else { return }
        listingSample["_0"] = saved["evidence"]["listing"]
        both["schemaVersion"] = "pellar/store-observation/1.1.0"
        both["evidence"] = ["listing": .object(listingSample)]
        var incomplete = both
        incomplete["evidence"] = ["listing": ["_0": saved["evidence"]["listing"].removing(["version"])]]
        sibling["evidence"] = ["popularity": popular["evidence"]["popularity"], "ranking": [:]]
        for value in [nested(saved, kind: "listing", version: "pellar/store-observation/1.0.0"),
                      nested(popular, kind: "popularity", version: "pellar/store-observation/1.1.0"), .object(flat),
                      .object(mixed), .object(sibling), .object(both), .object(incomplete)] {
            let file = try write(value)
            _ = try await run(["assess"] + market, exit: 81)
            try FileManager.default.removeItem(at: file)
        }
        _ = try await run(["assess"] + market)
    }
}

private extension JSONValue {
    func removing(_ keys: [String]) -> JSONValue {
        guard case .object(var object) = self else { return self }
        for key in keys { object.removeValue(forKey: key) }
        return .object(object)
    }
}
