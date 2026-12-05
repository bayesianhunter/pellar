@testable import PellarCLI
import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Testing

@Suite("App Store submission regressions: CLI", .serialized)
struct AppStoreSubmissionRegressionCommandTests {
    static let runID = "11111111-2222-3333-4444-555555555555"
    static let date = ISO8601DateFormatter().date(from: "2026-08-08T00:00:00Z")!

    static func authoringPlan(directory: URL) throws -> ReleasePlan {
        let commit = "0123456789abcdef0123456789abcdef01234567"
        return try ReleasePlanFactory.create(from: ReleasePlanDraft(
            createdAt: "2026-08-08T00:00:00Z",
            app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
            release: .init(marketingVersion: "1.9.1", build: "7"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: directory.appendingPathComponent("PellarSample.xcarchive").path),
            export: .init(optionsPath: directory.appendingPathComponent("InputExportOptions.plist").path),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"), commit: commit, dirty: false),
            artifact: .init(
                path: directory.appendingPathComponent("PellarSample.ipa").path, sourceCommit: commit,
                bundleIdentifier: "com.example.SampleApp", marketingVersion: "1.9.1", build: "7"
            ),
            testFlight: .init(
                groups: [.init(id: "internal", audience: .internal, distribution: .automatic)],
                betaReviewIntent: .none
            ),
            appStore: .init(
                submission: .submit, platform: .iOS, releasePolicy: .manual,
                readiness: .init(requiredLocales: ["zh-Hans"]),
                localizations: [.init(locale: "zh-Hans", whatsNew: "修复问题。")],
                metadataAuthoring: .enabled,
                reviewDetail: .init(
                    contact: .init(firstName: "PellarSample", lastName: "Team", email: "release@example.com", phone: "+1-555-0100"),
                    notes: "Review notes.", access: .init(demoAccountRequired: false)
                ),
                usesNonExemptEncryption: false
            )
        ))
    }

    /// Seals every step before `boundary` the way the real adapters would.
    static func seal(
        _ plan: ReleasePlan, store: ReleaseJournalStore, until boundary: ReleasePlan.StepKind
    ) throws {
        _ = try store.start(plan: plan, runID: runID, at: date)
        let fingerprint = ReleaseArtifactFingerprint(
            path: plan.artifact.path, sha256: String(repeating: "a", count: 64),
            sourceCommit: plan.source.commit, bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion, build: plan.release.build,
            planHash: plan.planHash
        )
        for step in plan.steps.prefix(while: { $0.kind != boundary }) {
            let evidence: [String: JSONValue]
            switch step.kind {
            case .archive:
                evidence = ["execution_path": "clean_build", "source_commit": .string(plan.source.commit), "plan_hash": .string(plan.planHash)]
            case .export:
                evidence = ["execution_path": "clean_build", "artifact_path": .string(plan.artifact.path), "plan_hash": .string(plan.planHash)]
            case .validateArtifact:
                evidence = fingerprint.evidence
            case .upload:
                evidence = ["build_upload_id": "upload-7", "correlation_strength": "exact_build_upload_id", "remote_identity_kind": "build_upload"]
            case .waitForBuildProcessing:
                evidence = ["build_upload_id": "upload-7", "remote_build_id": "build-7", "processing_state": "VALID", "observed_at": "2026-08-08T00:00:00Z"]
            case .distributeTestFlight:
                evidence = [
                    "build_upload_id": "upload-7", "remote_build_id": "build-7",
                    "group_ids": .array(["internal"]), "group_visibility": "visible",
                    "distribution_modes": .object(["internal": "automatic"]),
                ]
            case .createAppStoreVersion:
                evidence = ["app_store_version_id": "version-191", "marketing_version": "1.9.1", "platform": "IOS", "version_record_origin": "created"]
            case .bindAppStoreBuild:
                evidence = ["app_store_version_id": "version-191", "build_upload_id": "upload-7", "remote_build_id": "build-7", "bound_build_id": "build-7"]
            default:
                throw ReleasePlanValidationError(issues: ["unexpected fixture step \(step.id)"])
            }
            _ = try store.append(.init(kind: .stepSucceeded, stepID: step.id, evidence: evidence), boundTo: plan, at: date)
        }
    }

