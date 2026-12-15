import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("App Store release adapter")
struct AppStoreReleaseAdapterTests {
    @Test("an adopted draft requires current authorization after the final item read", arguments: ["add", "resolve", "submit"])
    func adoptedDraftExpiresDuringPreflight(_ action: String) async throws {
        let plan = try AppStoreFixtures.plan()
        let versionState = action == "resolve" ? "REJECTED" : "PREPARE_FOR_SUBMISSION"
        let auth = try submissionAuth(plan: plan, baseline: ["review-1"], adopt: "review-1",
            appStoreState: versionState, expiresAt: "2026-08-08T00:00:01Z")
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: versionState),
            submissions: [AppStoreFixtures.submission(state: action == "resolve" ? "UNRESOLVED_ISSUES" : "READY_FOR_REVIEW", submittedDate: nil)],
            items: action == "add" ? [] : [AppStoreFixtures.item(state: action == "resolve" ? "REJECTED" : "READY_FOR_REVIEW")])
        await client.setOnItemsRead { clock.advance(1) }
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: clock.now)
        let step = try #require(plan.steps.first { $0.kind == (action == "submit" ? .submitAppStoreReview : .addAppStoreReviewSubmissionItem) })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": "review-1", "review_submission_item_id": "item-1"]))
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.message?.contains("expired") == true)
        #expect(await client.writeCount() == 0)
    }

    @Test("explicitly unlinked non-version items in another draft do not occupy this version", arguments: ["appEvent", "appCustomProductPageVersion"])
    func unrelatedNonVersionItemDoesNotBlock(relationship: String) async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(), submissions: [
            AppStoreFixtures.submission(id: "review-1", state: "READY_FOR_REVIEW", submittedDate: nil),
            AppStoreFixtures.submission(id: "review-other", state: "READY_FOR_REVIEW", submittedDate: nil)
        ])
        let resourceType = relationship == "appEvent" ? "appEvents" : "appCustomProductPageVersions"
        let item = try AppStoreFixtures.resource(ASCReviewSubmissionItemResource.self,
            #"{"data":{"type":"reviewSubmissionItems","id":"event-item","attributes":{"state":"READY_FOR_REVIEW"},"relationships":{"appStoreVersion":{"data":null},"\#(relationship)":{"data":{"type":"\#(resourceType)","id":"other-resource"}}}}}"#)
        await client.setItemsBySubmission(["review-1": [], "review-other": [item]])
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": "review-1"]))
        #expect(result.state == .accepted)
        #expect(await client.writeCount() == 1)
        #expect(await client.canceledSubmissionIDs.isEmpty)
    }

    @Test("cancel recovery uses the original submission and requires positive completion")
    func cancelAttemptRecovery() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(), submissions: [try AppStoreFixtures.submission(state: "UNRESOLVED_ISSUES")], items: [try AppStoreFixtures.item(state: "REJECTED")])
        let step = try #require(plan.steps.first { $0.kind == .cancelBlockingReviewSubmission })
        let sealed = ReleaseObservationContext(sealedPredecessors: ["check-app-store-readiness": ["app_store_version_id": "version-1"]]).sealed
        let auth = Self.cancelGrant(for: "review-1")
        let adapter = AppStoreReleaseAdapter(client: client, cancelAuthorization: auth, now: { AppStoreFixtures.now })
        let initial = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: .init(sealed: sealed))
        let pending = ReleaseObservationContext(attemptID: "attempt", attemptStartedAt: "2026-08-07T23:58:00.000Z", attemptEvidence: ["_ops_initial_observation": .object(initial.evidence)], sealed: sealed)
        let ready = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: pending)
        #expect(ready.recoveryProof?.attemptID == "attempt")
        let noGrant = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        #expect(try await noGrant.observe(plan: plan, step: step, artifactFingerprint: nil, context: pending).recoveryProof == nil)
        let resumed = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil, context: pending)
        #expect(resumed.state == .accepted)
        #expect(await client.canceledSubmissionIDs == ["review-1"])
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: pending).state == .unknown)
        await client.setSubmissions([try AppStoreFixtures.submission(state: "COMPLETE")])
        let completed = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: pending)
        #expect(completed.state == .satisfied)
        #expect(completed.evidence["blocking_review_submission_id"] == "review-1")
        #expect(await client.writeCount() == 1)
    }
    @Test("another active submission holding the version stops item creation without cancellation", arguments: ["READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW"])
    func itemOccupantBlocksCreation(state: String) async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: state == "READY_FOR_REVIEW" ? "PREPARE_FOR_SUBMISSION" : state), submissions: [
            AppStoreFixtures.submission(id: "review-1", state: "READY_FOR_REVIEW", submittedDate: nil),
            AppStoreFixtures.submission(id: "review-other", state: state, submittedDate: nil)
        ])
        let other = try AppStoreFixtures.resource(ASCReviewSubmissionItemResource.self,
            #"{"data":{"type":"reviewSubmissionItems","id":"item-other","attributes":{"state":"READY_FOR_REVIEW"},"relationships":{"appStoreVersion":{"data":{"type":"appStoreVersions","id":"version-1"}},"reviewSubmission":{"data":{"type":"reviewSubmissions","id":"review-other"}}}}}"#)
        await client.setItemsBySubmission(["review-1": [], "review-other": [other]])
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": "review-1"]))
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.evidence["occupying_review_submission_id"] == "review-other")
        #expect(await client.writeCount() == 0)
        #expect(await client.canceledSubmissionIDs.isEmpty)
    }

    @Test("other submissions with an unrelated or removed item do not block item creation", arguments: [false, true])
    func unrelatedItemDoesNotBlock(removed: Bool) async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(), submissions: [
            AppStoreFixtures.submission(id: "review-1", state: "READY_FOR_REVIEW", submittedDate: nil),
            AppStoreFixtures.submission(id: "review-other", state: "READY_FOR_REVIEW", submittedDate: nil)
        ])
        let versionID = removed ? "version-1" : "other-version"
        let state = removed ? "REMOVED" : "READY_FOR_REVIEW"
        let item = try AppStoreFixtures.resource(ASCReviewSubmissionItemResource.self,
            #"{"data":{"type":"reviewSubmissionItems","id":"item-other","attributes":{"state":"\#(state)"},"relationships":{"appStoreVersion":{"data":{"type":"appStoreVersions","id":"\#(versionID)"}}}}}"#)
        await client.setItemsBySubmission(["review-1": [], "review-other": [item]])
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": "review-1"]))
        #expect(result.state == .accepted)
        #expect(await client.writeCount() == 1)
        #expect(await client.canceledSubmissionIDs.isEmpty)
    }

    @Test("unreadable linkage in another active submission stops before any write",
          arguments: ["missing_relationship", "links_only", "wrong_type", "empty_id"])
    func otherSubmissionUnreadableLinkage(kind: String) async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(), submissions: [
            AppStoreFixtures.submission(id: "review-1", state: "READY_FOR_REVIEW", submittedDate: nil),
            AppStoreFixtures.submission(id: "review-other", state: "IN_REVIEW", submittedDate: nil)
        ])
        let relationships: [String: Any]
        switch kind {
        case "missing_relationship": relationships = [:]
        case "links_only": relationships = ["appStoreVersion": ["links": ["related": "https://example.invalid/version"]]]
        case "wrong_type": relationships = ["appStoreVersion": ["data": ["type": "appEvents", "id": "event-1"]]]
        default: relationships = ["appStoreVersion": ["data": ["type": "appStoreVersions", "id": ""]]]
        }
        let bytes = try JSONSerialization.data(withJSONObject: ["data": [
            "type": "reviewSubmissionItems", "id": "item-other",
            "attributes": ["state": "READY_FOR_REVIEW"], "relationships": relationships,
        ]])
        let item = try AppStoreFixtures.resource(ASCReviewSubmissionItemResource.self, String(decoding: bytes, as: UTF8.self))
        await client.setItemsBySubmission(["review-1": [], "review-other": [item]])
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": "review-1"]))
        #expect(result.state == .abortedBeforeWrite)
        #expect(await client.writeCount() == 0)
    }
    private let prior = ReleaseObservationContext(
        sealed: .init(predecessors: [
            ("distribute-internal-testflight", AppStoreFixtures.terminalEvidence)
        ])
    )

    @Test("unanswered current questionnaire blocks readiness before any write", arguments: ["socialMedia", "healthOrWellnessTopics", "messagingAndChat"])
    func unansweredAgeQuestion(field: String) async throws {
        let plan = try AppStoreFixtures.plan(), client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setAgeAnswer(field, .null)
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(result.state == .unknown)
        guard case .array(let blockers)? = result.evidence["readiness_blockers"] else { Issue.record("missing blockers"); return }
        #expect(blockers.contains(.string("age_rating_unanswered." + field)))
        #expect(await client.writeCount() == 0)
    }

    @Test("listing, questionnaire and territory rating drift invalidate confirmation", arguments: ["name", "subtitle", "age", "territory"])
    func appSettingsDrift(field: String) async throws {
        let plan = try AppStoreFixtures.plan(), client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let readinessStep = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let readiness = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(plan: plan, step: readinessStep, artifactFingerprint: nil, context: prior)
        #expect(readiness.state == .satisfied)
        let raw = try #require(readiness.evidence["readiness_snapshot"])
        let snapshot = try JSONDecoder().decode(AppStoreReadinessSnapshot.self, from: CanonicalJSON.data(for: raw))
        #expect(snapshot.appSettingsHash != nil)
        let original = try submissionAuth(plan: plan)
        let auth = AppStoreSubmissionAuthorization(
            authorizationID: original.authorizationID, planHash: original.planHash, snapshot: snapshot,
            releasePolicyHash: original.releasePolicyHash, acknowledgedManualGates: snapshot.manualGates,
            baselineReviewSubmissionIDs: [], adoptReviewSubmissionID: nil,
            firstProductionSubmissionAcknowledged: true, testFlightTerminalEvidence: original.testFlightTerminalEvidence,
            authorizedAt: original.authorizedAt, expiresAt: original.expiresAt
        )
        switch field {
        case "name": await client.setListingName("Changed name")
        case "subtitle": await client.setListingRows([.init(infoID: "appinfo-1", rowID: "appinfo-loc-1", locale: "zh-Hans", subtitle: "Changed subtitle")])
        case "age": await client.setAgeAnswer("healthOrWellnessTopics", .bool(true))
        default: await client.setTerritoryRating("THIRTEEN_PLUS")
        }
        let context = ReleaseObservationContext(sealed: .init(predecessors: [
            ("check-app-store-readiness", readiness.evidence),
        ]))
        let step = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        let result = try await AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
            .apply(plan: plan, step: step, attemptID: "attempt-settings", artifactFingerprint: nil, context: context)
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.recoverySuggestion?.contains("re-seal") == true || result.message?.contains("re-seal") == true)
        #expect(await client.writeCount() == 0)
    }

    @Test("readiness preview includes public listing and modern territory ratings; portal declarations stay unverified")
    func settingsPreviewCoverage() async throws {
        let plan = try AppStoreFixtures.plan(), client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        let manifest = try #require(result.evidence["storefront_manifest"])
        let text = String(decoding: try CanonicalJSON.data(for: manifest), as: UTF8.self)
        for expected in ["Sample!", "Train smarter!", "socialMedia", "CHN", "NINE_PLUS", "not_verified_by_public_api"] {
            #expect(text.contains(expected))
        }
        #expect(!text.contains("FOUR_PLUS"))
    }

    @Test("observation errors preserve safe diagnostics without reflected prose")
    func settingsObservationDiagnostics() async throws {
        let plan = try AppStoreFixtures.plan(), client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setSettingsReadError(.init(code: .remoteStateError, message: "PRIVATE_VALUE", details: [
            "httpStatus": .int(409), "path": .string("PRIVATE_PATH"),
            "ascDiagnostics": .array([.object(["code": .string("ENTITY_ERROR.ATTRIBUTE.REQUIRED"),
                "resource": .string("ageRatingDeclarations"), "pointer": .string("/data/attributes/socialMedia"),
                "detail": .string("PRIVATE_VALUE")])]),
        ]))
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(result.state == .unknown)
        #expect(result.message?.contains("remote_state_error (HTTP 409)") == true)
        let text = String(decoding: try CanonicalJSON.data(for: result.evidence), as: UTF8.self)
        #expect(text.contains("/data/attributes/socialMedia"))
        #expect(!text.contains("PRIVATE_"))
        #expect(await client.writeCount() == 0)
    }

    @Test("legacy readiness snapshots omit new settings and preserve canonical hashes")
    func legacySettingsHashCompatibility() throws {
        let snapshot = try submissionAuth(plan: AppStoreFixtures.plan(), includeSettings: false).snapshot
        let bytes = try CanonicalJSON.data(for: snapshot)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("appSettingsHash"))
        let decoded = try JSONDecoder().decode(AppStoreReadinessSnapshot.self, from: bytes)
        #expect(decoded.appSettingsHash == nil)
        #expect(try CanonicalJSON.data(for: decoded) == bytes)
        #expect(try decoded.canonicalHash() == snapshot.canonicalHash())
    }

    func submissionAuth(
        plan: ReleasePlan,
        baseline: [String] = [],
        adopt: String? = nil,
        terminal: TestFlightTerminalEvidence? = nil,
        appStoreState: String = "PREPARE_FOR_SUBMISSION",
        authorizedAt: String = "2026-08-08T00:00:00Z", expiresAt: String = "2026-08-09T00:00:00Z",
        appClipID: String? = nil, includeSettings: Bool = true
    ) throws -> AppStoreSubmissionAuthorization {
        let terminal = try terminal ?? AppStoreFixtures.terminalReference()
        let snapshot = AppStoreReadinessSnapshot(
            appStoreVersionID: "version-1", buildUploadID: "upload-1", buildID: "build-1",
            platform: "IOS", marketingVersion: "1.8.0", appStoreState: appStoreState,
            stateEvidenceSource: "appVersionState", releaseType: "MANUAL", phasedReleaseState: "DISABLED_BY_PLAN",
            localeIDs: ["en-US"], screenshotCount: 1, previewCount: 0, reviewDetailValid: true,
            storefrontEvidenceHash: try AppStoreFixtures.storefrontHash(), usesNonExemptEncryption: false,
            blockers: [], manualGates: plan.appStore.readiness.manualGates.map(\.rawValue).sorted(),
            testFlightTerminalEvidence: terminal, appClipDefaultExperienceID: appClipID,
            appSettingsHash: includeSettings ? try AppStoreFixtures.settingsHash() : nil
        )
        return .init(
            authorizationID: "submit-auth", planHash: plan.planHash, snapshot: snapshot,
            releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
            acknowledgedManualGates: snapshot.manualGates,
            baselineReviewSubmissionIDs: baseline.sorted(), adoptReviewSubmissionID: adopt,
            firstProductionSubmissionAcknowledged: true,
            testFlightTerminalEvidence: terminal,
            authorizedAt: authorizedAt, expiresAt: expiresAt
        )
    }

    /// `sealedByEarlierSteps` is appended last, so it is the nearest predecessor.
    private func submissionContext(
        _ auth: AppStoreSubmissionAuthorization,
        sealedByEarlierSteps: [String: JSONValue] = [:]
    ) throws -> ReleaseObservationContext {
        let readiness: [String: JSONValue] = [
            "readiness_snapshot_hash": .string(try auth.snapshot.canonicalHash()),
            "app_store_version_id": .string(auth.snapshot.appStoreVersionID),
            "build_upload_id": .string(try #require(auth.snapshot.buildUploadID)),
            "remote_build_id": .string(auth.snapshot.buildID),
            "testflight_terminal_step_id": .string(auth.testFlightTerminalEvidence.sourceStepID),
            "testflight_terminal_evidence_hash": .string(auth.testFlightTerminalEvidence.sealedEvidenceHash),
            "readiness_blockers": .array([]),
        ]
        return .init(sealed: .init(predecessors: [
            (
                "create-app-store-version",
                ["app_store_version_id": .string(auth.snapshot.appStoreVersionID)]
            ),
            ("check-app-store-readiness", readiness),
            ("earlier-step", sealedByEarlierSteps),
        ]))
    }

    func seedPrerequisites(
        plan: ReleasePlan,
        store: ReleaseJournalStore,
        until boundary: ReleasePlan.StepKind = .checkAppStoreReadiness
    ) throws {
        let fingerprint = ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: String(repeating: "a", count: 64),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )
        _ = try store.start(
            plan: plan,
            runID: "11111111-2222-3333-4444-555555555555",
            at: AppStoreFixtures.now
        )
        for step in plan.steps.prefix(while: { $0.kind != boundary }) {
            let evidence: [String: JSONValue]
            switch step.kind {
            case .archive:
                evidence = [
                    "execution_path": .string("clean_build"),
                    "source_commit": .string(plan.source.commit),
                    "plan_hash": .string(plan.planHash),
                ]
            case .export:
                evidence = [
                    "execution_path": .string("clean_build"),
                    "artifact_path": .string(plan.artifact.path),
                    "plan_hash": .string(plan.planHash),
                ]
            case .validateArtifact:
                evidence = fingerprint.evidence
            case .upload:
                evidence = [
                    "build_upload_id": .string("upload-1"),
                    "correlation_strength": .string("exact_build_upload_id"),
                    "remote_identity_kind": .string("build_upload"),
                ]
            case .waitForBuildProcessing:
                evidence = [
                    "build_upload_id": .string("upload-1"),
                    "remote_build_id": .string("build-1"),
                    "processing_state": .string("VALID"),
                    "observed_at": .string("2026-08-08T00:00:00Z"),
                ]
            case .distributeTestFlight:
                evidence = AppStoreFixtures.terminalEvidence
            // Store metadata authoring steps sit between TestFlight and
            // readiness, so the submission fixtures must seal them too.
            case .createAppStoreVersion:
                evidence = [
                    "app_store_version_id": .string(AppStoreFixtures.versionID),
                    "marketing_version": .string(plan.release.marketingVersion),
                    "platform": .string(plan.appStore.platform.rawValue),
                    "version_record_origin": .string("adopted_existing"),
                ]
            case .bindAppStoreBuild:
                evidence = [
                    "app_store_version_id": .string(AppStoreFixtures.versionID),
                    "build_upload_id": .string(AppStoreFixtures.buildUploadID),
                    "remote_build_id": .string(AppStoreFixtures.buildID),
                    "bound_build_id": .string(AppStoreFixtures.buildID),
                ]
            case .setExportCompliance:
                evidence = [
                    "build_upload_id": .string(AppStoreFixtures.buildUploadID),
                    "remote_build_id": .string(AppStoreFixtures.buildID),
                    "uses_non_exempt_encryption": .string("false"),
                    "export_compliance_observation": .string("matched"),
                ]
            case .setAppStoreReleaseSchedule:
                evidence = [
                    "app_store_version_id": .string(AppStoreFixtures.versionID),
                    "release_type": .string(plan.appStore.releasePolicy.ascReleaseType),
                    "release_type_observation": .string("matched"),
                ]
            case .syncAppStoreLocalizations:
                evidence = [
                    "app_store_version_id": .string(AppStoreFixtures.versionID),
                    "planned_localization_hash": .string(
                        (try? CanonicalJSON.sha256(of: plan.appStore.localizations)) ?? ""
                    ),
                    "localization_observation": .string("matched"),
                ]
            case .syncAppStoreListing:
                evidence = [
                    "listing_locales": .string(""),
                    "planned_listing_hash": .string(
                        (try? CanonicalJSON.sha256(of: plan.appStore.listing)) ?? ""
                    ),
                    "listing_observation": .string("matched"),
                ]
            case .syncAppStoreReviewDetail:
                evidence = [
                    "app_store_version_id": .string(AppStoreFixtures.versionID),
                    "review_detail_observation": .string("nonsecret_fields_matched"),
                ]
            case .configurePhasedRelease:
                evidence = [
                    "app_store_version_id": .string(AppStoreFixtures.versionID),
                    "phased_release_state": .string("ACTIVE"),
                    "phased_release_observation": .string("matched"),
                ]
            default:
                throw ReleasePlanValidationError(issues: [
                    "unexpected prerequisite fixture step \(step.id)"
                ])
            }
            _ = try store.append(
                .init(
                    kind: .stepSucceeded, stepID: step.id,
                    evidence: evidence, message: "Fixture prerequisite sealed."
                ),
                boundTo: plan,
                at: AppStoreFixtures.now
            )
        }
    }

    /// The item step runs after a review submission already exists remotely,
    /// so it must accept the same resubmission states as readiness.
    @Test(
        "an item may be added to a version carrying a fixed rejection",
        arguments: ["REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED"]
    )
    func itemMayBeAddedAfterRejection(state: String) async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: state),
            submissions: [try AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)]
        )
        let item = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let result = try await AppStoreReleaseAdapter(
            client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now }
        ).apply(
            plan: plan, step: item, attemptID: "a-1", artifactFingerprint: nil,
            context: try submissionContext(auth, sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
            ])
        )
        #expect(result.state != .failed)
    }

    /// Apple's release-request resource has no `relationships`; a conformant
    /// response must succeed after the irreversible POST.
    @Test("requesting the release reports success and seals the request ID")
    func releaseRequestSealsItsID() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"),
            submissions: [try AppStoreFixtures.submission(state: "COMPLETE")],
            items: [try AppStoreFixtures.item(state: "APPROVED")]
        )
        let releaseAuth = AppStoreReleaseAuthorization(
            authorizationID: "release-auth", planHash: plan.planHash,
            appStoreVersionID: "version-1", buildUploadID: "upload-1", buildID: "build-1",
            reviewSubmissionID: "review-1",
            releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
            releaseSideEffectsAcknowledged: true,
            authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-09T00:00:00Z"
        )
        let step = try #require(plan.steps.first { $0.kind == .requestAppStoreRelease })
        let result = try await AppStoreReleaseAdapter(
            client: client, submissionAuthorization: try submissionAuth(plan: plan),
            releaseAuthorization: releaseAuth, now: { AppStoreFixtures.now }
        ).apply(
            plan: plan, step: step, attemptID: "a-1", artifactFingerprint: nil, context: prior
        )
        #expect(result.state == .accepted)
        #expect(result.evidence["release_request_id"] == .string("request-1"))
        #expect(
            result.evidence["release_request_correlation"] == .string("exact_release_request_id")
        )
    }

    @Test("a release grant that expires during the approval reads sends no release request")
    func releaseGrantExpiresDuringPreflight() async throws {
        let plan = try AppStoreFixtures.plan()
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"),
            submissions: [try AppStoreFixtures.submission(state: "COMPLETE")],
            items: [try AppStoreFixtures.item(state: "APPROVED")]
        )
        await client.setOnItemsRead { clock.advance(1) }
        let releaseAuth = AppStoreReleaseAuthorization(
            authorizationID: "release-auth", planHash: plan.planHash,
            appStoreVersionID: "version-1", buildUploadID: "upload-1", buildID: "build-1",
            reviewSubmissionID: "review-1",
            releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
            releaseSideEffectsAcknowledged: true,
            authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-08T00:00:01Z"
        )
        let step = try #require(plan.steps.first { $0.kind == .requestAppStoreRelease })
        let result = try await AppStoreReleaseAdapter(
            client: client, releaseAuthorization: releaseAuth, now: clock.now
        ).apply(
            plan: plan, step: step, attemptID: "a-1", artifactFingerprint: nil, context: prior
        )
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.message?.contains("expired") == true)
        #expect(await client.writeCount() == 0)
    }

    /// A rejected submission keeps its old `submittedDate`, which must not read
    /// as already submitted.
    @Test("a rejected submission's old submittedDate is not evidence of a new submission")
    func staleSubmittedDateIsNotASubmission() async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan, adopt: "review-1")
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "REJECTED"),
            submissions: [
                try AppStoreFixtures.submission(
                    state: "UNRESOLVED_ISSUES", submittedDate: "2026-08-19T15:05:06Z"
                )
            ],
            items: [try AppStoreFixtures.item(state: "REJECTED")]
        )
        let step = try #require(plan.steps.first { $0.kind == .submitAppStoreReview })
        let result = try await AppStoreReleaseAdapter(
            client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now }
        ).observe(
            plan: plan, step: step, artifactFingerprint: nil,
            context: try submissionContext(auth, sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
                "review_submission_item_id": .string("item-1"),
            ])
        )
        // Not satisfied: Apple has ruled on this submission and is not looking
        // at it, whatever date it carries.
        #expect(result.state != .satisfied)
    }

    /// A rejected submission keeps its item, so `POST /v1/reviewSubmissionItems`
    /// answers 409 for the same version.
    @Test("a rejected submission holding this version is reported as blocking")
    func unresolvedIssuesSubmissionBlocks() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            submissions: [try AppStoreFixtures.submission(state: "UNRESOLVED_ISSUES")],
            items: [try AppStoreFixtures.item(state: "REJECTED")]
        )
        let step = try #require(plan.steps.first { $0.kind == .cancelBlockingReviewSubmission })
        let result = try await AppStoreReleaseAdapter(
            client: client, now: { AppStoreFixtures.now }
        ).observe(
            plan: plan, step: step, artifactFingerprint: nil,
            context: .init(sealedPredecessors: [
                "check-app-store-readiness": ["app_store_version_id": .string("version-1")]
            ])
        )
        #expect(result.state == .notSatisfied)
        #expect(result.evidence["blocking_review_submission_id"] == "review-1")
    }

    /// A rejected submission authorized for adoption is reused, not cancelled.
    @Test("a submission authorized for adoption is never treated as blocking")
    func adoptedSubmissionIsNotBlocking() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "REJECTED"),
            submissions: [try AppStoreFixtures.submission(state: "UNRESOLVED_ISSUES")],
            items: [try AppStoreFixtures.item(state: "REJECTED")]
        )
        let step = try #require(plan.steps.first { $0.kind == .cancelBlockingReviewSubmission })
        let context = ReleaseObservationContext(sealedPredecessors: [
            "check-app-store-readiness": ["app_store_version_id": .string("version-1")]
        ])

        // Without an adoption grant it is a blocker.
        let blocking = try await AppStoreReleaseAdapter(
            client: client, now: { AppStoreFixtures.now }
        ).observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(blocking.state == .notSatisfied)

        // Named for adoption, it is ours.
        let adopted = try await AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: try submissionAuth(plan: plan, adopt: "review-1"),
            now: { AppStoreFixtures.now }
        ).observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(adopted.state == .satisfied)
        #expect(adopted.evidence["blocking_review_submission_id"] == .string("none"))
    }

    /// A READY_FOR_REVIEW submission is adoptable and one in review is with
    /// Apple; neither may be cancelled.
    @Test(
        "a submission that is not stuck on unresolved issues is never treated as blocking",
        arguments: ["READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETE"]
    )
    func onlyUnresolvedIssuesBlocks(state: String) async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            submissions: [try AppStoreFixtures.submission(state: state)],
            items: [try AppStoreFixtures.item(state: "READY_FOR_REVIEW")]
        )
        let step = try #require(plan.steps.first { $0.kind == .cancelBlockingReviewSubmission })
        let result = try await AppStoreReleaseAdapter(
            client: client, now: { AppStoreFixtures.now }
        ).observe(
            plan: plan, step: step, artifactFingerprint: nil,
            context: .init(sealedPredecessors: [
                "check-app-store-readiness": ["app_store_version_id": .string("version-1")]
            ])
        )
        #expect(result.state == .satisfied)
        #expect(result.evidence["blocking_review_submission_id"] == .string("none"))
    }

    /// Cancelling is irreversible, so only a grant naming that exact submission
    /// allows it.
    @Test("cancelling requires a grant naming that exact submission")
    func cancelNeedsExactGrant() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            submissions: [try AppStoreFixtures.submission(state: "UNRESOLVED_ISSUES")],
            items: [try AppStoreFixtures.item(state: "REJECTED")]
        )
        let step = try #require(plan.steps.first { $0.kind == .cancelBlockingReviewSubmission })
        let context = ReleaseObservationContext(sealedPredecessors: [
            "check-app-store-readiness": ["app_store_version_id": .string("version-1")]
        ])

        let ungranted = try await AppStoreReleaseAdapter(
            client: client, now: { AppStoreFixtures.now }
        ).apply(plan: plan, step: step, attemptID: "a-1", artifactFingerprint: nil, context: context)
        #expect(ungranted.state == .unknown)
        #expect(await client.writeCount() == 0)

        // A grant naming a *different* submission does not authorize this one.
        let wrongTarget = try await AppStoreReleaseAdapter(
            client: client,
            cancelAuthorization: Self.cancelGrant(for: "some-other-submission"),
            now: { AppStoreFixtures.now }
        ).apply(plan: plan, step: step, attemptID: "a-1", artifactFingerprint: nil, context: context)
        #expect(wrongTarget.state == .unknown)
        #expect(await client.writeCount() == 0)

        let granted = try await AppStoreReleaseAdapter(
            client: client,
            cancelAuthorization: Self.cancelGrant(for: "review-1"),
            now: { AppStoreFixtures.now }
        ).apply(plan: plan, step: step, attemptID: "a-1", artifactFingerprint: nil, context: context)
        #expect(granted.state == .accepted)
        #expect(granted.evidence["blocking_review_submission_id"] == .string("review-1"))
        #expect(await client.canceledSubmissionIDs == ["review-1"])
    }

    @Test("a cancel grant that expires before the cancellation sends no PATCH")
    func expiredCancelGrantSendsNothing() async throws {
        let plan = try AppStoreFixtures.plan()
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            submissions: [try AppStoreFixtures.submission(state: "UNRESOLVED_ISSUES")],
            items: [try AppStoreFixtures.item(state: "REJECTED")]
        )
        await client.setOnItemsRead { clock.advance(1) }
        let step = try #require(plan.steps.first { $0.kind == .cancelBlockingReviewSubmission })
        let result = try await AppStoreReleaseAdapter(
            client: client,
            cancelAuthorization: Self.cancelGrant(for: "review-1", expiresAt: "2026-08-08T00:00:01Z"),
            now: clock.now
        ).apply(plan: plan, step: step, attemptID: "a-1", artifactFingerprint: nil, context: .init(sealedPredecessors: [
            "check-app-store-readiness": ["app_store_version_id": .string("version-1")]
        ]))
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.message?.contains("expired") == true)
        #expect(await client.writeCount() == 0)
    }

    static func cancelGrant(
        for submissionID: String, expiresAt: String = "2026-08-09T00:00:00Z"
    ) -> AppStoreCancelSubmissionAuthorization {
        .init(
            authorizationID: "auth-1", appStoreVersionID: "version-1", reviewSubmissionID: submissionID,
            authorizedAt: "2026-08-08T00:00:00Z", expiresAt: expiresAt
        )
    }

    /// A fixed rejection is where a resubmission starts.
    @Test(
        "readiness treats a fixed rejection as preparable",
        arguments: ["REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED"]
    )
    func rejectionIsPreparable(state: String) async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: state))
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await AppStoreReleaseAdapter(
            client: client, now: { AppStoreFixtures.now }
        ).observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(result.evidence["readiness_blockers"] == .array([]))
    }

    /// The binary verdict is the one rejection resubmitting cannot fix.
    @Test("readiness still blocks an invalid binary")
    func invalidBinaryIsNotPreparable() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "INVALID_BINARY")
        )
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await AppStoreReleaseAdapter(
            client: client, now: { AppStoreFixtures.now }
        ).observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(result.evidence["readiness_blockers"] == .array([
            .string("app_store_state_not_preparable")
        ]))
    }

    @Test("readiness verifies exact build, metadata, screenshot content, review detail, and manual gates")
    func readiness() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(result.state == .satisfied)
        #expect(result.evidence["readiness_blockers"] == .array([]))
        #expect(result.evidence["app_version_state_source"] == .string("appVersionState"))
    }

    @Test("disabled phased plans reject a configuration added after the legacy readiness seal", arguments: ["INACTIVE", "ACTIVE", "COMPLETE"])
    func disabledPhasedRejectsConfigurationAfterSeal(state: String) async throws {
        let plan = try AppStoreFixtures.plan(), auth = try submissionAuth(plan: plan)
        let readiness = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let absent = try await adapter.observe(plan: plan, step: readiness, artifactFingerprint: nil, context: prior)
        #expect(absent.state == .satisfied)
        // Positive absence proof does not change the snapshot's phased state.
        #expect(absent.evidence["phased_release_state"] == "DISABLED_BY_PLAN")
        #expect(absent.evidence["readiness_snapshot_hash"] == .string(try auth.snapshot.canonicalHash()))
        await client.setPhasedRelease(state)
        let configured = try await adapter.observe(plan: plan, step: readiness, artifactFingerprint: nil, context: prior)
        #expect(configured.state == .unknown)
        #expect(configured.evidence["readiness_blockers"] == ["phased_release_disabled_but_configured"])
        for kind in [ReleasePlan.StepKind.createAppStoreReviewSubmission, .submitAppStoreReview] {
            let step = try #require(plan.steps.first { $0.kind == kind })
            let writer = try FakeAppStoreClient(version: AppStoreFixtures.version(),
                submissions: kind == .submitAppStoreReview ? [AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)] : [],
                items: kind == .submitAppStoreReview ? [AppStoreFixtures.item(state: "READY_FOR_REVIEW")] : [])
            await writer.setPhasedRelease(state)
            let result = try await AppStoreReleaseAdapter(client: writer, submissionAuthorization: auth, now: { AppStoreFixtures.now })
                .apply(plan: plan, step: step, attemptID: "synthetic-attempt", artifactFingerprint: nil,
                    context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": "review-1", "review_submission_item_id": "item-1"]))
            #expect(result.state == .abortedBeforeWrite)
            #expect(await writer.writeCount() == 0)
        }
        #expect(await client.phasedReleaseReads == 2)
    }

    @Test("explicit null phased release passes disabled-plan readiness and submission checks")
    func disabledPhasedExplicitNull() async throws {
        let plan = try AppStoreFixtures.plan(), auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setPhasedReleaseIsNull(true)
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let readiness = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await adapter.observe(plan: plan, step: readiness, artifactFingerprint: nil, context: prior)
        #expect(result.state == .satisfied)
        #expect(result.evidence["phased_release_state"] == "DISABLED_BY_PLAN")
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        let submitted = try await adapter.apply(plan: plan, step: create, attemptID: "synthetic-null-phase", artifactFingerprint: nil, context: submissionContext(auth))
        #expect(submitted.state == .accepted)
        #expect(await client.writeCount() == 1)
    }

    @Test("explicit null configuration cannot satisfy a configured phased plan")
    func requiredPhasedExplicitNullBlocked() async throws {
        let plan = try AppStoreFixtures.plan(phased: .requireConfigured)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setPhasedReleaseIsNull(true)
        let readiness = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await AppStoreReleaseAdapter(client: client).observe(plan: plan, step: readiness, artifactFingerprint: nil, context: prior)
        #expect(result.state == .unknown)
        #expect(result.evidence["readiness_blockers"] == ["phased_release_not_configured"])
        #expect(await client.writeCount() == 0)
    }

    @Test("disabled phased plans cannot turn unavailable read proof into absence", arguments: [0, 401, 403, 429, 500])
    func disabledPhasedMissingProofFailsClosed(status: Int) async throws {
        let plan = try AppStoreFixtures.plan(), auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let code: OpsErrorCode = status == 401 ? .authenticationError : status == 403 ? .authorizationError : status == 429 ? .rateLimited : .remoteStateError
        await client.setPhasedReleaseError(.init(code: code, message: "synthetic unavailable proof", details: status == 0 ? nil : ["httpStatus": .int(status)]))
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let readiness = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let observation = try await adapter.observe(plan: plan, step: readiness, artifactFingerprint: nil, context: prior)
        #expect(observation.state == .unknown)
        #expect(observation.evidence["error_code"] == .string(code.rawValue))
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        let result = try await adapter.apply(plan: plan, step: create, attemptID: "synthetic-attempt", artifactFingerprint: nil, context: submissionContext(auth))
        #expect(result.state != .accepted)
        #expect(await client.writeCount() == 0)
    }

    @Test("current appVersionState is authoritative over the legacy field")
    func currentStateWins() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(
            state: "PREPARE_FOR_SUBMISSION", legacy: "READY_FOR_REVIEW"
        ))
        let adapter = AppStoreReleaseAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: prior
        )
        #expect(result.state == .satisfied)
        #expect(result.evidence["app_version_state"] == .string("PREPARE_FOR_SUBMISSION"))
        #expect(result.evidence["app_version_state_source"] == .string("appVersionState"))
    }

    @Test("readiness blocks media that has not completed delivery")
    func mediaDeliveryState() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setAsset(try AppStoreFixtures.asset(state: "PROCESSING"))
        let adapter = AppStoreReleaseAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: prior
        )
        #expect(result.state == .unknown)
        #expect(result.evidence["readiness_blockers"] == .array([
            .string("screenshot_not_complete:en-US:shot-1")
        ]))
    }

    @Test("missing submit authorization and ambiguous multiple-new IDs never write")
    func authorizationAndAmbiguity() async throws {
        let plan = try AppStoreFixtures.plan()
        let noAuthClient = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        let missing = try await AppStoreReleaseAdapter(client: noAuthClient, now: { AppStoreFixtures.now }).apply(plan: plan, step: create, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil)
        // A missing grant is repairable and nothing was sent, so the attempt
        // closes and a later grant can apply.
        #expect(missing.state == .abortedBeforeWrite)
        #expect(await noAuthClient.writeCount() == 0)

        let two = try FakeAppStoreClient(version: AppStoreFixtures.version(), submissions: [
            AppStoreFixtures.submission(id: "new-1", state: "READY_FOR_REVIEW", submittedDate: nil),
            AppStoreFixtures.submission(id: "new-2", state: "READY_FOR_REVIEW", submittedDate: nil),
        ])
        let adapter = AppStoreReleaseAdapter(client: two, submissionAuthorization: try submissionAuth(plan: plan), now: { AppStoreFixtures.now })
        let item = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let result = try await adapter.apply(plan: plan, step: item, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil)
        // Ambiguous duplicates need a human; nothing was sent, so the attempt closes.
        #expect(result.state == .abortedBeforeWrite)
        #expect(await two.writeCount() == 0)
    }

    @Test("a throttled preflight defers instead of freezing the run")
    func throttledPreflightDefers() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListSubmissionsError(
            ASCClient.classify(.init(statusCode: 429, headers: ["retry-after": "45"], body: Data(
                #"{"errors":[{"code":"RATE_LIMIT_EXCEEDED","detail":"PRIVATE_REFLECTED_VALUE"}]}"#.utf8
            )), path: "/v1/reviewSubmissions/PRIVATE_RESOURCE_ID")
        )
        let adapter = AppStoreReleaseAdapter(
            client: client, submissionAuthorization: try submissionAuth(plan: plan),
            now: { AppStoreFixtures.now }
        )
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })

        let result = try await adapter.apply(
            plan: plan, step: create, attemptID: "throttled", artifactFingerprint: nil,
            context: submissionContext(try submissionAuth(plan: plan))
        )

        #expect(result.state == .deferred)
        #expect(result.retryAfterSeconds == 45)
        #expect(await client.writeCount() == 0)
        let durable = String(decoding: try CanonicalJSON.data(for: result.evidence), as: UTF8.self)
            + (result.message ?? "")
        #expect(!durable.contains("PRIVATE_"))
    }

    @Test("a definitively wrong remote state is still terminal")
    func wrongRemoteStateIsTerminal() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListSubmissionsError(
            OpsError(code: .remoteStateError, message: "app is not distributable")
        )
        let adapter = AppStoreReleaseAdapter(
            client: client, submissionAuthorization: try submissionAuth(plan: plan),
            now: { AppStoreFixtures.now }
        )
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })

        let result = try await adapter.apply(
            plan: plan, step: create, attemptID: "wrong-state", artifactFingerprint: nil,
            context: submissionContext(try submissionAuth(plan: plan))
        )

        #expect(result.state == .failed)
        #expect(await client.writeCount() == 0)
    }

    @Test("missing authorization exposes the exact review submission baseline")
    func missingAuthorizationStillObservesSubmissionEligibility() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            submissions: [
                AppStoreFixtures.submission(
                    id: "historical",
                    state: "COMPLETE",
                    submittedDate: "2026-01-01T00:00:00Z"
                )
            ]
        )
        let step = try #require(plan.steps.first {
            $0.kind == .createAppStoreReviewSubmission
        })
        let observed = try await AppStoreReleaseAdapter(
            client: client,
            now: { AppStoreFixtures.now }
        ).observe(
            plan: plan,
            step: step,
            artifactFingerprint: nil,
            context: try submissionContext(try submissionAuth(plan: plan))
        )

        #expect(observed.state == .notSatisfied)
        #expect(observed.evidence["baseline_review_submission_ids"] == .array([
            .string("historical")
        ]))
        #expect(await client.writeCount() == 0)
    }

    @Test("unexecuted submission writes enforce their own exact stage preconditions")
    func writeStagePreconditions() async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let authContext = try submissionContext(auth)
        let create = try #require(plan.steps.first {
            $0.kind == .createAppStoreReviewSubmission
        })
        let item = try #require(plan.steps.first {
            $0.kind == .addAppStoreReviewSubmissionItem
        })

        let advancedBeforeCreate = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "READY_FOR_REVIEW")
        )
        let createResult = try await AppStoreReleaseAdapter(
            client: advancedBeforeCreate,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        ).apply(
            plan: plan, step: create,
            attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil,
            context: authContext
        )
        #expect(createResult.state == .abortedBeforeWrite)
        #expect(createResult.recoverySuggestion?.isEmpty == false)
        #expect(await advancedBeforeCreate.writeCount() == 0)

        let advancedBeforeItem = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "WAITING_FOR_REVIEW"),
            submissions: [AppStoreFixtures.submission(state: "READY_FOR_REVIEW")]
        )
        let advancedItemResult = try await AppStoreReleaseAdapter(
            client: advancedBeforeItem,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        ).apply(
            plan: plan, step: item,
            attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil,
            context: try submissionContext(auth, sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
            ])
        )
        #expect(advancedItemResult.state == .abortedBeforeWrite)
        #expect(await advancedBeforeItem.writeCount() == 0)

        let submittedContainer = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            submissions: [AppStoreFixtures.submission(state: "WAITING_FOR_REVIEW")]
        )
        let containerResult = try await AppStoreReleaseAdapter(
            client: submittedContainer,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        ).apply(
            plan: plan, step: item,
            attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil,
            context: try submissionContext(auth, sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
            ])
        )
        #expect(containerResult.state == .abortedBeforeWrite)
        #expect(await submittedContainer.writeCount() == 0)

        let submit = try #require(plan.steps.first { $0.kind == .submitAppStoreReview })
        let submitted = try await AppStoreReleaseAdapter(
            client: advancedBeforeItem, submissionAuthorization: auth, now: { AppStoreFixtures.now }
        ).apply(plan: plan, step: submit, attemptID: UUID().uuidString.lowercased(),
                artifactFingerprint: nil, context: try submissionContext(auth, sealedByEarlierSteps: [
                    "review_submission_id": "review-1", "review_submission_item_id": "item-1"
                ]))
        #expect(submitted.state == .abortedBeforeWrite)
        #expect(await advancedBeforeItem.writeCount() == 0)

        // A rejected version before our item exists is the previous review's
        // verdict; adding the item moves it.
        let rejectedBeforeItem = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "DEVELOPER_REJECTED"),
            submissions: [AppStoreFixtures.submission(state: "READY_FOR_REVIEW")]
        )
        let rejectedObservation = try await AppStoreReleaseAdapter(
            client: rejectedBeforeItem,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        ).observe(
            plan: plan, step: item, artifactFingerprint: nil,
            context: .init(sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
            ])
        )
        #expect(rejectedObservation.state != .failed)
        #expect(await rejectedBeforeItem.writeCount() == 0)

        // The binary verdict stays terminal: resubmitting the same build cannot
        // make an invalid binary valid.
        let invalidBinary = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "INVALID_BINARY"),
            submissions: [AppStoreFixtures.submission(state: "READY_FOR_REVIEW")]
        )
        let invalidObservation = try await AppStoreReleaseAdapter(
            client: invalidBinary,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        ).observe(
            plan: plan, step: item, artifactFingerprint: nil,
            context: .init(sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
            ])
        )
        #expect(invalidObservation.state == .failed)
        #expect(await invalidBinary.writeCount() == 0)
    }

    @Test("nonempty historical baseline is a race guard, not a permanent create blocker")
    func historicalBaseline() async throws {
        let plan = try AppStoreFixtures.plan()
        let historical = try AppStoreFixtures.submission(id: "historical", state: "COMPLETE")
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(), submissions: [historical])
        let auth = try submissionAuth(plan: plan, baseline: ["historical"])
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil, context: submissionContext(auth))
        #expect(result.state == .accepted)
        #expect(await client.writeCount() == 1)
    }

    @Test("authorized submission preserves the authoring run's sealed version identity")
    func authoringSubmissionUsesSealedVersion() async throws {
        let plan = try AppStoreFixtures.authoringPlan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let auth = try submissionAuth(plan: plan)
        let step = try #require(
            plan.steps.first { $0.kind == .createAppStoreReviewSubmission }
        )
        let result = try await AppStoreReleaseAdapter(
            client: client, submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        ).apply(
            plan: plan, step: step, attemptID: "authoring-submission",
            artifactFingerprint: nil, context: submissionContext(auth)
        )
        #expect(result.state == .accepted)
        #expect(result.evidence["app_store_version_id"] == .string("version-1"))
        #expect(await client.writeCount() == 1)
    }

    /// An item whose version linkage was not returned must not read as absent,
    /// or the step creates a duplicate and fails with 409.
    @Test("an item whose version linkage is unreadable is never read as absent")
    func unreadableItemLinkageIsNotAbsence() async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW", linked: false)])
        let adapter = AppStoreReleaseAdapter(
            client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now }
        )
        let item = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let result = try await adapter.observe(
            plan: plan, step: item, artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
            ])
        )
        #expect(result.state == .unknown)
        #expect(await client.writeCount() == 0)
    }

    /// The submission ID comes from the per-step seals, so an out-of-order
    /// re-seal of an earlier step cannot hide it.
    @Test("re-sealing an earlier step does not shadow the submission identity")
    func resealedEarlierStepDoesNotShadow() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "READY_FOR_REVIEW"),
            submissions: [try AppStoreFixtures.submission(state: "COMPLETE")],
            items: [try AppStoreFixtures.item(state: "APPROVED")]
        )
        let adapter = AppStoreReleaseAdapter(
            client: client, submissionAuthorization: try submissionAuth(plan: plan),
            now: { AppStoreFixtures.now }
        )
        let step = try #require(plan.steps.first { $0.kind == .monitorAppStoreReview })
        // After an out-of-order re-seal, `trustedEvidence` is the earlier step
        // while the per-step map still holds the submission.
        let context = ReleaseObservationContext(
            sealedByEarlierSteps: AppStoreFixtures.terminalEvidence.merging([
                "app_store_version_id": .string("version-1"),
            ]) { _, new in new },
            sealedPredecessors: [
                "distribute-internal-testflight": AppStoreFixtures.terminalEvidence,
                "create-app-store-version": ["app_store_version_id": .string("version-1")],
                "submit-app-store-review": [
                    "review_submission_id": .string("review-1"),
                    "review_submission_item_id": .string("item-1"),
                ],
            ]
        )
        let result = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: context
        )
        // The point is that identity resolution succeeds.
        #expect(result.message?.contains("review submission ID is missing") != true)
        #expect(result.state != .failed)
    }

    @Test("submission create, item create, and submit timeouts reconcile exact state without replay")
    func submissionTimeouts() async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })

        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        await client.setWriteFailures(create: true)
        #expect(try await adapter.apply(plan: plan, step: create, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil, context: submissionContext(auth)).state == .unknown)
        await client.setSubmissions([try AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)])
        let createAttempt = ReleaseObservationContext(attemptID: UUID().uuidString.lowercased(), attemptStartedAt: "2026-08-08T00:00:01.000Z")
        let unconfirmed = try await adapter.observe(plan: plan, step: create, artifactFingerprint: nil, context: createAttempt)
        #expect(unconfirmed.state == .unknown)
        #expect(unconfirmed.evidence["candidate_review_submission_ids"] == .array(["review-1"]))
        #expect(unconfirmed.evidence["review_submission_id"] == nil)

        await client.setVersion(try AppStoreFixtures.version(state: "READY_FOR_REVIEW"))
        let item = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        await client.setWriteFailures(item: true)
        #expect(try await adapter.apply(
            plan: plan, step: item, attemptID: UUID().uuidString.lowercased(),
            artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": .string("review-1")])
        ).state == .unknown)
        await client.setItems([try AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        let itemAttempt = ReleaseObservationContext(attemptID: UUID().uuidString.lowercased(), attemptStartedAt: "2026-08-08T00:00:02.000Z", sealedByEarlierSteps: ["review_submission_id": .string("review-1")])
        let sealedItem = try await adapter.observe(plan: plan, step: item, artifactFingerprint: nil, context: itemAttempt)
        #expect(sealedItem.state == .satisfied)

        let submit = try #require(plan.steps.first { $0.kind == .submitAppStoreReview })
        await client.setWriteFailures(submit: true)
        #expect(try await adapter.apply(
            plan: plan, step: submit, attemptID: UUID().uuidString.lowercased(),
            artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
                "review_submission_item_id": .string("item-1"),
            ])
        ).state == .unknown)
        await client.setSubmissions([try AppStoreFixtures.submission(state: "WAITING_FOR_REVIEW")])
        let submitAttempt = ReleaseObservationContext(
            attemptID: UUID().uuidString.lowercased(), attemptStartedAt: "2026-08-08T00:00:03.000Z",
            sealed: .init(predecessors: [(item.id, sealedItem.evidence)]))
        #expect(try await adapter.observe(plan: plan, step: submit, artifactFingerprint: nil, context: submitAttempt).state == .unknown)
        await client.setVersion(try AppStoreFixtures.version(state: "WAITING_FOR_REVIEW"))
        let recovered = try await adapter.observe(plan: plan, step: submit, artifactFingerprint: nil, context: submitAttempt)
        #expect(recovered.state == .satisfied)
        #expect(recovered.evidence["review_submission_origin"] == "unattributed")
        #expect(await client.writeCount() == 3)
    }

    @Test("a submission readback must identify the sealed item and an actual submission state")
    func submitReadbackRejectsUnboundItemAndDraftTimestamp() async throws {
        let plan = try AppStoreFixtures.plan()
        let grant = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: "READY_FOR_REVIEW"),
            submissions: [AppStoreFixtures.submission(state: "READY_FOR_REVIEW")], items: [AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: grant, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .submitAppStoreReview })
        let predecessors = try submissionContext(grant, sealedByEarlierSteps: [
            "review_submission_id": "review-1", "review_submission_item_id": "item-1"])
        let context = ReleaseObservationContext(attemptID: UUID().uuidString, sealed: predecessors.sealed)
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: context).state != .satisfied)
        await client.setSubmissions([try AppStoreFixtures.submission(state: "WAITING_FOR_REVIEW")])
        let wrong = try submissionContext(grant, sealedByEarlierSteps: [
            "review_submission_id": "review-1", "review_submission_item_id": "another-item"])
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil,
            context: .init(attemptID: UUID().uuidString, sealed: wrong.sealed)).state == .unknown)
        #expect(await client.writeCount() == 0)
    }

    @Test func foreignEmptySubmissionIsNotAnOwnedCreate() async throws {
        let plan = try AppStoreFixtures.plan(), grant = try submissionAuth(plan: plan)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(),
            submissions: [AppStoreFixtures.submission(id: "foreign", state: "READY_FOR_REVIEW", submittedDate: nil)], items: [])
        let step = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        let observed = try await AppStoreReleaseAdapter(client: client, submissionAuthorization: grant, now: { AppStoreFixtures.now })
            .observe(plan: plan, step: step, artifactFingerprint: nil,
                context: .init(attemptID: "original", sealed: try submissionContext(grant).sealed))
        #expect(observed.state == .unknown)
        #expect(observed.evidence["candidate_review_submission_ids"] == .array(["foreign"]))
    }

    @Test(arguments: ["READY_FOR_REVIEW", "UNRESOLVED_ISSUES"])
    func pendingSubmitWindow(_ submissionState: String) async throws {
        let plan = try AppStoreFixtures.plan(), grant = try submissionAuth(plan: plan)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: "READY_FOR_REVIEW"),
            submissions: [AppStoreFixtures.submission(state: submissionState, submittedDate: nil)],
            items: [AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: grant, now: clock.now)
        let step = try #require(plan.steps.first { $0.kind == .submitAppStoreReview })
        let predecessors = try submissionContext(grant, sealedByEarlierSteps: [
            "review_submission_id": "review-1", "review_submission_item_id": "item-1"])
        let before = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: predecessors)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let attempt = ReleaseObservationContext(attemptID: UUID().uuidString, attemptStartedAt: formatter.string(from: clock.now()),
            attemptEvidence: ["_ops_initial_observation": .object(before.evidence)], sealed: predecessors.sealed)
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: attempt).state == .waiting)
        clock.advance(61)
        let observed = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: attempt)
        #expect(observed.recoveryProof?.attemptID == attempt.attemptID)
        #expect(await client.writeCount() == 0)
    }

    @Test("storefront metadata drift after authorization blocks submit with zero PATCH writes")
    func storefrontDrift() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "READY_FOR_REVIEW"),
            submissions: [AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)],
            items: [AppStoreFixtures.item(state: "READY_FOR_REVIEW")]
        )
        let auth = try submissionAuth(plan: plan)
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        await client.setLocalization(try AppStoreFixtures.changedLocalization())
        let step = try #require(plan.steps.first { $0.kind == .submitAppStoreReview })
        let result = try await adapter.apply(
            plan: plan, step: step, attemptID: UUID().uuidString.lowercased(),
            artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: [
                "review_submission_id": .string("review-1"),
                "review_submission_item_id": .string("item-1"),
            ])
        )
        // Storefront drift invalidates the grant; re-authorizing is a local
        // repair, so this stays recoverable and sends no PATCH.
        #expect(result.state == .abortedBeforeWrite)
        #expect(await client.writeCount() == 0)
    }

    @Test("production submission authorization requires sealed TestFlight evidence and at most 24 hours")
    func submissionAuthorizationLifetimeAndTestFlightBinding() throws {
        let plan = try AppStoreFixtures.plan()
        let tooLong = try submissionAuth(
            plan: plan, expiresAt: "2026-08-09T00:00:01Z"
        )
        #expect(throws: ReleasePlanValidationError.self) {
            try tooLong.validate(plan: plan, now: AppStoreFixtures.now)
        }

        let mismatched = TestFlightTerminalEvidence(
            sourceStepID: "distribute-internal-testflight",
            buildUploadID: "upload-1", buildID: "build-1",
            sealedEvidenceHash: String(repeating: "f", count: 64)
        )
        let mismatchedAuth = try submissionAuth(plan: plan, terminal: mismatched)
        let expected = try AppStoreFixtures.terminalReference()
        let rebound = AppStoreSubmissionAuthorization(
            authorizationID: mismatchedAuth.authorizationID,
            planHash: mismatchedAuth.planHash,
            snapshot: mismatchedAuth.snapshot,
            releasePolicyHash: mismatchedAuth.releasePolicyHash,
            acknowledgedManualGates: mismatchedAuth.acknowledgedManualGates,
            baselineReviewSubmissionIDs: mismatchedAuth.baselineReviewSubmissionIDs,
            firstProductionSubmissionAcknowledged: true,
            testFlightTerminalEvidence: expected,
            authorizedAt: mismatchedAuth.authorizedAt,
            expiresAt: mismatchedAuth.expiresAt
        )
        #expect(throws: ReleasePlanValidationError.self) {
            try rebound.validate(plan: plan, now: AppStoreFixtures.now)
        }
    }

    @Test("readiness fails closed without sealed TestFlight terminal evidence")
    func readinessRequiresTestFlightTerminalEvidence() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let context = ReleaseObservationContext(sealedByEarlierSteps: [
            "build_upload_id": .string("upload-1"),
            "remote_build_id": .string("build-1"),
        ])
        let result = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: context
        )
        #expect(result.state == .unknown)
        #expect(result.evidence["readiness_blockers"] == .array([
            .string("testflight_terminal_evidence_missing_or_mismatched")
        ]))
    }

    @Test("sealed readiness evidence remains byte-stable as App Store state advances")
    func sealedReadinessSurvivesForwardState() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let initial = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: prior
        )
        #expect(initial.state == .satisfied)
        await client.setVersion(try AppStoreFixtures.version(state: "WAITING_FOR_REVIEW"))
        let replay = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil,
            context: .init(
                ownSealed: initial.evidence,
                sealedPredecessors: [
                    "distribute-internal-testflight": AppStoreFixtures.terminalEvidence
                ]
            )
        )
        #expect(replay.state == .satisfied)
        #expect(replay.evidence == initial.evidence)
    }

    @Test("a malformed required Beta Review gate never falls back to internal distribution")
    func betaReviewGateDoesNotFallback() async throws {
        let plan = try AppStoreFixtures.plan(externalBeta: true)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let malformedBeta: [String: JSONValue] = [
            "build_upload_id": .string("upload-1"),
            "remote_build_id": .string("build-1"),
            "beta_review_state": .string("IN_REVIEW"),
        ]
        let result = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil,
            context: .init(
                sealedByEarlierSteps: AppStoreFixtures.terminalEvidence,
                sealedPredecessors: [
                "submit-beta-review": malformedBeta,
                "distribute-internal-testflight": AppStoreFixtures.terminalEvidence,
                ]
            )
        )
        #expect(result.state == .unknown)
        #expect(result.evidence["readiness_blockers"] == .array([
            .string("testflight_terminal_evidence_missing_or_mismatched")
        ]))
    }

    @Test("sealed write steps remain satisfied after their authorizations expire")
    func sealedWritesIgnoreExpiredAuthorization() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let releaseAuth = AppStoreReleaseAuthorization(
            authorizationID: "release-auth", planHash: plan.planHash,
            appStoreVersionID: "version-1", buildUploadID: "upload-1", buildID: "build-1",
            reviewSubmissionID: "review-1",
            releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
            releaseSideEffectsAcknowledged: true,
            authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-09T00:00:00Z"
        )
        let adapter = AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: try submissionAuth(plan: plan),
            releaseAuthorization: releaseAuth,
            now: { Date(timeIntervalSince1970: AppStoreFixtures.now.timeIntervalSince1970 + 172_800) }
        )
        let sealedByKind: [ReleasePlan.StepKind: [String: JSONValue]] = [
            .createAppStoreReviewSubmission: ["review_submission_id": .string("review-1")],
            .addAppStoreReviewSubmissionItem: ["review_submission_item_id": .string("item-1")],
            .submitAppStoreReview: [
                "review_submission_id": .string("review-1"),
                "review_submission_item_id": .string("item-1"),
                "submitted_date": .string("2026-08-08T00:00:00Z"),
            ],
            .requestAppStoreRelease: ["release_request_correlation": .string("exact_release_request_id")],
        ]
        for (kind, evidence) in sealedByKind {
            let step = try #require(plan.steps.first { $0.kind == kind })
            // The step's own seal makes an expired grant irrelevant once it succeeded.
            let observation = try await adapter.observe(
                plan: plan, step: step, artifactFingerprint: nil,
                context: .init(ownSealed: evidence)
            )
            #expect(observation.state == .satisfied)
            #expect(observation.evidence == evidence)
        }
        #expect(await client.writeCount() == 0)
    }

    @Test("self-consistent forged authorization cannot bypass journal-sealed readiness")
    func forgedAuthorizationCannotWrite() async throws {
        let plan = try AppStoreFixtures.plan()
        let realAuth = try submissionAuth(plan: plan)
        let forgedTerminal = TestFlightTerminalEvidence(
            sourceStepID: "distribute-internal-testflight",
            buildUploadID: "upload-1", buildID: "build-1",
            sealedEvidenceHash: String(repeating: "f", count: 64)
        )
        let forgedAuth = try submissionAuth(plan: plan, terminal: forgedTerminal)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(
            client: client, submissionAuthorization: forgedAuth,
            now: { AppStoreFixtures.now }
        )
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        let result = try await adapter.apply(
            plan: plan, step: create, attemptID: "forged-attempt", artifactFingerprint: nil,
            context: submissionContext(realAuth)
        )
        // A forged local artifact is rejected without writing, and supplying a
        // real one is a local repair.
        #expect(result.state == .abortedBeforeWrite)
        #expect(await client.writeCount() == 0)
    }

    @Test("engine drives submission through review and release without invalidating sealed predecessors")
    func engineMultiStageProgression() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-store-engine-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store)

        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let releaseAuth = AppStoreReleaseAuthorization(
            authorizationID: "release-auth", planHash: plan.planHash,
            appStoreVersionID: "version-1", buildUploadID: "upload-1",
            buildID: "build-1", reviewSubmissionID: "review-1",
            releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
            releaseSideEffectsAcknowledged: true,
            authorizedAt: "2026-08-08T00:00:00Z",
            expiresAt: "2026-08-09T00:00:00Z"
        )
        let appStore = AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: try submissionAuth(plan: plan),
            releaseAuthorization: releaseAuth,
            now: { AppStoreFixtures.now }
        )
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(), appStore,
            ]),
            artifactVerifier: PassingArtifactVerifier()
        )

        let submitted = try await engine.resume()
        #expect(submitted.status == .waiting)
        #expect(submitted.currentStepID == "monitor-app-store-review")
        #expect(await client.writeCount() == 3)

        let expiredAdapter = AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: try submissionAuth(plan: plan),
            releaseAuthorization: releaseAuth,
            now: { Date(timeIntervalSince1970: AppStoreFixtures.now.timeIntervalSince1970 + 172_800) }
        )
        let expiredEngine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(), expiredAdapter,
            ]),
            artifactVerifier: PassingArtifactVerifier()
        )
        let afterExpiry = try await expiredEngine.reconcile()
        #expect(afterExpiry.status == .waiting)
        #expect(afterExpiry.currentStepID == "monitor-app-store-review")
        #expect(await client.writeCount() == 3)

        await client.setSubmissions([try AppStoreFixtures.submission()])
        await client.setItems([try AppStoreFixtures.item(state: "APPROVED")])
        await client.setVersion(try AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"))
        let releasedRequested = try await engine.resume()
        #expect(releasedRequested.status == .waiting)
        #expect(releasedRequested.currentStepID == "monitor-app-store-release")
        #expect(await client.writeCount() == 4)

        await client.setVersion(try AppStoreFixtures.version(state: "READY_FOR_DISTRIBUTION"))
        let completed = try await engine.reconcile()
        #expect(completed.status == .completed)
        #expect(completed.nextAction == .none)
    }

    @Test("consumed App Store flow finishes after authorization expiry")
    func consumedFlowCrossesExpiry() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-store-expiry-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store)

        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let expiresAt = "2026-08-08T00:00:01Z"
        let submission = try submissionAuth(plan: plan, expiresAt: expiresAt)
        let stepIDs = plan.steps.filter {
            [.createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
             .submitAppStoreReview].contains($0.kind)
        }.map(\.id)
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try store.load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: submission.authorizationID,
                action: .appStoreSubmission,
                stepIDs: stepIDs,
                confirmationText:
                    "Submit this exact App Store version through the three-write review flow?",
                authorizedAt: submission.authorizedAt,
                expiresAt: submission.expiresAt,
                binding: .init(
                    snapshot: submission.snapshot,
                    releasePolicyHash: submission.releasePolicyHash,
                    acknowledgedManualGates: submission.acknowledgedManualGates,
                    baselineReviewSubmissionIDs: submission.baselineReviewSubmissionIDs,
                    firstProductionSubmissionAcknowledged:
                        submission.firstProductionSubmissionAcknowledged,
                    testFlightTerminalEvidence: submission.testFlightTerminalEvidence
                )
            )]
        )
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: artifact, plan: plan, journalEvents: try store.load(boundTo: plan).events, now: clock.now
        )
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setAfterCreate { clock.advance(2) }
        let adapter = AppStoreReleaseAdapter(
            client: client, submissionAuthorization: submission, now: clock.now
        )
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(), adapter,
            ]),
            clock: clock,
            artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: bundle
        )

        let state = try await engine.resume()
        #expect(state.status == .waiting)
        #expect(state.currentStepID == "monitor-app-store-review")
        #expect(await client.writeCount() == 3)
        #expect(clock.now() > ISO8601DateFormatter().date(from: expiresAt)!)
    }

    @Test("a rate-limited first write does not consume an expired App Store flow grant")
    func deferredFirstWriteDoesNotConsumeFlowGrant() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-store-deferred-expiry-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store)

        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let submission = try submissionAuth(
            plan: plan,
            expiresAt: "2026-08-08T00:00:01Z"
        )
        let stepIDs = plan.steps.filter {
            [.createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
             .submitAppStoreReview].contains($0.kind)
        }.map(\.id)
        let entry = ReleaseAuthorizationArtifact.Entry(
            authorizationID: submission.authorizationID,
            action: .appStoreSubmission,
            stepIDs: stepIDs,
            confirmationText: "Submit this exact App Store review flow?",
            authorizedAt: submission.authorizedAt,
            expiresAt: submission.expiresAt,
            binding: .init(
                snapshot: submission.snapshot,
                releasePolicyHash: submission.releasePolicyHash,
                acknowledgedManualGates: submission.acknowledgedManualGates,
                baselineReviewSubmissionIDs: submission.baselineReviewSubmissionIDs,
                firstProductionSubmissionAcknowledged:
                    submission.firstProductionSubmissionAcknowledged,
                testFlightTerminalEvidence: submission.testFlightTerminalEvidence
            )
        )
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try store.load(boundTo: plan).runID,
            authorizations: [entry]
        )
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: artifact,
            plan: plan, journalEvents: try store.load(boundTo: plan).events,
            now: clock.now
        )
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setCreateError(.init(
            code: .rateLimited,
            message: "HTTP 429",
            details: ["httpStatus": .int(429), "retryAfterSeconds": .int(30)]
        ))
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(
                    client: client,
                    submissionAuthorization: submission,
                    now: clock.now
                ),
            ]),
            clock: clock,
            artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: bundle
        )

        let deferred = try await engine.resume()
        #expect(deferred.status == .waiting)
        #expect(deferred.retryAfterSeconds == 30)
        let journal = try store.load(boundTo: plan)
        #expect(!ReleaseAuthorizationBundle.flowStarted(
            entry: entry,
            bindingSHA256: try CanonicalJSON.sha256(of: entry),
            schemaVersion: artifact.schemaVersion,
            in: journal.events
        ))

        clock.advance(2)
        let create = try #require(plan.steps.first {
            $0.kind == .createAppStoreReviewSubmission
        })
        let denied = bundle.authorize(
            plan: plan,
            step: create,
            artifactFingerprint: nil,
            journalEvents: journal.events
        )
        #expect(!denied.allowed)
        #expect(denied.recoverySuggestion.contains("fresh authorization"))
    }

    @Test("consumed App Store flow reloads after process restart and expiry")
    func consumedFlowReloadsAfterExpiry() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-store-restart-expiry-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store)

        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let submission = try submissionAuth(
            plan: plan,
            expiresAt: "2026-08-08T00:00:01Z"
        )
        let stepIDs = plan.steps.filter {
            [.createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
             .submitAppStoreReview].contains($0.kind)
        }.map(\.id)
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try store.load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: submission.authorizationID,
                action: .appStoreSubmission,
                stepIDs: stepIDs,
                confirmationText: "Submit this exact App Store review flow?",
                authorizedAt: submission.authorizedAt,
                expiresAt: submission.expiresAt,
                binding: .init(
                    snapshot: submission.snapshot,
                    releasePolicyHash: submission.releasePolicyHash,
                    acknowledgedManualGates: submission.acknowledgedManualGates,
                    baselineReviewSubmissionIDs: submission.baselineReviewSubmissionIDs,
                    firstProductionSubmissionAcknowledged:
                        submission.firstProductionSubmissionAcknowledged,
                    testFlightTerminalEvidence: submission.testFlightTerminalEvidence
                )
            )]
        )
        let bundle = try ReleaseAuthorizationBundle.validated(
            artifact: artifact,
            plan: plan, journalEvents: try store.load(boundTo: plan).events,
            now: clock.now
        )
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setWriteFailures(create: true)
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(
                    client: client,
                    submissionAuthorization: submission,
                    now: clock.now
                ),
            ]),
            clock: clock,
            artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: bundle
        )

        let interrupted = try await engine.resume()
        #expect(interrupted.status == .unknown)
        #expect(interrupted.currentStepID == "create-app-store-review-submission")
        clock.advance(2)

        let authorizationURL = root.appendingPathComponent("authorization.json")
        try CanonicalJSON.data(for: artifact).write(to: authorizationURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: authorizationURL.path
        )
        let journal = try store.load(boundTo: plan)
        let entry = try #require(artifact.authorizations.first)
        #expect(ReleaseAuthorizationBundle.flowStarted(
            entry: entry,
            bindingSHA256: try CanonicalJSON.sha256(of: entry),
            schemaVersion: artifact.schemaVersion,
            in: journal.events
        ))
        let reloaded = try ReleaseAuthorizationArtifactFile.read(
            at: authorizationURL,
            plan: plan,
            journalEvents: journal.events,
            now: clock.now
        )
        let nextStep = try #require(plan.steps.first {
            $0.kind == .addAppStoreReviewSubmissionItem
        })
        #expect(reloaded.authorize(
            plan: plan,
            step: nextStep,
            artifactFingerprint: nil,
            journalEvents: journal.events
        ).allowed)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseAuthorizationArtifactFile.read(
                at: authorizationURL,
                plan: plan,
                now: clock.now
            )
        }
    }

    /// Resolving a rejected item is a real write, so a timeout leaves the
    /// attempt ambiguous rather than closed.
    @Test("a timed-out rejected-item resolve leaves the attempt unresolved and is not resent")
    func timedOutResolveIsNotReplayed() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-store-resolve-timeout-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store)

        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let submission = try submissionAuth(
            plan: plan, baseline: ["review-1"], adopt: "review-1", appStoreState: "REJECTED"
        )
        let stepIDs = plan.steps.filter {
            [.createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
             .submitAppStoreReview].contains($0.kind)
        }.map(\.id)
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try store.load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: submission.authorizationID,
                action: .appStoreSubmission,
                stepIDs: stepIDs,
                confirmationText: "Submit this exact App Store review flow?",
                authorizedAt: submission.authorizedAt,
                expiresAt: submission.expiresAt,
                binding: .init(
                    snapshot: submission.snapshot,
                    releasePolicyHash: submission.releasePolicyHash,
                    acknowledgedManualGates: submission.acknowledgedManualGates,
                    baselineReviewSubmissionIDs: submission.baselineReviewSubmissionIDs,
                    firstProductionSubmissionAcknowledged:
                        submission.firstProductionSubmissionAcknowledged,
                    testFlightTerminalEvidence: submission.testFlightTerminalEvidence
                )
            )]
        )
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "REJECTED"),
            submissions: [try AppStoreFixtures.submission(state: "UNRESOLVED_ISSUES")],
            items: [try AppStoreFixtures.item(state: "REJECTED")]
        )
        await client.setResolveError(.init(code: .transportError, message: "The request timed out."))
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(
                    client: client,
                    submissionAuthorization: submission,
                    now: clock.now
                ),
            ]),
            clock: clock,
            artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: try ReleaseAuthorizationBundle.validated(
                artifact: artifact, plan: plan, journalEvents: try store.load(boundTo: plan).events, now: clock.now
            )
        )
        let itemStep = try #require(plan.steps.first {
            $0.kind == .addAppStoreReviewSubmissionItem
        })

        let interrupted = try await engine.resume()
        #expect(interrupted.status == .unknown)
        #expect(interrupted.currentStepID == itemStep.id)
        #expect(await client.resolvedItemIDs == ["item-1"])
        let events = try store.load(boundTo: plan).events.filter { $0.stepID == itemStep.id }
        let attemptID = try #require(events.first { $0.kind == .applyStarted }?.attemptID)
        #expect(!events.contains { $0.kind == .stepWaiting && $0.attemptID == attemptID })

        // The timeout clears; the next resume reconciles instead of resolving
        // the item a second time under a fresh attempt.
        await client.setResolveError(nil)
        let resumed = try await engine.resume()
        #expect(resumed.status == .waiting)
        #expect(await client.resolvedItemIDs == ["item-1"])
        let after = try store.load(boundTo: plan).events.filter { $0.stepID == itemStep.id }
        #expect(after.filter { $0.kind == .applyStarted }.count == 1)
    }

    /// A reused attempt that fails before writing proves only that this
    /// invocation sent nothing; its earlier PATCH may have landed.
    @Test("A-4.3: a reused localization attempt that fails before writing is never closed as unsent")
    func reusedLocalizationAttemptStaysUnresolved() async throws {
        let plan = try AppStoreFixtures.authoringPlan(
            localizations: [.init(locale: "en-US", whatsNew: "Faster sync.")]
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-store-reused-attempt-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store, until: .syncAppStoreLocalizations)
        let step = try #require(plan.steps.first { $0.kind == .syncAppStoreLocalizations })

        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: try store.load(boundTo: plan).runID,
            authorizations: [.init(
                authorizationID: "localizations-auth",
                action: .syncAppStoreLocalizations,
                stepIDs: [step.id],
                confirmationText: "Write this exact store copy?",
                authorizedAt: "2026-08-08T00:00:00Z",
                expiresAt: "2026-08-09T00:00:00Z",
                binding: .init(
                    metadataSHA256: try CanonicalJSON.sha256(of: plan.appStore.localizations),
                    appStoreVersionID: AppStoreFixtures.versionID,
                    localizationLocales: ["en-US"]
                )
            )]
        )
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(client: client, now: clock.now),
            ]),
            clock: clock,
            artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: try ReleaseAuthorizationBundle.validated(
                artifact: artifact, plan: plan, journalEvents: try store.load(boundTo: plan).events, now: clock.now
            )
        )
        func stepEvents() throws -> [ReleaseJournalEvent] {
            try store.load(boundTo: plan).events.filter { $0.stepID == step.id }
        }

        // 1. The PATCH is sent and its answer lost.
        await client.setAuthoringWriteError(.init(code: .transportError, message: "The request timed out."))
        let ambiguous = try await engine.resume()
        #expect(ambiguous.status == .unknown)
        #expect(ambiguous.currentStepID == step.id)
        #expect(await client.localizationUpdates == 0)
        let attemptID = try #require(try stepEvents().first { $0.kind == .applyStarted }?.attemptID)

        // 2. Reused attempt; the observation reads fine, the apply's own read
        //    fails before any PATCH.
        await client.setAuthoringWriteError(nil)
        await client.setLocalizationReadError(
            afterReads: 1, .init(code: .transportError, message: "The request timed out.")
        )
        #expect(try await engine.resume().status == .unknown)
        #expect(!(try stepEvents()).contains { $0.kind == .stepWaiting && $0.attemptID == attemptID })

        // 3. Still the same durable attempt, never a fresh one.
        _ = try await engine.resume()
        let started = try stepEvents().filter { $0.kind == .applyStarted }
        #expect(started.count == 3)
        #expect(Set(started.compactMap(\.attemptID)) == [attemptID])
    }

    @Test("after a lost PATCH an authorized resume converges the existing locale without creating another row")
    func resumeCompletesAmbiguousLocalePatch() async throws {
        let plan = try AppStoreFixtures.authoringPlan(localizations: [.init(locale: "en-US", whatsNew: "Planned copy.")])
        let step = try #require(plan.steps.first { $0.kind == .syncAppStoreLocalizations })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store, until: step.kind)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let journal = try store.load(boundTo: plan)
        let artifact = ReleaseAuthorizationArtifact(planHash: plan.planHash, runID: journal.runID, authorizations: [
            .init(authorizationID: "locale-grant", action: .syncAppStoreLocalizations, stepIDs: [step.id],
                  confirmationText: "Apply this exact copy.", authorizedAt: "2026-08-08T00:00:00Z",
                  expiresAt: "2026-08-09T00:00:00Z",
                  binding: .init(metadataSHA256: try CanonicalJSON.sha256(of: plan.appStore.localizations),
                                 appStoreVersionID: AppStoreFixtures.versionID, localizationLocales: ["en-US"]))
        ])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([
            SealedAppStorePrerequisiteAdapter(), AppStoreReleaseAdapter(client: client, now: clock.now)
        ]), clock: clock, artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: try ReleaseAuthorizationBundle.validated(artifact: artifact, plan: plan, journalEvents: journal.events, now: clock.now))
        await client.setAuthoringWriteError(.init(code: .transportError, message: "Lost response"))
        #expect(try await engine.resume().status == .unknown)
        await client.setAuthoringWriteError(nil)
        _ = try await engine.resume()
        let events = try store.load(boundTo: plan).events.filter { $0.stepID == step.id }
        #expect(events.contains { $0.kind == .stepSucceeded })
        #expect(Set(events.filter { $0.kind == .applyStarted }.compactMap(\.attemptID)).count == 1)
        #expect(await client.localizationUpdates == 1)
    }

    @Test("after a lost PATCH a changed third-party value blocks recovery without a write")
    func resumeRejectsThirdPartyLocaleChange() async throws {
        let plan = try AppStoreFixtures.authoringPlan(localizations: [.init(locale: "en-US", whatsNew: "Planned copy.")])
        let step = try #require(plan.steps.first { $0.kind == .syncAppStoreLocalizations })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store, until: step.kind)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let journal = try store.load(boundTo: plan)
        let artifact = ReleaseAuthorizationArtifact(planHash: plan.planHash, runID: journal.runID, authorizations: [
            .init(authorizationID: "locale-grant", action: .syncAppStoreLocalizations, stepIDs: [step.id],
                  confirmationText: "Apply this exact copy.", authorizedAt: "2026-08-08T00:00:00Z",
                  expiresAt: "2026-08-09T00:00:00Z",
                  binding: .init(metadataSHA256: try CanonicalJSON.sha256(of: plan.appStore.localizations),
                                 appStoreVersionID: AppStoreFixtures.versionID, localizationLocales: ["en-US"]))
        ])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([
            SealedAppStorePrerequisiteAdapter(), AppStoreReleaseAdapter(client: client, now: clock.now)
        ]), clock: clock, artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: try ReleaseAuthorizationBundle.validated(artifact: artifact, plan: plan, journalEvents: journal.events, now: clock.now))
        await client.setAuthoringWriteError(.init(code: .transportError, message: "Lost response"))
        #expect(try await engine.resume().status == .unknown)
        await client.setAuthoringWriteError(nil)
        await client.setLocalization(try AppStoreFixtures.resource(ASCAppStoreVersionLocalizationResource.self,
            #"{"data":{"type":"appStoreVersionLocalizations","id":"loc-1","attributes":{"locale":"en-US","whatsNew":"Third party copy"}}}"#))
        #expect(try await engine.resume().status == .unknown)
        let events = try store.load(boundTo: plan).events.filter { $0.stepID == step.id }
        #expect(!events.contains { $0.kind == .stepSucceeded })
        #expect(events.filter { $0.kind == .applyStarted }.count == 1)
        #expect(await client.localizationUpdates == 0)
        #expect(await client.localizationCreates == 0)
    }

    @Test("after a lost PATCH a missing locale never triggers creation")
    func resumeDoesNotCreateMissingLocale() async throws {
        let plan = try AppStoreFixtures.authoringPlan(localizations: [.init(locale: "en-US", whatsNew: "Planned copy.")])
        let step = try #require(plan.steps.first { $0.kind == .syncAppStoreLocalizations })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store, until: step.kind)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let journal = try store.load(boundTo: plan)
        let artifact = ReleaseAuthorizationArtifact(planHash: plan.planHash, runID: journal.runID, authorizations: [
            .init(authorizationID: "locale-grant", action: .syncAppStoreLocalizations, stepIDs: [step.id],
                  confirmationText: "Apply this exact copy.", authorizedAt: "2026-08-08T00:00:00Z",
                  expiresAt: "2026-08-09T00:00:00Z",
                  binding: .init(metadataSHA256: try CanonicalJSON.sha256(of: plan.appStore.localizations),
                                 appStoreVersionID: AppStoreFixtures.versionID, localizationLocales: ["en-US"]))
        ])
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([
            SealedAppStorePrerequisiteAdapter(), AppStoreReleaseAdapter(client: client, now: clock.now)
        ]), clock: clock, artifactVerifier: PassingArtifactVerifier(),
            applyAuthorizer: try ReleaseAuthorizationBundle.validated(artifact: artifact, plan: plan, journalEvents: journal.events, now: clock.now))
        await client.setAuthoringWriteError(.init(code: .transportError, message: "Lost response"))
        #expect(try await engine.resume().status == .unknown)
        await client.setAuthoringWriteError(nil)
        await client.setLocalizationsMissing(true)
        #expect(try await engine.resume().status == .unknown)
        let events = try store.load(boundTo: plan).events.filter { $0.stepID == step.id }
        #expect(events.filter { $0.kind == .applyStarted }.count == 1)
        #expect(await client.localizationUpdates == 0)
        #expect(await client.localizationCreates == 0)
    }

    @Test("journal-sealed 201 ID wins even when another submission appears concurrently")
    func sealedSubmissionIDControlsDependentWrite() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "READY_FOR_REVIEW"),
            submissions: [
                AppStoreFixtures.submission(id: "review-1", state: "READY_FOR_REVIEW", submittedDate: nil),
                AppStoreFixtures.submission(id: "foreign", state: "READY_FOR_REVIEW", submittedDate: nil),
            ]
        )
        let auth = try submissionAuth(plan: plan)
        let adapter = AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        )
        let item = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let result = try await adapter.apply(
            plan: plan, step: item, attemptID: "attempt-item", artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": .string("review-1")])
        )
        #expect(result.state == .accepted)
        #expect(result.evidence["review_submission_id"] == .string("review-1"))
    }

    /// Developer rejection is how a submission is pulled back to fix and resubmit.
    @Test("a developer-rejected version is a resubmission start, not a dead end")
    func developerRejectedAndWhatsNew() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "DEVELOPER_REJECTED"),
            submissions: [AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)],
            items: [AppStoreFixtures.item(state: "READY_FOR_REVIEW")]
        )
        let auth = try submissionAuth(plan: plan)
        let adapter = AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        )
        let item = try #require(plan.steps.first { $0.kind == .addAppStoreReviewSubmissionItem })
        let rejected = try await adapter.observe(
            plan: plan, step: item, artifactFingerprint: nil,
            context: .init(sealedByEarlierSteps: ["review_submission_id": .string("review-1")])
        )
        #expect(rejected.state != .failed)

        await client.setVersion(try AppStoreFixtures.version())
        await client.setLocalization(try AppStoreFixtures.localizationMissingWhatsNew())
        let readiness = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let missing = try await AppStoreReleaseAdapter(client: client).observe(
            plan: plan, step: readiness, artifactFingerprint: nil, context: prior
        )
        #expect(missing.state == .unknown)
        #expect(missing.evidence["readiness_blockers"] == .array([
            .string("metadata_incomplete:en-US")
        ]))
    }

    @Test("A-4.4: only 400/404/422 fail a write; a 409 closes a first write and other 4xx stay unknown",
          arguments: [
            (422, ReleaseStepApplication.State.failed),
            (404, .failed),
            (409, .abortedBeforeWrite),
            (418, .unknown),
          ])
    func deterministicWriteFailure(status: Int, expected: ReleaseStepApplication.State) async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setCreateError(.init(
            code: .remoteStateError, message: "HTTP \(status)", details: ["httpStatus": .int(status)]
        ))
        let auth = try submissionAuth(plan: plan)
        let adapter = AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        )
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        let result = try await adapter.apply(
            plan: plan, step: create, attemptID: "attempt-create", artifactFingerprint: nil,
            context: submissionContext(auth)
        )
        #expect(result.state == expected)
        switch expected {
        case .failed: #expect(result.recoverySuggestion == nil)
        case .abortedBeforeWrite: #expect(result.recoverySuggestion == ASCWriteRejection.conflictRecovery)
        default: #expect(result.recoverySuggestion?.isEmpty == false)
        }
    }

    @Test("rate-limited App Store write is deferred with retry evidence")
    func rateLimitedWrite() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setCreateError(.init(
            code: .rateLimited,
            message: "HTTP 429",
            details: ["httpStatus": .int(429), "retryAfterSeconds": .int(23)]
        ))
        let auth = try submissionAuth(plan: plan)
        let adapter = AppStoreReleaseAdapter(
            client: client,
            submissionAuthorization: auth,
            now: { AppStoreFixtures.now }
        )
        let create = try #require(plan.steps.first {
            $0.kind == .createAppStoreReviewSubmission
        })
        let result = try await adapter.apply(
            plan: plan,
            step: create,
            attemptID: "attempt-create",
            artifactFingerprint: nil,
            context: submissionContext(auth)
        )

        #expect(result.state == .deferred)
        #expect(result.retryAfterSeconds == 23)
        #expect(result.evidence["httpStatus"] == .int(429))
        #expect(await client.writeCount() == 1)
    }

    @Test("required phased release cannot complete after its resource disappears")
    func deletedPhasedReleaseFailsClosed() async throws {
        let plan = try AppStoreFixtures.plan(phased: .requireConfigured)
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "READY_FOR_DISTRIBUTION")
        )
        let adapter = AppStoreReleaseAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .monitorAppStoreRelease })
        let result = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: prior
        )
        #expect(result.state == .unknown)
        #expect(result.evidence["phased_release_state"] == .string("UNKNOWN"))
    }

    @Test("demo credentials are an explicit manual gate and secret fields are never decoded into evidence")
    func demoCredentialGate() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(), reviewDetail: AppStoreFixtures.reviewDetail(demoRequired: true))
        let adapter = AppStoreReleaseAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(result.state == .unknown)
        #expect(result.evidence["readiness_blockers"] == .array([.string("review_demo_credentials_require_explicit_manual_gate")]))
        #expect(try CanonicalJSON.string(for: result.evidence).contains("never-decode") == false)
    }

    @Test("ReviewSubmission COMPLETE never means released before READY_FOR_DISTRIBUTION")
    func releaseCompletionAuthority() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"), submissions: [AppStoreFixtures.submission()], items: [AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        let adapter = AppStoreReleaseAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .monitorAppStoreRelease })
        let pending = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(pending.state == .waiting)
        await client.setVersion(try AppStoreFixtures.version(state: "READY_FOR_DISTRIBUTION"))
        let released = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(released.state == .satisfied)
        #expect(released.evidence["released_evidence"] == .string("exact_ready_for_distribution"))
    }

    @Test("manual release timeout is observe-only and succeeds only after exact version state advances")
    func manualReleaseTimeout() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"), submissions: [AppStoreFixtures.submission()], items: [AppStoreFixtures.item()])
        await client.setReleaseThrows(true)
        let auth = AppStoreReleaseAuthorization(
            authorizationID: "release-auth", planHash: plan.planHash,
            appStoreVersionID: "version-1", buildUploadID: "upload-1", buildID: "build-1",
            reviewSubmissionID: "review-1", releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
            releaseSideEffectsAcknowledged: true, authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-09T00:00:00Z"
        )
        let adapter = AppStoreReleaseAdapter(client: client, releaseAuthorization: auth, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .requestAppStoreRelease })
        let applied = try await adapter.apply(plan: plan, step: step, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil)
        #expect(applied.state == .unknown)
        let attempt = ReleaseObservationContext(attemptID: UUID().uuidString.lowercased(),
            attemptStartedAt: "2026-08-07T23:58:00.000Z", attemptEvidence: [
                "app_store_version_id": "version-1", "build_upload_id": "upload-1", "remote_build_id": "build-1",
                "review_submission_id": "review-1", "authorization_id": "release-auth",
                "authorization_at": "2026-08-08T00:00:00Z", "release_side_effects_acknowledged": true
            ])
        let unresolved = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: attempt)
        #expect(unresolved.state == .unknown)
        await client.setVersion(try AppStoreFixtures.version(state: "PROCESSING_FOR_DISTRIBUTION"))
        let reconciled = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: attempt)
        #expect(reconciled.state == .satisfied)
        #expect(reconciled.evidence["release_request_id"] == .null)
        #expect(reconciled.evidence["release_request_correlation"] == .string("exact_version_state_transition"))
    }

    @Test("durable manual release intent remains observable without a current authorization artifact")
    func manualReleaseAttemptUsesDurableBindingEvidence() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "PROCESSING_FOR_DISTRIBUTION"),
            submissions: [AppStoreFixtures.submission()],
            items: [AppStoreFixtures.item()]
        )
        let step = try #require(plan.steps.first { $0.kind == .requestAppStoreRelease })
        let observed = try await AppStoreReleaseAdapter(client: client).observe(
            plan: plan,
            step: step,
            artifactFingerprint: nil,
            context: .init(
                attemptID: UUID().uuidString.lowercased(),
                attemptStartedAt: "2026-08-08T00:00:01.000Z",
                attemptEvidence: [
                    "app_store_version_id": .string("version-1"),
                    "build_upload_id": .string("upload-1"),
                    "remote_build_id": .string("build-1"),
                    "review_submission_id": .string("review-1"),
                    "authorization_id": .string("expired-release-auth"),
                    "authorization_at": .string("2026-08-07T00:00:00Z"),
                    "release_side_effects_acknowledged": .bool(true),
                ]
            )
        )

        #expect(observed.state == .satisfied)
        #expect(observed.evidence["release_request_correlation"] == .string("exact_version_state_transition"))
        #expect(observed.evidence["authorization_id"] == .string("expired-release-auth"))
        #expect(await client.writeCount() == 0)
    }

    @Test("missing authorization does not hide an eligible manual release")
    func missingReleaseAuthorizationStillObservesEligibility() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"),
            submissions: [AppStoreFixtures.submission()],
            items: [AppStoreFixtures.item()]
        )
        let step = try #require(plan.steps.first { $0.kind == .requestAppStoreRelease })
        let observed = try await AppStoreReleaseAdapter(client: client).observe(
            plan: plan,
            step: step,
            artifactFingerprint: nil,
            context: .init(sealedByEarlierSteps: [
                "build_upload_id": .string("upload-1"),
                "remote_build_id": .string("build-1"),
                "review_submission_id": .string("review-1"),
            ])
        )

        #expect(observed.state == .notSatisfied)
        #expect(observed.evidence["review_submission_id"] == .string("review-1"))
        #expect(await client.writeCount() == 0)
    }
}

