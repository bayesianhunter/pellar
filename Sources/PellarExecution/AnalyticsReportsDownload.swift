import PellarASC
import PellarCore
import CryptoKit
import Foundation

public protocol AnalyticsReportsASCClienting: Sendable {
    func getAnalyticsReportRequest(id: String) async throws -> ASCAnalyticsReportRequestResource
    func listAnalyticsReports(requestID: String, limit: Int, cursor: String?) async throws -> (items: [ASCAnalyticsReportResource], pagination: ASCPagination)
    func getAnalyticsReport(id: String) async throws -> ASCAnalyticsReportResource
    func listAnalyticsReportInstances(reportID: String, granularity: String?, processingDate: String?, limit: Int, cursor: String?) async throws -> (items: [ASCAnalyticsReportInstanceResource], pagination: ASCPagination)
    func getAnalyticsReportInstance(id: String) async throws -> ASCAnalyticsReportInstanceResource
    func listAnalyticsReportSegments(instanceID: String, limit: Int, cursor: String?) async throws -> (items: [ASCAnalyticsReportSegmentResource], pagination: ASCPagination)
    func getAnalyticsReportSegment(id: String) async throws -> ASCAnalyticsReportSegmentResource
}

extension ASCClient: AnalyticsReportsASCClienting {
    public func listAnalyticsReports(requestID: String, limit: Int, cursor: String?) async throws -> (items: [ASCAnalyticsReportResource], pagination: ASCPagination) {
        try await listAnalyticsReports(requestID: requestID, limit: limit, cursor: cursor, name: nil, category: nil)
    }
}

public struct SignedSegmentResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let temporaryFile: URL
    public init(statusCode: Int, headers: [String: String], temporaryFile: URL) {
        self.statusCode = statusCode; self.headers = headers; self.temporaryFile = temporaryFile
    }
}

/// Physically separate from `URLSessionASCTransport`: it accepts no token
/// provider and never adds an ASC Authorization header.
public protocol SignedSegmentDownloading: Sendable {
    func download(url: URL, rangeStart: Int64?) async throws -> SignedSegmentResponse
}

private final class HTTPSRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(URLSessionSignedSegmentDownloader.sanitizedRedirectRequest(request))
    }
}

public final class URLSessionSignedSegmentDownloader: SignedSegmentDownloading, @unchecked Sendable {
    private let configuration: URLSessionConfiguration
    public init(configuration: URLSessionConfiguration = StatelessHTTP.configuration) {
        self.configuration = Self.sanitizedConfiguration(configuration)
    }

    public static func sanitizedConfiguration(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        let copy = configuration.copy() as! URLSessionConfiguration
        if let headers = copy.httpAdditionalHeaders {
            copy.httpAdditionalHeaders = headers.filter { String(describing: $0.key).lowercased() != "authorization" }
        }
        return copy
    }

    public static func sanitizedRedirectRequest(_ request: URLRequest) -> URLRequest? {
        guard request.url?.scheme?.lowercased() == "https" else { return nil }
        var request = request
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        return request
    }

    public static func makeRequest(url: URL, rangeStart: Int64?) throws -> URLRequest {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else {
            throw OpsError(code: .configurationError, message: "Report segment download URL must be HTTPS and contain no user info.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Pellar/\(ContractInfo.version)", forHTTPHeaderField: "User-Agent")
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        if let rangeStart { request.setValue("bytes=\(rangeStart)-", forHTTPHeaderField: "Range") }
        return request
    }

    public func download(url: URL, rangeStart: Int64?) async throws -> SignedSegmentResponse {
        let request = try Self.makeRequest(url: url, rangeStart: rangeStart)
        let session = URLSession(configuration: configuration, delegate: HTTPSRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (file, response) = try await session.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OpsError(code: .transportError, message: "Report segment returned a non-HTTP response.")
            }
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
            }
            let owned = FileManager.default.temporaryDirectory
                .appendingPathComponent("pellar-reports-download-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: file, to: owned)
            return SignedSegmentResponse(statusCode: http.statusCode, headers: headers, temporaryFile: owned)
        } catch let error as OpsError {
            throw error
        } catch {
            throw OpsError(
                code: .transportError,
                message: "Report segment download failed; the signed URL was redacted.",
                details: ["urlErrorCode": (error as? URLError).map { .int($0.errorCode) } ?? .null]
            )
        }
    }
}

