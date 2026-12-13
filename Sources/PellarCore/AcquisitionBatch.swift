import CryptoKit
import Foundation

extension AcquisitionAnalysis {
    struct Group: Hashable {
        let territory: String
        let source: String
    }

    struct Day {
        let date: Date
        var groups = [Group: Metrics]()
        var signatures = [Data: Int]()
    }

    package struct Batch {
        let family: Family
        let processingDate: String
        let processingDay: Date
        let instanceID: String
        private let scope: AcquisitionScope
        private let windowDates: Set<String>
        private(set) var days = [String: Day]()
        package private(set) var columns = [String]()
        package private(set) var labels = Set<String>()
        package private(set) var rows = 0

        package init(scope: AcquisitionScope, family: Family, processingDate: String, instanceID: String) throws {
            guard let processingDay = AcquisitionScope.parse(processingDate) else { throw Self.invalid("Invalid processingDate.") }
            self.scope = scope
            self.family = family
            self.processingDate = processingDate
            self.processingDay = processingDay
            self.instanceID = instanceID
            windowDates = Set(scope.dates(ending: scope.baselineEnd) + scope.dates(ending: scope.end))
        }

        private static func invalid(_ message: String) -> OpsError {
            OpsError(code: .integrityError, message: message)
        }

        package mutating func append(gzip: Data) throws {
            let bytes = try BoundedInflater.decode(gzip, maximumDecodedBytes: 64 * 1024 * 1024, windowBits: 31,
                failure: Self.invalid("Invalid or oversized acquisition gzip segment."))
            guard var text = String(data: bytes, encoding: .utf8) else { throw Self.invalid("Expected UTF-8 TSV.") }
            if text.first == "\u{feff}" { text.removeFirst() }
            var lines = text.split(whereSeparator: \.isNewline).makeIterator()
            guard let header = lines.next() else { throw Self.invalid("Missing acquisition header.") }
            let fields = try Self.fields(header)
            let labelName = family == .discovery ? "Event" : "Download Type"
            guard Set(fields).count == fields.count, !fields.contains(""),
                  fields.allSatisfy({ !["Page Title", "Source Info", "Campaign"].contains($0) }),
                  columns.isEmpty || columns == fields,
                  let date = fields.firstIndex(of: "Date"), let app = fields.firstIndex(of: "App Apple Identifier"),
                  let label = fields.firstIndex(of: labelName), let count = fields.firstIndex(of: "Counts"),
                  let market = fields.firstIndex(of: "Territory"), let device = fields.firstIndex(of: "Device"),
                  let source = fields.firstIndex(of: "Source Type"), let page = fields.firstIndex(of: "Page Type")
            else { throw Self.invalid("Incompatible Standard acquisition headers. Check report family, variant and all segments.") }
            columns = fields
            while let line = lines.next() {
                let row = try Self.fields(line)
                guard row.count == fields.count, row[app] == scope.appID else {
                    throw Self.invalid("Malformed acquisition row or mismatched app ID.")
                }
                let day = row[date]
                if days[day] == nil {
                    guard let parsed = AcquisitionScope.parse(day), day <= processingDate else {
                        throw Self.invalid("Invalid event Date or event after processingDate.")
                    }
                    days[day] = Day(date: parsed)
                }
                let n = try Self.count(row[count])
                rows += 1
                labels.insert(row[label])
                // A correction can remove the last row matching the filters. Compare whole dates first.
                let signature = Data(SHA256.hash(data: Data(line.utf8)))
                days[day]?.signatures[signature, default: 0] += 1
                guard windowDates.contains(day),
                      scope.territories.isEmpty || scope.territories.contains(row[market]),
                      scope.devices.isEmpty || scope.devices.contains(row[device]) else { continue }
                var metrics: [Metric]
                switch (family, row[label].lowercased()) {
                case (.discovery, "impression"): metrics = [.impressions]
                case (.discovery, "page view") where row[page].lowercased() == "product page":
                    metrics = [.productPageViews]
                case (.downloads, "first-time download"):
                    metrics = [.firstTimeDownloads]
                    switch row[page].lowercased() {
                    case "no page": metrics.append(.firstTimeDownloadsNoPage)
                    case "product page": metrics.append(.firstTimeDownloadsProductPage)
                    default: break
                    }
                default: continue
                }
                let key = Group(territory: row[market], source: row[source])
                for metric in metrics {
                    try days[day]?.groups[key, default: Metrics()].record(metric, n)
                }
            }
        }

        private static func count(_ text: String) throws -> Int? {
            let raw = text.trimmingCharacters(in: .whitespaces)
            if ["", "-", "—", "*", "suppressed", "n/a", "null"].contains(raw.lowercased()) ||
                raw.wholeMatch(of: /< *[0-9]+/) != nil { return nil }
            guard raw.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(raw) else {
                throw invalid("Invalid acquisition Counts.")
            }
            return value
        }

        private static func fields(_ line: Substring) throws -> [String] {
            if !line.contains("\"") {
                return line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            }
            var result = [String](), value = ""
            var quoted = false, closed = false
            for character in line {
                if character == "\"" && quoted { quoted = false; closed = true }
                else if character == "\"" && closed { value.append(character); quoted = true; closed = false }
                else if character == "\t" && !quoted { result.append(value); value = ""; closed = false }
                else if character == "\"" && value.isEmpty { quoted = true }
                else if closed || character == "\"" { throw invalid("Malformed TSV quoting.") }
                else { value.append(character) }
            }
            guard !quoted else { throw invalid("Unterminated TSV field.") }
            return result + [value]
        }
    }
}