/// Version record authoring: every case is a boundary where the wrong
/// behaviour is silent, such as adopting a foreign record or re-pointing the
/// shipping build.
@Suite("App Store version record authoring")
struct AppStoreVersionAuthoringTests {
    @Test("pending setters reuse their exact attempt and reject changed targets or third values")
    func pendingSetterRecovery() async throws {
        let plan = try AppStoreFixtures.authoringPlan()
        for kind in [ReleasePlan.StepKind.bindAppStoreBuild, .setAppStoreReleaseSchedule, .setExportCompliance] {
            let client = try FakeAppStoreClient(version: AppStoreFixtures.version(bound: kind == .bindAppStoreBuild ? nil : "build-1", releaseType: kind == .setAppStoreReleaseSchedule ? "AFTER_APPROVAL" : "MANUAL"))
            if kind == .setExportCompliance { await client.setBuild(try AppStoreFixtures.build(usesNonExemptEncryption: true)) }
            let adapter = adapter(client)
            let operation = step(kind)
            let initial = try await adapter.observe(plan: plan, step: operation, artifactFingerprint: nil, context: sealedBuild)
            #expect(initial.state == .notSatisfied)
            let pending = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: ["attempt_id": "attempt", "_ops_initial_observation": .object(initial.evidence)], sealed: sealedBuild.sealed)
            let ready = try await adapter.observe(plan: plan, step: operation, artifactFingerprint: nil, context: pending)
            #expect(ready.recoveryProof?.attemptID == "attempt")
            let result = try await adapter.apply(plan: plan, step: operation, attemptID: "attempt", artifactFingerprint: nil, context: pending)
            #expect(result.state == .accepted)
            #expect(await client.writeCount() == 1)
            #expect(try await adapter.observe(plan: plan, step: operation, artifactFingerprint: nil, context: pending).state == .satisfied)
            if kind == .bindAppStoreBuild {
                await client.setVersion(try AppStoreFixtures.version(bound: "third-build"))
            } else if kind == .setAppStoreReleaseSchedule {
                await client.setVersion(try AppStoreFixtures.version(releaseType: "SCHEDULED"))
            } else {
                let undeclared = try AppStoreFixtures.resource(ASCBuildResource.self, #"{"data":{"type":"builds","id":"build-1","attributes":{"version":"12"}}}"#)
                await client.setBuild(undeclared)
            }
            let drift = try await adapter.observe(plan: plan, step: operation, artifactFingerprint: nil, context: pending)
            #expect(drift.recoveryProof == nil)
            let blocked = try await adapter.apply(plan: plan, step: operation, attemptID: "attempt", artifactFingerprint: nil, context: pending)
            #expect(blocked.state == .unknown)
            #expect(await client.writeCount() == 1)
        }
    }
    private func adapter(
        _ client: FakeAppStoreClient
    ) -> AppStoreReleaseAdapter {
        AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
    }