public enum ReportResumePolicy: String, Codable, Sendable {
    case restart
    case range
}

public struct AnalyticsReportManifest: Codable, Equatable, Sendable {
    public struct Digest: Codable, Equatable, Sendable {
        public let algorithm: String
        public let value: String
    }
    public struct Segment: Codable, Equatable, Sendable {
        public let segmentID: String
        public let apiOrdinal: Int
        public let rawByteCount: Int64
        public let appleChecksum: Digest
        public let localChecksum: Digest
        public let downloadedAt: String
        public let contentType: String?
        public let contentEncoding: String?
        public let magic: String
        public let finalRelativePath: String
        public let completionState: String
    }
    public let schemaVersion: String
    public let requestID: String
    public let requestAccessType: String?
    public let dailyInstances: [String: String]?
    public let reportID: String
    public let reportName: String
    public let reportCategory: String
    public let instanceID: String
    public let granularity: String
    public let processingDate: String
    public let segmentOrder: String
    public let completionState: String
    public let completedAt: String
    public let segments: [Segment]
}

public struct AnalyticsReportDownloadResult: Sendable {
    public let manifest: AnalyticsReportManifest
    public let manifestURL: URL
    public let idempotent: Bool
}

public struct AnalyticsReportDownloadService: Sendable {
    private struct Owner: Codable {
        let schemaVersion: String
        let requestID: String
        let reportID: String
        let instanceID: String
    }

    private let client: any AnalyticsReportsASCClienting
    private let downloader: any SignedSegmentDownloading
    private let now: @Sendable () -> Date
    private let maximumURLRefreshes: Int

    public init(
        client: any AnalyticsReportsASCClienting,
        downloader: any SignedSegmentDownloading,
        now: @escaping @Sendable () -> Date = { Date() },
        maximumURLRefreshes: Int = 1
    ) {
        self.client = client; self.downloader = downloader; self.now = now
        self.maximumURLRefreshes = maximumURLRefreshes
    }

    public func download(
        requestID: String,
        reportID: String,
        instanceID: String,
        outputDirectory: URL,
        resumePolicy: ReportResumePolicy,
        overwrite: Bool
    ) async throws -> AnalyticsReportDownloadResult {
        let manifestURL = outputDirectory.appendingPathComponent("manifest.json")
        try Self.rejectSymlink(outputDirectory, label: "output directory")
        try Self.rejectSymlink(manifestURL, label: "manifest")
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            let manifest = try Self.readManifest(manifestURL)
            guard manifest.requestID == requestID, manifest.reportID == reportID,
                  manifest.instanceID == instanceID, manifest.completionState == "completed"
            else { throw OpsError(code: .integrityError, message: "Existing manifest belongs to a different report selection; overwrite is forbidden.") }
            if !overwrite {
                try Self.verifyCompletedManifest(manifest, root: outputDirectory)
                // The only place an already-complete directory is touched, so
                // modes left by an earlier run are narrowed here.
                try Self.adopt(manifestURL, subject: "manifest")
                for segment in manifest.segments {
                    let url = outputDirectory.appendingPathComponent(segment.finalRelativePath)
                    try Self.adopt(url, subject: "segment destination")
                    try Self.adopt(
                        URL(fileURLWithPath: url.path + ".receipt.json"),
                        subject: "segment receipt"
                    )
                }
                return AnalyticsReportDownloadResult(manifest: manifest, manifestURL: manifestURL, idempotent: true)
            }
        }

