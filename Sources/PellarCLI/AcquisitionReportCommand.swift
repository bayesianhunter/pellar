import ArgumentParser
import Foundation
import PellarCore
import PellarExecution

struct AcquisitionReportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "acquisition",
        abstract: "Compare two equal windows of verified Standard DAILY acquisition reports offline.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .customLong("app"), help: "Numeric App Apple Identifier expected in every row.") var appID: String
    @Option(name: .long, help: "Completed reports download manifest.json. Repeat for all batches, including corrections.") var manifest: [String] = []
    @Option(name: .long, help: "Saved reports requests list --json for this app. Identifies historical snapshots in manifests without an access type.") var requests: String?
    @Option(name: .long, help: "Last Apple event Date in the current window (YYYY-MM-DD).") var end: String?
    @Option(name: .long, help: "Last baseline event Date. Defaults to the day before the current window.") var baselineEnd: String?
    @Option(name: .long, help: "Observed exposure Date to exclude between windows (YYYY-MM-DD). Use instead of end dates.") var exposureDate: String?
    @Option(name: .long, help: "Calendar days per window, 1 to 366 (default 30).") var days: Int?
    @Option(name: .long, help: "Exact report Territory. Repeat for multiple markets, omit for all.") var territory: [String] = []
    @Option(name: .long, help: "Exact report Device. Repeat for multiple devices, omit for all.") var device: [String] = []
    @Option(name: .long, help: "Recompute a private comparison with its original scope and verified inputs. Add new batches with --manifest.") var resume: String?
    @Option(name: .long, help: "New private comparison JSON file in an existing directory. Never overwrites.") var output: String?

    static let schema = "pellar/acquisition/1.0.0"

    private struct Saved: Decodable {
        struct Source: Decodable {
            let manifestPath: String
            let manifestSHA256: String
        }
        let schemaVersion: String
        let scope: AcquisitionScope
        let sources: [Source]
        let requests: AcquisitionReports.RequestList?
        let inputSHA256: String
    }

    private func inputs() throws -> (AcquisitionScope, [String: String], AcquisitionReports.RequestList?) {
        guard let resume else {
            return try (AcquisitionScope(appID: appID, days: days ?? 30, end: end, baselineEnd: baselineEnd,
                exposureDate: exposureDate, territories: territory, devices: device), [:], requests.map(AcquisitionReports.RequestList.init))
        }
        guard end == nil, baselineEnd == nil, exposureDate == nil, days == nil, territory.isEmpty, device.isEmpty else {
            throw OpsError(code: .usageError, message: "Resume keeps the original windows and filters. Start a new comparison to change them.")
        }
        let (scope, pins, saved) = try Self.restored(appID: appID, resume: resume)
        guard requests == nil || saved == nil else {
            throw OpsError(code: .usageError, message: "Resume retains the original request listing. Omit --requests.")
        }
        return try (scope, pins, saved ?? requests.map(AcquisitionReports.RequestList.init))
    }

    static func restored(appID: String, resume: String) throws -> (AcquisitionScope, [String: String], AcquisitionReports.RequestList?) {
        let invalid = OpsError(code: .integrityError, message: "Cannot resume this comparison. Check the app, schema and original input evidence.")
        guard let data = try? SecureLocalFile.readBoundedRegularFile(at: URL(fileURLWithPath: resume).path,
            maximumBytes: 64 * 1024 * 1024, subject: "Acquisition assessment"),
              let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.schemaVersion == Self.schema,
              saved.scope.appID == appID, !saved.sources.isEmpty else { throw invalid }
        let old = saved.scope
        guard let scope = try? AcquisitionScope(appID: appID, days: old.days,
            end: old.exposureDate == nil ? old.end : nil, baselineEnd: old.exposureDate == nil ? old.baselineEnd : nil,
            exposureDate: old.exposureDate, territories: old.territories, devices: old.devices),
              scope.end == old.end, scope.baselineEnd == old.baselineEnd else { throw invalid }
        var pinned: [String: String] = [:]
        for source in saved.sources {
            guard source.manifestPath.hasPrefix("/"), pinned[source.manifestPath] == nil else { throw invalid }
            pinned[source.manifestPath] = source.manifestSHA256
        }
        guard try Self.digest(scope, pinned, saved.requests) == saved.inputSHA256 else { throw invalid }
        return (scope, pinned, saved.requests)
    }

    private static func digest(_ scope: AcquisitionScope, _ pins: [String: String], _ requests: AcquisitionReports.RequestList?) throws -> String {
        var inputs: [String: JSONValue] = ["scope": .object(try CanonicalJSON.object(from: scope)),
                                          "manifests": .object(pins.mapValues(JSONValue.string))]
        if let requests { inputs["requests"] = .object(try CanonicalJSON.object(from: requests)) }
        return try CanonicalJSON.sha256(of: inputs)
    }

    func run() throws {
        let (scope, pinned, listing) = try inputs()
        var data = try Self.recompute(scope: scope, paths: manifest, pinned: pinned, requests: listing)
        try emit(scope: scope, data: &data)
    }

    static func recompute(scope: AcquisitionScope, paths: [String], pinned: [String: String],
                          requests: AcquisitionReports.RequestList?) throws -> [String: JSONValue] {
        let comparison = try AcquisitionReports.compare(scope: scope, paths: paths, pinned: pinned, requests: requests)
        var data = comparison.data
        data["schemaVersion"] = .string(Self.schema)
        data["inputSHA256"] = .string(try Self.digest(scope, comparison.pins, requests))
        return data
    }

    static func continuation(appID: String, path: String) -> JSONValue {
        let argv = ["pellar", "reports", "acquisition", "--app", appID, "--resume", path, "--json"]
        return ["compare": .array(argv.map(JSONValue.string))]
    }

    private func emit(scope: AcquisitionScope, data: inout [String: JSONValue]) throws {
        if let output {
            let path = URL(fileURLWithPath: output).standardizedFileURL.path
            data["artifacts"] = ["assessmentPath": .string(path)]
            data["continuations"] = Self.continuation(appID: appID, path: path)
            let bytes = try CanonicalJSON.data(for: data)
            guard bytes.count <= 64 * 1024 * 1024,
                  (try? SecureLocalFile.publishPrivate(bytes, at: path, replacingExisting: false)) == true else {
                throw OpsError(code: .configurationError, message: "Could not save comparison. Use a new file in a writable directory and keep the assessment within 64 MiB.")
            }
        }
        var lines: [String] = []
        if case .string(let status) = data["status"] { lines.append("Standard DAILY  \(status)  observed event counts") }
        for key in ["baseline", "current"] {
            guard case .object(let window) = data[key], case .string(let start) = window["start"],
                  case .string(let end) = window["end"], case .int(let count) = window["completeDays"] else { continue }
            lines.append("\(key)  \(start) – \(end)  \(count)/\(scope.days) mature days")
            if case .object(let coverage) = window["coverage"] {
                for family in AcquisitionAnalysis.Family.allCases {
                    let gaps = coverage.keys.sorted().filter { date in
                        guard case .object(let day) = coverage[date], case .object(let item) = day[family.rawValue] else { return false }
                        return item["status"] == "no_rows"
                    }
                    if !gaps.isEmpty {
                        lines.append("  \(family.rawValue)  no_rows on \(gaps.joined(separator: ", ")). Counts are partial. Missing values stay unknown.")
                    }
                }
            }
            if case .object(let metrics) = window["metrics"] {
                for name in ["impressions", "productPageViews", "firstTimeDownloads"] {
                    if case .object(let cell) = metrics[name], case .int(let n) = cell["observedCounts"] {
                        lines.append("  \(name)  \(n)")
                    } else { lines.append("  \(name)  unknown") }
                }
            }
        }
        if case .object(let matched) = data["comparableDays"], case .object(let metrics) = matched["metrics"] {
            lines.append("Same weekday occurrences with known counts on both sides. Selection may favor active days.")
            for name in ["impressions", "productPageViews", "firstTimeDownloads"] {
                guard case .object(let cell) = metrics[name], case .int(let days) = cell["matchedDays"] else { continue }
                let label = "  \(name)  \(days)/\(scope.days) matched days"
                if case .int(let a) = cell["baseline"], case .int(let b) = cell["current"] {
                    lines.append("\(label)  \(a) → \(b)")
                } else { lines.append("\(label)  unknown") }
            }
        }
        lines.append("Use --json for source and territory changes, daily coverage and measurement limits.")
        if let output { lines.append(output) }
        ASCCommandSupport.emit(subcommand: "reports acquisition", data: data, human: lines)
    }
}