    private func step(_ kind: ReleasePlan.StepKind) -> ReleasePlan.ReleaseStep {
        .init(
            id: kind.rawValue.replacingOccurrences(of: "_", with: "-"),
            kind: kind, irreversible: false,
            advisoryPreconditions: [], advisoryPostcondition: "",
            requiredEvidence: []
        )
    }

    private var sealedBuild: ReleaseObservationContext {
        .init(
            sealedByEarlierSteps: [
                "build_upload_id": .string("upload-1"),
                "remote_build_id": .string("build-1"),
            ],
            sealedPredecessors: [
                "create-app-store-version": [
                    "app_store_version_id": .string("version-1")
                ]
            ]
        )
    }

    private func value(_ application: ReleaseStepApplication, _ key: String) -> String? {
        if case .string(let v)? = application.evidence[key] { return v }
        return nil
    }

    /// ASC rejects a second record for the same version and platform, and
    /// adopting someone else's record differs from making one.
    @Test("an existing version record is adopted, not recreated, and says so")
    func adoptsExistingVersion() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.createAppStoreVersion),
            attemptID: "a-1", artifactFingerprint: nil, context: .init()
        )
        #expect(result.state == .accepted)
        #expect(value(result, "version_record_origin") == "adopted_existing")
        #expect(await client.writes == 0)
    }

    @Test("a missing version record is created and read back")
    func createsMissingVersion() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setVersionMissing(true)
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.createAppStoreVersion),
            attemptID: "a-1", artifactFingerprint: nil, context: .init()
        )
        #expect(result.state == .accepted)
        #expect(value(result, "version_record_origin") == "created")
        #expect(await client.writes == 1)
    }

    /// Failing locally keeps the reason readable.
    @Test("a version ASC will not let us edit fails closed instead of writing")
    func uneditableVersionFailsClosed() async throws {
        for state in ["IN_REVIEW", "READY_FOR_SALE", "PENDING_DEVELOPER_RELEASE"] {
            let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: state))
            let result = try await adapter(client).apply(
                plan: try AppStoreFixtures.plan(), step: step(.createAppStoreVersion),
                attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
            #expect(result.state == .failed, "\(state) must not be written to")
            #expect(await client.writes == 0)
        }
    }

    /// Already bound to this build, so nothing is written to the record that
    /// decides what ships.
    @Test("binding a build that is already bound writes nothing")
    func bindIsIdempotent() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.bindAppStoreBuild),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .accepted)
        #expect(value(result, "bound_build_id") == "build-1")
        #expect(await client.writes == 0)
    }

    /// Re-pointing a version changes which binary ships; the confirmation was
    /// about binding this build, not replacing another.
    @Test("a version already pointing at a different build is not silently repointed")
    func bindRefusesToReplaceADifferentBuild() async throws {
        let other = try AppStoreFixtures.resource(
            ASCAppStoreVersionResource.self,
            #"{"data":{"type":"appStoreVersions","id":"version-1","attributes":{"platform":"IOS","versionString":"1.8.0","appVersionState":"PREPARE_FOR_SUBMISSION","releaseType":"MANUAL"},"relationships":{"build":{"data":{"type":"builds","id":"some-other-build"}}}}}"#
        )
        let client = try FakeAppStoreClient(version: other)
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.bindAppStoreBuild),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .failed)
        #expect(await client.writes == 0)
    }

    /// Identity comes only from the run's own sealed journal.
    @Test("binding without sealed build identity fails rather than guessing")
    func bindRequiresSealedIdentity() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.bindAppStoreBuild),
            attemptID: "a-1", artifactFingerprint: nil, context: .init()
        )
        #expect(result.state == .failed)
        #expect(await client.writes == 0)
    }

    @Test("a release type that already matches the plan writes nothing")
    func releaseScheduleIsIdempotent() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.setAppStoreReleaseSchedule),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .accepted)
        #expect(value(result, "release_type") == "MANUAL")
        #expect(await client.writes == 0)
    }

    /// App Store Connect keeps a prepared version's phased release INACTIVE
    /// until release, and this step runs before readiness.
    @Test(
        "a phased release record in any recognized state counts as configured",
        arguments: ["INACTIVE", "ACTIVE", "PAUSED", "COMPLETE"]
    )
    func recognizedPhasedStateIsConfigured(state: String) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setPhasedRelease(.some(state))
        let result = try await adapter(client).observe(
            plan: try AppStoreFixtures.authoringPlan(phased: .requireConfigured),
            step: step(.configurePhasedRelease), artifactFingerprint: nil,
            context: sealedBuild
        )
        #expect(result.state == .satisfied)
        // The category, never the live value.
        #expect(result.evidence["phased_release_state"] == .string("CONFIGURED_BY_PLAN"))
    }

    /// A definitive `notSatisfied` authorizes a write, so an unreadable record
    /// must stay unknown.
    @Test("an unreadable phased release record asks rather than guesses")
    func unreadablePhasedReleaseIsUnknown() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setPhasedReleaseError(
            .init(code: .rateLimited, message: "slow down")
        )
        let result = try await adapter(client).observe(
            plan: try AppStoreFixtures.authoringPlan(phased: .requireConfigured),
            step: step(.configurePhasedRelease), artifactFingerprint: nil,
            context: sealedBuild
        )
        #expect(result.state == .unknown)
    }

    /// The fake lands its writes, so these start from the wrong value and
    /// assert convergence.
    @Test("declaring export compliance actually writes and reads back")
    func exportComplianceWritesWhenRemoteDiffers() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setBuild(try AppStoreFixtures.build(usesNonExemptEncryption: true))
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.authoringPlan(),  // declares false
            step: step(.setExportCompliance), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .accepted)
        #expect(value(result, "uses_non_exempt_encryption") == "false")
        #expect(await client.writes == 1)
    }

    @Test("setting the release schedule actually writes and reads back")
    func releaseScheduleWritesWhenRemoteDiffers() async throws {
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(releaseType: "AFTER_APPROVAL")
        )
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.authoringPlan(),  // plan says MANUAL
            step: step(.setAppStoreReleaseSchedule), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .accepted)
        #expect(value(result, "release_type") == "MANUAL")
        #expect(await client.writes == 1)
    }

    /// PENDING_DEVELOPER_RELEASE is uneditable but is what the release step
    /// acts on, so the version-record step must not refuse it.
    @Test(
        "a version awaiting release is still this plan's business",
        arguments: ["PENDING_DEVELOPER_RELEASE", "PENDING_APPLE_RELEASE", "WAITING_FOR_REVIEW", "IN_REVIEW"]
    )
    func approvedVersionDoesNotEndThePlan(state: String) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: state))
        let result = try await adapter(client).observe(
            plan: try AppStoreFixtures.authoringPlan(),
            step: step(.createAppStoreVersion), artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .satisfied)
    }

    /// These three are where the version really has moved past the plan.
    @Test(
        "a shipped version ends the plan with a legible reason",
        arguments: ["READY_FOR_SALE", "REPLACED_WITH_NEW_VERSION", "REMOVED_FROM_SALE"]
    )
    func shippedVersionEndsThePlan(state: String) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: state))
        let result = try await adapter(client).observe(
            plan: try AppStoreFixtures.authoringPlan(),
            step: step(.createAppStoreVersion), artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .failed)
        #expect(result.recoverySuggestion?.contains("new marketing version") == true)
    }

    /// Both writes are irreversible and version-scoped, so an in-review
    /// version is refused locally with a readable reason.
    @Test(
        "version-scoped writes refuse a version App Store Connect will not edit",
        arguments: [
            ReleasePlan.StepKind.syncAppStoreLocalizations,
            .syncAppStoreReviewDetail,
            .bindAppStoreBuild,
            .setAppStoreReleaseSchedule,
        ]
    )
    func uneditableVersionRefusesEveryWrite(kind: ReleasePlan.StepKind) async throws {
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "READY_FOR_SALE")
        )
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.authoringPlan(
                localizations: [.init(locale: "en-US", whatsNew: "Stability improvements.")]
            ),
            step: step(kind),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .failed)
        #expect(result.message?.contains("cannot be edited") == true)
        #expect(await client.writes == 0)
    }

    /// Apple lets promotional text change without a new review, so the gate
    /// follows what the write carries, not which step carries it.
    @Test(
        "promotional text alone is writable in states that block release-affecting copy",
        arguments: ["WAITING_FOR_REVIEW", "IN_REVIEW", "PENDING_DEVELOPER_RELEASE", "READY_FOR_SALE"]
    )
    func promotionalTextOnlyIsWritableWhileLocked(state: String) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: state))
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.authoringPlan(
                localizations: [.init(locale: "en-US", promotionalText: "本周新增分享卡片。")]
            ),
            step: step(.syncAppStoreLocalizations),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .accepted)
    }

    /// The narrowing is scoped by content, so one review-affecting field
    /// anywhere in the plan puts the whole write back behind the full gate.
    /// Without this, "promotional text is exempt" would quietly become "any
    /// localization write that happens to include promotional text is exempt".
    @Test("promotional text mixed with review-affecting copy keeps the full gate")
    func mixedCopyKeepsTheFullGate() async throws {
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(state: "WAITING_FOR_REVIEW")
        )
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.authoringPlan(
                localizations: [
                    .init(
                        locale: "en-US",
                        description: "A training log.",
                        promotionalText: "本周新增分享卡片。"
                    )
                ]
            ),
            step: step(.syncAppStoreLocalizations),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .failed)
        #expect(result.message?.contains("cannot be edited") == true)
        #expect(await client.writes == 0)
    }

    /// The states Apple really cannot serve: this version is no longer the one
    /// on the storefront, so there is nothing to promote.
    @Test(
        "promotional text is still refused on a superseded or withdrawn version",
        arguments: ["REPLACED_WITH_NEW_VERSION", "REMOVED_FROM_SALE"]
    )
    func promotionalTextRefusedOnExhaustedVersions(state: String) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: state))
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.authoringPlan(
                localizations: [.init(locale: "en-US", promotionalText: "本周新增分享卡片。")]
            ),
            step: step(.syncAppStoreLocalizations),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .failed)
        #expect(await client.writes == 0)
    }

    /// A 503 mid-release is repairable and must not become a terminal `failed`.
    @Test("a retryable remote failure stays recoverable instead of killing the run")
    func transportFailureIsRecoverable() async throws {
        let client = try FakeAppStoreClient(
            // Differs from the plan, so the write is attempted.
            version: AppStoreFixtures.version(releaseType: "AFTER_APPROVAL")
        )
        await client.setAuthoringWriteError(
            .init(code: .transportError, message: "upstream timeout; safe to retry")
        )
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.setAppStoreReleaseSchedule),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .unknown)
        // An ambiguous write must carry its diagnosis to be actionable.
        #expect(result.message?.contains("upstream timeout; safe to retry") == true)
    }

    @Test("ASC write failures preserve structured diagnostics without reflected values", arguments: [409, 429, 503])
    func structuredFailureDiagnostics(status: Int) async throws {
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(releaseType: "AFTER_APPROVAL")
        )
        let body = Data(#"{"errors":[{"code":"STATE_ERROR.ENTITY_STATE_INVALID","detail":"PRIVATE_REFLECTED_VALUE","meta":{"associatedErrors":{"/v1/appStoreVersionLocalizations/fixture":[{"code":"ENTITY_ERROR.ATTRIBUTE.REQUIRED","source":{"pointer":"/data/attributes/description"},"detail":"PRIVATE_REFLECTED_VALUE"}]}}}]}"#.utf8)
        await client.setAuthoringWriteError(ASCClient.classify(
            .init(statusCode: status, body: body), path: "/v1/appStoreVersions/PRIVATE_RESOURCE_ID"
        ))
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.setAppStoreReleaseSchedule),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        switch status {
        case 409: #expect(result.state == .abortedBeforeWrite)
        case 429: #expect(result.state == .deferred)
        default: #expect(result.state == .unknown)
        }
        let evidence = String(decoding: try CanonicalJSON.data(for: result.evidence), as: UTF8.self)
        #expect(result.evidence["httpStatus"] == .int(status))
        #expect(evidence.contains("STATE_ERROR.ENTITY_STATE_INVALID"))
        #expect(evidence.contains("ENTITY_ERROR.ATTRIBUTE.REQUIRED"))
        #expect(evidence.contains("appStoreVersionLocalizations"))
        #expect(evidence.contains("/data/attributes/description"))
        #expect(result.message?.contains("ENTITY_ERROR.ATTRIBUTE.REQUIRED") == true)
        #expect(!evidence.contains("PRIVATE_REFLECTED_VALUE"))
        #expect(result.message?.contains("PRIVATE_REFLECTED_VALUE") != true)
        #expect(result.message?.contains("PRIVATE_RESOURCE_ID") != true)
    }

    @Test("durable diagnostics drop fields and reflected values outside the journal allowlist")
    func ambiguousDiagnosisOmitsDetails() async throws {
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(releaseType: "AFTER_APPROVAL")
        )
        await client.setAuthoringWriteError(
            .init(
                code: .transportError,
                message: "upstream timeout; safe to retry",
                details: ["ascDiagnostics": .array([
                    .object(["code": .string("ENTITY_ERROR.ATTRIBUTE.INVALID"),
                             "pointer": .string("/data/attributes/reviewNote"),
                             "detail": .string("PRIVATE_REFLECTED_VALUE")])
                ])]
            )
        )
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.setAppStoreReleaseSchedule),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .unknown)
        #expect(result.message?.contains("transport_error") == true)
        let evidence = String(decoding: try CanonicalJSON.data(for: result.evidence), as: UTF8.self)
        #expect(evidence.contains("ENTITY_ERROR.ATTRIBUTE.INVALID"))
        #expect(!evidence.contains("reviewNote"))
        #expect(!evidence.contains("PRIVATE_REFLECTED_VALUE"))
        #expect(result.message?.contains("PRIVATE_REFLECTED_VALUE") == false)
    }

    /// Rate limiting must defer with the delay App Store Connect asked for,
    /// not be reported as a rejection.
    @Test("a throttled authoring write defers instead of failing")
    func throttledAuthoringWriteDefers() async throws {
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(releaseType: "AFTER_APPROVAL")
        )
        await client.setAuthoringWriteError(
            .init(code: .rateLimited, message: "slow down", details: ["retryAfterSeconds": .int(45)])
        )
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.plan(), step: step(.setAppStoreReleaseSchedule),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .deferred)
        #expect(result.retryAfterSeconds == 45)
    }

    @Test("a recreated version with the same tuple is not an authorized target")
    func replacementVersionFailsClosed() async throws {
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(id: "version-2")
        )
        let result = try await adapter(client).apply(
            plan: try AppStoreFixtures.authoringPlan(),
            step: step(.setAppStoreReleaseSchedule), attemptID: "a-1",
            artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .failed)
        #expect(result.message?.contains("changed from sealed version-1 to resolved version-2") == true)
        #expect(await client.writes == 0)
    }
}

