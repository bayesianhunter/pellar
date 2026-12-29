import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

enum StoreResearchOverrides {
    @TaskLocal static var http: StoreResearchHTTP = .live
    @TaskLocal static var adsJournalFiles: (any ReleaseJournalFileSystem)?
}

struct StoreResearchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "aso",
        abstract: "Observe public store results, query Apple Ads insights and review private history.",
        subcommands: [AdsSetupCommand.self, AdsAccountsCommand.self, StoreObserveCommand.self, StorePopularityCommand.self,
                      StoreListingCommand.self, StoreCompetitionCommand.self, StoreAssessCommand.self])
    @OptionGroup var global: GlobalOptions
}

struct AdsCredentials: ParsableArguments {
    @Option(name: .long, help: "Apple Ads profile selected from profiles list. Required if more than one is configured.") var profile: String?
    @Option(name: .long, help: "Read an existing legacy Ads directory directly instead of a profile.") var adsDirectory: String?

    func connect() async throws -> AdsInsights {
        if let adsDirectory {
            guard profile == nil else { throw OpsError(code: .usageError, message: "Choose --profile or --ads-directory.") }
            return try await AdsInsights.connect(directory: adsDirectory, http: StoreResearchOverrides.http)
        }
        let local = try LocalConfiguration.loadIfPresent()?.configuration ?? .empty
        let name = try local.adsName(profile)
        guard let saved = local.adsProfiles[name] else {
            throw LocalConfiguration.invalid("No matching Apple Ads profile. Start with pellar init --goal apple-ads.")
        }
        return try await AdsInsights.connect(profile: saved, http: StoreResearchOverrides.http)
    }
}

struct AdsAccountsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "accounts",
        abstract: "List accessible Apple Ads account IDs and roles using the dedicated OAuth identity.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var ads: AdsCredentials

    func run() async throws {
        let rows = try await ads.connect().accounts()
        ASCCommandSupport.emit(subcommand: "aso accounts", data: [
            "status": rows.isEmpty ? "no_accounts" : (rows.count == 1 ? "single_account" : "multiple_accounts"),
            "accounts": .array(try rows.map { .object(try CanonicalJSON.object(from: $0)) })
        ], human: rows.isEmpty ? ["No accessible ad accounts."] : rows.map {
            "\($0.adAccount.id)  \($0.adAccount.name ?? "-")  \($0.roles.joined(separator: ", "))"
        })
    }
}

struct MarketOptions: ParsableArguments {
    @Option(name: .customLong("app"), help: "Numeric app ID for the private history.") var appID: String
    @Option(name: .long, help: "Two-letter App Store country code.") var country: String
    @Option(name: .long, help: "Private directory for observations grouped by app and country.") var history: String

    func store() throws -> StoreHistory {
        try StoreHistory(market: StoreMarket(appID: appID, country: country), root: history)
    }

    func assess(_ store: StoreHistory, acquisition: String? = nil, top: Int? = nil) -> JSONValue {
        var command = ["pellar", "aso", "assess", "--app", appID, "--country", store.market.country, "--history", store.root.path]
        if let acquisition { command += ["--acquisition", acquisition] }
        if let top { command += ["--top", String(top)] }
        return .array((command + ["--json"]).map(JSONValue.string))
    }

