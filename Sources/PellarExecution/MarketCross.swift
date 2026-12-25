import Foundation
import PellarCore

extension MarketDiscovery {
    static let batch = 100

    /// Samples each storefront's charts, then looks every charted app up by ID in all of them.
    /// Every storefront keeps its own ordinary market snapshot in `directory`.
    package static func cross(countries: [String], genres: [String], charts kinds: [String], top: Int, directory: String,
                              reuse: String?, http: StoreResearchHTTP) async throws -> [String: JSONValue] {
        let recipe: [String: JSONValue] = [
            "kind": "cross", "countries": .array(countries.map(JSONValue.string)), "genres": .array(genres.map(JSONValue.string)),
            "charts": .array(kinds.map(JSONValue.string)), "top": .int(top)
        ]
        func file(_ directory: String, _ country: String) -> String {
            URL(fileURLWithPath: directory).appendingPathComponent(country + ".json").path
        }
        // A stopped run can lack files for storefronts it never reached.
        let earlier = reuse.map { folder in countries.map { file(folder, $0) }.filter(FileManager.default.fileExists) } ?? []
        guard reuse == nil || !earlier.isEmpty else {
            throw OpsError(code: .usageError, message: "Reuse needs the output directory of an earlier market cross run.")
        }
        let pace = MarketPace()
        let runs = try countries.map { country in
            let prior = reuse.map { file($0, country) }.flatMap { earlier.contains($0) ? $0 : nil }
            return try Self(country: country, output: file(directory, country), reuse: prior, recipe: recipe, http: http, pace: pace)
        }
        var charted = Set<Int>()
        for run in runs {
            for genre in genres {
                for id in Self.charts[genre] ?? [] {
                    for kind in kinds {
                        let request = MarketRecord(source: chartKinds[kind]?.source ?? kind, capturedAt: "",
                                                   url: chartURL(run.country, id, kind), genre: genre, id: id)
                        charted.formUnion(await run.capture(request)?.chart?.prefix(top).map(\.id) ?? [])
                    }
                }
            }
        }
        for run in runs { try await run.match(charted.sorted()) }
        for run in runs { try await run.localize() }
        let saved = try runs.map { try $0.save() }
        let states = Set(saved.compactMap { $0["status"]?.adsString })
        let paths = saved.compactMap { $0["snapshot"] }
        return [
            "status": states == ["captured"] ? "captured" : (states == ["empty"] ? "empty" : "partial"),
            "products": .int(charted.count),
            "markets": .array(saved.map { .object($0.filter { $0.key != "next" }) }),
            // Leads leave games out unless asked, which would empty a games-only sample.
            "next": .array(["pellar", "market", countries.count == 1 ? "leads" : "gaps"] + paths.flatMap { ["--snapshot", $0] }
                           + (countries.count == 1 && genres == ["GAMES"] ? ["--genre", "GAMES"] : []) + ["--json"])
        ]
    }

    /// Where Apple shows English, ask for the local store text as well. Without it a translated page looks untranslated.
    private func localize() async throws {
        guard let language = StoreLanguages(country).request else { return }
        let returned = Set(snapshot.records.filter { $0.source == "match" }.flatMap { $0.apps?.map(\.trackId) ?? [] })
        let kept = prior?.records.filter { $0.source == "localMatch" && $0.language == language && Set($0.ids ?? []).isSubset(of: returned) } ?? []
        snapshot.records += kept
        pending.removeAll { $0.source == "localMatch" }
        try await lookUp(returned.subtracting(kept.flatMap { $0.ids ?? [] }).sorted(), .init(source: "localMatch", capturedAt: "", url: "", language: language))
    }

    private func lookUp(_ open: [Int], _ request: MarketRecord) async throws {
        for start in stride(from: 0, to: open.count, by: Self.batch) {
            var row = request
            let ids = Array(open[start..<min(start + Self.batch, open.count)])
            var parameters = ["country": country, "entity": "software", "id": ids.map(String.init).joined(separator: ",")]
            parameters["lang"] = row.language
            row.url = try StoreResearchHTTP.storeURL(path: "lookup", parameters: parameters).absoluteString
            row.limit = ids.count
            row.ids = ids
            await capture(row)
        }
    }

    /// The second pass asks again for IDs the first one did not return.
    private func match(_ wanted: [Int]) async throws {
        for pass in 1...2 {
            let first = snapshot.records.filter { $0.source == "match" }
            let answered = Set(first.flatMap { $0.ids ?? [] }), returned = Set(first.flatMap { $0.apps?.map(\.trackId) ?? [] })
            let needed = pass == 1 ? wanted : wanted.filter { answered.contains($0) && !returned.contains($0) }
            // Batches change when an earlier run missed a chart. Keep each answer that still applies.
            let kept = prior?.records.filter { $0.source == "match" && $0.page == pass && Set($0.ids ?? []).isSubset(of: needed) } ?? []
            snapshot.records += kept
            pending.removeAll { $0.source == "match" && $0.page == pass }
            let known = Set(kept.flatMap { $0.ids ?? [] })
            try await lookUp(needed.filter { !known.contains($0) }, .init(source: "match", capturedAt: "", url: "", page: pass))
        }
    }
}