/// Export compliance and production review detail: a legal declaration about
/// the binary, and the reviewer login whose password must reach ASC and nowhere else.
@Suite("export compliance and production review detail")
struct AppStoreComplianceAndReviewDetailTests {
    private struct StubSecrets: ReviewSecretProviding {
        let name: String
        let password: String
        func reviewAccount(
            for locator: ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator
        ) throws -> (name: String, password: String) {
            (name: name, password: password)
        }
    }

    private func step(_ kind: ReleasePlan.StepKind) -> ReleasePlan.ReleaseStep {
        .init(
            id: kind.rawValue.replacingOccurrences(of: "_", with: "-"),
            kind: kind, irreversible: false,
            advisoryPreconditions: [], advisoryPostcondition: "",
            requiredEvidence: []
        )
    }

    private var sealedBuild: ReleaseObservationContext {
        .init(
            sealedByEarlierSteps: [
                "build_upload_id": .string("upload-1"),
                "remote_build_id": .string("build-1"),
            ],
            sealedPredecessors: [
                "create-app-store-version": [
                    "app_store_version_id": .string("version-1")
                ]
            ]
        )
    }

    /// The build already declares what the plan says, so nothing is written.
    @Test("an ambiguous review-detail write with an opaque password is not repeated or sealed")
    func ambiguousDemoPasswordIsNotRewritten() async throws {
        let plan = try AppStoreFixtures.authoringPlan(demoAccount: "demo")
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(),
            reviewDetail: AppStoreFixtures.reviewDetail(demoRequired: true, demoAccountName: "demo", notes: "Sign in with the demo account."))
        let adapter = AppStoreReleaseAdapter(client: client, reviewSecrets: StubSecrets(name: "demo", password: "local-only"), now: { AppStoreFixtures.now })
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: ["attempt_id": .string("attempt")], sealed: sealedBuild.sealed)
        let observed = try await adapter.observe(plan: plan, step: step(.syncAppStoreReviewDetail), artifactFingerprint: nil, context: context)
        #expect(observed.state == .unknown)
        #expect(try await adapter.apply(plan: plan, step: step(.syncAppStoreReviewDetail), attemptID: "attempt", artifactFingerprint: nil, context: context).state == .unknown)
        #expect(await client.reviewDetailWrites == 0)
    }

    @Test("a compliance value that already matches writes nothing")
    func complianceIsIdempotent() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let plan = try AppStoreFixtures.authoringPlan()
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: plan, step: step(.setExportCompliance),
                attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
            )
        #expect(result.state == .accepted)
        #expect(await client.writes == 0)
    }

    /// A declaration nobody made is not `false`.
    @Test("a plan carrying no declaration cannot declare anything")
    func complianceRefusesToInvent() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let plan = try AppStoreFixtures.plan()  // authoring disabled, no declaration
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: plan, step: step(.setExportCompliance),
                attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
            )
        #expect(result.state == .failed)
        #expect(await client.writes == 0)
    }

    @Test("review detail syncs and reports non-secret read-back equality")
    func reviewDetailSyncs() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try AppStoreFixtures.authoringPlan(), step: step(.syncAppStoreReviewDetail),
                attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
            )
        #expect(result.state == .accepted)
        #expect(await client.reviewDetailWrites == 1)
    }

    /// A Keychain account other than the sealed one fails closed.
    @Test("a Keychain account that disagrees with the sealed plan stops the write")
    func demoAccountMustMatchThePlan() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await AppStoreReleaseAdapter(
            client: client,
            reviewSecrets: StubSecrets(name: "someone-else", password: "irrelevant"),
            now: { AppStoreFixtures.now }
        ).apply(
            plan: try AppStoreFixtures.authoringPlan(demoAccount: "13600000000"),
            step: step(.syncAppStoreReviewDetail),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .failed)
        #expect(await client.reviewDetailWrites == 0)
    }

    /// A 2xx with a different read-back must not seal success.
    @Test("a record that does not hold what we sent is not success")
    func readBackDriftIsNotSuccess() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setDriftReviewDetailNotes(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try AppStoreFixtures.authoringPlan(), step: step(.syncAppStoreReviewDetail),
                attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
            )
        #expect(result.state == .unknown)
    }

    /// Evidence is sealed into the journal forever, so it must not hold the password.
    @Test("the demo password never appears in evidence")
    func passwordNeverEntersEvidence() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let secret = "correct-horse-battery-staple"
        let result = try await AppStoreReleaseAdapter(
            client: client,
            reviewSecrets: StubSecrets(name: "13600000000", password: secret),
            now: { AppStoreFixtures.now }
        ).apply(
            plan: try AppStoreFixtures.authoringPlan(demoAccount: "13600000000"),
            step: step(.syncAppStoreReviewDetail),
            attemptID: "a-1", artifactFingerprint: nil, context: sealedBuild
        )
        #expect(result.state == .accepted)
        let serialized = String(
            data: try CanonicalJSON.data(for: result.evidence), encoding: .utf8
        ) ?? ""
        #expect(!serialized.contains(secret))
        #expect(!(result.message ?? "").contains(secret))
    }
}

