import ArgumentParser
import PellarASC
import PellarCore
import Foundation

public struct BuildHealthCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "health",
        abstract: "Read exact-build TestFlight usage and feedback evidence; never authorize release.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID; the build must belong to it.") public var appID: String
    @Option(name: .customLong("build"), help: "Exact ASC build ID.") public var buildID: String
    @Option(name: .customLong("limit"), help: "Maximum feedback rows per source (1–1000); incomplete results stay explicitly partial.")
    public var limit: Int = 200
    public init() {}

    public func validate() throws {
        guard (1...PagingOptions.maxLimit).contains(limit) else { throw ValidationError("--limit must be 1–1000.") }
    }

    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let app = try await client.getBuildApp(buildID: buildID)
        guard app.id == appID else { throw OpsError(code: .integrityError, message: "Selected build does not belong to --app.") }
        let build = try await client.getBuild(id: buildID)
        guard build.id == buildID else { throw OpsError(code: .integrityError, message: "Build response identity changed.") }
        let usage = try await client.betaBuildUsage(buildID: buildID)
        let crashes = try await client.buildFeedback(appID: appID, buildID: buildID, crashes: true, limit: limit)
        let screenshots = try await client.buildFeedback(appID: appID, buildID: buildID, crashes: false, limit: limit)
        let summary = TestFlightHealthSummary.make(items: usage.items, pagination: usage.pagination)
        let observation = summary["observation"].flatMap { value -> String? in
            if case .string(let text) = value { return text }; return nil
        } ?? "insufficient_data"
        func feedback(_ count: Int, _ pagination: ASCPagination) -> JSONValue {
            .object(["observedSubmissionCount": .int(count), "complete": .bool(!pagination.hasMore),
                "pagination": ASCCommandSupport.paginationJSON(pagination)])
        }
        ASCCommandSupport.emit(subcommand: "builds health", data: [
            "observedAt": .string(ISO8601DateFormatter().string(from: Date())),
            "app": ASCCommandSupport.appJSON(app), "build": ASCCommandSupport.buildJSON(build),
            "usage": .object(["items": .array(try usage.items.map(JSONValue.fromEncodable)),
                "pagination": ASCCommandSupport.paginationJSON(usage.pagination), "summary": .object(summary)]),
            "testerSubmittedFeedback": .object(["crashes": feedback(crashes.items.count, crashes.pagination),
                "screenshots": feedback(screenshots.items.count, screenshots.pagination)]),
            "releaseDecision": "not_assessed",
            "limitations": .array([
                "Apple supplies the usage window; no arbitrary date range or realtime freshness is inferred.",
                "Crash feedback counts only tester submissions, not all crashes; feedback has its own build-wide scope.",
                "Crash events/session is not a crash-free user or session percentage. Device/OS coverage, hangs, UAT and release gates remain separate.",
                "No release thresholds or release authorization are implied by this observation."
            ])
        ], human: ["\(appID) build \(build.attributes?.version ?? buildID): \(observation)",
            "Release decision: not assessed; inspect --json for counters, Apple window and coverage."])
    }
}

enum TestFlightHealthSummary {
    static func make(items: [ASCBetaBuildUsage], pagination: ASCPagination) -> [String: JSONValue] {
        let keys = ["installCount", "sessionCount", "crashCount", "inviteCount", "feedbackCount"]
        var counters = Dictionary(uniqueKeysWithValues: keys.map { ($0, JSONValue.null) })
        var coverage: String
        if pagination.hasMore { coverage = "partial" }
        else if items.isEmpty { coverage = "empty" }
        else if items.contains(where: { $0.dataPoints?.isEmpty != false }) { coverage = "incomplete_resources" }
        else if items.count != 1 || items.first?.dataPoints?.count != 1 { coverage = "ambiguous_windows" }
        else { coverage = "complete" }
        let point = coverage == "complete" ? items.first?.dataPoints?.first : nil
        var missing: [String] = []
        if let point {
            for key in keys {
                if case .int(let value)? = point.values?[key], value >= 0 { counters[key] = .int(value) }
                else { missing.append(key) }
            }
            if !missing.isEmpty { coverage = "incomplete_counters" }
            if let start = point.start.flatMap(date), let end = point.end.flatMap(date), start <= end {} else {
                coverage = "missing_or_invalid_window"
            }
        }
        let sessions: Int? = { if case .int(let value)? = counters["sessionCount"] { return value }; return nil }()
        let crashes: Int? = { if case .int(let value)? = counters["crashCount"] { return value }; return nil }()
        let observation: String
        if coverage != "complete" { observation = "insufficient_data" }
        else if let crashes, crashes > 0 { observation = "reported_crashes" }
        else if sessions == 0 { observation = "no_usage_observed" }
        else { observation = "no_crashes_in_observed_sessions" }
        var result: [String: JSONValue] = ["coverage": .string(coverage), "observation": .string(observation),
            "counters": .object(counters), "missingOrInvalidCounters": .array(missing.map(JSONValue.string)),
            "window": .object(["start": point?.start.map(JSONValue.string) ?? .null,
                "end": point?.end.map(JSONValue.string) ?? .null]), "crashEventsPer100Sessions": .null]
        if coverage == "complete", let sessions, sessions > 0, let crashes {
            result["crashEventsPer100Sessions"] = .double(Double(crashes) / Double(sessions) * 100)
        }
        return result
    }

    private static func date(_ value: String) -> Date? {
        if value.count == 10 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
            guard let result = formatter.date(from: value), formatter.string(from: result) == value else { return nil }
            return result
        }
        let formatter = ISO8601DateFormatter()
        if let result = formatter.date(from: value) { return result }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}
