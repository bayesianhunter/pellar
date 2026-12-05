import PellarCore
import Foundation
import Testing

final class MemoryJournalFileSystem: ReleaseJournalFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var bytesByPath: [String: Data] = [:]

    func readIfPresent(at url: URL) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return bytesByPath[url.path]
    }

    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        guard bytesByPath[url.path] == expected else {
            throw ReleaseJournalError(issues: ["test compare-and-swap conflict"], fault: .conflict)
        }
        bytesByPath[url.path] = replacement
    }

    func mutate(at url: URL, _ transform: (Data) -> Data) {
        lock.lock()
        defer { lock.unlock() }
        if let existing = bytesByPath[url.path] {
            bytesByPath[url.path] = transform(existing)
        }
    }

    func bytes(at url: URL) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return bytesByPath[url.path]
    }
}

enum JournalFixture {
    static let runID = "11111111-2222-3333-4444-555555555555"
    static let date = Date(timeIntervalSince1970: 1_787_760_000)

    static func plan(
        createdAt: String = "2026-08-08T00:00:00Z",
        artifactPath: String = "/tmp/PellarSample.ipa"
    ) throws -> ReleasePlan {
        try ReleasePlanFactory.create(
            from: ReleasePlanDraft(
                createdAt: createdAt,
                app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
                release: .init(marketingVersion: "1.8.0", build: "12"),
                build: .init(scheme: "PellarSample", configuration: "Release"),
                archive: .init(path: "/tmp/PellarSample.xcarchive"),
                export: .init(optionsPath: "/tmp/InputExportOptions.plist"),
                source: .init(
                    repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"),
                    commit: "0123456789abcdef0123456789abcdef01234567",
                    dirty: false
                ),
                artifact: .init(
                    path: artifactPath,
                    sourceCommit: "0123456789abcdef0123456789abcdef01234567",
                    bundleIdentifier: "com.example.SampleApp",
                    marketingVersion: "1.8.0",
                    build: "12"
                ),
                testFlight: .init(
                    groups: [.init(id: "internal", audience: .internal, distribution: .automatic)],
                    betaReviewIntent: .none
                )
            )
        )
    }

