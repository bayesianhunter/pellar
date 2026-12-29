import CryptoKit
import Foundation
import PellarCore
import PellarExecution
import Testing
import zlib
@testable import PellarCLI

private struct DetailedSegments: SignedSegmentDownloading {
    let data: [Data]
    func download(url: URL, rangeStart: Int64?) async throws -> SignedSegmentResponse {
        let index = try #require(Int(url.lastPathComponent))
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data[index].write(to: temp)
        return .init(statusCode: 200, headers: [:], temporaryFile: temp)
    }
}

private extension JSONValue {
    subscript(_ key: String) -> JSONValue {
        guard case .object(let fields) = self, let value = fields[key] else { return .null }
        return value
    }

    var items: [JSONValue] {
        guard case .array(let values) = self else { return [] }
        return values
    }

    func page(_ title: String) -> JSONValue {
        items.first { $0["pageTitle"] == .string(title) } ?? .null
    }
}

@Suite("Detailed acquisition by page")
struct PageReportTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private static let discovery = ["Date", "App Name", "App Apple Identifier", "Event", "Page Type", "Page Title", "Source Type",
        "Source Info", "Campaign", "Engagement Type", "Device", "Platform Version", "Territory", "Counts", "Unique Counts"]
    private static let downloads = ["Date", "App Name", "App Apple Identifier", "Download Type", "App Version", "Device",
        "Platform Version", "Source Type", "Source Info", "Campaign", "Page Type", "Page Title", "Pre-Order", "Territory", "Counts"]

    /// Synthetic Detailed rows in Apple's column order.
    private func view(_ date: String, _ event: String, _ count: String, title: String = "Fast notes",
                      type: String = "Product page", source: String = "App Store search", market: String = "AA", app: String = "123") -> String {
        [date, "Synthetic", app, event, type, title, source, "", "", "", "iPhone", "iOS 26.0", market, count, "999"].joined(separator: "\t")
    }

    private func get(_ date: String, _ kind: String, _ count: String, title: String = "Fast notes",
                     type: String = "Product page", source: String = "App Store search", market: String = "AA") -> String {
        [date, "Synthetic", "123", kind, "1.0", "iPhone", "iOS 26.0", source, "", "", type, title, "", market, count].joined(separator: "\t")
    }

    private func download(_ id: String, processing: String, downloads: Bool = false, granularity: String = "WEEKLY",
                          detailed: Bool = true, rows: [String]) async throws -> String {
        let header = detailed ? (downloads ? Self.downloads : Self.discovery)
            : ["Date", "App Apple Identifier", "Territory", "Device", "Source Type", "Page Type", downloads ? "Download Type" : "Event", "Counts"]
        let name = (downloads ? "App Downloads " : "App Store Discovery and Engagement ") + (detailed ? "Detailed" : "Standard")
        let category = downloads ? "COMMERCE" : "APP_STORE_ENGAGEMENT"
        let report = #"{"id":"report-\#(id)","attributes":{"name":"\#(name)","category":"\#(category)"}}"#
        let instance = #"{"id":"\#(id)","attributes":{"granularity":"\#(granularity)","processingDate":"\#(processing)"}}"#
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data(([header.joined(separator: "\t")] + rows).joined(separator: "\n").utf8)
        let file = root.appendingPathComponent(UUID().uuidString)
        let gz = try #require(gzopen(file.path, "wb"))
        let n = bytes.withUnsafeBytes { gzwrite(gz, $0.baseAddress, UInt32($0.count)) }
        #expect(gzclose(gz) == Z_OK && n == bytes.count)
        let compressed = try Data(contentsOf: file)
        let md5 = Insecure.MD5.hash(data: compressed).map { String(format: "%02x", $0) }.joined()
        let wire = ScriptedTransport(bodies: [
            #"{"data":{"id":"request","attributes":{"accessType":"ONGOING"}}}"#,
            "{\"data\":[\(report)]}", "{\"data\":\(report)}", "{\"data\":[\(instance)]}", "{\"data\":\(instance)}",
            #"{"data":[{"id":"part","attributes":{"checksum":"\#(md5)","sizeInBytes":\#(compressed.count),"url":"https://example.invalid/0"}}]}"#
        ])
        let dir = root.appendingPathComponent(id)
        let response = await runReportsCLI(["download", "--request", "request", "--report", "report-" + id,
            "--instance", id, "--output", dir.path, "--json"], transport: wire, downloader: DetailedSegments(data: [compressed]))
        try #require(response.0 == 0)
        return dir.appendingPathComponent("manifest.json").path
    }

    private func pages(_ args: [String], _ manifests: [String], exit: Int32 = 0) async throws -> Envelope {
        let wire = ScriptedTransport(bodies: [])
        let (code, result, _) = await runReportsCLI(["pages", "--app", "123", "--json"] + args + manifests.flatMap { ["--manifest", $0] },
                                                    transport: wire)
        #expect(wire.requests.isEmpty)
        #expect(code == exit, "\(String(describing: result.error))")
        return result
    }

    @Test("Pages keep delivered counts, unknown periods and unattributable search results apart")
    func weeklyPages() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let week1 = try await download("v1", processing: "2026-04-10", rows: [
            view("2026-04-06", "Impression", "40", title: "No page", type: "No page"),
            view("2026-04-06", "Page view", "7"), view("2026-04-06", "Page view", "3", source: "Web referrer"),
            view("2026-04-06", "Page view", "5", title: "Default product page"),
            view("2026-04-06", "Page view", "<5", market: "BB"), view("2026-04-06", "Page view", "9", market: "BB", app: "123"),
            view("2026-04-06", "Tap", "<5")
        ])
        let week2 = try await download("v2", processing: "2026-04-17", rows: [view("2026-04-13", "Page view", "2")])
        let gets = try await download("d1", processing: "2026-04-10", downloads: true, rows: [
            get("2026-04-06", "First-time download", "2"), get("2026-04-06", "Redownload", "1"),
            get("2026-04-06", "First-time download", "4", title: "No page", type: "No page")
        ])
        let all = try await pages([], [week1, week2, gets])
        let data = try #require(all.data)
        #expect(all.command == "pellar reports pages")
        #expect(data["schemaVersion"] == "pellar/page-acquisition/1.0.0")
        #expect(data["granularity"] == "WEEKLY")
        #expect(data["observedPageTitles"] == ["Default product page", "Fast notes", "No page"])
        #expect(data["missingFamilies"] == [["date": "2026-04-13", "family": "downloads"]])
        let page = data["pages"].page("Fast notes")
        #expect(page["attributable"] == true)
        #expect(page["observedTotals"] == ["discovery": ["Page view": 21], "downloads": ["First-time download": 2, "Redownload": 1]])
        let suppressed = page["rows"].items.first { $0["date"] == "2026-04-06" && $0["sourceType"] == "App Store search" && $0["label"] == "Page view" }
        #expect(suppressed?["suppressedRows"] == 1)
        let hidden = page["rows"].items.first { $0["label"] == "Tap" }
        #expect(hidden?["counts"] == .null && hidden?["suppressedRows"] == 1)
        #expect(page["suppressedRows"] == 2)
        #expect(data["periods"].items.first?["discovery"]["provisional"] == false)
        #expect(data["pages"].page("No page")["attributable"] == false)
        #expect(data["pages"].page("No page")["observedTotals"] == ["discovery": ["Impression": 40], "downloads": ["First-time download": 4]])

        let filtered = try #require(try await pages(["--page-title", "Fast notes", "--territory", "AA"], [week1, week2, gets]).data)
        #expect(filtered["pages"].items.map { $0["pageTitle"] } == ["Fast notes"])
        #expect(filtered["pages"].page("Fast notes")["observedTotals"]["discovery"] == ["Page view": 12])
        #expect(filtered["observedPageTitles"] == data["observedPageTitles"])

        let none = try #require(try await pages(["--page-title", "Renamed"], [week1]).data)
        #expect(none["status"] == "no_rows")
        #expect(none["pages"] == [])

        let saved = root.appendingPathComponent("pages.json")
        let first = try await pages(["--output", saved.path], [week1])
        #expect(first.data?["artifacts"] == ["reportPath": .string(saved.standardizedFileURL.path)])
        let mode = try FileManager.default.attributesOfItem(atPath: saved.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        _ = try await pages(["--output", saved.path], [week1], exit: 78)
        #expect(throws: OpsError.self) { try AcquisitionReportCommand.restored(appID: "123", resume: saved.path) }
    }

    @Test("Daily periods processed before Apple's completion lag are provisional")
    func provisionalDaily() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let early = try await download("d-views", processing: "2026-04-08", granularity: "DAILY", rows: [view("2026-04-06", "Page view", "3")])
        let gets = try await download("d-gets", processing: "2026-04-08", downloads: true, granularity: "DAILY",
                                      rows: [get("2026-04-06", "First-time download", "1")])
        let silent = try await download("d-empty", processing: "2026-04-09", downloads: true, granularity: "DAILY", rows: [])
        let data = try #require(try await pages([], [early, gets, silent]).data)
        #expect(data["granularity"] == "DAILY")
        #expect(data["emptyInstances"] == [["instanceID": "d-empty", "family": "downloads", "processingDate": "2026-04-09"]])
        #expect(data["periods"].items.first?["downloads"]["instanceID"] == "d-gets")
        #expect(data["periods"].items.first?["discovery"]["provisional"] == true)
        #expect(data["periods"].items.first?["downloads"]["provisional"] == false)
    }

    @Test("A later instance for the same period replaces it, even when it removes a page's last row")
    func correction() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await download("old", processing: "2026-04-10", rows: [
            view("2026-04-06", "Page view", "7"), view("2026-04-06", "Page view", "5", title: "Default product page")
        ])
        let corrected = try await download("new", processing: "2026-04-12", rows: [
            view("2026-04-06", "Page view", "6", title: "Default product page")
        ])
        let data = try #require(try await pages([], [original, corrected]).data)
        #expect(data["pages"].items.map { $0["pageTitle"] } == ["Default product page"])
        #expect(data["pages"].page("Default product page")["observedTotals"] == ["discovery": ["Page view": 6]])
        #expect(data["periods"] == [["date": "2026-04-06", "discovery": ["instanceID": "new", "processingDate": "2026-04-12", "superseded": ["old"], "provisional": false],
                                     "downloads": .null]])
    }

    @Test("Only a named page is attributable. Notifications, empty and missing titles keep their counts without a page")
    func attribution() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await download("n", processing: "2026-04-10", rows: [
            view("2026-04-06", "Impression", "4", title: "", type: "Notification"),
            view("2026-04-06", "Impression", "3", title: "Default product page", type: "Notification"),
            view("2026-04-06", "Page view", "2", title: ""), view("2026-04-06", "Page view", "1", title: "No page"),
            view("2026-04-06", "Page view", "8", title: "Spring event", type: "In-app event"), view("2026-04-06", "Page view", "7")
        ])
        let rows = try #require(try await pages([], [source]).data)["pages"].items
        let expected: [(type: String, title: String, attributable: JSONValue, count: JSONValue)] = [
            ("In-app event", "Spring event", true, 8), ("Notification", "", false, 4), ("Notification", "Default product page", false, 3),
            ("Product page", "", false, 2), ("Product page", "Fast notes", true, 7), ("Product page", "No page", false, 1)]
        #expect(rows.map { $0["pageType"] } == expected.map { .string($0.type) })
        #expect(rows.map { $0["pageTitle"] } == expected.map { .string($0.title) })
        #expect(rows.map { $0["attributable"] } == expected.map(\.attributable))
        #expect(rows.map { $0["rows"].items.first?["counts"] } == expected.map(\.count))
    }

    @Test("Two instances with one processingDate are refused even when a later revision replaces both")
    func supersededTie() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await download("a", processing: "2026-04-10", rows: [view("2026-04-06", "Page view", "7")])
        let twin = try await download("b", processing: "2026-04-10", rows: [view("2026-04-06", "Page view", "8")])
        let latest = try await download("c", processing: "2026-04-12", rows: [view("2026-04-06", "Page view", "9")])
        for inputs in [[first, twin, latest], [latest, twin, first]] {
            let refused = try await pages([], inputs, exit: 81)
            #expect(refused.error?.message.contains("same processingDate") == true)
        }
        // The same dates in different families or on different days are separate revisions.
        let gets = try await download("d", processing: "2026-04-10", downloads: true, rows: [get("2026-04-06", "Redownload", "1")])
        let next = try await download("e", processing: "2026-04-10", rows: [view("2026-04-07", "Page view", "1")])
        #expect(try await pages([], [first, latest, gets, next]).ok)
    }

    @Test("Mixed granularity, Standard rows, another app and Detailed input to the daily comparison are refused")
    func refusals() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let weekly = try await download("w", processing: "2026-04-10", rows: [view("2026-04-06", "Page view", "7")])
        let monthly = try await download("m", processing: "2026-05-05", granularity: "MONTHLY", rows: [view("2026-04-01", "Page view", "30")])
        let standard = try await download("s", processing: "2026-04-10", detailed: false,
                                          rows: ["2026-04-06\t123\tAA\tiPhone\tApp Store search\tProduct page\tPage view\t7"])
        let foreign = try await download("f", processing: "2026-04-10", rows: [view("2026-04-06", "Page view", "7", app: "456")])
        let late = try await download("l", processing: "2026-04-10", rows: [view("2026-04-20", "Page view", "7")])
        let twin = try await download("t", processing: "2026-04-10", rows: [view("2026-04-06", "Page view", "8")])
        for (inputs, needle) in [([weekly, monthly], "one granularity"), ([standard], "reports acquisition"),
                                 ([foreign], "app ID"), ([late], "after processingDate"), ([weekly, twin], "same processingDate")] {
            let refused = try await pages([], inputs, exit: 81)
            #expect(refused.error?.message.contains(needle) == true, "\(String(describing: refused.error?.message))")
        }
        _ = try await pages([], [], exit: 64)
        _ = try await pages(["--page-title", "A", "--page-title", "A"], [weekly], exit: 64)
        let (code, result, _) = await runReportsCLI(["acquisition", "--app", "123", "--days", "1", "--end", "2026-04-06",
                                                     "--manifest", weekly, "--json"], transport: ScriptedTransport(bodies: []))
        #expect(code == 81)
        #expect(result.error?.message.contains("reports pages") == true)
    }
}