    func emit(_ observation: StoreObservation, store: StoreHistory, verb: String) throws {
        // A listing is reviewed against the whole history, so an unreadable history fails before the capture is saved.
        var prior: [(path: String, observation: StoreObservation)] = []
        if case .listing = observation.evidence { prior = try store.loadIfPresent() }
        let path = try store.save(observation)
        var data: [String: JSONValue] = [
            "capturedAt": .string(observation.capturedAt), "market": .object(try CanonicalJSON.object(from: observation.market))
        ]
        data["artifacts"] = ["observationPath": .string(path)]
        data["continuations"] = ["assess": assess(store)]
        var lines = [path]
        switch observation.evidence {
        case .search(let sample):
            let positions = sample.results.mapValues { apps in
                apps.firstIndex { String($0.trackId) == appID }.map { JSONValue.int($0 + 1) } ?? .null
            }
            data["sample"] = .object(try CanonicalJSON.object(from: sample))
            data["observedPositions"] = .object(positions)
            data["source"] = "itunes_search"
            data["status"] = sample.results.values.allSatisfy(\.isEmpty) ? "empty" : "observed"
            lines.append("Search API positions only. A missing app has no observed position.")
            for term in positions.keys.sorted() {
                if case .int(let n) = positions[term] { lines.append("\(term)  \(n)") }
                else { lines.append("\(term)  not observed") }
            }
        case .popularity(let sample):
            data["source"] = "apple_ads_search_term_popularity"
            data["status"] = sample.rows.isEmpty ? "empty" : "observed"
            data["sample"] = .object(try sample.summary())
            lines.append("Apple Ads relative popularity  \(sample.rows.count) rows. Missing terms have unknown demand.")
        case .listing(let sample):
            data["source"] = "app_store_connect_listing"
            data["status"] = "observed"
            data["sample"] = .object(try CanonicalJSON.object(from: sample))
            let history = (prior.filter { $0.path != path } + [(path, observation)]).sorted { $0.observation.capturedAt < $1.observation.capturedAt }
            let coverage = try StoreKeywordCoverage.review(market: store.market, history: history)
            data["keywordCoverage"] = coverage
            lines.append("\(sample.version.versionString)  \(sample.copy.map(\.locale).joined(separator: ", "))  \(sample.localeSource)")
            if case .object(let object) = coverage, case .array(let missing)? = object["popularNotInMetadata"] {
                lines.append("Popular terms outside name, subtitle and keywords: \(missing.count)")
            }
            if case .object(let object) = coverage, case .object(let counts)? = object["keywordStatusCounts"] {
                for key in counts.keys.sorted() {
                    if case .int(let count) = counts[key] { lines.append("Keyword entries \(key): \(count)") }
                }
            }
        }
        ASCCommandSupport.emit(subcommand: "aso \(verb)", data: data, human: lines)
    }
}

struct StoreObserveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "observe",
        abstract: "Capture public Search API result order and listing evidence for watched apps.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var options: MarketOptions
    @Option(name: .long, help: "Public search term. Repeat for up to five terms.") var term: [String]
    @Option(name: .long, help: "Additional public app ID to track even outside the search results. Repeat up to 20 times.") var competitor: [String] = []
    @Option(name: .long, help: "Search result sample size per term, from 1 to 200.") var limit: Int = 50

    func run() async throws {
        let store = try options.store()
        let observation = try await StoreResearchOverrides.http.observe(market: store.market, terms: term,
            competitors: competitor, limit: limit)
        try options.emit(observation, store: store, verb: "observe")
    }
}

struct StorePopularityCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "popularity",
        abstract: "Read one bounded Apple Ads search term popularity sample. No campaign changes.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var options: MarketOptions
    @OptionGroup var ads: AdsCredentials
    @Option(name: .long, help: "Exact numeric Apple Ads ad account ID from aso accounts.") var adAccount: Int
    @Option(name: .long, help: ArgumentHelp("Apple Ads genre code.", discussion: "One of " + PopularityQuery.genres.joined(separator: ", ") + ".")) var genre: String
    @Option(name: .long, help: "One UTC month (YYYY-MM), instead of a week.") var month: String?
    @Option(name: .long, help: "One Sunday UTC (YYYY-MM-DD) for a Sunday–Saturday week.") var weekStart: String?
    @Option(name: .long, help: "Exact term filter. Repeat up to 50 times or omit to discover popular terms.") var term: [String] = []
    @Option(name: .long, help: "Maximum popularity rows to sample, from 1 to 200.") var limit: Int = 50

    func run() async throws {
        let store = try options.store()
        guard adAccount > 0 else { throw OpsError(code: .usageError, message: "Choose a positive ad account ID.") }
        let query = try PopularityQuery(genre: genre, month: month, weekStart: weekStart, terms: term, limit: limit)
        let observation = try await ads.connect().popularity(market: store.market, accountID: adAccount, query: query)
        try options.emit(observation, store: store, verb: "popularity")
    }
}