    static func fingerprint(for plan: ReleasePlan) -> ReleaseArtifactFingerprint {
        ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: String(repeating: "a", count: 64),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )
    }

    /// A submit plan with metadata authoring enabled, so the authoring steps exist.
    static func authoringPlan() throws -> ReleasePlan {
        try ReleasePlanFactory.create(from: ReleasePlanDraft(
            createdAt: "2026-08-08T00:00:00Z",
            app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
            release: .init(marketingVersion: "1.8.0", build: "12"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: "/tmp/PellarSample.xcarchive"),
            export: .init(optionsPath: "/tmp/InputExportOptions.plist"),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"), commit: "0123456789abcdef0123456789abcdef01234567", dirty: false),
            artifact: .init(
                path: "/tmp/PellarSample.ipa",
                sourceCommit: "0123456789abcdef0123456789abcdef01234567",
                bundleIdentifier: "com.example.SampleApp",
                marketingVersion: "1.8.0",
                build: "12"
            ),
            testFlight: .init(
                groups: [.init(id: "internal", audience: .internal, distribution: .automatic)],
                betaReviewIntent: .none,
                reviewNotes: "Review this build.",
                reviewContact: .init(
                    firstName: "PellarSample", lastName: "Team",
                    email: "release@example.com", phone: "+1-555-0100"
                ),
                whatToTest: [.init(locale: "en-US", text: "Test this build.")],
                reviewAccess: .init(demoAccountRequired: false)
            ),
            appStore: .init(
                submission: .submit,
                releasePolicy: .manual,
                phasedRelease: .requireConfigured,
                readiness: .init(
                    requiredLocales: ["zh-Hans"],
                    manualGates: [
                        .agreementsTaxAndBanking, .contentRights,
                        .finalStorefrontPreview, .firstProductionSubmission,
                        .phasedReleaseConfiguration,
                    ]
                ),
                localizations: [.init(locale: "zh-Hans", whatsNew: "优化头像上传与读取")],
                metadataAuthoring: .enabled,
                reviewDetail: .init(
                    contact: .init(
                        firstName: "PellarSample", lastName: "Team",
                        email: "release@example.com", phone: "+1-555-0100"
                    ),
                    notes: "Sign in with the demo account.",
                    access: .init(demoAccountRequired: false)
                ),
                usesNonExemptEncryption: false
            )
        ))
    }

    static func reviewPlan() throws -> ReleasePlan {
        try ReleasePlanFactory.create(from: ReleasePlanDraft(
            createdAt: "2026-08-08T00:00:00Z",
            app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
            release: .init(marketingVersion: "1.8.0", build: "12"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: "/tmp/PellarSample.xcarchive"),
            export: .init(optionsPath: "/tmp/InputExportOptions.plist"),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"), commit: "0123456789abcdef0123456789abcdef01234567", dirty: false),
            artifact: .init(
                path: "/tmp/PellarSample.ipa",
                sourceCommit: "0123456789abcdef0123456789abcdef01234567",
                bundleIdentifier: "com.example.SampleApp",
                marketingVersion: "1.8.0",
                build: "12"
            ),
            testFlight: .init(
                groups: [.init(id: "external", audience: .external, distribution: .manual)],
                betaReviewIntent: .submit,
                reviewNotes: "Review this build.",
                reviewContact: .init(
                    firstName: "PellarSample", lastName: "Team",
                    email: "release@example.com", phone: "+1-555-0100"
                ),
                whatToTest: [.init(locale: "en-US", text: "Test this build.")],
                reviewAccess: .init(demoAccountRequired: false)
            )
        ))
    }

    static func evidence(
        for step: ReleasePlan.ReleaseStep,
        plan: ReleasePlan
    ) -> [String: JSONValue] {
        switch step.kind {
        case .adoptRemoteBuild: return plan.remoteBuild?.evidence ?? [:]
        case .cancelBlockingReviewSubmission:
            // Nothing held the version, recorded explicitly rather than by omission.
            return [
                "app_store_version_id": .string("version-1"),
                "blocking_review_submission_id": .string("none"),
                "blocking_review_submission_observation": .string("none_blocking"),
            ]
        case .adoptPredecessorBuild:
            return plan.predecessor?.evidence ?? [:]
        case .archive:
            return [
                "execution_path": .string("clean_build"),
                "source_commit": .string(plan.source.commit),
                "plan_hash": .string(plan.planHash),
            ]
        case .export:
            return [
                "execution_path": .string("clean_build"),
                "artifact_path": .string(plan.artifact.path),
                "plan_hash": .string(plan.planHash),
            ]
        case .validateArtifact:
            return fingerprint(for: plan).evidence
        case .upload:
            return [
                "build_upload_id": .string("build-upload-1"),
                "correlation_strength": .string("exact_build_upload_id"),
                "remote_identity_kind": .string("build_upload"),
            ]
        case .waitForBuildProcessing:
            return [
                "build_upload_id": .string("build-upload-1"),
                "remote_build_id": .string("build-1"),
                "processing_state": .string("VALID"),
                "observed_at": .string("2026-08-08T01:00:00Z"),
            ]
        case .distributeTestFlight:
            let audience: ReleasePlan.TestFlightIntent.BetaGroup.Audience =
                step.id == "distribute-internal-testflight" ? .internal : .external
            let targets = plan.testFlight.groups.filter { $0.audience == audience }
            var evidence: [String: JSONValue] = [
                "build_upload_id": .string("build-upload-1"),
                "remote_build_id": .string("build-1"),
                "group_ids": .array(targets.map { .string($0.id) }),
                "group_visibility": .string("visible"),
                "distribution_modes": .object(Dictionary(uniqueKeysWithValues: targets.map {
                    ($0.id, .string($0.distribution.rawValue))
                })),
            ]
            if audience == .external { evidence["beta_review_state"] = .string("APPROVED") }
            return evidence
        // Store metadata authoring
        case .createAppStoreVersion:
            return [
                "app_store_version_id": .string("asv-1"),
                "marketing_version": .string(plan.release.marketingVersion),
                "platform": .string(plan.appStore.platform.rawValue),
                "version_record_origin": .string("adopted_existing"),
            ]
        case .bindAppStoreBuild:
            return [
                "app_store_version_id": .string("asv-1"),
                "build_upload_id": .string("build-upload-1"),
                "remote_build_id": .string("build-1"),
                "bound_build_id": .string("build-1"),
            ]
        case .setAppStoreReleaseSchedule:
            return [
                "app_store_version_id": .string("asv-1"),
                "release_type": .string(plan.appStore.releasePolicy.ascReleaseType),
                "release_type_observation": .string("matched"),
            ]
        case .syncAppStoreLocalizations:
            return [
                "app_store_version_id": .string("asv-1"),
                "planned_localization_hash": .string(
                    (try? CanonicalJSON.sha256(of: plan.appStore.localizations)) ?? ""
                ),
                "localization_observation": .string("matched"),
            ]
        case .syncAppStoreScreenshots:
            return [
                "app_store_version_id": .string("asv-1"),
                "planned_screenshot_hash": .string(
                    (try? CanonicalJSON.sha256(of: plan.appStore.screenshots)) ?? ""
                ),
                "screenshot_observation": .string("matched"),
                "screenshot_delivery_state": .string("all_complete"),
            ]
        case .syncAppStoreListing:
            return [
                "listing_locales": .string(""),
                "planned_listing_hash": .string(
                    (try? CanonicalJSON.sha256(of: plan.appStore.listing)) ?? ""
                ),
                "listing_observation": .string("matched"),
            ]
        case .syncAppStoreReviewDetail:
            return [
                "app_store_version_id": .string("asv-1"),
                "review_detail_observation": .string("nonsecret_fields_matched"),
            ]
        case .setExportCompliance:
            return [
                "build_upload_id": .string("build-upload-1"),
                "remote_build_id": .string("build-1"),
                "uses_non_exempt_encryption": .string("false"),
                "export_compliance_observation": .string("matched"),
            ]
        case .configurePhasedRelease:
            return [
                "app_store_version_id": .string("asv-1"),
                "phased_release_state": .string("CONFIGURED_BY_PLAN"),
                "phased_release_observation": .string("matched"),
            ]
        case .syncBetaReviewMetadata:
            return [
                "build_upload_id": .string("build-upload-1"),
                "remote_build_id": .string("build-1"),
                "planned_review_metadata_hash": .string(
                    (try? CanonicalJSON.sha256(of: plan.testFlight)) ?? ""
                ),
                "review_metadata_observation": .string("nonsecret_fields_matched"),
            ]
        case .submitBetaReview:
            return [
                "build_upload_id": .string("build-upload-1"),
                "remote_build_id": .string("build-1"),
                "beta_review_submission_id": .string("review-1"),
                "beta_review_state": .string("APPROVED"),
                "submitted_at": .string("2026-08-08T01:00:00Z"),
            ]
        case .checkAppStoreReadiness, .createAppStoreReviewSubmission,
             .addAppStoreReviewSubmissionItem, .submitAppStoreReview,
             .monitorAppStoreReview, .requestAppStoreRelease, .monitorAppStoreRelease:
            return [:]
        }
    }
}

