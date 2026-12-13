import Foundation

package struct AcquisitionScope: Codable {
    package let appID: String
    package let days: Int
    package let end: String
    package let baselineEnd: String
    package let exposureDate: String?
    package let territories: [String]
    package let devices: [String]

    package init(appID: String, days: Int, end: String?, baselineEnd: String?, exposureDate: String?,
                 territories: [String], devices: [String]) throws {
        guard !appID.isEmpty, appID.utf8.allSatisfy({ (48...57).contains($0) }), (1...366).contains(days),
              (territories + devices).allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw OpsError(code: .usageError, message: "Use a numeric app ID, 1–366 days and nonempty exact filters.") }
        self.appID = appID
        self.days = days
        self.territories = Set(territories).sorted()
        self.devices = Set(devices).sorted()
        self.exposureDate = exposureDate
        if let exposureDate, end == nil, baselineEnd == nil, let date = Self.parse(exposureDate) {
            self.end = Self.shift(date, days)
            self.baselineEnd = Self.shift(date, -1)
        } else if exposureDate == nil, let end, let date = Self.parse(end) {
            self.end = end
            self.baselineEnd = baselineEnd ?? Self.shift(date, -days)
        } else {
            throw OpsError(code: .usageError, message: "Supply --end with optional --baseline-end, or --exposure-date alone (YYYY-MM-DD).")
        }
        guard let last = Self.parse(self.end), let prior = Self.parse(self.baselineEnd),
              self.baselineEnd <= Self.shift(last, -days), Self.parse(Self.shift(prior, 1 - days)) != nil else {
            throw OpsError(code: .usageError, message: "Use valid, non-overlapping dates with the baseline first.")
        }
    }

    private static let format = Date.ISO8601FormatStyle().year().month().day()

    static func parse(_ day: String) -> Date? {
        guard day.utf8.count == 10, let date = try? format.parse(day), format.format(date) == day else { return nil }
        return date
    }

    static func shift(_ date: Date, _ days: Int) -> String {
        format.format(date.addingTimeInterval(Double(days) * 86_400))
    }

    func dates(ending day: String) -> [String] {
        let date = Self.parse(day)!
        return ((1 - days)...0).map { Self.shift(date, $0) }
    }
}