    static func entry(
        _ template: [String: JSONValue], action: ReleaseAuthorizationAction
    ) throws -> [String: JSONValue] {
        guard case .array(let entries)? = template["authorizations"],
              case .object(let entry)? = entries.first(where: {
                  if case .object(let value) = $0 { return value["action"] == .string(action.rawValue) }
                  return false
              })
        else { throw ReleasePlanValidationError(issues: ["no template entry for \(action.rawValue)"]) }
        return entry
    }

    /// Validation accepts only the plan's declaration, so the template must show it, never null.
    @Test("an export-compliance grant built from the template validates without hand-filling")
    func exportComplianceTemplateIsComplete() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-191-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try Self.authoringPlan(directory: directory)
        let store = ReleaseJournalStore(url: directory.appendingPathComponent("journal.jsonl"))
        try Self.seal(plan, store: store, until: .setExportCompliance)
        let journal = try store.load(boundTo: plan)

        let template = try ReleaseAuthorizationTemplate.make(plan: plan, journal: journal)
        let entry = try Self.entry(template, action: .setExportCompliance)
        let known = try #require(entry["knownBinding"])
        let binding = try JSONDecoder().decode(
            ReleaseAuthorizationArtifact.Binding.self, from: CanonicalJSON.data(for: known)
        )
        guard case .array(let stepIDs)? = entry["stepIDs"] else { Issue.record("no step IDs"); return }
        let grant = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: journal.runID,
            authorizations: [.init(
                authorizationID: "export-compliance",
                action: .setExportCompliance,
                stepIDs: stepIDs.compactMap { if case .string(let id) = $0 { id } else { nil } },
                confirmationText: "Declare export compliance for this build?",
                authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-08T12:00:00Z",
                binding: binding
            )]
        )
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: grant, plan: plan, journalEvents: journal.events, now: { Self.date }
        )
        let step = try #require(plan.steps.first { $0.kind == .setExportCompliance })
        #expect(bundle.authorize(plan: plan, step: step, artifactFingerprint: journal.artifactFingerprint,
                                 journalEvents: journal.events).allowed)
    }

    /// The submission entry points the `final_storefront_preview` gate at the
    /// manifest readiness sealed, so the operator confirms the exact
    /// storefront rather than a count and a hash.
    @Test("the submission template carries the sealed storefront manifest for the preview gate")
    func submissionTemplatePointsAtSealedManifest() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-191-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try Self.authoringPlan(directory: directory)
        let store = ReleaseJournalStore(url: directory.appendingPathComponent("journal.jsonl"))
        try Self.seal(plan, store: store, until: .setExportCompliance)
        let manifest: JSONValue = .object([
            "schemaVersion": "pellar/1.0.0", "appStoreVersionID": "version-191",
            "locales": .array([.object(["locale": "zh-Hans", "screenshotSets": .array([])])]),
            "appSettings": .object([
                "observed": .object(["appInfoID": "info-191", "ageRatingAnswers": .object(["healthOrWellnessTopics": .bool(true)])]),
                "verificationScope": "public_api_only; content accuracy requires owner review",
            ]),
        ])
        let readinessHash = String(repeating: "b", count: 64)
        for step in plan.steps.drop(while: { $0.kind != .setExportCompliance })
            .prefix(while: { $0.kind != .cancelBlockingReviewSubmission }) {
            let evidence: [String: JSONValue]
            switch step.kind {
            case .setExportCompliance:
                evidence = ["build_upload_id": "upload-7", "remote_build_id": "build-7", "uses_non_exempt_encryption": "false", "export_compliance_observation": "matched"]
            case .setAppStoreReleaseSchedule:
                evidence = ["app_store_version_id": "version-191", "release_type": "MANUAL", "release_type_observation": "matched"]
            case .syncAppStoreLocalizations:
                evidence = ["app_store_version_id": "version-191", "planned_localization_hash": .string(try CanonicalJSON.sha256(of: plan.appStore.localizations)), "localization_observation": "matched"]
            case .syncAppStoreReviewDetail:
                evidence = ["app_store_version_id": "version-191", "review_detail_observation": "nonsecret_fields_matched"]
            case .checkAppStoreReadiness:
                evidence = [
                    "app_store_version_id": "version-191", "build_upload_id": "upload-7", "remote_build_id": "build-7",
                    "platform": "IOS", "marketing_version": "1.9.1", "app_version_state": "PREPARE_FOR_SUBMISSION",
                    "release_type": "MANUAL", "phased_release_state": "DISABLED_BY_PLAN",
                    "readiness_snapshot_hash": .string(readinessHash), "readiness_blockers": .array([]),
                    "manual_gates": .array([]), "testflight_terminal_step_id": "distribute-internal-testflight",
                    "testflight_terminal_evidence_hash": .string(String(repeating: "c", count: 64)),
                    "storefront_manifest": manifest,
                ]
            default:
                throw ReleasePlanValidationError(issues: ["unexpected fixture step \(step.id)"])
            }
            _ = try store.append(.init(kind: .stepSucceeded, stepID: step.id, evidence: evidence), boundTo: plan, at: Self.date)
        }
        let template = try ReleaseAuthorizationTemplate.make(plan: plan, journal: try store.load(boundTo: plan))
        let entry = try Self.entry(template, action: .appStoreSubmission)
        guard case .object(let preview)? = entry["finalStorefrontPreview"] else {
            Issue.record("submission template has no storefront preview"); return
        }
        #expect(preview["manifest"] == manifest)
        #expect(preview["readinessSnapshotHash"] == .string(readinessHash))
    }

    // MARK: - Asset Library scope arguments

    final class LibraryTransport: ASCTransporting, @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        var requested: [String] { lock.withLock { paths } }
        func send(_ request: ASCRequest) async throws -> ASCResponse {
            lock.withLock { paths.append(request.path) }
            switch request.path {
            case "/v1/apps/app-1/assetLibrary":
                return .init(statusCode: 200, body: Data(#"{"data":{"type":"appAssetLibraries","id":"library-1"}}"#.utf8))
            case "/v1/appAssetLibraries/library-1/images":
                return .init(statusCode: 200, body: Data(#"{"data":[{"type":"appAssetLibraryImages","id":"image-1","attributes":{"state":"COMPLETE"}}],"links":{}}"#.utf8))
            default:
                return .init(statusCode: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND","title":"not found"}]}"#.utf8))
            }
        }
    }

    static func run(_ arguments: [String], transport: LibraryTransport) async -> (Int32, Envelope?) {
        let out = OutputLines()
        let code = await ASCOverrides.$transport.withValue(transport) {
            await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                arguments: arguments + ["--json", "--non-interactive"],
                channels: .init(out: { out.append($0) }, err: { _ in }))
        }
        return (code, try? JSONDecoder().decode(Envelope.self, from: Data(out.text.utf8)))
    }

    /// One pair must carry across a whole asset session, so every command takes it.
    @Test("asset-library reads take the same --app/--library-id pair as plan create")
    func assetLibraryScopeArgumentsAgree() async throws {
        let transport = LibraryTransport()
        let byApp = await Self.run(["asset-library", "images", "--app", "app-1"], transport: transport)
        #expect(byApp.0 == 0)
        guard case .object(let data)? = byApp.1?.data else { Issue.record("no images envelope"); return }
        #expect(data["libraryID"] == .string("library-1"))
        #expect(transport.requested.contains("/v1/appAssetLibraries/library-1/images"))

        let mismatched = await Self.run(
            ["asset-library", "images", "--app", "app-1", "--library-id", "library-2"], transport: transport
        )
        #expect(mismatched.1?.error?.code == "configuration_error")
        #expect(!transport.requested.contains("/v1/appAssetLibraries/library-2/images"))
    }
}