private struct InterveningJournalFileSystem: ReleaseJournalFileSystem {
    let storage: MemoryJournalFileSystem
    let beforeCompare: @Sendable () throws -> Void
    func readIfPresent(at url: URL) throws -> Data? { try storage.readIfPresent(at: url) }
    func compareAndSwap(at url: URL, expected: Data?, replacement: Data) throws {
        try beforeCompare()
        try storage.compareAndSwap(at: url, expected: expected, replacement: replacement)
    }
}

@Suite("append-only release journal")
struct ReleaseJournalTests {
    @Test func flatSigningIdentityIsRejected() throws {
        let storage = MemoryJournalFileSystem()
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: "/journal.jsonl"), fileSystem: storage)
        let plan = try JournalFixture.plan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        let step = try #require(plan.steps.first)
        #expect(throws: ReleaseJournalError.self) {
            try store.append(.init(kind: .applyStarted, stepID: step.id,
                attemptID: "2aecdc66-134b-42d5-94de-01d6550181e6",
                evidence: ["replaySafety": "safe_to_repeat", "_ops_signing_identity": .object([
                    "kind": "team", "issuerID": "synthetic-issuer", "keyID": "SYNTHKEY01"])]),
                boundTo: plan, at: JournalFixture.date)
        }
        #expect(try store.load(boundTo: plan).events.count == 1)
    }

    @Test("authoring evidence cannot switch App Store version IDs after creation")
    func authoringVersionIdentityIsStable() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/authoring-version-identity.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.authoringPlan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)

        for step in plan.steps {
            var evidence = JournalFixture.evidence(for: step, plan: plan)
            if step.kind == .setAppStoreReleaseSchedule {
                evidence["app_store_version_id"] = .string("asv-recreated")
                #expect(throws: ReleaseJournalError.self) {
                    _ = try store.append(
                        .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                        boundTo: plan, at: JournalFixture.date
                    )
                }
                return
            }
            _ = try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                boundTo: plan, at: JournalFixture.date
            )
        }
        Issue.record("authoring plan did not compose set-app-store-release-schedule")
    }

    @Test("full external TestFlight journal validates exact build, review, and group evidence")
    func fullExternalSuccessValidation() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/review-journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.reviewPlan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        for (index, step) in plan.steps.enumerated() {
            _ = try store.append(
                .init(
                    kind: .stepSucceeded,
                    stepID: step.id,
                    evidence: JournalFixture.evidence(for: step, plan: plan)
                ),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(TimeInterval(index + 1))
            )
        }
        _ = try store.append(
            .init(kind: .runCompleted),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(100)
        )
        #expect(try store.load(boundTo: plan).events.last?.kind == .runCompleted)

        let badFileSystem = MemoryJournalFileSystem()
        let badStore = ReleaseJournalStore(
            url: URL(fileURLWithPath: "/bad-review-journal.jsonl"),
            fileSystem: badFileSystem
        )
        _ = try badStore.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        for (index, step) in plan.steps.enumerated() {
            var evidence = JournalFixture.evidence(for: step, plan: plan)
            if step.kind == .syncBetaReviewMetadata {
                evidence["planned_review_metadata_hash"] = .string(String(repeating: "0", count: 64))
                #expect(throws: ReleaseJournalError.self) {
                    _ = try badStore.append(
                        .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                        boundTo: plan,
                        at: JournalFixture.date.addingTimeInterval(TimeInterval(index + 1))
                    )
                }
                break
            }
            _ = try badStore.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(TimeInterval(index + 1))
            )
        }
    }

    @Test("start is immutable and binds one run to one plan hash")
    func startBinding() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.plan()

        let first = try store.start(
            plan: plan,
            runID: JournalFixture.runID,
            at: JournalFixture.date
        )
        let replay = try store.start(
            plan: plan,
            runID: JournalFixture.runID,
            at: JournalFixture.date.addingTimeInterval(10)
        )
        #expect(first == replay)
        #expect(first.events.count == 1)
        #expect(first.events[0].kind == .runStarted)
        #expect(first.events[0].planHash == plan.planHash)
        #expect(fileSystem.bytes(at: url)?.last == 0x0A)

        #expect(throws: ReleaseJournalError.self) {
            _ = try store.start(
                plan: plan,
                runID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                at: JournalFixture.date
            )
        }
        #expect(throws: ReleaseJournalError.self) {
            _ = try store.start(
                plan: plan,
                runID: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
                at: JournalFixture.date
            )
        }
        let otherPlan = try JournalFixture.plan(createdAt: "2026-08-08T00:00:01Z")
        #expect(throws: ReleaseJournalError.self) {
            _ = try store.load(boundTo: otherPlan)
        }
    }

    @Test("valid append extends sequence and hash chain without editing the prefix")
    func appendChain() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.plan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        let prefix = try #require(fileSystem.bytes(at: url))
        let step = try #require(plan.steps.first)

        let journal = try store.append(
            ReleaseJournalAppend(
                kind: .stepSucceeded,
                stepID: step.id,
                evidence: JournalFixture.evidence(for: step, plan: plan)
            ),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(1)
        )
        let complete = try #require(fileSystem.bytes(at: url))
        #expect(complete.starts(with: prefix))
        #expect(journal.events.map(\.sequence) == [1, 2])
        #expect(journal.events[1].previousEventHash == journal.events[0].eventHash)
        #expect(try store.load(boundTo: plan) == journal)
    }

    @Test("snapshot-bound append rejects cancellation before read or during CAS", arguments: ["fresh", "stale", "race"])
    func appendRequiresValidatedHead(_ boundary: String) throws {
        let storage = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: storage)
        let plan = try JournalFixture.plan()
        let step = try #require(plan.steps.first)
        let attempt = "2aecdc66-134b-42d5-94de-01d6550181e6"
        try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        let validated = try store.append(.init(kind: .applyStarted, stepID: step.id, attemptID: attempt,
            evidence: ["replaySafety": .string("safe_to_repeat"), "_ops_signing_identity": .null]), boundTo: plan, at: JournalFixture.date)
        let head = try #require(validated.events.last?.eventHash)
        let cancel: @Sendable () throws -> Void = {
            try store.append(.init(kind: .runCancelled, stepID: step.id, attemptID: attempt),
                boundTo: plan, at: JournalFixture.date.addingTimeInterval(1))
        }
        let appendingStore = boundary == "race" ? ReleaseJournalStore(url: url,
            fileSystem: InterveningJournalFileSystem(storage: storage, beforeCompare: cancel)) : store
        if boundary == "stale" { try cancel() }
        if boundary == "fresh" {
            let result = try appendingStore.append(.init(kind: .stepUnknown, stepID: step.id,
                recoverySuggestion: "Inspect the original attempt."),
                boundTo: plan, at: JournalFixture.date.addingTimeInterval(2), expectedJournalHead: head)
            #expect(result.events.last?.kind == .stepUnknown)
        } else {
            #expect {
                _ = try appendingStore.append(.init(kind: .stepUnknown, stepID: step.id,
                    recoverySuggestion: "Inspect the original attempt."),
                    boundTo: plan, at: JournalFixture.date.addingTimeInterval(2), expectedJournalHead: head)
            } throws: { ($0 as? ReleaseJournalError)?.fault == .conflict }
            let preserved = try store.load(boundTo: plan)
            #expect(preserved.events.count == 3)
            #expect(preserved.events.last?.kind == .runCancelled)
            #expect(ReleaseMachineProjection.state(for: plan, journal: preserved).status == .cancelled)
        }
    }

    @Test("truncation and tampering stop without repairing original evidence")
    func corruptionFailsClosed() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.plan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)

        fileSystem.mutate(at: url) { Data($0.dropLast()) }
        let truncated = try #require(fileSystem.bytes(at: url))
        #expect {
            _ = try store.load(boundTo: plan)
        } throws: { error in
            (error as? ReleaseJournalError)?.issues.contains(where: {
                $0.contains("truncated")
            }) == true
        }
        #expect(fileSystem.bytes(at: url) == truncated)

        fileSystem.mutate(at: url) { bytes in
            var restored = bytes
            restored.append(0x0A)
            if let offset = restored.firstIndex(of: 0x31) {
                restored[offset] = 0x32
            }
            return restored
        }
        let tampered = try #require(fileSystem.bytes(at: url))
        #expect(throws: ReleaseJournalError.self) {
            _ = try store.load(boundTo: plan)
        }
        #expect(fileSystem.bytes(at: url) == tampered)
    }

    @Test("out-of-order success and incomplete evidence never commit")
    func invalidAppendPreservesPrefix() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.plan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        let prefix = try #require(fileSystem.bytes(at: url))

        #expect(throws: ReleaseJournalError.self) {
            _ = try store.append(
                ReleaseJournalAppend(
                    kind: .stepSucceeded,
                    stepID: plan.steps[1].id,
                    evidence: JournalFixture.evidence(for: plan.steps[1], plan: plan)
                ),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(1)
            )
        }
        #expect(fileSystem.bytes(at: url) == prefix)

        #expect(throws: ReleaseJournalError.self) {
            _ = try store.append(
                ReleaseJournalAppend(
                    kind: .stepSucceeded,
                    stepID: plan.steps[0].id,
                    evidence: [:]
                ),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(1)
            )
        }
        #expect(fileSystem.bytes(at: url) == prefix)

        #expect(throws: ReleaseJournalError.self) {
            _ = try store.append(
                ReleaseJournalAppend(
                    kind: .applyStarted,
                    stepID: plan.steps[0].id,
                    attemptID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
                ),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(1)
            )
        }
        #expect(fileSystem.bytes(at: url) == prefix)
    }

    @Test("secret-like evidence is rejected before persistence")
    func secretEvidenceRejected() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.plan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        let prefix = try #require(fileSystem.bytes(at: url))

        #expect(throws: ReleaseJournalError.self) {
            _ = try store.append(
                ReleaseJournalAppend(
                    kind: .stepObserved,
                    stepID: plan.steps[0].id,
                    evidence: ["accessToken": .string("eyJabc.def.ghi")]
                ),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(1)
            )
        }
        #expect(fileSystem.bytes(at: url) == prefix)
    }

    @Test("step_failed is terminal and run_completed cannot hide failed history")
    func failedIsTerminal() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/failed-journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.plan()
        let step = plan.steps[0]
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        _ = try store.append(
            ReleaseJournalAppend(kind: .stepFailed, stepID: step.id, message: "terminal"),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(1)
        )
        let failedPrefix = try #require(fileSystem.bytes(at: url))

        for append in [
            ReleaseJournalAppend(kind: .stepObserved, stepID: step.id),
            ReleaseJournalAppend(
                kind: .applyStarted,
                stepID: step.id,
                attemptID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                evidence: ["replaySafety": .string("idempotent_by_attempt_id"), "_ops_signing_identity": .null]
            ),
            ReleaseJournalAppend(
                kind: .stepSucceeded,
                stepID: step.id,
                evidence: JournalFixture.evidence(for: step, plan: plan)
            ),
        ] {
            #expect(throws: ReleaseJournalError.self) {
                _ = try store.append(
                    append,
                    boundTo: plan,
                    at: JournalFixture.date.addingTimeInterval(2)
                )
            }
            #expect(fileSystem.bytes(at: url) == failedPrefix)
        }

        #expect {
            _ = try store.append(
                ReleaseJournalAppend(kind: .runCompleted),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(3)
            )
        } throws: { error in
            (error as? ReleaseJournalError)?.issues.contains(where: {
                $0.contains("failed step history")
            }) == true
        }
        #expect(fileSystem.bytes(at: url) == failedPrefix)
    }

    @Test("trusted success evidence is immutable across regression and reseal")
    func succeededEvidenceIsImmutable() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/reseal-journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.plan()
        let step = plan.steps[0]
        let trusted = JournalFixture.evidence(for: step, plan: plan)
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        _ = try store.append(
            ReleaseJournalAppend(kind: .stepSucceeded, stepID: step.id, evidence: trusted),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(1)
        )
        _ = try store.append(
            ReleaseJournalAppend(
                kind: .stepUnknown,
                stepID: step.id,
                evidence: ["remote_state": .string("regressed")],
                recoverySuggestion: "restore trusted state"
            ),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(2)
        )
        #expect {
            _ = try store.append(
                ReleaseJournalAppend(kind: .runCompleted),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(3)
            )
        } throws: { error in
            (error as? ReleaseJournalError)?.issues.contains(where: {
                $0.contains("latest event to reseal success")
            }) == true
        }
        let resealed = try store.append(
            ReleaseJournalAppend(kind: .stepSucceeded, stepID: step.id, evidence: trusted),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(3)
        )
        let state = ReleaseMachineProjection.state(for: plan, journal: resealed)
        #expect(state.evidence[step.id] == trusted)
        #expect(state.latestEvidence[step.id] == nil)

        var changed = trusted
        changed["source_commit"] = .string(String(repeating: "f", count: 40))
        let prefix = try #require(fileSystem.bytes(at: url))
        #expect(throws: ReleaseJournalError.self) {
            _ = try store.append(
                ReleaseJournalAppend(kind: .stepSucceeded, stepID: step.id, evidence: changed),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(4)
            )
        }
        #expect(throws: ReleaseJournalError.self) {
            _ = try store.append(
                ReleaseJournalAppend(
                    kind: .applyStarted,
                    stepID: step.id,
                    attemptID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                    evidence: ["replaySafety": .string("idempotent_by_attempt_id"), "_ops_signing_identity": .null]
                ),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(4)
            )
        }
        #expect(fileSystem.bytes(at: url) == prefix)
    }

    @Test("archive and export converge on one path before typed artifact binding")
    func twoPhaseArtifactBinding() throws {
        let fileSystem = MemoryJournalFileSystem()
        let url = URL(fileURLWithPath: "/binding-journal.jsonl")
        let store = ReleaseJournalStore(url: url, fileSystem: fileSystem)
        let plan = try JournalFixture.plan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)

        var archiveEvidence = JournalFixture.evidence(for: plan.steps[0], plan: plan)
        archiveEvidence["execution_path"] = .string("prebuilt_adoption")
        _ = try store.append(
            ReleaseJournalAppend(
                kind: .stepSucceeded,
                stepID: plan.steps[0].id,
                evidence: archiveEvidence
            ),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(1)
        )
        let archivePrefix = try #require(fileSystem.bytes(at: url))

        #expect(throws: ReleaseJournalError.self) {
            _ = try store.append(
                ReleaseJournalAppend(
                    kind: .stepSucceeded,
                    stepID: plan.steps[1].id,
                    evidence: JournalFixture.evidence(for: plan.steps[1], plan: plan)
                ),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(2)
            )
        }
        #expect(fileSystem.bytes(at: url) == archivePrefix)

        var exportEvidence = JournalFixture.evidence(for: plan.steps[1], plan: plan)
        exportEvidence["execution_path"] = .string("prebuilt_adoption")
        _ = try store.append(
            ReleaseJournalAppend(
                kind: .stepSucceeded,
                stepID: plan.steps[1].id,
                evidence: exportEvidence
            ),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(2)
        )
        let bound = try store.append(
            ReleaseJournalAppend(
                kind: .stepSucceeded,
                stepID: plan.steps[2].id,
                evidence: JournalFixture.fingerprint(for: plan).evidence
            ),
            boundTo: plan,
            at: JournalFixture.date.addingTimeInterval(3)
        )
        #expect(bound.artifactFingerprint == JournalFixture.fingerprint(for: plan))

        var uploadEvidence = JournalFixture.evidence(for: plan.steps[3], plan: plan)
        uploadEvidence["correlation_strength"] = .string("unique_attempt_time_window")
        #expect(throws: ReleaseJournalError.self) {
            _ = try store.append(
                ReleaseJournalAppend(
                    kind: .stepSucceeded,
                    stepID: plan.steps[3].id,
                    evidence: uploadEvidence
                ),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(4)
            )
        }
    }
}

