import CryptoKit
import Foundation
import PellarCore
import PellarExecution
import Testing
import zlib

private struct Segments: SignedSegmentDownloading {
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
        guard case .object(let fields) = self, let value = fields[key] else {
            Issue.record("Missing \(key)")
            return .null
        }
        return value
    }

    func group(_ label: String) throws -> JSONValue {
        guard case .array(let groups) = self else { throw CocoaError(.fileReadCorruptFile) }
        return try #require(groups.first { $0["value"] == .string(label) })
    }
}

@Suite("Offline acquisition through the reports CLI")
struct AcquisitionReportTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let scope = ["--days", "1", "--exposure-date", "2026-04-02", "--device", "Phone"]
    private let search = "App Store search"

    private func date(_ day: Int) -> String { String(format: "2026-04-%02d", day) }

    private func row(_ day: Int, _ label: String, _ count: String, market: String = "AA",
                     device: String = "Phone", source: String = "App Store search", page: String = "Product page") -> String {
        "\(date(day))\t123\t\(market)\t\(device)\t\(source)\t\(page)\t\(label)\t\(count)\t999"
    }

    private func download(_ id: String, processing: Int = 6, downloads: Bool = false,
                          segments: [[String]], variant: String = "Standard", granularity: String = "DAILY",
                          access: String? = "ONGOING", reportID: String? = nil, other: [String: Int] = [:]) async throws -> String {
        let label = downloads ? "Download Type" : "Event"
        let header = "\u{feff}Date\tApp Apple Identifier\tTerritory\tDevice\tSource Type\tPage Type\t\(label)\tCounts\tUnique Counts"
        let name = (downloads ? "App Downloads " : "App Store Discovery and Engagement ") + variant
        let category = downloads ? "COMMERCE" : "APP_STORE_ENGAGEMENT"
        let reportID = reportID ?? "report-" + id
        let requestID = access == "ONE_TIME_SNAPSHOT" ? "snapshot" : "request"
        let report = #"{"id":"\#(reportID)","attributes":{"name":"\#(name)","category":"\#(category)"}}"#
        func reference(_ id: String, _ day: Int) -> String {
            #"{"id":"\#(id)","attributes":{"granularity":"\#(granularity)","processingDate":"\#(date(day))"}}"#
        }
        let instance = reference(id, processing)
        let inventory = ([instance] + other.map { reference($0.key, $0.value) }).joined(separator: ",")
        let attributes = access.map { #"{"accessType":"\#($0)"}"# } ?? "{}"
        var payloads = [Data](), metadata = [String]()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (index, rows) in segments.enumerated() {
            let bytes = Data(([header] + rows).joined(separator: "\r\n").utf8)
            let file = root.appendingPathComponent(UUID().uuidString)
            let gz = try #require(gzopen(file.path, "wb"))
            let n = bytes.withUnsafeBytes { gzwrite(gz, $0.baseAddress, UInt32($0.count)) }
            let result = gzclose(gz)
            #expect(n == bytes.count && result == Z_OK)
            let compressed = try Data(contentsOf: file)
            let md5 = Insecure.MD5.hash(data: compressed).map { String(format: "%02x", $0) }.joined()
            metadata.append(#"{"id":"part-\#(index)","attributes":{"checksum":"\#(md5)","sizeInBytes":\#(compressed.count),"url":"https://example.invalid/\#(index)"}}"#)
            payloads.append(compressed)
        }
        let wire = ScriptedTransport(bodies: [
            #"{"data":{"id":"\#(requestID)","attributes":\#(attributes)}}"#,
            "{\"data\":[\(report)]}", "{\"data\":\(report)}",
            "{\"data\":[\(inventory)]}", "{\"data\":\(instance)}",
            "{\"data\":[\(metadata.joined(separator: ","))]}"
        ])
        let dir = root.appendingPathComponent(id)
        let response = await runReportsCLI(["download", "--request", requestID, "--report", reportID,
            "--instance", id, "--output", dir.path, "--json"], transport: wire, downloader: Segments(data: payloads))
        try #require(response.0 == 0)
        return dir.appendingPathComponent("manifest.json").path
    }

    private func run(_ args: [String], _ manifests: [String] = [], exit: Int32 = 0, app: String = "123") async throws -> JSONValue {
        let wire = ScriptedTransport(bodies: [])
        let options = ["acquisition", "--app", app, "--json", "--non-interactive"] + args + manifests.flatMap { ["--manifest", $0] }
        let (code, result, _) = await runReportsCLI(options, transport: wire)
        #expect(wire.requests.isEmpty)
        #expect(result.command == "pellar reports acquisition")
        try #require(code == exit, "\(String(describing: result.error))")
        return result.data ?? .null
    }

    @Test("an offline store review rechecks original acquisition inputs and refuses a different country")
    func combinedAssessment() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let views = try await download("views", segments: [[
            row(1, "Impression", "10"), row(1, "Page view", "1"), row(3, "Impression", "20"), row(3, "Page view", "3")
        ]])
        let downloads = try await download("downloads", downloads: true, segments: [[
            row(1, "First-time download", "1"), row(3, "First-time download", "3")
        ]])
        let args = ["--app", "123", "--country", "AA", "--history", root.path]
        _ = try await runStore(["observe"] + args + ["--term", "a+b & 记录", "--competitor", "456"], http: publicStoreHTTP(time: 100))
        for country in ["AA", "BB"] {
            let packet = root.appendingPathComponent(country + ".json")
            let data = try await run(scope + ["--territory", country, "--output", packet.path], [views, downloads])
            guard case .object(var edited) = data else { Issue.record("Missing comparison"); return }
            edited["delta"] = ["firstTimeDownloads": 999]
            edited["continuations"] = ["compare": ["do-not-trust"]]
            try CanonicalJSON.data(for: edited).write(to: packet)
            let review = try await runStore(["assess"] + args + ["--acquisition", packet.path], exit: country == "AA" ? 0 : 64)
            if country == "AA" {
                #expect(review["acquisition"]["status"] == "observed")
                #expect(review["acquisition"]["delta"]["firstTimeDownloads"] == 2)
                #expect(review["acquisition"]["continuations"] == data["continuations"])
                #expect(review["acquisition"]["artifacts"] == ["comparisonPath": .string(packet.standardizedFileURL.path)])
            }
        }
        let pending = root.appendingPathComponent("pending.json")
        let saved = try await run(scope + ["--territory", "AA", "--output", pending.path], [views])
        let review = try await runStore(["assess"] + args + ["--acquisition", pending.path])
        #expect(review["acquisition"]["status"] == "pending")
        #expect(review["acquisition"]["continuations"] == saved["continuations"])
        #expect(review["acquisition"]["delta"] == .null)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: views))
        _ = try await runStore(["assess"] + args + ["--acquisition", root.appendingPathComponent("AA.json").path], exit: 81)
    }

    @Test("a pending packet resumes with all segments, excluding exposure and replacing whole dates before filtering")
    func followUp() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await download("snapshot", processing: 5, segments: [[
            row(1, "Impression", "20"), row(1, "Page view", "4"), row(2, "Impression", "900"),
            row(3, "Impression", "500"), row(3, "Page view", "50", market: "BB")
        ]])
        let downloads = try await download("downloads", processing: 5, downloads: true, segments: [[
            row(1, "First-time download", "2"), row(3, "First-time download", "4", page: "No page"),
            row(3, "First-time download", "1", source: "Another source"), row(3, "Auto-update", "80"),
            row(3, "Redownload", "20"), row(3, "Restore", "2"), row(3, "First-time download", "99", device: "Desktop")
        ]])
        let packet = root.appendingPathComponent("before.json")
        let pending = try await run(scope + ["--output", packet.path], [original, downloads])
        #expect(pending["status"] == "pending")
        #expect(pending["current"]["metrics"] == .null)
        #expect(pending["current"]["coverage"]["2026-04-03"]["discovery"]["status"] == "provisional")
        #expect(pending["delta"] == .null)
        let saved = try Data(contentsOf: packet)
        let permissions = try FileManager.default.attributesOfItem(atPath: packet.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
        let replacement = try await download("ongoing", segments: [
            [row(3, "Impression", "15"), row(3, "Page view", "88", page: "Developer page")],
            [row(3, "Impression", "25"), row(3, "Page view", "6"), row(3, "Tap", "22")]
        ])
        let resume = ["--resume", packet.path]
        let observed = try await run(resume, [replacement])
        #expect(observed["status"] == "observed")
        #expect(observed["baseline"]["end"] == "2026-04-01")
        #expect(observed["current"]["start"] == "2026-04-03")
        #expect(observed["baseline"]["coverage"]["2026-04-01"]["discovery"]["instanceID"] == "snapshot")
        #expect(observed["current"]["coverage"]["2026-04-03"]["discovery"]["instanceID"] == "ongoing")
        #expect(observed["current"]["metrics"]["impressions"]["observedCounts"] == 40)
        #expect(observed["current"]["metrics"]["productPageViews"]["observedCounts"] == 6)
        #expect(observed["current"]["metrics"]["firstTimeDownloads"]["observedCounts"] == 5)
        #expect(observed["delta"]["firstTimeDownloads"] == 3)
        #expect(try observed["byTerritory"].group("AA")["delta"]["impressions"] == 20)
        #expect(try observed["bySource"].group(search)["current"]["firstTimeDownloadsPerImpression"] == 0.1)
        #expect(try observed["bySource"].group(search)["current"]["firstTimeDownloadsNoPage"]["observedCounts"] == 4)
        #expect(try observed["bySource"].group("Another source")["baseline"] == .null)
        #expect(try observed["bySource"].group("Another source")["delta"]["firstTimeDownloads"] == .null)
        let fresh = try await run(scope, [replacement, downloads, original])
        #expect(observed == fresh)
        _ = try await run(resume + ["--output", packet.path], exit: 78)
        #expect(try Data(contentsOf: packet) == saved)
        _ = try await run(resume + ["--days", "1"], exit: 64)
        _ = try await run(resume, exit: 81, app: "456")
        let path = URL(fileURLWithPath: original)
        try (Data(contentsOf: path) + Data(" ".utf8)).write(to: path)
        _ = try await run(resume, exit: 81)
    }

    @Test("a missing date stays pending despite later mature dates and has a separate contiguous fallback")
    func missingDate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let views = try await download("v", processing: 9, segments: [(1...4).map { row($0, "Impression", "11") }])
        let downloads = try await download("d", processing: 9, downloads: true, segments: [[1, 2, 4].map { row($0, "First-time download", "1") }])
        let result = try await run(["--end", "2026-04-04", "--days", "1"], [views, downloads])
        #expect(result["latestCompleteEventDate"]["common"] == "2026-04-04")
        #expect(result["latestContiguousEnd"] == "2026-04-02")
        #expect(result["baseline"]["coverage"]["2026-04-03"]["downloads"]["status"] == "missing")
        #expect(result["baseline"]["metrics"] == .null)
        #expect(result["status"] == "pending")
        #expect(result["delta"] == .null)
        #expect(result["comparableDays"] == .null)
    }

    @Test("snapshot gaps exclude both dates per metric while suppressed, filtered and explicit zero counts stay distinct")
    func snapshotPairs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let views = try await download("v", processing: 18, segments: [(1...14).flatMap {
            [row($0, "Impression", "10"), row($0, "Page view", "1")]
        }], access: "ONE_TIME_SNAPSHOT")
        let rows = (1...14).filter { ![9, 10].contains($0) }.map { day in
            row(day, "First-time download", day == 11 ? "0" : day == 12 ? "<5" : "2", market: day == 13 ? "BB" : "AA")
        }
        let downloads = try await download("d", processing: 18, downloads: true, segments: [rows], access: "ONE_TIME_SNAPSHOT")
        let args = ["--end", date(14), "--days", "7", "--territory", "AA"]
        let result = try await run(args, [views, downloads])
        #expect(result["status"] == "insufficient")
        #expect(result["latestContiguousEnd"] == .string(date(14)))
        for day in [9, 10] {
            let item = result["current"]["coverage"][date(day)]
            #expect(item["downloads"]["status"] == "no_rows")
            #expect(item["downloads"]["noRowsBasis"] == "snapshot")
            #expect(item["observedCounts"]["firstTimeDownloads"] == .null)
        }
        #expect(result["current"]["coverage"][date(13)]["downloads"]["status"] == "complete")
        #expect(result["delta"]["firstTimeDownloads"] == .null)
        let metrics = result["comparableDays"]["metrics"]
        #expect(metrics["impressions"]["matchedDays"] == 7)
        #expect(metrics["productPageViews"]["delta"] == 0)
        let matched = metrics["firstTimeDownloads"]
        #expect(matched["pairs"] == [
            ["baseline": "2026-04-01", "current": "2026-04-08"],
            ["baseline": "2026-04-04", "current": "2026-04-11"],
            ["baseline": "2026-04-07", "current": "2026-04-14"]
        ])
        #expect(matched["matchedDays"] == 3)
        #expect(matched["coverage"] == .double(3.0 / 7))
        #expect(matched["baseline"] == 6)
        #expect(matched["current"] == 4)
        #expect(matched["delta"] == -2)
        let outside = try await run(["--end", date(15), "--days", "7"], [views, downloads])
        #expect(outside["status"] == "pending")
        #expect(outside["current"]["coverage"][date(15)]["downloads"]["status"] == "missing")
        let later = try await run(["--end", date(30), "--days", "7"], [views, downloads])
        #expect(later["latestContiguousEnd"] == .string(date(14)))
        let corrected = try await download("new", processing: 19, downloads: true, segments: [[row(9, "First-time download", "3")]])
        let revised = try await run(args, [views, downloads, corrected])
        #expect(revised["current"]["coverage"][date(9)]["downloads"]["noRowsBasis"] == .null)
        #expect(revised["comparableDays"]["metrics"]["firstTimeDownloads"]["matchedDays"] == 4)
    }

    @Test("resume can bind an older snapshot to a same-app request listing once and assessment verifies the listing")
    func snapshotListing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let views = try await download("v", processing: 10, segments: [(1...6).map { row($0, "Impression", "1") }], access: nil)
        let downloads = try await download("d", processing: 10, downloads: true, segments: [
            [1, 2, 5, 6].map { row($0, "First-time download", "2") }
        ], access: nil)
        let raw = root.appendingPathComponent("raw.json"), bound = root.appendingPathComponent("bound.json")
        let listing = root.appendingPathComponent("requests.json")
        let args = ["--end", date(6), "--days", "3", "--territory", "AA"]
        let inputs = [views, downloads]
        let pending = try await run(args + ["--output", raw.path], inputs)
        #expect(pending["status"] == "pending")
        let evidence = #"{"ok":true,"command":"pellar reports requests list","data":{"appId":"123","items":[{"id":"request","accessType":"ONE_TIME_SNAPSHOT"}]}}"#
        let list = ["--requests", listing.path]
        try Data(evidence.replacingOccurrences(of: "123", with: "456").utf8).write(to: listing)
        _ = try await run(args + list, inputs, exit: 81)
        try Data(evidence.utf8).write(to: listing)
        let verified = try await run(["--resume", raw.path, "--output", bound.path] + list)
        #expect(verified["status"] == "insufficient")
        #expect(verified["current"]["coverage"][date(4)]["downloads"]["noRowsBasis"] == "snapshot")
        let resume = ["--resume", bound.path]
        let direct = try await run(args + list, inputs)
        #expect(try await run(resume) == direct)
        _ = try await run(resume + list, exit: 64)
        let ongoing = try await download("o", processing: 12, downloads: true, segments: [[row(4, "Redownload", "1")]])
        _ = try await run(resume, [ongoing], exit: 81)
        let market = ["--app", "123", "--country", "AA", "--history", root.appendingPathComponent("history").path]
        _ = try await runStore(["observe"] + market + ["--term", "a+b & 记录", "--competitor", "456"], http: publicStoreHTTP(time: 100))
        let assess = ["assess"] + market + ["--acquisition", bound.path]
        let result = try await runStore(assess)
        #expect(result["acquisition"]["comparableDays"] == verified["comparableDays"])
        try Data((evidence + "\n").utf8).write(to: listing)
        _ = try await run(resume, exit: 81)
        _ = try await runStore(assess, exit: 81)
    }

    @Test("a continuous DAILY inventory needs both anchors and every listed download in the same report")
    func ongoingInventory() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let views = try await download("v", processing: 9, segments: [(1...6).map { row($0, "Impression", "1") }])
        let first = try await download("first", processing: 4, downloads: true, segments: [
            [1, 2].map { row($0, "First-time download", "2") }
        ], reportID: "daily")
        let last = try await download("last", processing: 7, downloads: true, segments: [
            [5, 6].map { row($0, "First-time download", "3") }
        ], reportID: "daily", other: ["first": 4, "middle": 5, "outside": 9])
        let args = ["--end", date(5), "--days", "2"]
        let pending = try await run(args, [views, first, last])
        #expect(pending["status"] == "pending")
        let foreign = try await download("foreign", processing: 5, downloads: true, segments: [[]])
        #expect(try await run(args, [views, first, last, foreign])["status"] == "pending")
        let empty = try await download("middle", processing: 5, downloads: true, segments: [[]], reportID: "daily")
        #expect(try await run(args, [views, last, empty])["status"] == "pending")
        let closed = try await run(args, [views, first, last, empty])
        #expect(closed["status"] == "insufficient")
        for (key, day) in [("baseline", 3), ("current", 4)] {
            let gap = closed[key]["coverage"][date(day)]
            #expect(gap["downloads"]["noRowsBasis"] == "daily_inventory")
            #expect(gap["observedCounts"]["firstTimeDownloads"] == .null)
        }
        let later = try await download("later", processing: 12, downloads: true,
            segments: [[row(10, "First-time download", "1")]], reportID: "daily")
        #expect(try await run(args, [first, views, last, empty, later])["status"] == "insufficient")
        let conflict = try await download("conflict", processing: 13, downloads: true,
            segments: [[]], reportID: "daily", other: ["first": 6])
        _ = try await run(args, [views, first, last, conflict], exit: 81)
    }

    @Test("weekday slots precede filtering and omit unmatched weekdays even across an excluded release day")
    func weekdaySlots() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let views = try await download("v", processing: 21, segments: [(1...17).map { row($0, "Impression", "1") }])
        let downloads = try await download("d", processing: 21, downloads: true, segments: [(1...17).map {
            row($0, "First-time download", $0 == 10 ? "<5" : String($0))
        }])
        let result = try await run(["--days", "8", "--exposure-date", date(9)], [views, downloads])
        let matched = result["comparableDays"]
        #expect(matched["calendarPairs"] == 7)
        #expect(matched["metrics"]["impressions"]["matchedDays"] == 7)
        let counts = matched["metrics"]["firstTimeDownloads"]
        #expect(counts["matchedDays"] == 6)
        #expect(counts["baseline"] == 25)
        #expect(counts["current"] == 81)
        let single = try await run(scope, [views, downloads])
        let empty = single["comparableDays"]["metrics"]["firstTimeDownloads"]
        #expect(empty["matchedDays"] == 0)
        #expect(empty["baseline"] == .null)
        #expect(empty["current"] == .null)
        #expect(empty["delta"] == .null)
    }

    @Test("a mature empty downloads partition closes the wait, preserves partial counts and accepts a later correction")
    func matureEmptyDownloads() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let args = ["--end", "2026-04-04", "--days", "2", "--territory", "AA"]
        let views = try await download("v", processing: 7, segments: [(1...4).flatMap {
            [row($0, "Impression", "10"), row($0, "Page view", "3")]
        }])
        let downloads = try await download("d", processing: 6, downloads: true, segments: [
            [1, 2, 4].map { row($0, "First-time download", "2", page: "No page") }
        ])
        let initial = root.appendingPathComponent("initial.json")
        let pending = try await run(args + ["--output", initial.path], [views, downloads])
        #expect(pending["status"] == "pending")
        let batch = try await download("mature", processing: 5, downloads: true, segments: [
            [row(4, "Redownload", "1", market: "BB")]
        ])
        let saved = root.appendingPathComponent("sparse.json")
        let sparse = try await run(["--resume", initial.path, "--output", saved.path], [batch])
        #expect(sparse["status"] == "insufficient")
        #expect(sparse["latestContiguousEnd"] == "2026-04-04")
        #expect(sparse["current"]["completeDays"] == 2)
        let day = sparse["current"]["coverage"]["2026-04-03"]
        #expect(day["downloads"]["status"] == "no_rows")
        #expect(day["downloads"]["noRowsBasis"] == "maturity_batch")
        #expect(day["downloads"]["instanceID"] == "mature")
        #expect(day["downloads"]["processingDate"] == "2026-04-05")
        #expect(day["observedCounts"]["firstTimeDownloads"] == .null)
        #expect(day["observedCounts"]["impressions"] == 10)
        let metrics = sparse["current"]["metrics"]
        #expect(metrics["firstTimeDownloads"]["observedCounts"] == 2)
        #expect(metrics["firstTimeDownloads"]["daysWithRows"] == 1)
        #expect(metrics["firstTimeDownloads"]["hasNoRowDates"] == true)
        #expect(metrics["impressions"]["hasNoRowDates"] == false)
        #expect(metrics["firstTimeDownloadsPerImpression"] == .null)
        #expect(metrics["pageViewEventsPerImpression"] == 0.3)
        for comparison in [sparse, try sparse["bySource"].group(search), try sparse["byTerritory"].group("AA")] {
            #expect(comparison["delta"]["firstTimeDownloads"] == .null)
            #expect(comparison["delta"]["firstTimeDownloadsNoPage"] == .null)
            #expect(comparison["delta"]["productPageViews"] == 0)
        }
        #expect(try sparse["bySource"].group(search)["current"]["firstTimeDownloadsPerImpression"] == .null)
        #expect(try sparse["byTerritory"].group("AA")["current"]["firstTimeDownloads"]["hasNoRowDates"] == true)
        let market = ["--app", "123", "--country", "AA", "--history", root.appendingPathComponent("history").path]
        _ = try await runStore(["observe"] + market + ["--term", "a+b & 记录", "--competitor", "456"], http: publicStoreHTTP(time: 100))
        let assessment = try await runStore(["assess"] + market + ["--acquisition", saved.path])
        #expect(assessment["acquisition"]["current"] == sparse["current"])
        #expect(assessment["acquisition"]["status"] == "insufficient")
        #expect(try CanonicalJSON.string(for: assessment["nextChecks"]).contains("no_rows"))
        let correction = try await download("fixed", processing: 8, downloads: true, segments: [
            [row(3, "First-time download", "5")]
        ])
        let corrected = try await run(["--resume", saved.path], [correction])
        let direct = try await run(args, [batch, views, correction, downloads])
        #expect(corrected == direct)
        #expect(corrected["status"] == "observed")
        #expect(corrected["delta"]["firstTimeDownloads"] == 3)
    }

    @Test("discovery uses its own maturity date and empty partitions cannot create a denominator")
    func matureEmptyDiscovery() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = try await download("d", processing: 5, downloads: true, segments: [
            [row(1, "First-time download", "1"), row(3, "First-time download", "2")]
        ])
        let views = try await download("v", processing: 6, segments: [
            [row(1, "Impression", "10"), row(1, "Page view", "3")], [row(4, "Impression", "19")]
        ])
        let sparse = try await run(scope, [views, downloads])
        #expect(sparse["status"] == "insufficient")
        #expect(sparse["current"]["coverage"]["2026-04-03"]["discovery"]["status"] == "no_rows")
        #expect(sparse["latestCompleteEventDate"]["common"] == "2026-04-03")
        #expect(sparse["delta"]["impressions"] == .null)
        #expect(sparse["delta"]["firstTimeDownloads"] == 1)
        #expect(sparse["current"]["metrics"]["firstTimeDownloadsPerImpression"] == .null)
        let split = try await download("split", processing: 6, segments: [
            [row(4, "Impression", "19")], [row(3, "Impression", "0"), row(3, "Page view", "0")]
        ])
        let explicit = try await run(scope, [downloads, views, split])
        #expect(explicit["status"] == "observed")
        #expect(explicit["current"]["coverage"]["2026-04-03"]["discovery"]["instanceID"] == "split")
        #expect(explicit["current"]["metrics"]["impressions"]["observedCounts"] == 0)
    }

    @Test("only a covering batch can witness no rows and it never overwrites provisional records")
    func emptyCoverageGuards() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = try await download("older", processing: 5, downloads: true, segments: [[row(1, "Redownload", "2")]])
        let views = try await download("v", processing: 6, segments: [[row(1, "Impression", "1"), row(3, "Impression", "1")]])
        let result = try await run(scope, [views, earlier])
        #expect(result["status"] == "pending")
        #expect(result["current"]["coverage"]["2026-04-03"]["downloads"]["status"] == "missing")
        let provisional = try await download("early", processing: 4, downloads: true, segments: [[row(3, "First-time download", "1")]])
        let later = try await download("later", processing: 5, downloads: true, segments: [[row(4, "First-time download", "1")]])
        let incomplete = try await run(scope, [views, earlier, provisional, later])
        #expect(incomplete["current"]["coverage"]["2026-04-03"]["downloads"]["status"] == "provisional")
        #expect(incomplete["status"] == "pending")
    }

    @Test("missing, suppressed, filtered and zero counts have different evidence and no invented ratios")
    func sparse() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let views = try await download("v", segments: [[row(1, "Impression", "0"), row(3, "Impression", "8"),
            row(3, "Page view", "2"), row(3, "Page view", "<5")]])
        let downloads = try await download("d", downloads: true, segments: [[row(1, "First-time download", "1"),
            row(3, "First-time download", "9", market: "BB")]])
        let result = try await run(scope + ["--territory", "AA"], [views, downloads])
        #expect(result["status"] == "insufficient")
        #expect(result["baseline"]["metrics"]["impressions"]["observedCounts"] == 0)
        #expect(result["baseline"]["metrics"]["firstTimeDownloadsPerImpression"] == .null)
        let metrics = result["current"]["metrics"]
        #expect(metrics["productPageViews"]["unavailableRows"] == 1)
        #expect(metrics["productPageViews"]["observedCounts"] == .null)
        #expect(metrics["pageViewEventsPerImpression"] == .null)
        #expect(metrics["firstTimeDownloads"]["rows"] == 0)
        #expect(result["delta"]["firstTimeDownloads"] == .null)
    }

    @Test("ties compare all rows independent of segment order and reject a change outside the filter")
    func conflict() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let a = row(1, "Impression", "2"), b = row(1, "Impression", "1", device: "Desktop")
        let one = try await download("a", segments: [[a, b]])
        let two = try await download("b", segments: [[b], [a]])
        let three = try await download("c", segments: [[a]])
        let result = try await run(scope, [two, one])
        #expect(result["baseline"]["coverage"]["2026-04-01"]["discovery"]["instanceID"] == "a")
        _ = try await run(scope, [one, three], exit: 81)
    }

    @Test("wrong app, variant, granularity, malformed counts, truncated files and changed scope fail closed")
    func invalid() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let rows = [[row(1, "Impression", "9")]]
        let detailed = try await download("detailed", segments: rows, variant: "Detailed")
        let monthly = try await download("monthly", segments: rows, granularity: "MONTHLY")
        let invalid = try await download("invalid", segments: [[row(1, "Impression", "-8")]])
        let valid = try await download("valid", segments: rows)
        for path in [detailed, monthly, invalid] { _ = try await run(scope, [path], exit: 81) }
        _ = try await run(scope, [valid], exit: 81, app: "456")
        _ = try await run(["--end", "2026-02-30"], [valid], exit: 64)
        _ = try await run(["--end", "2026-04-03", "--baseline-end", "2026-04-02", "--days", "2"], [valid], exit: 64)
        let directory = root.appendingPathComponent("valid/segments")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        try Data([0]).write(to: try #require(files.first))
        _ = try await run(scope, [valid], exit: 81)
    }
}