        let request = try await client.getAnalyticsReportRequest(id: requestID)
        guard request.id == requestID else { throw OpsError(code: .remoteStateError, message: "Report request detail ID mismatched the explicit request ID.") }
        let reports = try await client.listAnalyticsReports(requestID: requestID, limit: 1000, cursor: nil)
        try Self.requireUnique(reports.items.map(\.id), noun: "report")
        guard !reports.pagination.hasMore, reports.items.contains(where: { $0.id == reportID }) else {
            throw OpsError(code: .remoteStateError, message: "Explicit report ID is not bound to the explicit request ID, or the bounded listing is incomplete.")
        }
        let report = try await client.getAnalyticsReport(id: reportID)
        guard report.id == reportID else { throw OpsError(code: .remoteStateError, message: "Report detail ID mismatched the explicit report ID.") }
        let instances = try await client.listAnalyticsReportInstances(reportID: reportID, granularity: nil, processingDate: nil, limit: 1000, cursor: nil)
        try Self.requireUnique(instances.items.map(\.id), noun: "instance")
        guard !instances.pagination.hasMore, instances.items.contains(where: { $0.id == instanceID }) else {
            throw OpsError(code: .remoteStateError, message: "Explicit instance ID is not bound to the explicit report ID, or the bounded listing is incomplete.")
        }
        let instance = try await client.getAnalyticsReportInstance(id: instanceID)
        guard instance.id == instanceID else { throw OpsError(code: .remoteStateError, message: "Instance detail ID mismatched the explicit instance ID.") }
        let segmentPage = try await client.listAnalyticsReportSegments(instanceID: instanceID, limit: 1000, cursor: nil)
        try Self.requireUnique(segmentPage.items.map(\.id), noun: "segment")
        guard !segmentPage.pagination.hasMore, !segmentPage.items.isEmpty else {
            throw OpsError(code: .remoteStateError, message: "Report instance has no downloadable segments or exceeds the bounded download set.")
        }
        guard let reportName = report.attributes?.name, let reportCategory = report.attributes?.category,
              let granularity = instance.attributes?.granularity, let processingDate = instance.attributes?.processingDate
        else { throw OpsError(code: .remoteStateError, message: "Report or instance is missing provenance required by the manifest.") }

        let existed = FileManager.default.fileExists(atPath: outputDirectory.path)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let ownerURL = outputDirectory.appendingPathComponent(".pellar-reports-owner.json")
        try Self.rejectSymlink(ownerURL, label: "output ownership sentinel")
        let owner = Owner(schemaVersion: PellarSchemaVersion.v1, requestID: requestID, reportID: reportID, instanceID: instanceID)
        if FileManager.default.fileExists(atPath: ownerURL.path) {
            let stored = try Self.read(Owner.self, from: ownerURL, label: "output ownership sentinel")
            guard stored.schemaVersion == PellarSchemaVersion.v1, stored.requestID == requestID,
                  stored.reportID == reportID, stored.instanceID == instanceID else {
                throw OpsError(code: .integrityError, message: "Output directory is owned by a different report selection; overwrite is forbidden.")
            }
        } else {
            let contents = existed ? try FileManager.default.contentsOfDirectory(atPath: outputDirectory.path) : []
            guard contents.isEmpty else { throw OpsError(code: .integrityError, message: "Output directory is nonempty and has no matching analytics-report ownership sentinel.") }
            try Self.write(owner, to: ownerURL)
        }
        let segmentDirectory = outputDirectory.appendingPathComponent("segments", isDirectory: true)
        try Self.rejectSymlink(segmentDirectory, label: "segments directory")
        try FileManager.default.createDirectory(at: segmentDirectory, withIntermediateDirectories: true)
        try Self.rejectSymlink(segmentDirectory, label: "segments directory")
        if overwrite, FileManager.default.fileExists(atPath: manifestURL.path) {
            try FileManager.default.removeItem(at: manifestURL)
        }