/// Negative cases for store metadata authoring evidence; the happy-path fixtures only prove acceptance.
@Suite("Authoring journal evidence rejects wrong values")
struct StoreMetadataJournalEvidenceTests {
    private func sealAuthoringPlan(
        mutating stepKind: ReleasePlan.StepKind,
        with override: [String: JSONValue]
    ) throws {
        let fileSystem = MemoryJournalFileSystem()
        let store = ReleaseJournalStore(
            url: URL(fileURLWithPath: "/s9-journal.jsonl"), fileSystem: fileSystem
        )
        let plan = try JournalFixture.authoringPlan()
        _ = try store.start(plan: plan, runID: JournalFixture.runID, at: JournalFixture.date)
        // Every authoring step comes before readiness, so sealing up to it covers them all.
        let scope = plan.steps.prefix {
            $0.kind != .checkAppStoreReadiness
        }
        for (index, step) in scope.enumerated() {
            var evidence = JournalFixture.evidence(for: step, plan: plan)
            if step.kind == stepKind { evidence.merge(override) { _, new in new } }
            _ = try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence),
                boundTo: plan,
                at: JournalFixture.date.addingTimeInterval(TimeInterval(index + 1))
            )
        }
    }

    /// A non-empty check would let a version bound to a different build seal as success.
    @Test("a bound build that is not the run's build cannot seal")
    func boundBuildMustBeThisBuild() throws {
        #expect(throws: ReleaseJournalError.self) {
            try sealAuthoringPlan(
                mutating: .bindAppStoreBuild,
                with: ["bound_build_id": .string("some-other-build")]
            )
        }
    }

    @Test("a localization digest that is not the plan's copy cannot seal")
    func localizationDigestMustMatchPlan() throws {
        #expect(throws: ReleaseJournalError.self) {
            try sealAuthoringPlan(
                mutating: .syncAppStoreLocalizations,
                with: ["planned_localization_hash": .string(String(repeating: "a", count: 64))]
            )
        }
    }

    @Test("review detail that did not read back equal cannot seal")
    func reviewDetailMustReadBackEqual() throws {
        #expect(throws: ReleaseJournalError.self) {
            try sealAuthoringPlan(
                mutating: .syncAppStoreReviewDetail,
                with: ["review_detail_observation": .string("mismatch")]
            )
        }
    }

    /// A sealed live rollout state would wedge a healthy release once the rollout moves on.
    @Test("a live phased rollout state cannot seal in place of the category")
    func phasedStateSealsCategoryOnly() throws {
        for live in ["INACTIVE", "ACTIVE", "PAUSED", "COMPLETE"] {
            #expect(throws: ReleaseJournalError.self) {
                try sealAuthoringPlan(
                    mutating: .configurePhasedRelease,
                    with: ["phased_release_state": .string(live)]
                )
            }
        }
    }

    /// Proves the negative cases fail for their assertion, not because the fixture cannot seal.
    @Test("the same plan seals cleanly when every value is right")
    func happyPathStillSeals() throws {
        try sealAuthoringPlan(mutating: .archive, with: [:])
    }
}