package struct AcquisitionAnalysis {
    package enum Family: String, CaseIterable {
        case discovery, downloads
        var lag: Int { self == .discovery ? 3 : 2 }
        var metrics: Set<Metric> {
            self == .discovery ? [.impressions, .productPageViews]
                : [.firstTimeDownloads, .firstTimeDownloadsNoPage, .firstTimeDownloadsProductPage]
        }
    }

    struct Selected {
        let instanceID: String
        let processingDate: String
        let matureOn: String
        let columns: [String]
        let day: Day
        var mature: Bool { processingDate >= matureOn }
        var basis: String? = nil
        var noRows: Bool { basis != nil }
    }

    let scope: AcquisitionScope
    private let windowDates: [String]
    private var selected: [Family: [String: Selected]] = [:]
    private var inventories = [ReportChain: DailyInventory]()
    private var covered = [Family: MatureDates]()

    package init(scope: AcquisitionScope) {
        self.scope = scope
        windowDates = scope.dates(ending: scope.baselineEnd) + scope.dates(ending: scope.end)
    }

    package mutating func include(_ batch: Batch, snapshot: Bool) throws {
        for (date, day) in batch.days {
            if let old = selected[batch.family]?[date], !old.noRows {
                if old.processingDate > batch.processingDate { continue }
                if old.processingDate == batch.processingDate {
                    guard day.signatures == old.day.signatures, batch.columns == old.columns else {
                        throw OpsError(code: .integrityError, message: "Conflicting \(batch.family.rawValue) batches for \(date) at processingDate \(batch.processingDate).")
                    }
                    if old.instanceID <= batch.instanceID { continue }
                }
            }
            let matureOn = AcquisitionScope.shift(day.date, batch.family.lag)
            selected[batch.family, default: [:]][date] = Selected(instanceID: batch.instanceID,
                processingDate: batch.processingDate, matureOn: matureOn, columns: batch.columns, day: day)
        }
        let date = AcquisitionScope.shift(batch.processingDay, -batch.family.lag)
        if snapshot {
            guard let first = batch.days.keys.min(), let last = batch.days.keys.max() else { return }
            fillGaps(batch.family, after: first, through: min(last, date), instance: batch.instanceID,
                processing: batch.processingDate, basis: "snapshot")
        } else if batch.days.keys.contains(where: { $0 > date && $0 < batch.processingDate }) {
            markGap(batch.family, date: date, instance: batch.instanceID, processing: batch.processingDate, basis: "maturity_batch")
        }
    }

    private mutating func markGap(_ family: Family, date: String, instance: String, processing: String, basis: String) {
        if let old = selected[family]?[date] {
            guard old.noRows, basis != "daily_inventory" || old.basis == basis, processing > old.processingDate ||
                (processing == old.processingDate && instance < old.instanceID) else { return }
        }
        guard let parsed = AcquisitionScope.parse(date) else { return }
        selected[family, default: [:]][date] = Selected(instanceID: instance, processingDate: processing,
            matureOn: AcquisitionScope.shift(parsed, family.lag), columns: [], day: Day(date: parsed), basis: basis)
    }

    private mutating func fillGaps(_ family: Family, after first: String, through last: String,
                                   instance: String, processing: String, basis: String) {
        guard first < last else { return }
        covered[family, default: MatureDates()].cover(after: first, through: last)
        for date in windowDates where first < date && date <= last {
            markGap(family, date: date, instance: instance, processing: processing, basis: basis)
        }
    }

    package mutating func recordInventory(_ batch: Batch, request: String, report: String, dates: [String: String]?) throws {
        let key = ReportChain(family: batch.family, request: request, report: report)
        try inventories[key, default: DailyInventory()].record(batch, dates: dates)
    }

    package mutating func closeInventoryGaps() {
        for (key, inventory) in inventories {
            for span in inventory.verifiedSpans() {
                fillGaps(key.family, after: span.first, through: span.last, instance: span.id,
                    processing: span.processing, basis: "daily_inventory")
            }
        }
    }

    package func comparison() throws -> [String: JSONValue] {
        let baseline = try window(ending: scope.baselineEnd)
        let current = try window(ending: scope.end)
        let ready = baseline.complete && current.complete
        let gaps = baseline.gaps.union(current.gaps)
        let enough = gaps.isEmpty && baseline.total.hasPrimaryCounts && current.total.hasPrimaryCounts
        var latest: [String: JSONValue] = [:]
        var common: MatureDates?
        for family in Family.allCases {
            var mature = covered[family] ?? MatureDates()
            for item in (selected[family] ?? [:]).values { mature.select(item) }
            latest[family.rawValue] = mature.latest
            if common == nil { common = mature }
            else { common?.days.formIntersection(mature.days) }
        }
        latest["common"] = common?.latest ?? .null
        return [
            "scope": .object(try CanonicalJSON.object(from: scope)),
            "population": "Standard DAILY", "reportingTimeZone": "unknown",
            "latestCompleteEventDate": .object(latest),
            "latestContiguousEnd": common?.contiguousEnd(scope) ?? .null,
            "status": .string(!ready ? "pending" : enough ? "observed" : "insufficient"),
            "baseline": baseline.json, "current": current.json,
            "delta": ready ? current.total.delta(from: baseline.total, excluding: gaps) : .null,
            "comparableDays": ready ? try comparableDays(baseline, current) : .null,
            "byTerritory": breakdown(\.markets, baseline, current),
            "bySource": breakdown(\.sources, baseline, current),
            "limitations": [
                "Only observed Counts in supplied batches. Missing rows can reflect privacy suppression. A no_rows date leaves affected sums partial and is never counted as zero.",
                "Comparable days pair equal weekday occurrences before excluding unknown counts. This can favor active days. Do not extrapolate to the full window.",
                "Event ratios are not an ASC conversion rate or a linked cohort. Downloads can bypass the product page.",
                "App Store search may include ads. No keyword, asset or causal attribution."
            ]
        ]
    }

    private func comparableDays(_ baseline: Window, _ current: Window) throws -> JSONValue {
        let start = AcquisitionScope.parse(current.dates[0])!
        let distance = Int(start.timeIntervalSince(AcquisitionScope.parse(baseline.dates[0])!) / 86_400)
        // Pair the nth occurrence of each weekday before inspecting values. A missing
        // Monday must never shift a later Monday into an earlier pair.
        let calendarPairs = current.dates.indices.compactMap { i -> (String, String)? in
            let j = i / 7 * 7 + (i + distance) % 7
            guard j < baseline.dates.count else { return nil }
            return (baseline.dates[j], current.dates[i])
        }
        var result: [String: JSONValue] = [:]
        for metric in [Metric.impressions, .productPageViews, .firstTimeDownloads] {
            var pairs = [JSONValue]()
            var before = Counts(), after = Counts()
            for (a, b) in calendarPairs {
                guard let lhs = baseline.daily[a]?[metric], let rhs = current.daily[b]?[metric] else { continue }
                try before.add(lhs)
                try after.add(rhs)
                pairs.append(["baseline": .string(a), "current": .string(b)])
            }
            result[metric.rawValue] = [
                "pairs": .array(pairs), "matchedDays": .int(pairs.count),
                "coverage": .double(Double(pairs.count) / Double(scope.days)),
                "baseline": pairs.isEmpty ? .null : .int(before.sum),
                "current": pairs.isEmpty ? .null : .int(after.sum),
                "delta": pairs.isEmpty ? .null : .int(after.sum - before.sum)
            ]
        }
        return ["method": "weekday_occurrence", "daysPerWindow": .int(scope.days),
                "calendarPairs": .int(calendarPairs.count), "metrics": .object(result)]
    }

    private func breakdown(_ group: KeyPath<Window, [String: Metrics]>, _ baseline: Window, _ current: Window) -> JSONValue {
        let before = baseline[keyPath: group], after = current[keyPath: group]
        let ready = baseline.complete && current.complete
        let gaps = baseline.gaps.union(current.gaps)
        return .array(Set(before.keys).union(after.keys).sorted().map { key in
            .object(["value": .string(key), "baseline": before[key]?.json(excluding: baseline.gaps) ?? .null,
                     "current": after[key]?.json(excluding: current.gaps) ?? .null,
                     "delta": ready ? (after[key] ?? Metrics()).delta(from: before[key] ?? Metrics(), excluding: gaps) : .null])
        })
    }

    private struct Window {
        let dates: [String]
        var daily = [String: [Metric: Int]]()
        var coverage: [String: JSONValue] = [:]
        var completeDays = 0
        var gaps = Set<Metric>()
        var total = Metrics()
        var markets = [String: Metrics]()
        var sources = [String: Metrics]()
        var complete: Bool { completeDays == dates.count }

        var json: JSONValue {
            ["start": .string(dates[0]), "end": .string(dates[dates.count - 1]),
             "completeDays": .int(completeDays), "coverage": .object(coverage),
             "metrics": complete ? total.json(excluding: gaps) : .null]
        }
    }

    private func window(ending end: String) throws -> Window {
        var result = Window(dates: scope.dates(ending: end))
        for day in result.dates {
            var entries: [String: JSONValue] = [:]
            var mature = true
            for family in Family.allCases {
                let batch = selected[family]?[day]
                let expected = AcquisitionScope.shift(AcquisitionScope.parse(day)!, family.lag)
                let status: String
                if let batch, batch.noRows {
                    status = "no_rows"
                    result.gaps.formUnion(family.metrics)
                } else {
                    status = batch == nil ? "missing" : batch?.mature == true ? "complete" : "provisional"
                }
                entries[family.rawValue] = [
                    "status": .string(status),
                    "noRowsBasis": batch?.basis.map(JSONValue.string) ?? .null,
                    "instanceID": batch.map { .string($0.instanceID) } ?? .null,
                    "processingDate": batch.map { .string($0.processingDate) } ?? .null,
                    "earliestCompleteProcessingDate": .string(expected)
                ]
                if batch?.mature != true { mature = false }
            }
            if mature {
                result.completeDays += 1
                var daily = Metrics()
                for family in Family.allCases {
                    guard let batch = selected[family]?[day] else { continue }
                    for (key, metrics) in batch.day.groups {
                        try daily.add(metrics, on: day)
                        try result.markets[key.territory, default: Metrics()].add(metrics, on: day)
                        try result.sources[key.source, default: Metrics()].add(metrics, on: day)
                    }
                }
                try result.total.add(daily, on: day)
                result.daily[day] = daily.counts.compactMapValues(\.observed)
                entries["observedCounts"] = .object(Dictionary(uniqueKeysWithValues: Metric.allCases.map {
                    ($0.rawValue, daily.counts[$0]?.observed.map(JSONValue.int) ?? .null)
                }))
            }
            result.coverage[day] = .object(entries)
        }
        if !result.complete {
            result.markets = [:]
            result.sources = [:]
        }
        return result
    }

    enum Metric: String, CaseIterable {
        case impressions, productPageViews, firstTimeDownloads
        case firstTimeDownloadsNoPage, firstTimeDownloadsProductPage
    }

    struct Counts {
        var sum = 0
        var rows = 0
        var unavailable = 0
        var days = Set<String>()

        var observed: Int? { rows > 0 && unavailable == 0 ? sum : nil }

        mutating func add(_ value: Int) throws {
            let (next, overflow) = sum.addingReportingOverflow(value)
            guard !overflow else { throw OpsError(code: .integrityError, message: "Report count overflow.") }
            sum = next
        }
    }

    struct Metrics {
        var counts: [Metric: Counts] = [:]
        var hasPrimaryCounts: Bool {
            [.impressions, .productPageViews, .firstTimeDownloads].allSatisfy { counts[$0]?.observed != nil }
        }

        mutating func record(_ metric: Metric, _ value: Int?) throws {
            counts[metric, default: Counts()].rows += 1
            if let value { try counts[metric]?.add(value) }
            else { counts[metric]?.unavailable += 1 }
        }

        mutating func add(_ group: Metrics, on date: String) throws {
            for (metric, cell) in group.counts {
                try counts[metric, default: Counts()].add(cell.sum)
                counts[metric]?.rows += cell.rows
                counts[metric]?.unavailable += cell.unavailable
                counts[metric]?.days.insert(date)
            }
        }

        func json(excluding gaps: Set<Metric>) -> JSONValue {
            var result: [String: JSONValue] = [:]
            for metric in Metric.allCases {
                let count = counts[metric] ?? Counts()
                result[metric.rawValue] = [
                    "observedCounts": count.observed.map(JSONValue.int) ?? .null,
                    "hasNoRowDates": .bool(gaps.contains(metric)),
                    "rows": .int(count.rows), "daysWithRows": .int(count.days.count),
                    "unavailableRows": .int(count.unavailable)
                ]
            }
            func ratio(_ metric: Metric) -> JSONValue {
                guard !gaps.contains(metric), !gaps.contains(.impressions),
                      let n = counts[metric]?.observed, let d = counts[.impressions]?.observed, d > 0 else { return .null }
                return .double(Double(n) / Double(d))
            }
            result["pageViewEventsPerImpression"] = ratio(.productPageViews)
            result["firstTimeDownloadsPerImpression"] = ratio(.firstTimeDownloads)
            return .object(result)
        }

        func delta(from baseline: Metrics, excluding gaps: Set<Metric>) -> JSONValue {
            var result: [String: JSONValue] = [:]
            for metric in Metric.allCases {
                if !gaps.contains(metric), let a = baseline.counts[metric]?.observed, let b = counts[metric]?.observed {
                    result[metric.rawValue] = .int(b - a)
                } else { result[metric.rawValue] = .null }
            }
            return .object(result)
        }
    }
}