        var records: [AnalyticsReportManifest.Segment] = []
        for (index, segment) in segmentPage.items.enumerated() {
            let ordinal = index + 1
            let relative = "segments/\(Self.safeID(segment.id)).raw"
            let finalURL = outputDirectory.appendingPathComponent(relative)
            let partialURL = URL(fileURLWithPath: finalURL.path + ".partial")
            let receiptURL = URL(fileURLWithPath: finalURL.path + ".receipt.json")
            try Self.rejectSymlink(finalURL, label: "segment destination")
            try Self.rejectSymlink(partialURL, label: "segment partial")
            try Self.rejectSymlink(receiptURL, label: "segment receipt")
            // Reused files keep the mode they were created with; every reuse
            // path passes through here, so they are narrowed here.
            for (url, subject) in [
                (finalURL, "segment destination"),
                (partialURL, "segment partial"),
                (receiptURL, "segment receipt"),
            ] {
                try Self.adopt(url, subject: subject)
            }
            if FileManager.default.fileExists(atPath: finalURL.path), !overwrite {
                let receipt: AnalyticsReportManifest.Segment
                if FileManager.default.fileExists(atPath: receiptURL.path) {
                    receipt = try Self.read(AnalyticsReportManifest.Segment.self, from: receiptURL, label: "segment receipt")
                } else {
                    guard !FileManager.default.fileExists(atPath: partialURL.path) else {
                        throw OpsError(code: .integrityError, message: "Tool-owned segment has ambiguous final and partial files; both were preserved.")
                    }
                    receipt = try recoverReceipt(
                        segment: segment, ordinal: ordinal, relativePath: relative, finalURL: finalURL
                    )
                    try Self.write(receipt, to: receiptURL)
                }
                try Self.verify(receipt, file: finalURL, expectedID: segment.id, expectedMD5: segment.attributes?.checksum, expectedSize: segment.attributes?.sizeInBytes)
                let reordered = AnalyticsReportManifest.Segment(
                    segmentID: receipt.segmentID, apiOrdinal: ordinal,
                    rawByteCount: receipt.rawByteCount, appleChecksum: receipt.appleChecksum,
                    localChecksum: receipt.localChecksum, downloadedAt: receipt.downloadedAt,
                    contentType: receipt.contentType, contentEncoding: receipt.contentEncoding,
                    magic: receipt.magic, finalRelativePath: receipt.finalRelativePath,
                    completionState: receipt.completionState
                )
                if reordered != receipt { try Self.write(reordered, to: receiptURL) }
                records.append(reordered)
                continue
            }
            if overwrite {
                if FileManager.default.fileExists(atPath: finalURL.path) { try FileManager.default.removeItem(at: finalURL) }
                if FileManager.default.fileExists(atPath: receiptURL.path) { try FileManager.default.removeItem(at: receiptURL) }
            }
            let record = try await downloadOne(
                segment: segment, ordinal: ordinal, relativePath: relative,
                finalURL: finalURL, partialURL: partialURL, resumePolicy: resumePolicy
            )
            try Self.write(record, to: receiptURL)
            records.append(record)
        }