struct StoreListingCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "listing",
        abstract: "Save one version's name, subtitle and keywords for the storefront's locales and compare them with saved popularity. Read-only.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var credentials: ASCCredentialOptions
    @OptionGroup var options: MarketOptions
    @Option(name: .customLong("marketing-version"), help: "Exact marketing version whose keywords to read: the live version string from aso observe's lookup, or the version being prepared.") var marketingVersion: String
    @Option(name: .customLong("platform"), help: "App Store version platform.") var platform: ListingPlatformOption = .iOS
    @Option(name: .customLong("app-info"), help: "Exact app info ID for name and subtitle. Required when the app has several app infos.") var appInfo: String?
    @Option(name: .long, help: "App Store Connect locale to read instead of Apple's documented storefront languages. Repeat up to 50 times.") var locale: [String] = []

    func run() async throws {
        let store = try options.store()
        let locales: [String]
        let source: String
        if locale.isEmpty {
            guard let documented = StorefrontLanguages.languages(country: store.market.country) else {
                throw OpsError(code: .usageError, message: "Apple's storefront table has no languages for this country. Pass each intended --locale explicitly.")
            }
            locales = try ListingSample.locales(documented.map(\.locale))
            source = "apple_storefront_languages"
        } else {
            locales = try ListingSample.locales(locale)
            source = "requested"
        }
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let infos = try await client.listAppInfos(appID: options.appID)
        func role(_ info: ASCAppInfoResource) -> String { AppStoreReleaseAdapter.appInfoRole(info) }
        let candidates = infos.map { info -> JSONValue in
            ["id": .string(info.id), "state": info.attributes?.state.map(JSONValue.string) ?? .null,
             "appStoreState": info.attributes?.appStoreState.map(JSONValue.string) ?? .null, "role": .string(role(info))]
        }
        let info: ASCAppInfoResource
        if let appInfo {
            guard let match = infos.first(where: { $0.id == appInfo }) else {
                throw OpsError(code: .usageError, message: "Choose an app info ID returned for this app.", details: ["appInfos": .array(candidates)])
            }
            info = match
        } else {
            guard let only = infos.first else {
                throw OpsError(code: .remoteStateError, message: "App Store Connect returned no app info for this app.")
            }
            guard infos.count == 1 else {
                throw OpsError(code: .usageError,
                    message: "This app has several app infos: the live listing and one for a version in preparation or review. Choose with --app-info; role live is what customers see.",
                    details: ["appInfos": .array(candidates)])
            }
            info = only
        }
        let versions = try await client.listAppStoreVersions(appID: options.appID, marketingVersion: marketingVersion, platform: platform.rawValue)
        guard versions.count == 1, let version = versions.first, version.attributes?.versionString == marketingVersion,
              let observedPlatform = version.attributes?.platform, observedPlatform == platform.rawValue else {
            throw OpsError(code: .remoteStateError, message: "Expected exactly one App Store version for this marketing version and platform.",
                           details: ["matches": .int(versions.count)])
        }
        func requested(_ code: String) -> String? { locales.first { $0.lowercased() == code.lowercased() } }
        var names: [String: ASCAppInfoLocalizationResource.Attributes] = [:]
        for row in try await client.listAppInfoLocalizations(appInfoID: info.id) {
            if let attributes = row.attributes, let code = attributes.locale.flatMap(requested) { names[code] = attributes }
        }
        var keywords: [String: String?] = [:]
        for row in try await client.listAppStoreVersionLocalizations(versionID: version.id) {
            if let code = row.attributes?.locale.flatMap(requested) { keywords[code] = row.attributes?.keywords }
        }
        let copy = locales.filter { names[$0] != nil || keywords[$0] != nil }.map { code in
            ListingSample.Copy(locale: code, name: names[code]?.name, subtitle: names[code]?.subtitle, keywords: keywords[code] ?? nil)
        }
        let sample = ListingSample(localeSource: source, locales: locales,
            appInfo: .init(id: info.id, state: info.attributes?.state, appStoreState: info.attributes?.appStoreState),
            version: .init(id: version.id, versionString: marketingVersion, platform: observedPlatform,
                           appVersionState: version.attributes?.appVersionState, appStoreState: version.attributes?.appStoreState),
            copy: copy, appInfoLocales: Array(names.keys), versionLocales: Array(keywords.keys))
        let observation = try StoreObservation(market: store.market, at: StoreResearchOverrides.http.now(), evidence: .listing(sample))
        try options.emit(observation, store: store, verb: "listing")
    }
}