@Suite("local journal files")
struct LocalJournalFileTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("journal-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("reads refuse a symlinked or oversized journal and report a missing one as absent")
    func boundedNoFollowRead() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real.jsonl"), link = root.appendingPathComponent("link.jsonl")
        try Data("12345".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        #expect(try LocalReleaseJournalFileSystem().readIfPresent(at: real) == Data("12345".utf8))
        #expect(try LocalReleaseJournalFileSystem().readIfPresent(at: root.appendingPathComponent("none")) == nil)
        #expect(throws: SecureLocalFile.Error.self) { try LocalReleaseJournalFileSystem().readIfPresent(at: link) }
        #expect(throws: SecureLocalFile.Error.self) {
            try LocalReleaseJournalFileSystem(maximumReadBytes: 4).readIfPresent(at: real)
        }
    }

    @Test("an append refuses a symlinked lock without touching its target")
    func lockIsNotFollowed() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("run.jsonl"), elsewhere = root.appendingPathComponent("elsewhere")
        try Data("other".utf8).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: journal.appendingPathExtension("lock"), withDestinationURL: elsewhere)

        #expect(throws: ReleaseJournalError.self) {
            try LocalReleaseJournalFileSystem().compareAndSwap(at: journal, expected: nil, replacement: Data("x\n".utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(try Data(contentsOf: elsewhere) == Data("other".utf8))
    }
}