        let completedAt = Self.timestamp(now())
        let access = request.attributes?.accessType
        var inventory: [String: String]?
        if granularity == "DAILY", access == "ONGOING",
           instances.items.allSatisfy({ $0.attributes?.granularity != nil }) {
            let daily = instances.items.filter { $0.attributes?.granularity == "DAILY" }
            let dates = Dictionary(uniqueKeysWithValues: daily.compactMap { item in
                item.attributes?.processingDate.map { (item.id, $0) }
            })
            if dates.count == daily.count, dates[instanceID] == processingDate { inventory = dates }
        }
        let manifest = AnalyticsReportManifest(
            schemaVersion: PellarSchemaVersion.v1, requestID: requestID,
            requestAccessType: access, dailyInstances: inventory, reportID: reportID,
            reportName: reportName, reportCategory: reportCategory, instanceID: instanceID,
            granularity: granularity, processingDate: processingDate,
            segmentOrder: "api_response_ordinal_only_no_semantic_ordering",
            completionState: "completed", completedAt: completedAt, segments: records
        )
        try Self.verifyInProgressArtifacts(records, in: segmentDirectory)
        for segment in records {
            let receipt = outputDirectory.appendingPathComponent(segment.finalRelativePath + ".receipt.json")
            try Self.rejectSymlink(receipt, label: "segment receipt")
            if FileManager.default.fileExists(atPath: receipt.path) { try FileManager.default.removeItem(at: receipt) }
        }
        try Self.verifyFinalArtifactSet(records, in: segmentDirectory)
        try Self.writeManifest(manifest, to: manifestURL)
        try Self.verifyCompletedManifest(manifest, root: outputDirectory)
        return AnalyticsReportDownloadResult(manifest: manifest, manifestURL: manifestURL, idempotent: false)
    }

    private func recoverReceipt(
        segment: ASCAnalyticsReportSegmentResource,
        ordinal: Int,
        relativePath: String,
        finalURL: URL
    ) throws -> AnalyticsReportManifest.Segment {
        guard let expectedSize = segment.attributes?.sizeInBytes, expectedSize >= 0,
              let expectedMD5 = segment.attributes?.checksum?.lowercased(), Self.isMD5(expectedMD5)
        else { throw OpsError(code: .remoteStateError, message: "Segment metadata lacks a valid sizeInBytes or Apple MD5 checksum.") }
        let digest = try Self.digest(finalURL)
        guard digest.size == expectedSize, digest.md5 == expectedMD5 else {
            throw OpsError(code: .integrityError, message: "Tool-owned completed segment without a receipt failed Apple size/MD5 verification; it was preserved.")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: finalURL.path)
        let completedAt = attributes[.modificationDate] as? Date ?? now()
        return AnalyticsReportManifest.Segment(
            segmentID: segment.id, apiOrdinal: ordinal, rawByteCount: digest.size,
            appleChecksum: .init(algorithm: "MD5", value: expectedMD5),
            localChecksum: .init(algorithm: "SHA-256", value: digest.sha256),
            downloadedAt: Self.timestamp(completedAt), contentType: nil, contentEncoding: nil,
            magic: digest.magic, finalRelativePath: relativePath, completionState: "completed"
        )
    }

    private func downloadOne(
        segment: ASCAnalyticsReportSegmentResource,
        ordinal: Int,
        relativePath: String,
        finalURL: URL,
        partialURL: URL,
        resumePolicy: ReportResumePolicy
    ) async throws -> AnalyticsReportManifest.Segment {
        guard let expectedSize = segment.attributes?.sizeInBytes, expectedSize >= 0,
              let expectedMD5 = segment.attributes?.checksum?.lowercased(), Self.isMD5(expectedMD5)
        else { throw OpsError(code: .remoteStateError, message: "Segment metadata lacks a valid sizeInBytes or Apple MD5 checksum.") }
        if resumePolicy == .restart, FileManager.default.fileExists(atPath: partialURL.path) {
            try FileManager.default.removeItem(at: partialURL)
        }
        let existingSize = try Self.fileSizeIfPresent(partialURL) ?? 0
        guard existingSize <= expectedSize else { throw OpsError(code: .integrityError, message: "Partial segment is larger than Apple's declared size; it was preserved. Use --resume-policy restart explicitly.") }

        if existingSize == expectedSize, expectedSize > 0 {
            let digest = try Self.digest(partialURL)
            guard digest.md5 == expectedMD5 else { throw OpsError(code: .integrityError, message: "Full-size partial does not match Apple's MD5; it was preserved. Use --resume-policy restart explicitly.") }
            try FileManager.default.moveItem(at: partialURL, to: finalURL)
            return AnalyticsReportManifest.Segment(
                segmentID: segment.id, apiOrdinal: ordinal, rawByteCount: digest.size,
                appleChecksum: .init(algorithm: "MD5", value: expectedMD5),
                localChecksum: .init(algorithm: "SHA-256", value: digest.sha256),
                downloadedAt: Self.timestamp(now()), contentType: nil, contentEncoding: nil,
                magic: digest.magic, finalRelativePath: relativePath, completionState: "completed"
            )
        }

        var current = segment
        var refreshes = 0
        var response: SignedSegmentResponse?
        while response == nil {
            guard let rawURL = current.attributes?.url, let url = URL(string: rawURL), url.scheme?.lowercased() == "https" else {
                throw OpsError(code: .remoteStateError, message: "Segment has no valid HTTPS download URL.")
            }
            OpsContext.current.secretVault.register(rawURL)
            let candidate: SignedSegmentResponse
            do {
                candidate = try await downloader.download(url: url, rangeStart: existingSize > 0 && resumePolicy == .range ? existingSize : nil)
            } catch let error as OpsError {
                throw OpsError(
                    code: error.code,
                    message: OpsContext.current.secretVault.redact(error.message),
                    command: error.command,
                    details: error.details
                )
            } catch {
                throw OpsError(
                    code: .transportError,
                    message: "Report segment download failed; signed URL and query were redacted.",
                    details: ["segmentID": .string(segment.id)]
                )
            }
            if [401, 403].contains(candidate.statusCode), refreshes < maximumURLRefreshes {
                try? FileManager.default.removeItem(at: candidate.temporaryFile)
                refreshes += 1
                let refreshed = try await client.getAnalyticsReportSegment(id: segment.id)
                guard refreshed.id == segment.id,
                      refreshed.attributes?.sizeInBytes == expectedSize,
                      refreshed.attributes?.checksum?.lowercased() == expectedMD5
                else { throw OpsError(code: .remoteStateError, message: "Refreshed segment details changed immutable size/checksum identity.") }
                current = refreshed
                continue
            }
            response = candidate
        }
        guard let response else { throw OpsError(code: .internalError, message: "Missing segment response.") }
        defer { try? FileManager.default.removeItem(at: response.temporaryFile) }
        if response.statusCode == 429 {
            throw OpsError(code: .rateLimited, message: "Signed report data plane was rate limited; URL redacted.", details: ["httpStatus": .int(429), "segmentID": .string(segment.id)])
        }
        let resumed = existingSize > 0 && resumePolicy == .range
        if resumed {
            guard response.statusCode == 206,
                  Self.validContentRange(response.headers["content-range"], start: existingSize, total: expectedSize, file: response.temporaryFile)
            else { throw OpsError(code: .remoteStateError, message: "Range resume was ignored or Content-Range mismatched; partial preserved. Use --resume-policy restart explicitly.") }
        } else {
            guard response.statusCode == 200 else {
                throw OpsError(code: response.statusCode >= 500 ? .transportError : .remoteStateError, message: "Segment data plane returned HTTP \(response.statusCode); signed URL redacted.", details: ["httpStatus": .int(response.statusCode), "segmentID": .string(segment.id)])
            }
        }
        try Self.copy(response.temporaryFile, to: partialURL, append: resumed)
        let digest = try Self.digest(partialURL)
        guard digest.size == expectedSize else { throw OpsError(code: .integrityError, message: "Segment size does not match Apple sizeInBytes; partial preserved.") }
        guard digest.md5 == expectedMD5 else { throw OpsError(code: .integrityError, message: "Segment checksum does not match Apple's MD5; partial preserved.") }
        try FileManager.default.moveItem(at: partialURL, to: finalURL)
        return AnalyticsReportManifest.Segment(
            segmentID: segment.id, apiOrdinal: ordinal, rawByteCount: digest.size,
            appleChecksum: .init(algorithm: "MD5", value: expectedMD5),
            localChecksum: .init(algorithm: "SHA-256", value: digest.sha256),
            downloadedAt: Self.timestamp(now()), contentType: response.headers["content-type"],
            contentEncoding: response.headers["content-encoding"], magic: digest.magic,
            finalRelativePath: relativePath, completionState: "completed"
        )
    }

    private static func requireUnique(_ ids: [String], noun: String) throws {
        guard Set(ids).count == ids.count else { throw OpsError(code: .remoteStateError, message: "Duplicate \(noun) IDs returned by App Store Connect; failing closed.") }
    }

    private static func safeID(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let prefix = String(id.unicodeScalars.prefix(80).map { allowed.contains($0) ? Character(String($0)) : "_" })
        let suffix = SHA256.hash(data: Data(id.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(suffix)"
    }

    private static func fileSizeIfPresent(_ url: URL) throws -> Int64? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// Narrows a tool-owned artifact left by an earlier run, translating the
    /// file-layer error into this command's `integrity_error` vocabulary.
    private static func adopt(_ url: URL, subject: String) throws {
        do {
            try SecureLocalFile.adoptExistingPrivateFile(at: url.path, subject: subject)
        } catch let error as SecureLocalFile.Error {
            throw OpsError(code: .integrityError, message: error.message)
        }
    }

    private static func rejectSymlink(_ url: URL, label: String) throws {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw OpsError(code: .integrityError, message: "Tool-owned \(label) must not be a symbolic link.")
        }
    }

    private static func copy(_ source: URL, to destination: URL, append: Bool) throws {
        try rejectSymlink(source, label: "download temporary file")
        try rejectSymlink(destination, label: "segment partial")
        // Segments are resumable, so this only fires on first creation; the
        // mode has to be right there rather than narrowed later.
        if !FileManager.default.fileExists(atPath: destination.path) {
            FileManager.default.createFile(
                atPath: destination.path, contents: nil,
                attributes: [.posixPermissions: NSNumber(value: Int16(S_IRUSR | S_IWUSR))]
            )
        }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? input.close(); try? output.close() }
        if append { try output.seekToEnd() } else { try output.truncate(atOffset: 0) }
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty { try output.write(contentsOf: data) }
        try output.synchronize()
    }

    private static func validContentRange(_ value: String?, start: Int64, total: Int64, file: URL) -> Bool {
        guard let value, value.hasPrefix("bytes ") else { return false }
        let pieces = value.dropFirst(6).split(separator: "/")
        guard pieces.count == 2, Int64(pieces[1]) == total else { return false }
        let bounds = pieces[0].split(separator: "-")
        guard bounds.count == 2, Int64(bounds[0]) == start, let end = Int64(bounds[1]), end == total - 1,
              let size = try? fileSizeIfPresent(file), size == total - start else { return false }
        return true
    }

    private static func isMD5(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy { $0.isHexDigit }
    }

    private static func digest(_ url: URL) throws -> (size: Int64, md5: String, sha256: String, magic: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var md5 = Insecure.MD5(), sha = SHA256(), size: Int64 = 0, prefix = Data()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            if prefix.count < 8 { prefix.append(data.prefix(8 - prefix.count)) }
            size += Int64(data.count); md5.update(data: data); sha.update(data: data)
        }
        let magic = prefix.starts(with: [0x1f, 0x8b]) ? "gzip" : "unrecognized"
        return (size, md5.finalize().map { String(format: "%02x", $0) }.joined(), sha.finalize().map { String(format: "%02x", $0) }.joined(), magic)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func writeManifest(_ manifest: AnalyticsReportManifest, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(manifest)
        try rejectSymlink(url, label: "manifest")
        try SecureLocalFile.publishPrivate(data, at: url.path, replacingExisting: true)
    }

    /// Downloaded reports and their bookkeeping are private like the journal
    /// and the command logs: always 0600, never left to the process umask.
    private static func write<Value: Encodable>(_ value: Value, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try SecureLocalFile.publishPrivate(
            try encoder.encode(value), at: url.path, replacingExisting: true
        )
    }

    private static func read<Value: Decodable>(_ type: Value.Type, from url: URL, label: String) throws -> Value {
        do { return try JSONDecoder().decode(Value.self, from: bookkeeping(url)) }
        catch { throw OpsError(code: .integrityError, message: "Existing \(label) is missing or invalid.") }
    }

    private static func readManifest(_ url: URL) throws -> AnalyticsReportManifest {
        do { return try JSONDecoder().decode(AnalyticsReportManifest.self, from: bookkeeping(url)) }
        catch { throw OpsError(code: .integrityError, message: "Existing report manifest is invalid.") }
    }

    private static func bookkeeping(_ url: URL) throws -> Data {
        try SecureLocalFile.readBoundedRegularFile(at: url.path, maximumBytes: 16 * 1_024 * 1_024, subject: "Report bookkeeping")
    }

    package static func verifiedCompletedFiles(in root: URL) throws -> Set<String> {
        let manifestURL = root.appendingPathComponent("manifest.json")
        let ownerURL = root.appendingPathComponent(".pellar-reports-owner.json")
        let manifest = try completedManifest(in: root, bytes: bookkeeping(manifestURL))
        try verifyCompletedManifest(manifest, root: root)
        return Set([manifestURL.path, ownerURL.path] + manifest.segments.map { root.appendingPathComponent($0.finalRelativePath).path })
    }

    static func completedManifest(in root: URL, bytes: Data) throws -> AnalyticsReportManifest {
        try rejectSymlink(root, label: "report directory")
        let ownerURL = root.appendingPathComponent(".pellar-reports-owner.json")
        let manifest = try JSONDecoder().decode(AnalyticsReportManifest.self, from: bytes)
        let owner = try read(Owner.self, from: ownerURL, label: "output ownership sentinel")
        guard owner.schemaVersion == PellarSchemaVersion.v1, manifest.schemaVersion == owner.schemaVersion,
              manifest.completionState == "completed", !manifest.segments.isEmpty,
              owner.requestID == manifest.requestID, owner.reportID == manifest.reportID,
              owner.instanceID == manifest.instanceID else {
            throw OpsError(code: .integrityError, message: "No matching completed analytics report.")
        }
        return manifest
    }

    static func validateSegmentLayout(_ manifest: AnalyticsReportManifest, root: URL) throws {
        let segmentDirectory = root.appendingPathComponent("segments", isDirectory: true)
        try rejectSymlink(segmentDirectory, label: "segments directory")
        let expectedFiles = Set(manifest.segments.map { URL(fileURLWithPath: $0.finalRelativePath).lastPathComponent })
        // Finder and similar tools add dotfiles such as .DS_Store; only listed segments may start with a dot.
        let actualFiles = Set(try FileManager.default.contentsOfDirectory(atPath: segmentDirectory.path)
            .filter { !$0.hasPrefix(".") || expectedFiles.contains($0) })
        guard actualFiles == expectedFiles, expectedFiles.count == manifest.segments.count else {
            throw OpsError(code: .integrityError, message: "Completed report directory contains unlisted or missing segment artifacts.")
        }
        for (index, segment) in manifest.segments.enumerated() {
            guard !segment.segmentID.isEmpty, segment.apiOrdinal == index + 1, segment.completionState == "completed",
                  segment.appleChecksum.algorithm == "MD5", segment.localChecksum.algorithm == "SHA-256",
                  segment.finalRelativePath == "segments/\(safeID(segment.segmentID)).raw"
            else { throw OpsError(code: .integrityError, message: "Completed report manifest has invalid provenance/order.") }
            try rejectSymlink(root.appendingPathComponent(segment.finalRelativePath), label: "completed segment")
        }
    }

    private static func verifyCompletedManifest(_ manifest: AnalyticsReportManifest, root: URL) throws {
        try validateSegmentLayout(manifest, root: root)
        for segment in manifest.segments {
            let digest = try digest(root.appendingPathComponent(segment.finalRelativePath))
            guard digest.size == segment.rawByteCount, digest.md5 == segment.appleChecksum.value,
                  digest.sha256 == segment.localChecksum.value
            else { throw OpsError(code: .integrityError, message: "Completed report file no longer matches its manifest.") }
        }
    }

    private static func verifyInProgressArtifacts(
        _ segments: [AnalyticsReportManifest.Segment],
        in directory: URL
    ) throws {
        let finalNames = segments.map {
            URL(fileURLWithPath: $0.finalRelativePath).lastPathComponent
        }
        let expected = Set(finalNames + finalNames.map { $0 + ".receipt.json" })
        let actual = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        guard actual == expected else {
            throw OpsError(
                code: .integrityError,
                message: "In-progress report directory contains replaced, orphaned, partial, or missing segment artifacts; completion was refused."
            )
        }
    }

    private static func verifyFinalArtifactSet(
        _ segments: [AnalyticsReportManifest.Segment],
        in directory: URL
    ) throws {
        let expected = Set(segments.map {
            URL(fileURLWithPath: $0.finalRelativePath).lastPathComponent
        })
        let actual = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        guard actual == expected else {
            throw OpsError(
                code: .integrityError,
                message: "Report directory changed during finalization; completion was refused."
            )
        }
    }

    private static func verify(
        _ segment: AnalyticsReportManifest.Segment,
        file: URL,
        expectedID: String,
        expectedMD5: String?,
        expectedSize: Int64?
    ) throws {
        let digest = try digest(file)
        guard segment.segmentID == expectedID,
              segment.appleChecksum.algorithm == "MD5", segment.localChecksum.algorithm == "SHA-256",
              segment.appleChecksum.value == expectedMD5?.lowercased(), segment.rawByteCount == expectedSize,
              digest.size == segment.rawByteCount, digest.md5 == segment.appleChecksum.value,
              digest.sha256 == segment.localChecksum.value
        else { throw OpsError(code: .integrityError, message: "Tool-owned completed segment receipt/file failed verification.") }
    }
}
