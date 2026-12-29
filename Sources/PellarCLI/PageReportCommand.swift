import ArgumentParser
import Foundation
import PellarCore
import PellarExecution

struct PageReportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pages",
        abstract: "Group verified Detailed acquisition reports by Page Type and Page Title offline.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .customLong("app"), help: "Numeric App Apple Identifier expected in every row.") var appID: String
    @Option(name: .long, help: "Completed Detailed reports download manifest.json. Repeat for both families and every period of one granularity.") var manifest: [String] = []
    @Option(name: .customLong("page-title"), help: "Exact Page Title, such as a custom product page name. Repeat or omit for all.") var pageTitle: [String] = []
    @Option(name: .long, help: "Exact report Territory. Repeat or omit for all.") var territory: [String] = []
    @Option(name: .long, help: "Exact report Device. Repeat or omit for all.") var device: [String] = []
    @Option(name: .long, help: "New private JSON file in an existing directory. Never overwrites.") var output: String?

    static let schema = "pellar/page-acquisition/1.0.0"

    func run() throws {
        let filter = try PageAcquisition.Filter(appID: appID, territories: territory, devices: device, pageTitles: pageTitle)
        var data = try AcquisitionReports.pages(filter: filter, paths: manifest)
        data["schemaVersion"] = .string(Self.schema)
        if let output {
            let path = URL(fileURLWithPath: output).standardizedFileURL.path
            data["artifacts"] = ["reportPath": .string(path)]
            let bytes = try CanonicalJSON.data(for: data)
            guard bytes.count <= 64 * 1024 * 1024,
                  (try? SecureLocalFile.publishPrivate(bytes, at: path, replacingExisting: false)) == true else {
                throw OpsError(code: .configurationError, message: "Could not save the page report. Use a new file in a writable directory.")
            }
        }
        var lines: [String] = []
        if case .string(let status) = data["status"], case .string(let granularity) = data["granularity"] {
            lines.append("Detailed \(granularity)  \(status)  delivered Counts only. Missing rows are unknown, not zero.")
        }
        if case .array(let periods) = data["periods"] {
            let dates = periods.compactMap { item -> String? in
                guard case .object(let period) = item, case .string(let date) = period["date"] else { return nil }
                let provisional = ["discovery", "downloads"].contains { family in
                    guard case .object(let source) = period[family] else { return false }
                    return source["provisional"] == true
                }
                return provisional ? date + " (provisional)" : date
            }
            lines.append("Periods: \(dates.isEmpty ? "none" : dates.joined(separator: ", "))")
        }
        if case .array(let missing) = data["missingFamilies"], !missing.isEmpty {
            let gaps = missing.compactMap { item -> String? in
                guard case .object(let gap) = item, case .string(let date) = gap["date"], case .string(let family) = gap["family"] else { return nil }
                return "\(date) \(family)"
            }
            lines.append("No rows for: \(gaps.joined(separator: ", "))")
        }
        if case .array(let empty) = data["emptyInstances"], !empty.isEmpty {
            lines.append("\(empty.count) supplied instance(s) had no rows and cover no known period.")
        }
        if case .array(let pages) = data["pages"] {
            for case .object(let page) in pages {
                guard case .string(let type) = page["pageType"], case .string(let title) = page["pageTitle"] else { continue }
                lines.append("\(type)  \(title)\(page["attributable"] == false ? "  (not attributable to a page)" : "")")
                if case .object(let totals) = page["observedTotals"] {
                    for family in totals.keys.sorted() {
                        guard case .object(let labels) = totals[family] else { continue }
                        let text = labels.keys.sorted().compactMap { label -> String? in
                            guard case .int(let n) = labels[label] else { return nil }
                            return "\(label) \(n)"
                        }
                        lines.append("  \(family)  \(text.joined(separator: ", "))")
                    }
                }
            }
        }
        lines.append("Use --json for periods, sources, suppressed rows and limits.")
        if let output { lines.append(output) }
        ASCCommandSupport.emit(subcommand: "reports pages", data: data, human: lines)
    }
}
