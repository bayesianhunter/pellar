import CryptoKit
import Foundation
import PellarCore

package enum AcquisitionReports {
    package struct RequestList: Codable {
        package let path: String
        let sha256: String

        package init(path: String) throws {
            self.path = URL(fileURLWithPath: path).standardizedFileURL.path
            sha256 = hex(SHA256.hash(data: try Self.read(self.path)))
        }

        private static func read(_ path: String) throws -> Data {
            try SecureLocalFile.readBoundedRegularFile(at: path, maximumBytes: 4 * 1024 * 1024, subject: "Report request listing")
        }

        func accessTypes(appID: String) throws -> [String: String] {
            struct Listing: Decodable {
                struct Page: Decodable {
                    struct Item: Decodable { let id: String; let accessType: String? }
                    let appId: String
                    let items: [Item]
                }
                let ok: Bool
                let command: String
                let data: Page
            }
            let bytes = try Self.read(path)
            guard path.hasPrefix("/"), hex(SHA256.hash(data: bytes)) == sha256,
                  let listing = try? JSONDecoder().decode(Listing.self, from: bytes),
                  listing.ok, listing.command == "pellar reports requests list",
                  listing.data.appId == appID, Set(listing.data.items.map(\.id)).count == listing.data.items.count else {
                throw invalid("Check the saved reports requests list JSON, digest and app ID.")
            }
            var types = [String: String]()
            for item in listing.data.items { types[item.id] = item.accessType }
            return types
        }
    }

    private struct Input {
        let url: URL
        let sha256: String
        let manifest: AnalyticsReportManifest
        let family: AcquisitionAnalysis.Family

        init(path: String, expected: String?) throws {
            url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.lastPathComponent == "manifest.json" else { throw invalid("Use a reports download manifest.json path.") }
            let data = try SecureLocalFile.readBoundedRegularFile(at: url.path, maximumBytes: 16 * 1024 * 1024, subject: "Acquisition manifest")
            sha256 = hex(SHA256.hash(data: data))
            guard expected == nil || expected == sha256 else { throw invalid("Saved report manifest changed. Restore the original download.") }
            manifest = try AnalyticsReportDownloadService.completedManifest(in: url.deletingLastPathComponent(), bytes: data)
            guard manifest.granularity == "DAILY", !manifest.requestID.isEmpty, !manifest.reportID.isEmpty,
                  !manifest.instanceID.isEmpty, !manifest.completedAt.isEmpty else {
                throw invalid("Expected a complete DAILY report identity. Use reports pages for WEEKLY or MONTHLY Detailed reports.")
            }
            switch (manifest.reportCategory, manifest.reportName) {
            case ("APP_STORE_ENGAGEMENT", "App Store Discovery and Engagement Standard"):
                family = .discovery
            case ("COMMERCE", "App Downloads Standard"), ("COMMERCE", "App Store Downloads Standard"):
                family = .downloads
            default: throw invalid("Expected Standard Discovery and Engagement or Downloads. Do not mix report populations. Use reports pages for Detailed reports.")
            }
        }

        func read(scope: AcquisitionScope) throws -> AcquisitionAnalysis.Batch {
            var batch = try AcquisitionAnalysis.Batch(scope: scope, family: family,
                processingDate: manifest.processingDate, instanceID: manifest.instanceID)
            try AcquisitionReports.forEachSegment(manifest, root: url.deletingLastPathComponent()) { try batch.append(gzip: $0) }
            return batch
        }

        func evidence(_ batch: AcquisitionAnalysis.Batch, accessType: String?) -> JSONValue {
            [
                "family": .string(family.rawValue), "manifestPath": .string(url.path),
                "manifestSHA256": .string(sha256), "completedAt": .string(manifest.completedAt),
                "requestID": .string(manifest.requestID), "reportID": .string(manifest.reportID),
                "requestAccessType": accessType.map(JSONValue.string) ?? .null,
                "reportName": .string(manifest.reportName), "instanceID": .string(manifest.instanceID),
                "processingDate": .string(manifest.processingDate), "segments": .int(manifest.segments.count),
                "rows": .int(batch.rows), "columns": .array(batch.columns.map(JSONValue.string)),
                "eventOrDownloadTypes": .array(batch.labels.sorted().map(JSONValue.string))
            ]
        }
    }

    package static func compare(scope: AcquisitionScope, paths: [String], pinned: [String: String], requests: RequestList?) throws
        -> (data: [String: JSONValue], pins: [String: String]) {
        let all = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }).union(pinned.keys)
        guard !all.isEmpty else { throw OpsError(code: .usageError, message: "Supply --manifest for each completed report download.") }
        do {
            let inputs = try all.sorted().map { try Input(path: $0, expected: pinned[$0]) }
                .sorted { ($0.manifest.processingDate, $0.manifest.instanceID) > ($1.manifest.processingDate, $1.manifest.instanceID) }
            var types = try requests?.accessTypes(appID: scope.appID) ?? [:]
            for input in inputs {
                let manifest = input.manifest
                if let access = manifest.requestAccessType {
                    if let other = types[manifest.requestID], other != access {
                        throw invalid("Report request access type conflicts with the supplied evidence.")
                    }
                    types[manifest.requestID] = access
                }
            }
            var analysis = AcquisitionAnalysis(scope: scope)
            var sources: [JSONValue] = []
            var pins = [String: String]()
            var instances = Set<String>()
            for input in inputs {
                guard instances.insert(input.manifest.instanceID).inserted else {
                    throw invalid("Duplicate instance ID across acquisition manifests. Select one verified copy.")
                }
                let batch = try input.read(scope: scope)
                let manifest = input.manifest
                let type = types[manifest.requestID]
                try analysis.include(batch, snapshot: type == "ONE_TIME_SNAPSHOT")
                if type == "ONGOING" {
                    try analysis.recordInventory(batch, request: manifest.requestID, report: manifest.reportID,
                        dates: manifest.dailyInstances)
                }
                pins[input.url.path] = input.sha256
                sources.append(input.evidence(batch, accessType: type))
            }
            analysis.closeInventoryGaps()
            var result = try analysis.comparison()
            if let requests { result["requests"] = .object(try CanonicalJSON.object(from: requests)) }
            result["sources"] = .array(sources)
            return (result, pins)
        } catch let error as OpsError { throw error }
        catch { throw invalid("Cannot read a completed report. Check the manifest, ownership sentinel and all segments.") }
    }

    /// Reads one segment at a time from a completed download after gzip, size, MD5 and SHA-256 checks.
    package static func forEachSegment(_ manifest: AnalyticsReportManifest, root: URL, _ body: (Data) throws -> Void) throws {
        try AnalyticsReportDownloadService.validateSegmentLayout(manifest, root: root)
        for segment in manifest.segments {
            let data = try SecureLocalFile.readBoundedRegularFile(
                at: root.appendingPathComponent(segment.finalRelativePath).path,
                maximumBytes: 32 * 1024 * 1024, subject: "Acquisition segment")
            guard segment.magic == "gzip", data.count == segment.rawByteCount,
                  hex(Insecure.MD5.hash(data: data)) == segment.appleChecksum.value,
                  hex(SHA256.hash(data: data)) == segment.localChecksum.value else {
                throw invalid("Acquisition segment failed gzip, size, MD5 or SHA-256 verification.")
            }
            try body(data)
        }
    }

    /// Detailed reports at one granularity, grouped by page. Nothing is compared or inferred.
    package static func pages(filter: PageAcquisition.Filter, paths: [String]) throws -> [String: JSONValue] {
        let all = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }).sorted()
        guard !all.isEmpty else { throw OpsError(code: .usageError, message: "Supply --manifest for each completed Detailed report download.") }
        do {
            var report = PageAcquisition()
            var sources: [JSONValue] = []
            for path in all {
                let url = URL(fileURLWithPath: path)
                guard url.lastPathComponent == "manifest.json" else { throw invalid("Use a reports download manifest.json path.") }
                let bytes = try SecureLocalFile.readBoundedRegularFile(at: path, maximumBytes: 16 * 1024 * 1024, subject: "Page report manifest")
                let manifest = try AnalyticsReportDownloadService.completedManifest(in: url.deletingLastPathComponent(), bytes: bytes)
                let family: PageAcquisition.Family
                switch (manifest.reportCategory, manifest.reportName) {
                case ("APP_STORE_ENGAGEMENT", "App Store Discovery and Engagement Detailed"): family = .discovery
                case ("COMMERCE", "App Downloads Detailed"), ("COMMERCE", "App Store Downloads Detailed"): family = .downloads
                default: throw invalid("Expected Detailed Discovery and Engagement or Downloads. Use reports acquisition for Standard reports.")
                }
                guard !manifest.requestID.isEmpty, !manifest.reportID.isEmpty, !manifest.completedAt.isEmpty else {
                    throw invalid("Expected a complete report identity.")
                }
                var instance = try PageAcquisition.Instance(filter: filter, family: family, granularity: manifest.granularity,
                    processingDate: manifest.processingDate, instanceID: manifest.instanceID)
                try forEachSegment(manifest, root: url.deletingLastPathComponent()) { try instance.append(gzip: $0) }
                try report.include(instance)
                sources.append(["family": .string(family.rawValue), "manifestPath": .string(path),
                    "manifestSHA256": .string(hex(SHA256.hash(data: bytes))), "reportName": .string(manifest.reportName),
                    "instanceID": .string(manifest.instanceID), "processingDate": .string(manifest.processingDate),
                    "granularity": .string(manifest.granularity), "segments": .int(manifest.segments.count),
                    "rows": .int(instance.rows), "columns": .array(instance.columns.map(JSONValue.string))])
            }
            var result = try report.result()
            result["sources"] = .array(sources)
            result["filter"] = .object(try CanonicalJSON.object(from: filter))
            return result
        } catch let error as OpsError { throw error }
        catch { throw invalid("Cannot read a completed report. Check the manifest, ownership sentinel and all segments.") }
    }

    private static func invalid(_ message: String) -> OpsError {
        OpsError(code: .integrityError, message: message)
    }

    private static func hex(_ digest: some Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
