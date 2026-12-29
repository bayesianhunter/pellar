import Foundation

/// Per-page counts from Detailed Discovery and Engagement and Downloads reports.
/// Apple names custom product pages in Page Title. Rows below its privacy
/// threshold are omitted, so an absent period, page or event stays unknown.
package struct PageAcquisition {
    package enum Family: String, CaseIterable, Sendable { case discovery, downloads }

    package struct Filter: Codable, Equatable, Sendable {
        package let appID: String
        package let territories: [String]
        package let devices: [String]
        package let pageTitles: [String]

        package init(appID: String, territories: [String], devices: [String], pageTitles: [String]) throws {
            let lists = [territories, devices, pageTitles]
            guard !appID.isEmpty, appID.utf8.allSatisfy({ (48...57).contains($0) }),
                  lists.allSatisfy({ Set($0).count == $0.count && $0.allSatisfy { !$0.isEmpty && $0.count <= 200 } }) else {
                throw OpsError(code: .usageError, message: "Use a numeric --app and distinct, nonempty filters.")
            }
            self.appID = appID
            self.territories = territories.sorted()
            self.devices = devices.sorted()
            self.pageTitles = pageTitles.sorted()
        }
    }

    struct Key: Hashable, Comparable {
        let pageType, pageTitle, sourceType, label: String
        static func < (a: Self, b: Self) -> Bool {
            (a.pageType, a.pageTitle, a.sourceType, a.label) < (b.pageType, b.pageTitle, b.sourceType, b.label)
        }
    }

    /// Counts stay nil until a row delivers a number; a suppressed-only cell is unknown, not zero.
    struct Cell {
        var counts: Int?
        var suppressedRows = 0
    }

    /// One verified instance. Dates count before filters, so a correction can remove a page's last row.
    package struct Instance {
        let family: Family
        let granularity: String
        let processingDate: String
        let instanceID: String
        private let filter: Filter
        private(set) var days = [String: [Key: Cell]]()
        private(set) var titles = Set<String>()
        package private(set) var columns = [String]()
        package private(set) var rows = 0

        package init(filter: Filter, family: Family, granularity: String, processingDate: String, instanceID: String) throws {
            guard ["DAILY", "WEEKLY", "MONTHLY"].contains(granularity), AcquisitionScope.parse(processingDate) != nil,
                  !instanceID.isEmpty else { throw invalid("Expected a complete DAILY, WEEKLY or MONTHLY report identity.") }
            self.filter = filter
            self.family = family
            self.granularity = granularity
            self.processingDate = processingDate
            self.instanceID = instanceID
        }

        package mutating func append(gzip: Data) throws {
            let bytes = try BoundedInflater.decode(gzip, maximumDecodedBytes: 64 * 1024 * 1024, windowBits: 31,
                failure: invalid("Invalid or oversized page report gzip segment."))
            guard var text = String(data: bytes, encoding: .utf8) else { throw invalid("Expected UTF-8 TSV.") }
            if text.first == "\u{feff}" { text.removeFirst() }
            var lines = text.split(whereSeparator: \.isNewline).makeIterator()
            guard let header = lines.next() else { throw invalid("Missing page report header.") }
            let fields = try AcquisitionAnalysis.Batch.fields(header)
            let labelName = family == .discovery ? "Event" : "Download Type"
            guard Set(fields).count == fields.count, !fields.contains(""), columns.isEmpty || columns == fields,
                  let title = fields.firstIndex(of: "Page Title") else {
                throw invalid("Expected Detailed report headers with Page Title. Use reports acquisition for Standard reports.")
            }
            guard let date = fields.firstIndex(of: "Date"), let app = fields.firstIndex(of: "App Apple Identifier"),
                  let label = fields.firstIndex(of: labelName), let count = fields.firstIndex(of: "Counts"),
                  let market = fields.firstIndex(of: "Territory"), let device = fields.firstIndex(of: "Device"),
                  let source = fields.firstIndex(of: "Source Type"), let page = fields.firstIndex(of: "Page Type") else {
                throw invalid("Incompatible Detailed headers. Check the report family and all segments.")
            }
            columns = fields
            while let line = lines.next() {
                let row = try AcquisitionAnalysis.Batch.fields(line)
                guard row.count == fields.count, row[app] == filter.appID else {
                    throw invalid("Malformed page report row or mismatched app ID.")
                }
                let day = row[date]
                if days[day] == nil {
                    guard AcquisitionScope.parse(day) != nil, day <= processingDate else {
                        throw invalid("Invalid event Date or event after processingDate.")
                    }
                    days[day] = [:]
                }
                rows += 1
                titles.insert(row[title])
                guard filter.territories.isEmpty || filter.territories.contains(row[market]),
                      filter.devices.isEmpty || filter.devices.contains(row[device]),
                      filter.pageTitles.isEmpty || filter.pageTitles.contains(row[title]) else { continue }
                let key = Key(pageType: row[page], pageTitle: row[title], sourceType: row[source], label: row[label])
                if let n = try AcquisitionAnalysis.Batch.count(row[count]) {
                    let (sum, overflow) = (days[day]?[key]?.counts ?? 0).addingReportingOverflow(n)
                    guard !overflow else { throw invalid("Counts overflow.") }
                    days[day]?[key, default: Cell()].counts = sum
                } else {
                    days[day]?[key, default: Cell()].suppressedRows += 1
                }
            }
        }
    }

    private var instances = [Instance]()

    package init() {}

    package mutating func include(_ instance: Instance) throws {
        guard instances.allSatisfy({ $0.granularity == instance.granularity }) else {
            throw invalid("Use one granularity per report. Weeks and months are separate populations.")
        }
        guard !instances.contains(where: { $0.instanceID == instance.instanceID }) else {
            throw invalid("Duplicate instance ID across page report manifests. Select one verified copy.")
        }
        instances.append(instance)
    }

    package func result() throws -> [String: JSONValue] {
        // A later instance for the same family and date is Apple's correction and replaces the earlier rows.
        var chosen = [Family: [String: Instance]]()
        var superseded = [Family: [String: [String]]]()
        // Newest first, so equal revisions are adjacent. Older ones are checked too: a tie is ambiguous input at any age.
        var previous = [Family: [String: String]]()
        for instance in instances.sorted(by: { ($0.processingDate, $0.instanceID) > ($1.processingDate, $1.instanceID) }) {
            for day in instance.days.keys {
                guard previous[instance.family]?[day] != instance.processingDate else {
                    throw invalid("Two instances with the same processingDate cover \(day). Select one verified revision.")
                }
                previous[instance.family, default: [:]][day] = instance.processingDate
                if chosen[instance.family]?[day] != nil {
                    superseded[instance.family, default: [:]][day, default: []].append(instance.instanceID)
                } else { chosen[instance.family, default: [:]][day] = instance }
            }
        }
        let dates = Set(chosen.values.flatMap(\.keys)).sorted()
        let periods: [JSONValue] = dates.map { day in
            var period: [String: JSONValue] = ["date": .string(day)]
            for family in Family.allCases {
                guard let source = chosen[family]?[day] else { period[family.rawValue] = .null; continue }
                // Apple completes daily discovery within three days and downloads within two.
                var provisional = false
                if source.granularity == "DAILY", let event = AcquisitionScope.parse(day),
                   let processed = AcquisitionScope.parse(source.processingDate) {
                    provisional = processed < event.addingTimeInterval(Double(family == .discovery ? 3 : 2) * 86_400)
                }
                period[family.rawValue] = ["instanceID": .string(source.instanceID), "processingDate": .string(source.processingDate),
                    "superseded": .array((superseded[family]?[day] ?? []).sorted().map(JSONValue.string)),
                    "provisional": .bool(provisional)]
            }
            return .object(period)
        }
        struct Page: Hashable, Comparable {
            let type, title: String
            /// Apple names the page in Page Title, which can also be "no page" or null. A notification is not a page.
            var isNamed: Bool {
                let name = title.trimmingCharacters(in: .whitespaces).lowercased()
                return !["no page", "notification"].contains(type.lowercased()) && !["", "no page", "null"].contains(name)
            }
            static func < (a: Self, b: Self) -> Bool { (a.type, a.title) < (b.type, b.title) }
        }
        var cells = [Page: [(day: String, family: Family, key: Key, cell: Cell)]]()
        for (family, byDay) in chosen {
            for (day, instance) in byDay {
                for (key, cell) in instance.days[day] ?? [:] {
                    cells[Page(type: key.pageType, title: key.pageTitle), default: []].append((day, family, key, cell))
                }
            }
        }
        let pages: [JSONValue] = cells.keys.sorted().map { page in
            let items = (cells[page] ?? []).sorted { ($0.day, $0.family.rawValue, $0.key) < ($1.day, $1.family.rawValue, $1.key) }
            var totals = [String: [String: Int]]()
            for item in items {
                guard let n = item.cell.counts else { continue }
                totals[item.family.rawValue, default: [:]][item.key.label, default: 0] += n
            }
            return [
                "pageType": .string(page.type), "pageTitle": .string(page.title),
                "attributable": .bool(page.isNamed),
                "suppressedRows": .int(items.reduce(0) { $0 + $1.cell.suppressedRows }),
                "observedTotals": .object(totals.mapValues { .object($0.mapValues(JSONValue.int)) }),
                "rows": .array(items.map { item in
                    ["date": .string(item.day), "family": .string(item.family.rawValue), "sourceType": .string(item.key.sourceType),
                     "label": .string(item.key.label), "counts": item.cell.counts.map(JSONValue.int) ?? .null, "suppressedRows": .int(item.cell.suppressedRows)]
                })
            ]
        }
        let missing: [JSONValue] = dates.flatMap { day in
            Family.allCases.filter { chosen[$0]?[day] == nil }.map { ["date": .string(day), "family": .string($0.rawValue)] as JSONValue }
        }
        let titles = Set(instances.flatMap(\.titles)).sorted()
        // An instance without rows covers no known period, so it can neither fill a gap nor replace a date.
        let empty: [JSONValue] = instances.filter { $0.days.isEmpty }.sorted { $0.instanceID < $1.instanceID }.map {
            ["instanceID": .string($0.instanceID), "family": .string($0.family.rawValue), "processingDate": .string($0.processingDate)]
        }
        return [
            "status": pages.isEmpty ? "no_rows" : "observed",
            "granularity": instances.first.map { .string($0.granularity) } ?? .null,
            "periods": .array(periods), "missingFamilies": .array(missing), "emptyInstances": .array(empty),
            "observedPageTitles": .array(titles.map(JSONValue.string)),
            "pages": .array(pages),
            "limitations": [
                "Apple omits rows below its privacy threshold. A missing period, page, source or event is unknown, never zero.",
                "A provisional DAILY period was processed before Apple's completion lag and may still change.",
                "observedTotals add only delivered Counts; Unique Counts are not additive and are ignored.",
                "No page rows, such as search result impressions and direct downloads from results, notifications and rows without a page title are not attributable to any page.",
                "Page Title names a custom product page. Match it with the page name in custom-product-pages show; a renamed page splits history.",
                "Do not subtract these rows from Standard totals or sum weeks into months."
            ]
        ]
    }
}

private func invalid(_ message: String) -> OpsError {
    OpsError(code: .integrityError, message: message)
}
