import Foundation

extension AcquisitionAnalysis {
    // Keep coverage outside the requested windows compact, including long
    // stretches of sparse history that can affect the suggested fallback.
    struct MatureDates {
        var days = IndexSet()

        private static func index(_ date: Date) -> Int {
            Int((date.timeIntervalSince(.distantPast) / 86_400).rounded())
        }

        mutating func cover(after first: String, through last: String) {
            guard let start = AcquisitionScope.parse(first), let end = AcquisitionScope.parse(last) else { return }
            days.insert(integersIn: (Self.index(start) + 1)...Self.index(end))
        }

        mutating func select(_ batch: Selected) {
            let index = Self.index(batch.day.date)
            if batch.mature { days.insert(index) }
            else { days.remove(index) }
        }

        var latest: JSONValue {
            days.last.map { .string(AcquisitionScope.shift(.distantPast, $0)) } ?? .null
        }

        func contiguousEnd(_ scope: AcquisitionScope) -> JSONValue {
            guard scope.exposureDate == nil, let end = AcquisitionScope.parse(scope.end),
                  scope.baselineEnd == AcquisitionScope.shift(end, -scope.days) else { return .null }
            let limit = Self.index(end)
            for range in days.rangeView.reversed() {
                let last = min(limit, range.upperBound - 1)
                if last - range.lowerBound + 1 >= 2 * scope.days {
                    return .string(AcquisitionScope.shift(.distantPast, last))
                }
            }
            return .null
        }
    }

    struct ReportChain: Hashable {
        let family: Family
        let request: String
        let report: String
    }

    struct DailyInventory {
        private var downloaded = [String: String]()
        private var listed = [String: String]()
        private var anchors = [String: String]()
        private var listings = [(id: String, processing: String, dates: [String: String])]()

        mutating func record(_ batch: Batch, dates: [String: String]?) throws {
            let id = batch.instanceID
            let invalid = OpsError(code: .integrityError, message: "Inconsistent DAILY instance inventory.")
            if let date = listed[id], date != batch.processingDate { throw invalid }
            downloaded[id] = batch.processingDate
            let mature = AcquisitionScope.shift(batch.processingDay, -batch.family.lag)
            if batch.days.keys.contains(where: { $0 >= mature && $0 < batch.processingDate }) {
                anchors[id] = mature
            }
            guard let dates else { return }
            guard dates[id] == batch.processingDate, dates.count <= 1_000 else { throw invalid }
            for (instance, date) in dates {
                guard !instance.isEmpty, AcquisitionScope.parse(date) != nil,
                      downloaded[instance] == nil || downloaded[instance] == date,
                      listed[instance] == nil || listed[instance] == date else { throw invalid }
                listed[instance] = date
            }
            listings.append((id, batch.processingDate, dates))
        }

        func verifiedSpans() -> [(first: String, last: String, id: String, processing: String)] {
            // A skipped download splits the range. Never bridge two unrelated
            // listings or infer coverage from a header without app rows on both sides.
            let missing = Set(listed.compactMap { downloaded[$0.key] == $0.value ? nil : $0.value })
            var spans = [(String, String, String, String)]()
            for witness in listings {
                let endpoints = witness.dates.compactMap { id, date -> (String, String)? in
                    guard date <= witness.processing, let anchor = anchors[id] else { return nil }
                    return (date, anchor)
                }
                guard endpoints.count >= 2 else { continue }
                let anchorsByDate = Dictionary(endpoints, uniquingKeysWith: min)
                var start: String?, end: String?
                func finish() {
                    if let start, let end, start < end { spans.append((start, end, witness.id, witness.processing)) }
                }
                for date in missing.union(anchorsByDate.keys).sorted() {
                    guard let day = anchorsByDate[date], !missing.contains(date) else {
                        finish()
                        start = nil
                        continue
                    }
                    if start == nil { start = day }
                    end = day
                }
                finish()
            }
            return spans
        }
    }
}
