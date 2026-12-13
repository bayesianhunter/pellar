import ArgumentParser
import Foundation
import PellarCore
import PellarExecution

enum StoreResearchOverrides {
    @TaskLocal static var http: StoreResearchHTTP = .live
}

struct StoreResearchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "aso",
        abstract: "Observe public store results, query Apple Ads insights and review private history.",
        subcommands: [AdsSetupCommand.self, AdsAccountsCommand.self, StoreObserveCommand.self, StorePopularityCommand.self, StoreAssessCommand.self])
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

    func assess(_ store: StoreHistory, acquisition: String? = nil) -> JSONValue {
        let command = ["pellar", "aso", "assess", "--app", appID, "--country", store.market.country, "--history", store.root.path, "--json"]
        return .array((command + (acquisition.map { ["--acquisition", $0] } ?? [])).map(JSONValue.string))
    }

    func emit(_ observation: StoreObservation, store: StoreHistory, verb: String) throws {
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
    @Option(name: .long, help: "Apple Ads genre code such as PRODUCTIVITY_UTILITIES.") var genre: String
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

struct StoreAssessCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "assess",
        abstract: "Review observed positions, watched listing changes and optional verified acquisition evidence offline.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var options: MarketOptions
    @Option(name: .long, help: "Saved reports acquisition comparison for the same app and one matching territory.") var acquisition: String?
    @Option(name: .long, help: "Save a new private assessment without replacing any file.") var output: String?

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
            metrics?["artifacts"] = ["assessmentPath": .string(source)]
            metrics?["continuations"] = AcquisitionReportCommand.continuation(appID: options.appID, path: source)
        }
        var data = try StoreAssessment.review(market: store.market, history: history, acquisition: metrics)
        data["continuations"] = ["assess": options.assess(store, acquisition: source)]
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