/// Store copy: the tool only transports copy the user confirmed, so these
/// cases are about never writing something nobody stated.
@Suite("App Store store copy")
struct AppStoreLocalizationTests {
    private var sealedVersion: ReleaseObservationContext {
        .init(sealedPredecessors: [
            "create-app-store-version": [
                "app_store_version_id": .string("version-1")
            ]
        ])
    }

    private func step() -> ReleasePlan.ReleaseStep {
        .init(
            id: "sync-app-store-localizations", kind: .syncAppStoreLocalizations,
            irreversible: true, advisoryPreconditions: [], advisoryPostcondition: "",
            requiredEvidence: []
        )
    }

    private func plan(
        _ localizations: [ReleasePlan.AppStoreIntent.Localization]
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
                // The plan validator requires these to agree.
                readiness: .init(
                    requiredLocales: localizations.map(\.locale).sorted(),
                    manualGates: base.appStore.readiness.manualGates
                ),
                localizations: localizations,
                metadataAuthoring: .enabled,
                reviewDetail: base.appStore.reviewDetail,
                usesNonExemptEncryption: base.appStore.usesNonExemptEncryption
            )
        ))
    }

    @Test("a 429 creating a later localization preserves the earlier accepted write")
    func laterLocalizationRateLimitStaysUnknown() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setLocalizationCreateError(.init(code: .rateLimited, message: "fixture 429",
            details: ["httpStatus": .int(429), "retryAfterSeconds": .int(23)]))
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now }).apply(
            plan: plan([.init(locale: "en-US", whatsNew: "New copy."), .init(locale: "zh-Hans", whatsNew: "更新文案。")]),
            step: step(), attemptID: "attempt-localization", artifactFingerprint: nil, context: sealedVersion)
        #expect(result.state == .unknown)
        #expect(result.evidence["accepted_write_before_failure"] == .bool(true))
        #expect(result.evidence["retryAfterSeconds"] == .int(23))
        #expect(await client.writeCount() == 1)
    }

    @Test("a version with no localization rows gets them created")
    func createsMissingLocalizationRows() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setLocalizationsMissing(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "zh-Hans", whatsNew: "优化头像上传与读取")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: sealedVersion
            )
        #expect(result.state == .accepted)
        #expect(await client.localizationCreates == 1)
        #expect(await client.localizationUpdates == 0)
    }

    @Test("an existing localization row is patched, not duplicated")
    func patchesExistingRow() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setLocalization(try AppStoreFixtures.localizationMissingWhatsNew())
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "en-US", whatsNew: "Stability improvements.")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: sealedVersion
            )
        #expect(result.state == .accepted)
        #expect(await client.localizationCreates == 0)
        #expect(await client.localizationUpdates == 1)
    }

    /// ASC took the call but the row holds something else; that is not success.
    @Test("copy that did not read back equal is not success")
    func readBackDriftIsNotSuccess() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setLocalization(try AppStoreFixtures.localizationMissingWhatsNew())
        await client.setDriftWhatsNew(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "en-US", whatsNew: "Stability improvements.")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: sealedVersion
            )
        #expect(result.state == .unknown)
    }

    @Test("partial recovery patches only fields still different")
    func partialRecoveryPatchesOnlyRemainingFields() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let release = try plan([.init(locale: "en-US", whatsNew: "New notes", supportURL: "https://example.com/new-support")])
        let initial = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: sealedVersion)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: [
            "_ops_initial_observation": .object(initial.evidence), "attempt_id": .string("attempt")
        ], sealed: sealedVersion.sealed)
        await client.setLocalization(try AppStoreFixtures.resource(ASCAppStoreVersionLocalizationResource.self,
            #"{"data":{"type":"appStoreVersionLocalizations","id":"loc-1","attributes":{"locale":"en-US","whatsNew":"New notes","supportUrl":"https://example.com/support"}}}"#))
        let observed = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: context)
        #expect(observed.recoveryProof?.attemptID == "attempt")
        #expect(try await adapter.apply(plan: release, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: context).state == .accepted)
        #expect(await client.localizationUpdateFields == ["supportURL"])
        #expect(await client.localizationCreates == 0)
    }

    @Test("missing localization during recovery never becomes a POST")
    func missingRowDuringRecoveryDoesNotCreate() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let release = try plan([.init(locale: "en-US", whatsNew: "New notes")])
        let initial = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: sealedVersion)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: [
            "_ops_initial_observation": .object(initial.evidence), "attempt_id": .string("attempt")
        ], sealed: sealedVersion.sealed)
        await client.setLocalizationsMissing(true)
        let observed = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: context)
        #expect(observed.recoveryProof == nil)
        #expect(try await adapter.apply(plan: release, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: context).state == .unknown)
        #expect(await client.localizationCreates == 0)
    }

    @Test("every stated localization field participates in observation")
    func allFieldsParticipateInObservation() async throws {
        let individualDrifts: [ReleasePlan.AppStoreIntent.Localization] = [
            .init(locale: "en-US", promotionalText: "Different promotion"),
            .init(locale: "en-US", supportURL: "https://example.com/other-support"),
            .init(locale: "en-US", marketingURL: "https://example.com/other-marketing"),
        ]
        for drift in individualDrifts {
            let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
            let result = try await AppStoreReleaseAdapter(
                client: client, now: { AppStoreFixtures.now }
            ).observe(
                plan: try plan([drift]), step: step(), artifactFingerprint: nil,
                context: sealedVersion
            )
            #expect(result.state == .notSatisfied)
        }
    }

    @Test("a promotional text write that drifts is not success")
    func promotionalTextReadBackDriftIsNotSuccess() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setDriftPromotionalText(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(
                    locale: "en-US", promotionalText: "New promotion."
                )]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: sealedVersion
            )
        #expect(result.state == .unknown)
    }

    @Test("a support URL write that drifts is not success")
    func supportURLReadBackDriftIsNotSuccess() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setDriftSupportURL(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(
                    locale: "en-US", supportURL: "https://example.com/new-support"
                )]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil,
                context: sealedVersion
            )
        #expect(result.state == .unknown)
    }

    @Test("a marketing URL write that drifts is not success")
    func marketingURLReadBackDriftIsNotSuccess() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setDriftMarketingURL(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(
                    locale: "en-US", marketingURL: "https://example.com/marketing"
                )]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil,
                context: sealedVersion
            )
        #expect(result.state == .unknown)
    }

    /// Silence in a plan means "do not touch", never "erase".
    @Test("a field the plan does not state is left alone, not cleared")
    func unstatedFieldsAreNotCleared() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "en-US", whatsNew: "Only the notes.")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: sealedVersion
            )
        #expect(result.state == .accepted)
        // The fixture's description survives the write untouched.
        #expect(await client.localization.attributes?.description == "Train smarter.")
    }
}