struct StoreCompetitionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "competition",
        abstract: "List verifiable facts about the top saved Search API results per term and their overlap offline. No difficulty score.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var options: MarketOptions
    @Option(name: .long, help: "Search results per term to list, from 1 to 200.") var top: Int = 10

    func run() throws {
        let store = try options.store()
        var data: [String: JSONValue] = ["market": .object(try CanonicalJSON.object(from: store.market))]
        guard case .object(let review) = try StoreCompetition.review(market: store.market, history: try store.load(), top: top) else { return }
        data.merge(review) { $1 }
        data["continuations"] = ["assess": options.assess(store, top: top)]
        var lines = ["\(store.market.country)  top \(top) public Search API results per term"]
        if case .array(let terms)? = review["terms"] {
            for case .object(let term) in terms {
                guard case .string(let name) = term["term"], case .int(let returned) = term["returned"] else { continue }
                lines.append("\(name)  returned \(returned)")
            }
        }
        lines.append("Use --json for listings, overlap and limitations.")
        ASCCommandSupport.emit(subcommand: "aso competition", data: data, human: lines)
    }
}

struct StoreAssessCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "assess",
        abstract: "Review observed positions, watched listing changes and optional verified acquisition evidence offline.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var options: MarketOptions
    @Option(name: .long, help: "Saved reports acquisition comparison for the same app and one matching territory.") var acquisition: String?
    @Option(name: .long, help: "Save a new private assessment without replacing any file.") var output: String?
    @Option(name: .long, help: "Search results per term to list as competition evidence, from 1 to 200.") var top: Int = 10

    func run() throws {
        let store = try options.store()
        let history = try store.load()
        let source = acquisition.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        var metrics: [String: JSONValue]?
        if let source {
            let (scope, pins, requests) = try AcquisitionReportCommand.restored(appID: options.appID, resume: source)
            guard scope.territories == [store.market.country] else {
                throw OpsError(code: .usageError, message: "Choose an acquisition comparison scoped to exactly this country.")
            }
            metrics = try AcquisitionReportCommand.recompute(scope: scope, paths: [], pinned: pins, requests: requests)
            metrics?["artifacts"] = ["comparisonPath": .string(source)]
            metrics?["continuations"] = AcquisitionReportCommand.continuation(appID: options.appID, path: source)
        }
        var data = try StoreAssessment.review(market: store.market, history: history, acquisition: metrics, top: top)
        data["continuations"] = ["assess": options.assess(store, acquisition: source, top: top)]
        if let output {
            let destination = URL(fileURLWithPath: output).standardizedFileURL
            try store.checkAssessmentDestination(destination)
            let path = destination.path
            data["artifacts"] = ["assessmentPath": .string(path)]
            let bytes = try CanonicalJSON.data(for: data)
            guard (try? SecureLocalFile.publishPrivate(bytes, at: path, replacingExisting: false)) == true else {
                throw OpsError(code: .configurationError, message: "Choose a new assessment file in a writable private directory.")
            }
        }
        var lines = ["\(store.market.country)  \(history.count) observations  public Search API positions"]
        if case .array(let series) = data["visibility"] {
            for case .object(let item) in series {
                guard case .string(let term) = item["term"] else { continue }
                if case .int(let rank) = item["latestPosition"] { lines.append("\(term)  \(rank)") }
                else { lines.append("\(term)  not observed") }
            }
        }
        lines.append("Use --json for market evidence, limitations and next checks.")
        ASCCommandSupport.emit(subcommand: "aso assess", data: data, human: lines)
    }
}
