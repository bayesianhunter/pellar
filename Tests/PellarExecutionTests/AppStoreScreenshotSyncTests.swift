import PellarASC
import PellarCore
import Foundation
import Testing

@testable import PellarExecution

// Screenshot sync deletes the old images before creating new ones, with no
// undo, so the ordering tests matter more than the happy path.

/// Records sleeps from the `@Sendable` `sleepSeconds` closure, which cannot
/// capture a mutable local.
private final class SleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func record(_ seconds: Double) { lock.lock(); values.append(seconds); lock.unlock() }
    func count() -> Int { lock.lock(); defer { lock.unlock() }; return values.count }
}

@Suite("App Store screenshot sync")
struct AppStoreScreenshotSyncTests {
    @Test("a created-set checkpoint is cleared when recovery advances to an existing target")
    func crossTargetCreatedSetCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (a, sa) = try file(root, "a.png", bytes: "one")
        let (b, sb) = try file(root, "b.png", bytes: "two")
        let (c, sc) = try file(root, "c.png", bytes: "three")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_65", files: [a, b]),
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [c])
        ])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: a.fileName, size: sa, path: a.path)
        try await client.stageUpload(fileName: b.fileName, size: sb, path: b.path)
        try await client.stageUpload(fileName: c.fileName, size: sc, path: c.path)
        await client.rateLimitNextScreenshotReserve(named: "b.png")
        let adapter = AppStoreReleaseAdapter(client: client, binaryTransport: FakeBuildUploadBinaryTransport(), now: { AppStoreFixtures.now }, sleepSeconds: { _ in })
        let before = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion)
        let first = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: ["_ops_dispatch_id": "claim1"], sealed: sealedVersion.sealed))
        #expect(first.state == .unknown)
        #expect(first.evidence["screenshot_created_set"] == "set-APP_IPHONE_65")
        var receipt = first.evidence
        receipt["_ops_dispatch_id"] = "claim1"
        receipt["_ops_initial_observation"] = .object(before.evidence)
        let observed = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: receipt, sealed: sealedVersion.sealed))
        #expect(observed.recoveryProof != nil)
        await client.rateLimitNextScreenshotReserve(named: "c.png")
        receipt["_ops_dispatch_id"] = "claim2"
        let second = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: receipt, sealed: sealedVersion.sealed))
        #expect(second.state == .unknown)
        #expect(second.evidence["screenshot_touched_through"] == .int(1))
        // Same newest-value merge as ReleaseExecutionEngine.observationContext.
        receipt.merge(second.evidence) { _, newer in newer }
        let after = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: receipt, sealed: sealedVersion.sealed))
        #expect(after.recoveryProof != nil)
        let resumed = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil,
            context: .init(attemptID: "attempt", attemptEvidence: receipt, sealed: sealedVersion.sealed))
        #expect(resumed.state == .accepted)
        let calls = await client.screenshotCalls
        #expect(calls.filter { $0 == "createSet:APP_IPHONE_65" }.count == 1)
        #expect(calls.filter { $0 == "delete:stale-1" }.count == 1)
        #expect(calls.filter { $0 == "reserve:a.png" }.count == 1)
        #expect(calls.filter { $0 == "reserve:b.png" }.count == 2)
        #expect(calls.filter { $0 == "reserve:c.png" }.count == 2)
    }

    @Test("upload and commit 429 resume the exact screenshot reservation without another reserve", arguments: [false, true])
    func screenshotCommit429(duringUpload: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "one.png", bytes: "abcdef")
        let subject = try plan(screenshots: [.init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: one.fileName, size: size, path: one.path)
        await client.enableScreenshotReservationReadback()
        let transport = FakeBuildUploadBinaryTransport()
        if duringUpload { await transport.rateLimitNextUpload() } else { await client.rateLimitNextScreenshotCommit() }
        let adapter = AppStoreReleaseAdapter(client: client, binaryTransport: transport, now: { AppStoreFixtures.now }, sleepSeconds: { _ in })
        let before = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion)
        let first = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: ["_ops_dispatch_id": "claim"], sealed: sealedVersion.sealed))
        var receipt = first.evidence
        receipt["_ops_dispatch_id"] = "claim"
        receipt["_ops_initial_observation"] = .object(before.evidence)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: receipt, sealed: sealedVersion.sealed)
        let observed = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: context)
        #expect(observed.recoveryProof != nil)
        let resumed = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: context)
        #expect(resumed.state == .accepted)
        let calls = await client.screenshotCalls
        #expect(calls.filter { $0 == "reserve:one.png" }.count == 1)
        #expect(calls.filter { $0.hasPrefix("commit:shot-one.png:") }.count == (duringUpload ? 1 : 2))
        #expect(await transport.recorded().count == (duringUpload ? 2 : 1))
        #expect(calls.filter { $0 == "delete:stale-1" }.count == 1)
    }
    @Test("a reserve 429 continues within the same screenshot target without repeating completed writes", arguments: [false, true])
    func partialTarget429(newSet: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (a, sa) = try file(root, "a.png", bytes: "one")
        let (b, sb) = try file(root, "b.png", bytes: "two")
        let display = newSet ? "APP_IPHONE_65" : "APP_IPHONE_67"
        let subject = try plan(screenshots: [.init(locale: "en-US", displayType: display, files: [a, b])])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: a.fileName, size: sa, path: a.path)
        try await client.stageUpload(fileName: b.fileName, size: sb, path: b.path)
        await client.rateLimitNextScreenshotReserve(named: "b.png")
        let adapter = AppStoreReleaseAdapter(client: client, binaryTransport: FakeBuildUploadBinaryTransport(), now: { AppStoreFixtures.now }, sleepSeconds: { _ in })
        let before = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion)
        let first = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: ["_ops_dispatch_id": "claim"], sealed: sealedVersion.sealed))
        #expect(first.state == .unknown)
        var receipt = first.evidence
        receipt["_ops_dispatch_id"] = "claim"
        receipt["_ops_initial_observation"] = .object(before.evidence)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: receipt, sealed: sealedVersion.sealed)
        let observed = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: context)
        #expect(observed.recoveryProof != nil)
        await client.timeoutNextScreenshotReserve(named: "b.png")
        let timedOut = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: context)
        #expect(timedOut.state == .unknown)
        #expect(timedOut.evidence["screenshot_retry_safe"] == false)
        var afterTimeout = receipt
        afterTimeout.merge(timedOut.evidence) { _, new in new }
        let unsafe = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: afterTimeout, sealed: sealedVersion.sealed))
        #expect(unsafe.state == .unknown)
        // The rest of this test exercises the successful retry independently;
        // a real run must retain the timeout's unknown outcome.
        let resumed = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: context)
        #expect(resumed.state == .accepted)
        let calls = await client.screenshotCalls
        #expect(calls.filter { $0 == "delete:stale-1" }.count == (newSet ? 0 : 1))
        #expect(calls.filter { $0 == "createSet:\(display)" }.count == (newSet ? 1 : 0))
        #expect(calls.filter { $0 == "reserve:a.png" }.count == 1)
        #expect(calls.filter { $0 == "reserve:b.png" }.count == 3)
    }
    @Test("processing readback preserves checkpoint and observes waiting")
    func processingPreservesCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "pending.png", bytes: "abcdef")
        let subject = try plan(screenshots: [.init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: one.fileName, size: size, path: one.path)
        await client.setPendingReadBacks(20)
        let adapter = AppStoreReleaseAdapter(client: client, binaryTransport: FakeBuildUploadBinaryTransport(), now: { AppStoreFixtures.now }, sleepSeconds: { _ in })
        let before = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion)
        let first = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: ["_ops_dispatch_id": "claim"], sealed: sealedVersion.sealed))
        #expect(first.state == .unknown)
        #expect(first.evidence["screenshot_touched_through"] == .int(0))
        var receipt = first.evidence
        receipt["_ops_dispatch_id"] = "claim"
        receipt["_ops_initial_observation"] = .object(before.evidence)
        let observation = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: receipt, sealed: sealedVersion.sealed))
        #expect(observation.state == .waiting)
    }

    @Test("readback timeout keeps the screenshot mutation checkpoint")
    func readBackTimeoutKeepsCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "one.png", bytes: "abcdef")
        let subject = try plan(screenshots: [.init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: one.fileName, size: size, path: one.path)
        await client.setLocalizationReadError(afterReads: 1, OpsError(code: .transportError, message: "readback timeout"))
        let adapter = AppStoreReleaseAdapter(client: client, binaryTransport: FakeBuildUploadBinaryTransport(), now: { AppStoreFixtures.now }, sleepSeconds: { _ in })
        let result = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: .init(attemptID: "attempt", attemptEvidence: ["_ops_dispatch_id": "claim"], sealed: sealedVersion.sealed))
        #expect(result.state == .unknown)
        #expect(result.evidence["screenshot_touched_through"] == .int(0))
        #expect(result.evidence["screenshot_dispatch"] == "claim")
    }
    private func file(_ root: URL, _ name: String, bytes: String) throws -> (
        ReleasePlan.AppStoreIntent.ScreenshotSet.File, Int64
    ) {
        let url = root.appendingPathComponent(name)
        try Data(bytes.utf8).write(to: url)
        return (
            .init(
                fileName: name,
                path: url.path,
                sha256: try AppStoreScreenshotChecksum.sha256(path: url.path)
            ),
            Int64(bytes.utf8.count)
        )
    }

    private var sealedVersion: ReleaseObservationContext {
        .init(sealedPredecessors: [
            "create-app-store-version": ["app_store_version_id": .string("version-1")]
        ])
    }

    private func step() -> ReleasePlan.ReleaseStep {
        .init(
            id: "sync-app-store-screenshots", kind: .syncAppStoreScreenshots,
            irreversible: true, advisoryPreconditions: [], advisoryPostcondition: "",
            requiredEvidence: []
        )
    }

    private func plan(
        screenshots: [ReleasePlan.AppStoreIntent.ScreenshotSet]
    ) throws -> ReleasePlan {
        let base = try AppStoreFixtures.authoringPlan()
        return try ReleasePlanFactory.create(from: .init(
            createdAt: "2026-08-08T00:00:00Z",
            app: base.app, release: base.release, build: base.build,
            archive: base.archive, export: base.export, source: base.source,
            artifact: base.artifact, testFlight: base.testFlight,
            appStore: .init(
                submission: base.appStore.submission,
                platform: base.appStore.platform,
                releasePolicy: base.appStore.releasePolicy,
                phasedRelease: base.appStore.phasedRelease,
                readiness: base.appStore.readiness,
                localizations: base.appStore.localizations,
                listing: base.appStore.listing,
                screenshots: screenshots,
                metadataAuthoring: base.appStore.metadataAuthoring,
                reviewDetail: base.appStore.reviewDetail,
                usesNonExemptEncryption: base.appStore.usesNonExemptEncryption
            )
        ))
    }

    @Test("destructive screenshots cannot replay an ambiguous write")
    func screenshotReplaySafety() throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        #expect(adapter.replaySafety(for: step()) == .observeOnlyAfterAmbiguousWrite)
    }

    @Test("after a lost commit resume keeps the completed screenshot set and fills the untouched target")
    func resumeUntouchedScreenshotSet() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (a, sa) = try file(root, "a.png", bytes: "one")
        let (b, sb) = try file(root, "b.png", bytes: "two")
        let subject = try plan(screenshots: [.init(locale: "en-US", displayType: "APP_IPHONE_67", files: [a]),
            .init(locale: "en-US", displayType: "APP_IPHONE_65", files: [b])])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: a.fileName, size: sa, path: a.path)
        try await client.stageUpload(fileName: b.fileName, size: sb, path: b.path)
        await client.loseNextScreenshotCommitResponse()
        let adapter = AppStoreReleaseAdapter(client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now }, sleepSeconds: { _ in })
        let before = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion)
        let first = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil,
            context: .init(attemptID: "attempt", attemptEvidence: ["_ops_dispatch_id": "claim"], sealed: sealedVersion.sealed))
        #expect(first.state == .unknown)
        var receipt = first.evidence
        receipt["_ops_dispatch_id"] = "claim"
        receipt["_ops_initial_observation"] = .object(before.evidence)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: receipt, sealed: sealedVersion.sealed)
        let next = try await adapter.observe(plan: subject, step: step(), artifactFingerprint: nil, context: context)
        #expect(next.recoveryProof?.attemptID == "attempt")
        let resumed = try await adapter.apply(plan: subject, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: context)
        #expect(resumed.state == .accepted)
        #expect(await client.screenshotCalls.filter { $0.hasPrefix("reserve:") } == ["reserve:a.png", "reserve:b.png"])
        #expect(await !client.screenshotCalls.contains("delete:shot-a.png"))
    }

    @Test("source symlinks cannot authorize a replacement even with the expected digest")
    func sourceSymlinkIsUnknown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, _) = try file(root, "original.png", bytes: "same sealed bytes")
        let link = root.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: source.path))
        let subject = try plan(screenshots: [.init(locale: "en-US", displayType: "APP_IPHONE_67", files: [
            .init(fileName: "link.png", path: link.path, sha256: source.sha256)
        ])])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let observation = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now }).observe(
            plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion
        )
        #expect(observation.state == .unknown)
        let calls = await client.screenshotCalls
        #expect(calls.isEmpty)
    }

    @Test("the step only exists when the plan actually carries screenshots")
    func stepIsOptIn() throws {
        let none = try plan(screenshots: [])
        #expect(!none.steps.contains { $0.kind == .syncAppStoreScreenshots })

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, _) = try file(root, "01.png", bytes: "abcdef")
        let some = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])
        let step = try #require(some.steps.first { $0.kind == .syncAppStoreScreenshots })
        // Irreversible, because the delete cannot be undone.
        #expect(step.irreversible)
        #expect(step.requiredEvidence.contains("screenshot_delivery_state"))
    }

    @Test("an empty screenshot set leaves the canonical plan byte-identical")
    func additiveEvolution() throws {
        // The whole point of the absent-means-empty encoding: a plan that
        // authors no screenshots must hash exactly as it did before this field
        // existed, or every already-sealed plan would be retroactively invalid.
        let encoded = try CanonicalJSON.data(for: try plan(screenshots: []))
        let text = try #require(String(data: encoded, encoding: .utf8))
        // Not a bare "screenshots" search: readiness already carries an
        // unrelated `screenshotsRequired` flag, so only the key itself counts.
        #expect(!text.contains("\"screenshots\":"))
    }

    @Test("every planned file is read and hashed before anything is deleted")
    func preflightPrecedesDeletion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (good, _) = try file(root, "01.png", bytes: "abcdef")
        // The second file is named in the plan but never written to disk. If
        // the adapter deleted as it walked, the live listing would already be
        // empty by the time it noticed.
        let missing = ReleasePlan.AppStoreIntent.ScreenshotSet.File(
            fileName: "02.png",
            path: root.appendingPathComponent("02.png").path,
            sha256: String(repeating: "0", count: 64)
        )
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [good, missing])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .failed)
        #expect(await client.screenshotCalls.allSatisfy { !$0.hasPrefix("delete:") })
    }

    @Test("missing sealed sources leave observation unknown rather than authorizing a delete")
    func missingSourceIsUnknownToObservation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = ReleasePlan.AppStoreIntent.ScreenshotSet.File(
            fileName: "01.png", path: root.appendingPathComponent("01.png").path,
            sha256: String(repeating: "0", count: 64)
        )
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [missing])
        ])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()

        let observation = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now }
        ).observe(
            plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion
        )
        #expect(observation.state == .unknown)
        #expect(observation.confidence == .unknown)
        #expect(await client.screenshotCalls.isEmpty)
    }

    @Test("a changed sealed source leaves observation unknown rather than authorizing replacement")
    func digestDriftIsUnknownToObservation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (planned, _) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [planned])
        ])
        try Data("changed-after-sealing".utf8).write(to: URL(fileURLWithPath: planned.path))
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()

        let observation = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now }
        ).observe(
            plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion
        )
        #expect(observation.state == .unknown)
        #expect(observation.confidence == .unknown)
        #expect(await client.screenshotCalls.isEmpty)
    }

    @Test("a file whose bytes changed after the plan was sealed is refused")
    func digestDriftIsRefused() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (planned, _) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [planned])
        ])
        // Someone re-exported the screenshot after confirming it.
        try Data("CHANGED".utf8).write(to: URL(fileURLWithPath: planned.path))

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .failed)
        #expect(await client.screenshotCalls.allSatisfy { !$0.hasPrefix("delete:") })
    }

    @Test("an ambiguous device-class set is refused rather than guessed")
    func ambiguousSetIsRefused() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, _) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedDuplicateSets(displayType: "APP_IPHONE_67")
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .failed)
        #expect(await client.screenshotCalls.allSatisfy { !$0.hasPrefix("delete:") })
    }

    @Test("a later target shape failure occurs before the first target is deleted")
    func lateTargetFailurePrecedesAllDeletes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, _) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one]),
            .init(locale: "en-US", displayType: "APP_IPHONE_65", files: [one]),
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        // The invalid target is deliberately second: resolution must finish
        // before the valid first target's stale image is touched.
        try await client.seedDuplicateSets(displayType: "APP_IPHONE_65")
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .failed)
        #expect(await client.screenshotCalls.allSatisfy { !$0.hasPrefix("delete:") })
    }

    /// A lax observation produces no write at all: one matching duplicate set
    /// would skip the step while the other keeps serving stale images.
    @Test("observation refuses a duplicate device-class set rather than reporting matched")
    func ambiguousSetIsRefusedByObservation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, _) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedDuplicateSets(displayType: "APP_IPHONE_67")
        let adapter = AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        )
        await #expect(throws: ReleasePlanValidationError.self) {
            _ = try await adapter.observe(
                plan: subject, step: step(), artifactFingerprint: nil, context: sealedVersion
            )
        }
    }

    @Test("a set that does not read back COMPLETE is unknown, never accepted")
    func deliveryStateDecidesAcceptance() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(
            fileName: "01.png", size: size, path: one.path, deliveryState: "FAILED"
        )
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        // Apple returns 2xx on the commit and reports the problem in the
        // delivery state, so a status-code-only adapter would call this done.
        #expect(result.state == .unknown)
    }

    /// If `sourceFileChecksum` differs from the checksum we computed, the step
    /// must refuse to seal.
    @Test("a checksum Apple stored differently is refused, not sealed")
    func checksumDisagreementIsRefused() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(
            fileName: "01.png", size: size, path: one.path,
            readBackChecksum: "0000000000000000000000000000cafe"
        )
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .unknown)
    }

    @Test("an asset that reads back under another name is refused")
    func fileNameDisagreementIsRefused() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(
            fileName: "01.png", size: size, path: one.path, readBackFileName: "renamed.png"
        )
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .unknown)
    }

    @Test("a set left holding an image the plan never asked for is refused")
    func strayAssetIsRefused() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        // The delete reports success but the old image is still there.
        try await client.leaveStrayAsset()
        try await client.stageUpload(fileName: "01.png", size: size, path: one.path)
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .unknown)
    }

    /// Apple briefly reports `UPLOAD_COMPLETE` with a null checksum after the
    /// commit, so the read-back is polled rather than read once.
    @Test("a set still processing on the first read-back is polled, not called unknown")
    func readBackIsPolledWhileAppleProcesses() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: "01.png", size: size, path: one.path)
        // Two read-backs answer UPLOAD_COMPLETE before Apple publishes COMPLETE.
        await client.setPendingReadBacks(2)

        let slept = SleepLog()
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { seconds in slept.record(seconds) }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .accepted)
        #expect(result.evidence["screenshot_delivery_state"] == .string("all_complete"))
        // It waited rather than spinning, and stopped as soon as Apple agreed.
        #expect(slept.count() == 2)
    }

    @Test("read-back keeps using the byte snapshot when the source path changes during processing")
    func readBackUsesPreparedBytesAfterSourceMutation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: "01.png", size: size, path: one.path)
        // Force a read-back delay. The mutation happens after the upload has
        // begun, before the only successful read-back, which distinguishes a
        // sealed-byte comparison from reopening `one.path` for its MD5.
        await client.setPendingReadBacks(1)

        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now },
            sleepSeconds: { _ in
                try? Data("re-exported-during-processing".utf8).write(
                    to: URL(fileURLWithPath: one.path)
                )
            }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .accepted)
        #expect(result.evidence["screenshot_delivery_state"] == .string("all_complete"))
    }

    @Test("a commit failure after a delete remains an unknown partial batch")
    func postMutationFailureIsRecoverableUnknown() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (one, size) = try file(root, "01.png", bytes: "abcdef")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [one])
        ])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: "01.png", size: size, path: one.path)
        await client.setCommitScreenshotThrows(true)

        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: FakeBuildUploadBinaryTransport(),
            now: { AppStoreFixtures.now }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .unknown)
        #expect(result.message?.contains("partially changed") == true)
        let calls = await client.screenshotCalls
        #expect(calls.contains { $0.hasPrefix("delete:") })
        #expect(calls.contains { $0.hasPrefix("commit:") })
    }

    @Test("a complete sync deletes first, uploads in plan order, and reads back")
    func happyPath() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (first, firstSize) = try file(root, "01.png", bytes: "abcdef")
        let (second, secondSize) = try file(root, "02.png", bytes: "ghijkl")
        let subject = try plan(screenshots: [
            .init(locale: "en-US", displayType: "APP_IPHONE_67", files: [first, second])
        ])

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        try await client.seedExistingScreenshots()
        try await client.stageUpload(fileName: "01.png", size: firstSize, path: first.path)
        try await client.stageUpload(fileName: "02.png", size: secondSize, path: second.path)
        let transport = FakeBuildUploadBinaryTransport()
        let result = try await AppStoreReleaseAdapter(
            client: client, binaryTransport: transport, now: { AppStoreFixtures.now },
            sleepSeconds: { _ in }
        ).apply(
            plan: subject, step: step(), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedVersion
        )
        #expect(result.state == .accepted)
        #expect(result.evidence["screenshot_delivery_state"] == .string("all_complete"))
        #expect(
            result.evidence["planned_screenshot_hash"]
                == .string(try CanonicalJSON.sha256(of: subject.appStore.screenshots))
        )

        let calls = await client.screenshotCalls
        let deletes = calls.enumerated().filter { $0.element.hasPrefix("delete:") }.map(\.offset)
        let reserves = calls.enumerated().filter { $0.element.hasPrefix("reserve:") }.map(\.offset)
        #expect(!deletes.isEmpty && !reserves.isEmpty)
        // Every delete precedes every reserve: the set is emptied, then filled.
        #expect(deletes.max()! < reserves.min()!)
        #expect(calls.filter { $0.hasPrefix("reserve:") } == ["reserve:01.png", "reserve:02.png"])
        // The bytes Apple asked for are the bytes that were sent.
        #expect(await transport.recorded().map(\.bytes) == [
            Data("abcdef".utf8), Data("ghijkl".utf8),
        ])
    }
}