/// Listing copy — the subtitle every search result shows.
@Suite("App Store listing copy")
struct AppStoreListingTests {
    private func step() -> ReleasePlan.ReleaseStep {
        .init(
            id: "sync-app-store-listing", kind: .syncAppStoreListing, irreversible: true,
            advisoryPreconditions: [], advisoryPostcondition: "", requiredEvidence: []
        )
    }

    private func plan(
        _ listing: [ReleasePlan.AppStoreIntent.ListingLocalization]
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
                listing: listing,
                metadataAuthoring: .enabled,
                reviewDetail: base.appStore.reviewDetail,
                usesNonExemptEncryption: base.appStore.usesNonExemptEncryption
            )
        ))
    }

    @Test(arguments: ["WAITING_FOR_REVIEW", "ACCEPTED", "PENDING_RELEASE", "READY_FOR_REVIEW", "REPLACED_WITH_NEW_INFO"])
    func sealedListingSurvivesSubmission(_ state: String) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let plan = try plan([.init(locale: "zh-Hans", subtitle: "planned")])
        let adapter = AppStoreReleaseAdapter(client: client)
        let live = FakeAppStoreClient.ListingRow(infoID: "live", rowID: "live-row", locale: "zh-Hans", subtitle: "planned",
            infoState: "READY_FOR_DISTRIBUTION", legacyState: "READY_FOR_SALE")
        var next = FakeAppStoreClient.ListingRow(infoID: "next", rowID: "next-row", locale: "zh-Hans", subtitle: "planned")
        await client.setListingRows([live, next])
        let initial = try await adapter.observe(plan: plan, step: step(), artifactFingerprint: nil, context: .none)
        #expect(initial.state == .satisfied)
        next.infoState = state
        await client.setListingRows([live, next])
        let after = try await adapter.observe(plan: plan, step: step(), artifactFingerprint: nil,
            context: .init(sealed: .init(own: initial.evidence, predecessors: [])))
        #expect(after.state == .satisfied && after.evidence == initial.evidence)
        #expect(await client.writeCount() == 0)
    }

    @Test("a matching live listing cannot seal a different editable listing")
    func liveMatchDoesNotHideEditableDifference() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListingRows([
            .init(infoID: "live", rowID: "live-zh", locale: "zh-Hans", subtitle: "planned", infoState: "READY_FOR_DISTRIBUTION"),
            .init(infoID: "editable", rowID: "edit-zh", locale: "zh-Hans", subtitle: "old")
        ])
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(plan: try plan([.init(locale: "zh-Hans", subtitle: "planned")]),
                     step: step(), artifactFingerprint: nil, context: .init())
        #expect(result.state == .notSatisfied)
    }

    @Test("the subtitle is written and read back")
    func writesSubtitle() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "zh-Hans", subtitle: "健身记录 · 训练计划 · Apple Watch")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .accepted)
        #expect(await client.appInfoSubtitle == "健身记录 · 训练计划 · Apple Watch")
    }

    /// If every candidate app info rejects the patch, the subtitle is unchanged.
    @Test("a listing that no app info accepted is not success")
    func rejectedEverywhereIsNotSuccess() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setEditableAppInfoRejects(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "zh-Hans", subtitle: "健身记录 · 训练计划 · Apple Watch")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .unknown)
    }

    @Test("a refused subtitle write is classified like every other store write",
          arguments: [
            (422, OpsErrorCode.remoteStateError, ReleaseStepApplication.State.failed),
            (403, .authorizationError, .abortedBeforeWrite),
            (418, .remoteStateError, .unknown),
          ])
    func refusedSubtitleWriteIsClassified(status: Int, code: OpsErrorCode,
                                          expected: ReleaseStepApplication.State) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setAppInfoWriteError(.init(code: code, message: "refused", details: ["httpStatus": .int(status)]))
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "zh-Hans", subtitle: "健身记录 · 训练计划 · Apple Watch")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == expected)
    }

    @Test("multiple editable app infos never authorize or apply a listing update")
    func multipleEditableInfosFailClosed() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListingRows([
            .init(infoID: "one", rowID: "one-zh", locale: "zh-Hans", subtitle: "old"),
            .init(infoID: "two", rowID: "two-zh", locale: "zh-Hans", subtitle: "old")
        ])
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let release = try plan([.init(locale: "zh-Hans", subtitle: "planned")])
        #expect(try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init()).state == .unknown)
        #expect(try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()).state == .abortedBeforeWrite)
        let replay = ReleaseObservationContext(attemptID: "a-1", attemptEvidence: [ReleaseEvidenceKey.attemptID: "a-1"])
        #expect(try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: replay).state == .unknown)
        #expect(await client.appInfoWrites == 0)
    }

    @Test("an app info with unknown state prevents choosing an editable target")
    func unknownAppInfoStateBlocksSelection() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListingRows([
            .init(infoID: "unknown", rowID: "unknown-zh", locale: "zh-Hans", subtitle: "old", infoState: "SOMETHING_NEW"),
            .init(infoID: "editable", rowID: "edit-zh", locale: "zh-Hans", subtitle: "old")
        ])
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let release = try plan([.init(locale: "zh-Hans", subtitle: "planned")])
        #expect(try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init()).state == .unknown)
        #expect(try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()).state == .abortedBeforeWrite)
        #expect(await client.appInfoWrites == 0)
    }

    @Test("listing recovery rejects a third value")
    func listingRecoveryRejectsThirdValue() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let release = try plan([.init(locale: "zh-Hans", subtitle: "planned")])
        let initial = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init())
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: [
            "_ops_initial_observation": .object(initial.evidence), "attempt_id": .string("attempt")
        ])
        await client.setListingRows([.init(infoID: "appinfo-1", rowID: "appinfo-loc-1", locale: "zh-Hans", subtitle: "third")])
        let observed = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: context)
        #expect(observed.recoveryProof == nil)
        #expect(try await adapter.apply(plan: release, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: context).state == .unknown)
        #expect(await client.appInfoWrites == 0)
    }

    @Test("a subtitle that did not read back equal is not success")
    func readBackDriftIsNotSuccess() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setDriftSubtitle(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "zh-Hans", subtitle: "健身记录 · 训练计划 · Apple Watch")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .unknown)
    }

    /// Production shape: a live and an editable app info, each with every
    /// locale; only the editable one takes a patch.
    private func liveAndEditableRows(
        zhSubtitle: String, enSubtitle: String
    ) -> [FakeAppStoreClient.ListingRow] {
        [
            .init(infoID: "live", rowID: "live-zh", locale: "zh-Hans", subtitle: zhSubtitle, infoState: "READY_FOR_DISTRIBUTION", rejects: true),
            .init(infoID: "live", rowID: "live-en", locale: "en-US", subtitle: enSubtitle, infoState: "READY_FOR_DISTRIBUTION", rejects: true),
            .init(infoID: "editable", rowID: "edit-zh", locale: "zh-Hans", subtitle: zhSubtitle),
            .init(infoID: "editable", rowID: "edit-en", locale: "en-US", subtitle: enSubtitle),
        ]
    }

    /// Coverage is counted per locale, so a locale matching on both app infos
    /// cannot stand in for one whose every row refused.
    @Test("a locale whose rows all reject is never covered by another locale's rows")
    func rowCountNeverStandsInForLocaleCoverage() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        // zh-Hans already matches everywhere; en-US matches nowhere and its
        // editable row refuses the patch.
        var rows = liveAndEditableRows(zhSubtitle: "健身记录", enSubtitle: "stale subtitle")
        rows[3].rejects = true
        await client.setListingRows(rows)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([
                    .init(locale: "en-US", subtitle: "Track. Plan. Train."),
                    .init(locale: "zh-Hans", subtitle: "健身记录"),
                ]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .unknown)
        #expect(result.message?.contains("en-US") == true)
    }

    @Test("every planned locale written on the editable app info seals covered locales")
    func everyLocaleCoveredSeals() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListingRows(
            liveAndEditableRows(zhSubtitle: "old zh", enSubtitle: "old en")
        )
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([
                    .init(locale: "en-US", subtitle: "Track. Plan. Train."),
                    .init(locale: "zh-Hans", subtitle: "健身记录"),
                ]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .accepted)
        // Locales, not row IDs: the live app info's rows are replaced when the
        // version goes live, so row IDs would read as a remote regression.
        #expect(result.evidence["listing_locales"] == .string("en-US,zh-Hans"))
    }

    /// The owner can add the locale and resume; a terminal failure would strand the run.
    @Test("a missing locale without a planned name waits for the owner and writes nothing")
    func unnamedMissingLocaleIsUnknown() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let release = try plan([.init(locale: "ja", subtitle: "フィットネス記録")])
        let observed = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init())
        #expect(observed.state == .unknown)
        let applied = try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init())
        #expect(applied.state == .abortedBeforeWrite)
        #expect(await client.appInfoWrites == 0)
        let replay = ReleaseObservationContext(attemptID: "a-1", attemptEvidence: ["attempt_id": .string("a-1")])
        let replayed = try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: replay)
        #expect(replayed.state == .unknown)
        // The apply gate stops this replay first; the step itself must not claim nothing was sent either.
        #expect(await adapter.syncListing(plan: release, context: replay).state == .unknown)
        #expect(await client.appInfoWrites == 0)
    }

    @Test("a missing locale with a planned name is created on the editable app info and read back")
    func missingLocaleIsCreated() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListingRows(liveAndEditableRows(zhSubtitle: "健身记录", enSubtitle: "Track."))
        let release = try plan([
            .init(locale: "en-GB", name: "Sample! Gym Log", subtitle: "Strength log for Apple Watch"),
            .init(locale: "zh-Hans", subtitle: "健身记录"),
        ])
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let before = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init())
        #expect(before.state == .notSatisfied)
        #expect(before.evidence["listing_missing_locales"] == .array([.string("en-GB")]))
        let result = try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init())
        #expect(result.state == .accepted)
        let creates = await client.appInfoCreates
        #expect(creates.count == 1)
        #expect(creates.first?.appInfoID == "editable" && creates.first?.locale == "en-GB")
        #expect(creates.first?.name == "Sample! Gym Log" && creates.first?.subtitle == "Strength log for Apple Watch")
        #expect(await client.appInfoWrites == 1)
        #expect(try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init()).state == .satisfied)
    }

    @Test("a created row is read back by the ID the create returned")
    func createdRowIsBoundByID() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setCreateReturnsForeignID(true)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "en-GB", name: "Sample! Gym Log", subtitle: "Strength log")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .unknown)
    }

    @Test func successfulCreateIsBoundEvenIfALaterPatchFails() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let release = try plan([
            .init(locale: "en-GB", name: "Sample", subtitle: "New"),
            .init(locale: "zh-Hans", subtitle: "New"),
        ])
        await client.setAppInfoWriteError(.init(code: .remoteStateError, message: "Response lost"))
        let result = try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init())
        #expect(result.state == .unknown)
        #expect(result.evidence["listing_created_ids"] == ["en-GB": "appinfo-1-en-GB"])
        await client.setListingRows([
            .init(infoID: "appinfo-1", rowID: "different", locale: "en-GB", subtitle: "New", name: "Sample"),
            .init(infoID: "appinfo-1", rowID: "appinfo-loc-1", locale: "zh-Hans", subtitle: "New"),
        ])
        let context = ReleaseObservationContext(attemptID: "a-1", attemptEvidence: result.evidence)
        let check = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: context)
        #expect(check.state == .unknown && check.recoveryProof == nil)
        #expect(await client.appInfoCreates.count == 1)
    }

    /// The owner confirmed updates to rows that existed; one removed before the
    /// first write must not quietly become a create.
    @Test("a row removed between observation and the first write aborts the whole batch")
    func removedRowAbortsBeforeAnyWrite() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListingRows([
            .init(infoID: "appinfo-1", rowID: "row-gb", locale: "en-GB", subtitle: "old gb"),
            .init(infoID: "appinfo-1", rowID: "row-zh", locale: "zh-Hans", subtitle: "old zh"),
        ])
        let release = try plan([
            .init(locale: "en-GB", name: "Sample! Gym Log", subtitle: "Strength log"),
            .init(locale: "zh-Hans", subtitle: "健身记录"),
        ])
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let observed = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init())
        #expect(observed.state == .notSatisfied)
        await client.setListingRows([
            .init(infoID: "appinfo-1", rowID: "row-zh", locale: "zh-Hans", subtitle: "old zh"),
        ])
        let firstDispatch = ReleaseObservationContext(
            attemptID: "a-1", attemptEvidence: [ReleaseEvidenceKey.initialObservation: .object(observed.evidence)])
        let result = await adapter.syncListing(plan: release, context: firstDispatch)
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.message?.contains("en-GB") == true)
        #expect(await client.appInfoWrites == 0)
        #expect(await client.appInfoCreates.isEmpty)
    }

    @Test("an existing row whose locale differs only in case is patched, never created")
    func localeCaseMatchesExistingRow() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListingRows([.init(infoID: "appinfo-1", rowID: "row-gb", locale: "en-GB", subtitle: "old gb")])
        let release = try plan([.init(locale: "en-gb", name: "Sample! Gym Log", subtitle: "Strength log")])
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let observed = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init())
        #expect(observed.evidence["listing_missing_locales"] == .array([]))
        let result = try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init())
        #expect(result.state == .accepted)
        #expect(await client.appInfoCreates.isEmpty)
        #expect(await client.appInfoWrites == 1)
        #expect(try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init()).state == .satisfied)
        #expect(throws: ReleasePlanValidationError.self) {
            try self.plan([
                .init(locale: "en-GB", subtitle: "Strength log"),
                .init(locale: "en-gb", subtitle: "Strength log"),
            ])
        }
    }

    @Test("a planned name is patched with only the fields that differ")
    func nameIsPatched() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let release = try plan([.init(locale: "zh-Hans", name: "Sample! - 健身记录", subtitle: "Train smarter!")])
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let before = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init())
        #expect(before.state == .notSatisfied)
        guard case .object(let differences)? = before.evidence["setting_differences"] else {
            Issue.record("differences are recorded by field")
            return
        }
        #expect(Set(differences.keys) == ["zh-Hans.name"])
        let result = try await adapter.apply(plan: release, step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init())
        #expect(result.state == .accepted)
        #expect(await client.appInfoUpdateFields == [["name"]])
        #expect(await client.listingRows.first?.name == "Sample! - 健身记录")
    }

    @Test("a plan without a name never touches the live name")
    func absentNameIsLeftAlone() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setListingName("Live name")
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "zh-Hans", subtitle: "planned")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .accepted)
        #expect(await client.appInfoUpdateFields == [["subtitle"]])
        #expect(await client.listingName == "Live name")
    }

    @Test("a name that did not read back equal is not success", arguments: ["en-GB", "zh-Hans"])
    func nameDriftIsNotSuccess(_ locale: String) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setDriftName(true)
        let subtitle = locale == "zh-Hans" ? "Train smarter!" : "Strength log"
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: locale, name: "Sample! Gym Log", subtitle: subtitle)]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .unknown)
        #expect(await client.appInfoWrites == 1)
    }

    /// A create cannot be repeated safely: the earlier POST may have landed.
    @Test("a replay after an unresolved create stays observe-only")
    func replayAfterCreateIsObserveOnly() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let release = try plan([.init(locale: "en-GB", name: "Sample! Gym Log", subtitle: "Strength log")])
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let initial = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: .init())
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: [
            "_ops_initial_observation": .object(initial.evidence), "attempt_id": .string("attempt")
        ])
        let observed = try await adapter.observe(plan: release, step: step(), artifactFingerprint: nil, context: context)
        #expect(observed.state == .notSatisfied && observed.recoveryProof == nil)
        let replay = try await adapter.apply(plan: release, step: step(), attemptID: "attempt", artifactFingerprint: nil, context: context)
        #expect(replay.state == .unknown)
        #expect(await client.appInfoWrites == 0)
    }

    @Test("a refused create is classified like every other store write",
          arguments: [
            (422, OpsErrorCode.remoteStateError, ReleaseStepApplication.State.failed),
            (403, .authorizationError, .abortedBeforeWrite),
            (418, .remoteStateError, .unknown),
          ])
    func refusedCreateIsClassified(status: Int, code: OpsErrorCode,
                                   expected: ReleaseStepApplication.State) async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setAppInfoCreateError(.init(code: code, message: "refused", details: ["httpStatus": .int(status)]))
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try plan([.init(locale: "en-GB", name: "Sample! Gym Log", subtitle: "Strength log")]),
                step: step(), attemptID: "a-1", artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == expected)
    }
}

