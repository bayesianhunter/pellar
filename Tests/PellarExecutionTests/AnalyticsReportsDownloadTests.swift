import PellarASC
import PellarCore
@testable import PellarExecution
import CryptoKit
import Foundation
import Testing

private func decodeResource<T: Decodable>(_ type: T.Type, _ json: String) -> T {
    try! JSONDecoder().decode(T.self, from: Data(json.utf8))
}

private func request(_ id: String = "request-1") -> ASCAnalyticsReportRequestResource {
    decodeResource(ASCAnalyticsReportRequestResource.self, #"{"id":"\#(id)","attributes":{"accessType":"ONGOING","stoppedDueToInactivity":false}}"#)
}
private func report(_ id: String = "report-1") -> ASCAnalyticsReportResource {
    decodeResource(ASCAnalyticsReportResource.self, #"{"id":"\#(id)","attributes":{"name":"App Usage Detailed","category":"APP_USAGE"}}"#)
}
private func instance(_ id: String = "instance-1") -> ASCAnalyticsReportInstanceResource {
    decodeResource(ASCAnalyticsReportInstanceResource.self, #"{"id":"\#(id)","attributes":{"granularity":"DAILY","processingDate":"2026-08-07"}}"#)
}
private func md5(_ data: Data) -> String { Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() }
private func segment(_ id: String, data: Data, url: String = "https://download.example/file.csv.gz?secret=SIGNED") -> ASCAnalyticsReportSegmentResource {
    decodeResource(ASCAnalyticsReportSegmentResource.self, #"{"id":"\#(id)","attributes":{"checksum":"\#(md5(data))","sizeInBytes":\#(data.count),"url":"\#(url)"}}"#)
}

private final class FixtureReportsClient: AnalyticsReportsASCClienting, @unchecked Sendable {
    let requestValue: ASCAnalyticsReportRequestResource
    let reportValues: [ASCAnalyticsReportResource]
    let reportValue: ASCAnalyticsReportResource
    let instanceValues: [ASCAnalyticsReportInstanceResource]
    let instanceValue: ASCAnalyticsReportInstanceResource
    let segmentValues: [ASCAnalyticsReportSegmentResource]
    let refreshed: ASCAnalyticsReportSegmentResource?
    init(
        requestValue: ASCAnalyticsReportRequestResource = request(),
        reportValues: [ASCAnalyticsReportResource] = [report()],
        reportValue: ASCAnalyticsReportResource = report(),
        instanceValues: [ASCAnalyticsReportInstanceResource] = [instance()],
        instanceValue: ASCAnalyticsReportInstanceResource = instance(),
        segmentValues: [ASCAnalyticsReportSegmentResource],
        refreshed: ASCAnalyticsReportSegmentResource? = nil
    ) {
        self.requestValue = requestValue; self.reportValues = reportValues; self.reportValue = reportValue
        self.instanceValues = instanceValues; self.instanceValue = instanceValue
        self.segmentValues = segmentValues; self.refreshed = refreshed
    }
    func getAnalyticsReportRequest(id: String) async throws -> ASCAnalyticsReportRequestResource { requestValue }
    func listAnalyticsReports(requestID: String, limit: Int, cursor: String?) async throws -> (items: [ASCAnalyticsReportResource], pagination: ASCPagination) { (reportValues, .init(count: reportValues.count, hasMore: false, nextCursor: nil)) }
    func getAnalyticsReport(id: String) async throws -> ASCAnalyticsReportResource { reportValue }
    func listAnalyticsReportInstances(reportID: String, granularity: String?, processingDate: String?, limit: Int, cursor: String?) async throws -> (items: [ASCAnalyticsReportInstanceResource], pagination: ASCPagination) { (instanceValues, .init(count: instanceValues.count, hasMore: false, nextCursor: nil)) }
    func getAnalyticsReportInstance(id: String) async throws -> ASCAnalyticsReportInstanceResource { instanceValue }
    func listAnalyticsReportSegments(instanceID: String, limit: Int, cursor: String?) async throws -> (items: [ASCAnalyticsReportSegmentResource], pagination: ASCPagination) { (segmentValues, .init(count: segmentValues.count, hasMore: false, nextCursor: nil)) }
    func getAnalyticsReportSegment(id: String) async throws -> ASCAnalyticsReportSegmentResource { refreshed ?? segmentValues.first! }
}

private actor FixtureSegmentDownloader: SignedSegmentDownloading {
    struct Script: Sendable { let status: Int; let headers: [String: String]; let data: Data }
    private var scripts: [Script]
    private(set) var calls: [(url: String, range: Int64?)] = []
    init(_ scripts: [Script]) { self.scripts = scripts }
    func download(url: URL, rangeStart: Int64?) async throws -> SignedSegmentResponse {
        calls.append((url.absoluteString, rangeStart))
        guard !scripts.isEmpty else { throw OpsError(code: .internalError, message: "fixture exhausted") }
        let script = scripts.removeFirst()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("report-fixture-\(UUID().uuidString)")
        try script.data.write(to: file)
        return .init(statusCode: script.status, headers: script.headers, temporaryFile: file)
    }
    var callCount: Int { calls.count }
}

private struct LeakyFailingDownloader: SignedSegmentDownloading {
    func download(url: URL, rangeStart: Int64?) async throws -> SignedSegmentResponse {
        throw OpsError(code: .transportError, message: "timeout at \(url.absoluteString)")
    }
}

private func tempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("app-reports-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let fixedNow = Date(timeIntervalSince1970: 1_786_156_800)

@Suite("Raw Analytics Reports downloader")
struct AnalyticsReportsDownloadTests {
    @Test("multi-segment gzip bytes stay separate and manifest labels MD5 and SHA-256 honestly")
    func multiSegmentRawManifest() async throws {
        let a = Data([0x1f, 0x8b, 0x08, 0x00, 0x41])
        let b = Data([0x1f, 0x8b, 0x08, 0x00, 0x42, 0x43])
        let client = FixtureReportsClient(segmentValues: [segment("a/b", data: a), segment("a?b", data: b)])
        let binary = FixtureSegmentDownloader([
            .init(status: 200, headers: ["content-type": "text/csv", "content-encoding": "gzip"], data: a),
            .init(status: 200, headers: ["content-type": "text/csv", "content-encoding": "gzip"], data: b),
        ])
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        let result = try await AnalyticsReportDownloadService(client: client, downloader: binary, now: { fixedNow }).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
        #expect(result.manifest.segments.map(\.apiOrdinal) == [1, 2])
        #expect(result.manifest.segmentOrder == "api_response_ordinal_only_no_semantic_ordering")
        #expect(result.manifest.segments.allSatisfy { $0.appleChecksum.algorithm == "MD5" && $0.localChecksum.algorithm == "SHA-256" && $0.magic == "gzip" })
        #expect(result.manifest.segments[0].finalRelativePath != result.manifest.segments[1].finalRelativePath)
        #expect(try Data(contentsOf: output.appendingPathComponent(result.manifest.segments[0].finalRelativePath)) == a)
        let manifestBytes = try Data(contentsOf: result.manifestURL)
        #expect(!String(decoding: manifestBytes, as: UTF8.self).contains("SIGNED"))
        let verifiedFiles = try AnalyticsReportDownloadService.verifiedCompletedFiles(in: output)
        #expect(verifiedFiles == Set([result.manifestURL.path, output.appendingPathComponent(".pellar-reports-owner.json").path]
            + result.manifest.segments.map { output.appendingPathComponent($0.finalRelativePath).path }))
        try Data("replacement".utf8).write(to: output.appendingPathComponent(result.manifest.segments[0].finalRelativePath))
        #expect(throws: OpsError.self) { try AnalyticsReportDownloadService.verifiedCompletedFiles(in: output) }
    }

    @Test("a completed manifest past the bookkeeping bound is refused, not read whole")
    func oversizedManifestIsRefused() async throws {
        let a = Data([0x1f, 0x8b, 0x08, 0x00, 0x41])
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        func download() async throws -> AnalyticsReportDownloadResult {
            try await AnalyticsReportDownloadService(
                client: FixtureReportsClient(segmentValues: [segment("a", data: a)]),
                downloader: FixtureSegmentDownloader([.init(status: 200, headers: ["content-type": "text/csv"], data: a)]),
                now: { fixedNow }
            ).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
                       outputDirectory: output, resumePolicy: .restart, overwrite: false)
        }
        let manifest = try await download().manifestURL
        _ = try await download()

        let handle = try FileHandle(forWritingTo: manifest)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x20, count: 16 * 1_024 * 1_024))
        try handle.close()
        let error = await #expect(throws: OpsError.self) { _ = try await download() }
        #expect(error?.message == "Existing report manifest is invalid.")
    }

    @Test("downloaded reports and their bookkeeping are private on disk")
    func downloadedArtifactsArePrivate() async throws {
        let a = Data([0x1f, 0x8b, 0x08, 0x00, 0x41])
        let client = FixtureReportsClient(segmentValues: [segment("a", data: a)])
        let binary = FixtureSegmentDownloader([
            .init(status: 200, headers: ["content-type": "text/csv"], data: a),
        ])
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        let result = try await AnalyticsReportDownloadService(
            client: client, downloader: binary, now: { fixedNow }
        ).download(
            requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
            outputDirectory: output, resumePolicy: .restart, overwrite: false
        )

        var checked = 0
        for url in [
            result.manifestURL,
            output.appendingPathComponent(result.manifest.segments[0].finalRelativePath),
        ] {
            let mode = try #require(
                FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
                    as? NSNumber
            )
            #expect(mode.int16Value == 0o600, "\(url.lastPathComponent) is not private")
            checked += 1
        }
        #expect(checked == 2)
    }

    @Test("duplicate segment IDs fail before the signed data plane")
    func duplicateIDs() async throws {
        let data = Data("x".utf8), s = segment("dup", data: Data("x".utf8))
        let binary = FixtureSegmentDownloader([.init(status: 200, headers: [:], data: data)])
        let output = try tempDirectory(); defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s, s]), downloader: binary).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
            Issue.record("expected duplicate failure")
        } catch let error as OpsError { #expect(error.code == .remoteStateError) }
        #expect(await binary.callCount == 0)
    }

    @Test("expired URL refresh is bounded and signed URLs never enter manifest")
    func expiredRefresh() async throws {
        let bytes = Data("raw".utf8)
        let old = segment("s", data: bytes, url: "https://old.example/x?token=OLD")
        let fresh = segment("s", data: bytes, url: "https://new.example/x?token=NEW")
        let binary = FixtureSegmentDownloader([
            .init(status: 403, headers: [:], data: Data()), .init(status: 200, headers: [:], data: bytes),
        ])
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        let result = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [old], refreshed: fresh), downloader: binary, maximumURLRefreshes: 1).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
        #expect(await binary.callCount == 2)
        let text = String(decoding: try Data(contentsOf: result.manifestURL), as: UTF8.self)
        #expect(!text.contains("old.example") && !text.contains("new.example") && !text.contains("token="))
    }

    @Test("partial is preserved then exact 206 range resumes")
    func partialResume() async throws {
        let full = Data("abcdefghij".utf8), half = Data(full.prefix(5)), rest = Data(full.dropFirst(5))
        let s = segment("resume", data: full)
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        let first = FixtureSegmentDownloader([.init(status: 200, headers: [:], data: half)])
        do { _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: first).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .range, overwrite: false) } catch {}
        let partial = try #require(FileManager.default.enumerator(at: output.appendingPathComponent("segments"), includingPropertiesForKeys: nil)?.allObjects.compactMap { $0 as? URL }.first { $0.pathExtension == "partial" })
        #expect(try Data(contentsOf: partial) == half)
        let second = FixtureSegmentDownloader([.init(status: 206, headers: ["content-range": "bytes 5-9/10"], data: rest)])
        let result = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: second).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .range, overwrite: false)
        #expect(await second.calls.first?.range == 5)
        #expect(try Data(contentsOf: output.appendingPathComponent(result.manifest.segments[0].finalRelativePath)) == full)
    }

    /// A `.partial` is appended in place and renamed into the final, so its mode carries forward.
    @Test("a legacy world-readable partial or final is narrowed, not carried forward")
    func legacyArtifactsAreNarrowed() async throws {
        let full = Data("abcdefghij".utf8), half = Data(full.prefix(5))
        let s = segment("legacy", data: full)
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }

        let first = FixtureSegmentDownloader([.init(status: 200, headers: [:], data: half)])
        do {
            _ = try await AnalyticsReportDownloadService(
                client: FixtureReportsClient(segmentValues: [s]), downloader: first
            ).download(
                requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
                outputDirectory: output, resumePolicy: .range, overwrite: false
            )
        } catch {}
        let partial = try #require(
            FileManager.default.enumerator(
                at: output.appendingPathComponent("segments"), includingPropertiesForKeys: nil
            )?.allObjects.compactMap { $0 as? URL }.first { $0.pathExtension == "partial" }
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: partial.path
        )

        let second = FixtureSegmentDownloader([
            .init(status: 206, headers: ["content-range": "bytes 5-9/10"], data: Data(full.dropFirst(5)))
        ])
        let result = try await AnalyticsReportDownloadService(
            client: FixtureReportsClient(segmentValues: [s]), downloader: second
        ).download(
            requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
            outputDirectory: output, resumePolicy: .range, overwrite: false
        )
        let finalURL = output.appendingPathComponent(result.manifest.segments[0].finalRelativePath)
        #expect(try Data(contentsOf: finalURL) == full)
        #expect(try mode(of: finalURL) == 0o600)

        // A completed final that a recovery run adopts rather than redownloads.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: finalURL.path
        )
        _ = try await AnalyticsReportDownloadService(
            client: FixtureReportsClient(segmentValues: [s]),
            downloader: FixtureSegmentDownloader([])
        ).download(
            requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
            outputDirectory: output, resumePolicy: .range, overwrite: false
        )
        #expect(try mode(of: finalURL) == 0o600)
    }

    private func mode(of url: URL) throws -> Int16 {
        try #require(
            FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        ).int16Value
    }

    @Test("ignored or mismatched range fails closed and keeps partial", arguments: [
        (200, [:]), (206, ["content-range": "bytes 4-9/10"]),
    ])
    func rangeFailure(status: Int, headers: [String: String]) async throws {
        let full = Data("abcdefghij".utf8), half = Data(full.prefix(5)), s = segment("range", data: full)
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        do { _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: FixtureSegmentDownloader([.init(status: 200, headers: [:], data: half)])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .range, overwrite: false) } catch {}
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: FixtureSegmentDownloader([.init(status: status, headers: headers, data: Data(full.dropFirst(5)))])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .range, overwrite: false)
            Issue.record("expected range failure")
        } catch let error as OpsError { #expect(error.code == .remoteStateError) }
        #expect(!FileManager.default.fileExists(atPath: output.appendingPathComponent("manifest.json").path))
    }

    @Test("size and Apple MD5 mismatches fail with partial and no completed manifest", arguments: [
        Data("short".utf8), Data("xxxxxxxxxx".utf8),
    ])
    func integrityMismatch(downloaded: Data) async throws {
        let expected = Data("abcdefghij".utf8), output = try tempDirectory()
        try FileManager.default.removeItem(at: output); defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [segment("bad", data: expected)]), downloader: FixtureSegmentDownloader([.init(status: 200, headers: [:], data: downloaded)])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
            Issue.record("expected integrity failure")
        } catch let error as OpsError { #expect(error.code == .integrityError) }
        #expect(!FileManager.default.fileExists(atPath: output.appendingPathComponent("manifest.json").path))
    }

    @Test("signed data plane 429 is structured and URL-redacted")
    func rateLimited() async throws {
        let bytes = Data("x".utf8), output = try tempDirectory()
        try FileManager.default.removeItem(at: output); defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [segment("s", data: bytes)]), downloader: FixtureSegmentDownloader([.init(status: 429, headers: [:], data: Data())])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
            Issue.record("expected rate limit")
        } catch let error as OpsError {
            #expect(error.code == .rateLimited)
            #expect(!error.message.contains("download.example") && !String(describing: error.details).contains("SIGNED"))
        }
    }

    @Test("completed rerun is idempotent despite Finder dotfiles and mismatched overwrite selection is refused")
    func idempotentAndOverwriteRefusal() async throws {
        let bytes = Data("complete".utf8), s = segment("one", data: bytes)
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: FixtureSegmentDownloader([.init(status: 200, headers: [:], data: bytes)])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
        let unused = FixtureSegmentDownloader([])
        let rerun = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: unused).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
        let unusedCallCount = await unused.callCount
        #expect(rerun.idempotent && unusedCallCount == 0)
        try Data().write(to: output.appendingPathComponent("segments/.DS_Store"))
        let finderTouched = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: unused).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
        let finderCallCount = await unused.callCount
        #expect(finderTouched.idempotent && finderCallCount == 0)
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: unused).download(requestID: "other", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: true)
            Issue.record("expected selection refusal")
        } catch let error as OpsError { #expect(error.code == .integrityError) }
    }

    @Test("completed first segment is receipt-verified and not redownloaded after second fails")
    func multiSegmentFailureResume() async throws {
        let a = Data("first".utf8), b = Data("second".utf8)
        let segments = [segment("one", data: a), segment("two", data: b)]
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        let first = FixtureSegmentDownloader([
            .init(status: 200, headers: [:], data: a), .init(status: 500, headers: [:], data: Data()),
        ])
        do { _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: segments), downloader: first).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false) } catch {}
        let second = FixtureSegmentDownloader([.init(status: 200, headers: [:], data: b)])
        let result = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: segments), downloader: second).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
        #expect(await second.callCount == 1)
        #expect(result.manifest.segments.map(\.segmentID) == ["one", "two"])
    }

    @Test("segment identity paths survive API reordering without orphan files")
    func reorderedSegmentsResumeByID() async throws {
        let a = Data("first".utf8), b = Data("second".utf8)
        let one = segment("one", data: a), two = segment("two", data: b)
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await AnalyticsReportDownloadService(
                client: FixtureReportsClient(segmentValues: [one, two]),
                downloader: FixtureSegmentDownloader([
                    .init(status: 200, headers: [:], data: a),
                    .init(status: 500, headers: [:], data: Data()),
                ])
            ).download(
                requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
                outputDirectory: output, resumePolicy: .restart, overwrite: false
            )
        } catch {}

        let second = FixtureSegmentDownloader([.init(status: 200, headers: [:], data: b)])
        let result = try await AnalyticsReportDownloadService(
            client: FixtureReportsClient(segmentValues: [two, one]), downloader: second
        ).download(
            requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
            outputDirectory: output, resumePolicy: .restart, overwrite: false
        )
        #expect(await second.callCount == 1)
        #expect(result.manifest.segments.map(\.segmentID) == ["two", "one"])
        #expect(result.manifest.segments.map(\.apiOrdinal) == [1, 2])
        let files = try FileManager.default.contentsOfDirectory(
            atPath: output.appendingPathComponent("segments").path
        )
        #expect(files.count == 2)
        #expect(files.allSatisfy { $0.hasSuffix(".raw") })
    }

    @Test("completed manifests reject unlisted segment artifacts")
    func completedManifestRejectsOrphans() async throws {
        let bytes = Data("complete".utf8), value = segment("one", data: bytes)
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await AnalyticsReportDownloadService(
            client: FixtureReportsClient(segmentValues: [value]),
            downloader: FixtureSegmentDownloader([.init(status: 200, headers: [:], data: bytes)])
        ).download(
            requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
            outputDirectory: output, resumePolicy: .restart, overwrite: false
        )
        try Data("orphan".utf8).write(
            to: output.appendingPathComponent("segments/orphan.raw")
        )
        await #expect(throws: OpsError.self) {
            _ = try await AnalyticsReportDownloadService(
                client: FixtureReportsClient(segmentValues: [value]),
                downloader: FixtureSegmentDownloader([])
            ).download(
                requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
                outputDirectory: output, resumePolicy: .restart, overwrite: false
            )
        }
    }

    @Test("in-progress downloads reject segments removed from the refreshed API set")
    func inProgressManifestRejectsReplacedSegments() async throws {
        let a = Data("first".utf8), b = Data("second".utf8)
        let one = segment("one", data: a), two = segment("two", data: b)
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }

        do {
            _ = try await AnalyticsReportDownloadService(
                client: FixtureReportsClient(segmentValues: [one, two]),
                downloader: FixtureSegmentDownloader([
                    .init(status: 200, headers: [:], data: a),
                    .init(status: 500, headers: [:], data: Data()),
                ])
            ).download(
                requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
                outputDirectory: output, resumePolicy: .restart, overwrite: false
            )
        } catch {}

        await #expect(throws: OpsError.self) {
            _ = try await AnalyticsReportDownloadService(
                client: FixtureReportsClient(segmentValues: [two]),
                downloader: FixtureSegmentDownloader([
                    .init(status: 200, headers: [:], data: b)
                ])
            ).download(
                requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
                outputDirectory: output, resumePolicy: .restart, overwrite: false
            )
        }
        #expect(!FileManager.default.fileExists(
            atPath: output.appendingPathComponent("manifest.json").path
        ))
    }

    @Test("verified final without receipt recovers the crash window without redownloading")
    func finalWithoutReceiptRecovery() async throws {
        let a = Data([0x1f, 0x8b, 0x08, 0x00, 0x41]), b = Data("second".utf8)
        let segments = [segment("one", data: a), segment("two", data: b)]
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await AnalyticsReportDownloadService(
                client: FixtureReportsClient(segmentValues: segments),
                downloader: FixtureSegmentDownloader([
                    .init(status: 200, headers: ["content-type": "application/gzip"], data: a),
                    .init(status: 500, headers: [:], data: Data()),
                ])
            ).download(
                requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
                outputDirectory: output, resumePolicy: .restart, overwrite: false
            )
        } catch {}
        let receipt = try #require(
            FileManager.default.enumerator(
                at: output.appendingPathComponent("segments"), includingPropertiesForKeys: nil
            )?.allObjects.compactMap { $0 as? URL }.first { $0.lastPathComponent.hasSuffix(".receipt.json") }
        )
        try FileManager.default.removeItem(at: receipt)

        let second = FixtureSegmentDownloader([.init(status: 200, headers: [:], data: b)])
        let result = try await AnalyticsReportDownloadService(
            client: FixtureReportsClient(segmentValues: segments), downloader: second
        ).download(
            requestID: "request-1", reportID: "report-1", instanceID: "instance-1",
            outputDirectory: output, resumePolicy: .restart, overwrite: false
        )

        #expect(await second.callCount == 1)
        #expect(result.manifest.segments.map(\.segmentID) == ["one", "two"])
        #expect(result.manifest.segments[0].magic == "gzip")
        #expect(result.manifest.segments[0].contentType == nil)
        #expect(result.manifest.segments[0].contentEncoding == nil)
        #expect(result.manifest.segments[0].localChecksum.algorithm == "SHA-256")
        #expect(!FileManager.default.fileExists(atPath: receipt.path))
    }

    @Test("non-tool-owned output is refused and preserved even with overwrite")
    func foreignOutputPreserved() async throws {
        let output = try tempDirectory(); defer { try? FileManager.default.removeItem(at: output) }
        let foreign = output.appendingPathComponent("keep.txt"), bytes = Data("do not touch".utf8)
        try bytes.write(to: foreign)
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [segment("s", data: Data("x".utf8))]), downloader: FixtureSegmentDownloader([])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: true)
            Issue.record("expected ownership refusal")
        } catch let error as OpsError { #expect(error.code == .integrityError) }
        #expect(try Data(contentsOf: foreign) == bytes)
    }

    @Test("mismatched request report or instance detail ID fails before data plane")
    func detailIDMismatch() async throws {
        let bytes = Data("x".utf8), s = segment("s", data: bytes)
        let clients = [
            FixtureReportsClient(requestValue: request("wrong"), segmentValues: [s]),
            FixtureReportsClient(reportValue: report("wrong"), segmentValues: [s]),
            FixtureReportsClient(instanceValue: instance("wrong"), segmentValues: [s]),
        ]
        for client in clients {
            let binary = FixtureSegmentDownloader([]), output = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                _ = try await AnalyticsReportDownloadService(client: client, downloader: binary).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
                Issue.record("expected detail ID failure")
            } catch let error as OpsError { #expect(error.code == .remoteStateError) }
            #expect(await binary.callCount == 0)
        }
    }

    @Test("empty segment list fails without creating a completed manifest")
    func emptySegments() async throws {
        let output = try tempDirectory(); defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: []), downloader: FixtureSegmentDownloader([])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
            Issue.record("expected empty failure")
        } catch let error as OpsError { #expect(error.code == .remoteStateError) }
        #expect(!FileManager.default.fileExists(atPath: output.appendingPathComponent("manifest.json").path))
    }

    @Test("full-size verified partial is finalized without a Range request")
    func fullSizePartialReuse() async throws {
        let full = Data("abcdefghij".utf8), half = Data(full.prefix(5)), s = segment("full-partial", data: full)
        let output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        do { _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: FixtureSegmentDownloader([.init(status: 200, headers: [:], data: half)])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .range, overwrite: false) } catch {}
        let partial = try #require(FileManager.default.enumerator(at: output.appendingPathComponent("segments"), includingPropertiesForKeys: nil)?.allObjects.compactMap { $0 as? URL }.first { $0.pathExtension == "partial" })
        try full.write(to: partial)
        let unused = FixtureSegmentDownloader([])
        let result = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [s]), downloader: unused).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .range, overwrite: false)
        #expect(await unused.callCount == 0)
        #expect(result.manifest.segments[0].rawByteCount == Int64(full.count))
    }

    @Test("transport timeout text is replaced so signed URL and query cannot leak")
    func timeoutRedaction() async throws {
        let bytes = Data("x".utf8), output = try tempDirectory(); try FileManager.default.removeItem(at: output)
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [segment("s", data: bytes, url: "https://secret.example/file?token=TOPSECRET")]), downloader: LeakyFailingDownloader()).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: output, resumePolicy: .restart, overwrite: false)
            Issue.record("expected timeout")
        } catch let error as OpsError {
            let rendered = error.message + String(describing: error.details)
            #expect(error.code == .transportError && !rendered.contains("secret.example") && !rendered.contains("TOPSECRET"))
        }
    }

    @Test("tool-owned manifest segments and receipt symlinks fail closed without touching targets")
    func symlinkRejection() async throws {
        let bytes = Data("external".utf8), externalRoot = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: externalRoot) }
        let external = externalRoot.appendingPathComponent("target")
        try bytes.write(to: external)

        let manifestOutput = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: manifestOutput) }
        try FileManager.default.createSymbolicLink(at: manifestOutput.appendingPathComponent("manifest.json"), withDestinationURL: external)
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: []), downloader: FixtureSegmentDownloader([])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: manifestOutput, resumePolicy: .restart, overwrite: false)
            Issue.record("expected manifest symlink refusal")
        } catch let error as OpsError { #expect(error.code == .integrityError) }

        let segmentsOutput = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: segmentsOutput) }
        let owner = #"{"instanceID":"instance-1","reportID":"report-1","requestID":"request-1","schemaVersion":"pellar/1.0.0"}"#
        try owner.write(to: segmentsOutput.appendingPathComponent(".pellar-reports-owner.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: segmentsOutput.appendingPathComponent("segments"), withDestinationURL: externalRoot)
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: [segment("s", data: Data("x".utf8))]), downloader: FixtureSegmentDownloader([])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: segmentsOutput, resumePolicy: .restart, overwrite: false)
            Issue.record("expected segments symlink refusal")
        } catch let error as OpsError { #expect(error.code == .integrityError) }

        let receiptOutput = try tempDirectory(); try FileManager.default.removeItem(at: receiptOutput)
        defer { try? FileManager.default.removeItem(at: receiptOutput) }
        let firstBytes = Data("first".utf8), secondBytes = Data("second".utf8)
        let receiptSegments = [segment("first", data: firstBytes), segment("second", data: secondBytes)]
        do {
            _ = try await AnalyticsReportDownloadService(
                client: FixtureReportsClient(segmentValues: receiptSegments),
                downloader: FixtureSegmentDownloader([
                    .init(status: 200, headers: [:], data: firstBytes),
                    .init(status: 500, headers: [:], data: Data()),
                ])
            ).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: receiptOutput, resumePolicy: .restart, overwrite: false)
        } catch {}
        let receipt = try #require(FileManager.default.enumerator(at: receiptOutput.appendingPathComponent("segments"), includingPropertiesForKeys: nil)?.allObjects.compactMap { $0 as? URL }.first { $0.lastPathComponent.hasSuffix(".receipt.json") })
        try FileManager.default.removeItem(at: receipt)
        try FileManager.default.createSymbolicLink(at: receipt, withDestinationURL: external)
        do {
            _ = try await AnalyticsReportDownloadService(client: FixtureReportsClient(segmentValues: receiptSegments), downloader: FixtureSegmentDownloader([])).download(requestID: "request-1", reportID: "report-1", instanceID: "instance-1", outputDirectory: receiptOutput, resumePolicy: .restart, overwrite: false)
            Issue.record("expected receipt symlink refusal")
        } catch let error as OpsError { #expect(error.code == .integrityError) }
        #expect(try Data(contentsOf: external) == bytes)
    }

    @Test("initial signed request is HTTPS-only, identity encoded, and has no bearer")
    func noBearer() throws {
        let request = try URLSessionSignedSegmentDownloader.makeRequest(url: URL(string: "https://example.test/file?secret=x")!, rangeStart: 12)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=12-")
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        #expect(throws: OpsError.self) { try URLSessionSignedSegmentDownloader.makeRequest(url: URL(string: "http://example.test/file")!, rangeStart: nil) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["Authorization": "Bearer LEAK", "X-Test": "ok"]
        let sanitized = URLSessionSignedSegmentDownloader.sanitizedConfiguration(configuration)
        #expect((sanitized.httpAdditionalHeaders?["Authorization"] as? String) == nil)
        #expect((sanitized.httpAdditionalHeaders?["X-Test"] as? String) == "ok")

        var redirect = URLRequest(url: URL(string: "https://redirect.example/file")!)
        redirect.setValue("Bearer LEAK", forHTTPHeaderField: "Authorization")
        #expect(URLSessionSignedSegmentDownloader.sanitizedRedirectRequest(redirect)?.value(forHTTPHeaderField: "Authorization") == nil)
        redirect.url = URL(string: "http://redirect.example/file")!
        #expect(URLSessionSignedSegmentDownloader.sanitizedRedirectRequest(redirect) == nil)
    }
}