/// Sealed build identity across a multi-step run. The context is built the
/// way the engine builds it: identity sealed under an earlier step, and
/// `trustedEvidence` holding a later step's evidence without it.
@Suite("sealed build identity survives later steps")
struct SealedBuildIdentityTests {
    private func step(_ kind: ReleasePlan.StepKind) -> ReleasePlan.ReleaseStep {
        .init(
            id: kind.rawValue.replacingOccurrences(of: "_", with: "-"),
            kind: kind, irreversible: false,
            advisoryPreconditions: [], advisoryPostcondition: "",
            requiredEvidence: []
        )
    }

    /// Identity sealed by the TestFlight step; `trustedEvidence` is the
    /// version-record step's evidence, which names no binary.
    private var laterStepSucceeded: ReleaseObservationContext {
        .init(
            sealedByEarlierSteps: [
                "app_store_version_id": .string("version-1"),
                "marketing_version": .string("1.8.0"),
                "platform": .string("IOS"),
                "version_record_origin": .string("created"),
            ],
            sealedPredecessors: [
                "distribute-internal-testflight": AppStoreFixtures.terminalEvidence,
                "create-app-store-version": [
                    "app_store_version_id": .string("version-1")
                ],
            ]
        )
    }

    @Test("the sealing step is an earlier step of this very plan")
    func fixtureMatchesPlanShape() async throws {
        let plan = try AppStoreFixtures.authoringPlan()
        let ids = plan.steps.map(\.id)
        #expect(ids.contains("distribute-internal-testflight"))
        #expect(ids.contains("bind-app-store-build"))
        #expect(
            ids.firstIndex(of: "distribute-internal-testflight")!
                < ids.firstIndex(of: "bind-app-store-build")!
        )
    }

    @Test("binding a build reads identity sealed before the previous step")
    func bindApplyFindsEarlierSeal() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(bound: nil))
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try AppStoreFixtures.authoringPlan(), step: step(.bindAppStoreBuild),
                attemptID: "a-1", artifactFingerprint: nil, context: laterStepSucceeded
            )
        #expect(result.state == .accepted)
        #expect(result.evidence["bound_build_id"] == .string("build-1"))
    }

    @Test("an omitted build relationship cannot be treated as explicit null")
    func omittedBuildRelationshipFailsClosed() async throws {
        for relationship in ["{}", "{\"build\":{}}"] {
            let version = try AppStoreFixtures.resource(ASCAppStoreVersionResource.self,
                "{\"data\":{\"type\":\"appStoreVersions\",\"id\":\"version-1\",\"attributes\":{\"platform\":\"IOS\",\"versionString\":\"1.8.0\",\"appVersionState\":\"PREPARE_FOR_SUBMISSION\"},\"relationships\":\(relationship)}}")
            let client = try FakeAppStoreClient(version: version)
            let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            let plan = try AppStoreFixtures.authoringPlan()
            #expect(try await adapter.observe(plan: plan, step: step(.bindAppStoreBuild), artifactFingerprint: nil, context: laterStepSucceeded).state == .unknown)
            #expect(try await adapter.apply(plan: plan, step: step(.bindAppStoreBuild), attemptID: "a-1", artifactFingerprint: nil, context: laterStepSucceeded).state == .unknown)
            #expect(await client.writes == 0)
        }
    }

    @Test("observing a bound build does not report it unbound")
    func bindObserveFindsEarlierSeal() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(
                plan: try AppStoreFixtures.authoringPlan(), step: step(.bindAppStoreBuild),
                artifactFingerprint: nil, context: laterStepSucceeded
            )
        #expect(result.state == .satisfied)
        #expect(result.evidence["bound_build_id"] == .string("build-1"))
    }

    @Test("export compliance reads identity sealed before the previous step")
    func complianceFindsEarlierSeal() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .apply(
                plan: try AppStoreFixtures.authoringPlan(), step: step(.setExportCompliance),
                attemptID: "a-1", artifactFingerprint: nil, context: laterStepSucceeded
            )
        #expect(result.state == .accepted)
        #expect(result.evidence["remote_build_id"] == .string("build-1"))
    }

    /// A missing seal is a local gap, not a definitive claim about the remote.
    @Test("no seal at all is unknown, never a definitive verdict")
    func noSealIsUnknown() async throws {
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(
                plan: try AppStoreFixtures.authoringPlan(), step: step(.bindAppStoreBuild),
                artifactFingerprint: nil, context: .init()
            )
        #expect(result.state == .unknown)
    }

    /// `supportedKinds` is a promise the `observe` switch has to keep.
    @Test("every declared kind is actually observable")
    func observeCoversEverySupportedKind() async throws {
        let plan = try AppStoreFixtures.authoringPlan()
        let adapter = AppStoreReleaseAdapter(
            client: try FakeAppStoreClient(version: AppStoreFixtures.version()),
            now: { AppStoreFixtures.now }
        )
        for kind in adapter.supportedKinds {
            // Throwing means the case is handled; only reaching `default` fails.
            guard let result = try? await adapter.observe(
                plan: plan, step: step(kind), artifactFingerprint: nil,
                context: laterStepSucceeded
            ) else { continue }
            #expect(
                result.message != "Unsupported App Store step.",
                "\(kind.rawValue) is declared supported but observe does not handle it"
            )
        }
    }
}

/// Only terminally stable facts may be sealed: the engine re-observes sealed
/// steps on every reconcile, so a moving fact raises a regression alarm during
/// a normal release.
@Suite("sealed evidence stays stable as the release progresses")
struct StableEvidenceTests {
    private func step() -> ReleasePlan.ReleaseStep {
        .init(
            id: "create-app-store-version", kind: .createAppStoreVersion,
            irreversible: false, advisoryPreconditions: [],
            advisoryPostcondition: "", requiredEvidence: []
        )
    }

    @Test("creating a version record seals nothing that a later step will change")
    func versionRecordEvidenceSurvivesStateChange() async throws {
        let plan = try AppStoreFixtures.authoringPlan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(
            state: "PREPARE_FOR_SUBMISSION"
        ))
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let before = try await adapter.observe(
            plan: plan, step: step(), artifactFingerprint: nil, context: .init()
        )
        #expect(before.state == .satisfied)

        // Exactly what adding a review submission item does to the record.
        await client.setVersion(try AppStoreFixtures.version(state: "READY_FOR_REVIEW"))
        let after = try await adapter.observe(
            plan: plan, step: step(), artifactFingerprint: nil, context: .init()
        )
        #expect(after.state == .satisfied)
        #expect(after.evidence == before.evidence)
        #expect(after.evidence["app_version_state"] == nil)
    }
}

/// Every step a plan can compose must have an executor. This enumerates kinds
/// from the plan side, which a test over `supportedKinds` cannot do.
@Suite("every composable step kind has an executor")
struct ComposableKindCoverageTests {
    /// Every kind reachable from some valid draft, built by composing plan
    /// shapes rather than listing kinds by hand.
    private func composableKinds() throws -> Set<ReleasePlan.StepKind> {
        var kinds: Set<ReleasePlan.StepKind> = []
        for phased in [
            ReleasePlan.AppStoreIntent.PhasedRelease.disabled, .requireConfigured,
        ] {
            for externalBeta in [false, true] {
                let base = try AppStoreFixtures.plan(phased: phased, externalBeta: externalBeta)
                kinds.formUnion(base.steps.map(\.kind))
            }
        }
        kinds.formUnion(try AppStoreFixtures.authoringPlan().steps.map(\.kind))
        kinds.formUnion(try AppStoreFixtures.authoringPlan(phased: .requireConfigured).steps.map(\.kind))
        return kinds
    }

    @Test("the App Store adapter claims every App Store kind a plan can compose")
    func appStoreKindsAreAllClaimed() throws {
        let appStoreKinds = try composableKinds().filter { kind in
            kind.rawValue.contains("app_store") || kind == .setExportCompliance
                || kind == .configurePhasedRelease
        }
        let claimed = AppStoreReleaseAdapter(
            client: try FakeAppStoreClient(version: AppStoreFixtures.version())
        ).supportedKinds
        let orphans = appStoreKinds.subtracting(claimed).map(\.rawValue).sorted()
        #expect(orphans.isEmpty, "composable but unclaimed: \(orphans)")
    }
}

/// Grants and observations must check what a value says, not only that it exists.
@Suite("grants and read-backs mean what they say")
struct GrantMeaningTests {
    private func step(_ kind: ReleasePlan.StepKind, id: String) -> ReleasePlan.ReleaseStep {
        .init(
            id: id, kind: kind, irreversible: false, advisoryPreconditions: [],
            advisoryPostcondition: "", requiredEvidence: []
        )
    }

    private var sealedVersion: ReleaseObservationContext {
        .init(sealedPredecessors: [
            "create-app-store-version": [
                "app_store_version_id": .string("version-1")
            ]
        ])
    }

    /// App Store Connect seeds a new version's review detail from the previous
    /// one, so the demo account name, an identifier bound by `planHash`, must be
    /// compared. The password is never decoded.
    @Test("a review detail carrying someone else's demo account is not satisfied")
    func staleDemoAccountIsNotSatisfied() async throws {
        let plan = try AppStoreFixtures.authoringPlan(demoAccount: "13600000000")
        let client = try FakeAppStoreClient(
            version: AppStoreFixtures.version(),
            // Seeded from the previous release: everything matches except the
            // demo account name.
            reviewDetail: AppStoreFixtures.reviewDetail(
                demoRequired: true, demoAccountName: "18800000000",
                notes: "Sign in with the demo account."
            )
        )
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(
                plan: plan, step: step(.syncAppStoreReviewDetail, id: "sync-app-store-review-detail"),
                artifactFingerprint: nil, context: sealedVersion
            )
        #expect(result.state == .notSatisfied)
    }

    /// A dropped `subtitle` key would seal copy nobody wrote and clear the live
    /// subtitle; the outcome is asserted, not which guard fires.
    @Test("a misspelled listing key is refused rather than silently dropped")
    func misspelledListingKeyIsRefused() throws {
        let plan = try AppStoreFixtures.authoringPlan()
        var object = try #require(
            JSONSerialization.jsonObject(with: try CanonicalJSON.data(for: plan))
                as? [String: Any]
        )
        var appStore = try #require(object["appStore"] as? [String: Any])
        appStore["listing"] = [["locale": "zh-Hans", "subtitl": "健身记录"]]
        object["appStore"] = appStore
        #expect(throws: (any Error).self) {
            _ = try ReleasePlanFile.decodePlan(
                try JSONSerialization.data(withJSONObject: object)
            )
        }
    }

    @Test("unknown nested production review-detail keys are refused")
    func unknownNestedReviewDetailKeyIsRefused() throws {
        let plan = try AppStoreFixtures.authoringPlan()
        var object = try #require(
            JSONSerialization.jsonObject(with: try CanonicalJSON.data(for: plan))
                as? [String: Any]
        )
        var appStore = try #require(object["appStore"] as? [String: Any])
        var reviewDetail = try #require(appStore["reviewDetail"] as? [String: Any])
        var access = try #require(reviewDetail["access"] as? [String: Any])
        access["runtimeLogn"] = [
            "scheme": "keychain", "identifier": "com.example.appstore-review",
        ]
        reviewDetail["access"] = access
        appStore["reviewDetail"] = reviewDetail
        object["appStore"] = appStore

        #expect(throws: (any Error).self) {
            _ = try ReleasePlanFile.decodePlan(
                try JSONSerialization.data(withJSONObject: object)
            )
        }
    }

    /// The listing grant requires a sorted locale set built from the plan's array.
    @Test("unsorted listing locales are refused at plan creation")
    func unsortedListingIsRefused() throws {
        let base = try AppStoreFixtures.authoringPlan()
        #expect(throws: (any Error).self) {
            _ = try ReleasePlanFactory.create(from: .init(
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
                    listing: [
                        .init(locale: "zh-Hans", subtitle: "健身记录"),
                        .init(locale: "en-US", subtitle: "Track. Plan. Train."),
                    ],
                    metadataAuthoring: .enabled,
                    reviewDetail: base.appStore.reviewDetail,
                    usesNonExemptEncryption: base.appStore.usesNonExemptEncryption
                )
            ))
        }
    }

    @Test("a listing name round-trips through the sealed plan and an empty one is refused")
    func listingNameRoundTripsAndEmptyIsRefused() throws {
        let base = try AppStoreFixtures.authoringPlan()
        func draft(_ name: String?) -> ReleasePlanDraft {
            .init(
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
                    listing: [.init(locale: "zh-Hans", name: name, subtitle: "健身记录")],
                    metadataAuthoring: .enabled,
                    reviewDetail: base.appStore.reviewDetail,
                    usesNonExemptEncryption: base.appStore.usesNonExemptEncryption
                )
            )
        }
        let named = try ReleasePlanFactory.create(from: draft("Sample! 健身"))
        let decoded = try ReleasePlanFile.decodePlan(try CanonicalJSON.data(for: named))
        #expect(decoded.appStore.listing.first?.name == "Sample! 健身")
        #expect(decoded.planHash == named.planHash)
        // Unnamed entries keep their sealed bytes, so existing plans keep their hashes.
        let unnamed = try ReleasePlanFactory.create(from: draft(nil))
        let bytes = String(decoding: try CanonicalJSON.data(for: unnamed.appStore.listing), as: UTF8.self)
        #expect(!bytes.contains("\"name\""))
        #expect(throws: (any Error).self) { _ = try ReleasePlanFactory.create(from: draft("  ")) }
        // The draft file an agent writes keeps the name through decoding.
        let file = try ReleasePlanFile.decodeDraft(try CanonicalJSON.data(for: draft("Sample! 健身")))
        #expect(file.appStore.listing == [.init(locale: "zh-Hans", name: "Sample! 健身", subtitle: "健身记录")])
    }

    @Test("an export-compliance grant contradicting the plan is refused")
    func exportComplianceGrantMustMatchPlan() throws {
        let plan = try AppStoreFixtures.authoringPlan()  // plan declares false
        #expect(plan.appStore.usesNonExemptEncryption == false)
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash,
            authorizations: [
                .init(
                    authorizationID: "11111111-1111-1111-1111-111111111111",
                    action: .setExportCompliance,
                    stepIDs: ["set-export-compliance"],
                    confirmationText: "declare true",
                    authorizedAt: "2026-08-08T00:00:00Z",
                    expiresAt: "2026-08-08T01:00:00Z",
                    binding: .init(
                        buildUploadID: "upload-1", buildID: "build-1",
                        usesNonExemptEncryption: true
                    )
                )
            ]
        )
        #expect(throws: (any Error).self) {
            try ReleaseAuthorizationArtifactFile.validate(
                artifact, plan: plan, now: AppStoreFixtures.now
            )
        }
    }
}

extension AppStoreReleaseAdapterTests {
    @Test("App Clip identity participates in readiness without changing no-clip legacy hashes")
    func appClipReadinessBinding() async throws {
        let plan = try AppStoreFixtures.plan(), client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let legacy = try submissionAuth(plan: plan).snapshot
        #expect(try CanonicalJSON.object(from: legacy)["appClipDefaultExperienceID"] == nil)
        let before = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        await client.setVersion(try AppStoreFixtures.version(appClipID: "experience-1"))
        let after = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(before.state == .satisfied && after.state == .satisfied)
        #expect(before.evidence["readiness_snapshot_hash"] != after.evidence["readiness_snapshot_hash"])
        guard case .object(let snapshot)? = after.evidence["readiness_snapshot"] else { Issue.record("missing snapshot"); return }
        #expect(snapshot["appClipDefaultExperienceID"] == "experience-1")
    }
    @Test("a changed App Clip blocks an old sealed submission before any write", arguments: [false, true])
    func appClipSubmissionDrift(oldShape: Bool) async throws {
        let plan = try AppStoreFixtures.plan(), auth = try submissionAuth(plan: plan, appClipID: oldShape ? nil : "experience-old")
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: "READY_FOR_REVIEW", appClipID: "experience-new"),
            submissions: [AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)], items: [AppStoreFixtures.item(state: "READY_FOR_REVIEW")])
        let adapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .submitAppStoreReview })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: UUID().uuidString.lowercased(), artifactFingerprint: nil,
            context: submissionContext(auth, sealedByEarlierSteps: ["review_submission_id": "review-1", "review_submission_item_id": "item-1"]))
        #expect(result.state == .abortedBeforeWrite)
        #expect(await client.writeCount() == 0)
    }
}


extension AppStoreReleaseAdapterTests {
    @Test("readiness cannot treat an App Clip read failure as absence")
    func appClipMissingProof() async throws {
        let plan = try AppStoreFixtures.plan(), client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setClipLookupError(.init(code: .authorizationError, message: "Synthetic denied proof"))
        let adapter = AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let observation = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: prior)
        #expect(observation.state == .unknown)
        #expect(observation.evidence["error_code"] == .string("authorization_error"))
        #expect(await client.writeCount() == 0)
    }
}

private actor RecordingRefusalWire: ASCTransporting {
    struct Refused: Error {}
    private(set) var paths: [String] = []
    func send(_ request: ASCRequest) async throws -> ASCResponse {
        paths.append(request.path)
        throw Refused()
    }
}

@Suite("ASCClient as the App Store client")
struct ASCClientAppStoreConformanceTests {
    @Test("every read with an unavailable fallback reaches App Store Connect")
    func defaultedReadsAreServedByASCClient() async throws {
        let wire = RecordingRefusalWire()
        let client: any AppStoreASCClienting = ASCClient(transport: wire)
        let reads: [@Sendable () async throws -> Void] = [
            { _ = try await client.getAgeRatingDeclaration(appInfoID: "info-1") },
            { _ = try await client.listTerritoryAgeRatings(appInfoID: "info-1") },
            { _ = try await client.getAppScreenshot(id: "shot-1") },
            { _ = try await client.getAppClipDefaultExperienceID(versionID: "version-1") },
            { _ = try await client.getBuildApp(id: "build-1") },
            { _ = try await client.getBuildPreReleaseVersion(id: "build-1") },
        ]
        for (index, read) in reads.enumerated() {
            await #expect(throws: RecordingRefusalWire.Refused.self) { try await read() }
            #expect(await wire.paths.count == index + 1)
        }
    }
}
