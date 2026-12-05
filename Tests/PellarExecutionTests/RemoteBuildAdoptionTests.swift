import Foundation
import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private actor RemoteBuildWire: ASCTransporting {
    let fault: String
    var calls: [ASCRequest] = []
    init(fault: String = "") { self.fault = fault }
    func send(_ request: ASCRequest) throws -> ASCResponse {
        calls.append(request)
        #expect(request.method == "GET")
        let body: String
        switch request.path {
        case "/v1/builds/build-1":
            let state = fault == "processing" ? "PROCESSING" : "VALID"
            let audience = fault == "audience" ? "INTERNAL_ONLY" : "APP_STORE_ELIGIBLE"
            body = "{\"data\":{\"id\":\"build-1\",\"attributes\":{\"version\":\"12\",\"processingState\":\"\(state)\",\"expired\":\(fault == "expired"),\"buildAudienceType\":\"\(audience)\",\"uploadedDate\":\"2026-11-05T00:00:00Z\",\"usesNonExemptEncryption\":false}}}"
        case "/v1/builds/build-1/app":
            body = "{\"data\":{\"id\":\"\(fault == "app" ? "other-app" : "app-1")\",\"attributes\":{\"bundleId\":\"com.example.PellarSample\"}}}"
        case "/v1/builds/build-1/preReleaseVersion":
            body = "{\"data\":{\"id\":\"train\",\"attributes\":{\"version\":\"\(fault == "version" ? "9.9" : "1.8.0")\",\"platform\":\"\(fault == "platform" ? "MAC_OS" : "IOS")\"}}}"
        default: throw OpsError(code: .integrityError, message: "Unexpected request; remote selection must not discover or upload another build.")
        }
        return .init(statusCode: 200, body: Data(body.utf8))
    }
}

extension FakeAppStoreClient {
    func getBuildApp(id: String) async throws -> ASCAppResource {
        try AppStoreFixtures.resource(ASCAppResource.self, #"{"data":{"id":"app-1","attributes":{"bundleId":"com.example.PellarSample"}}}"#)
    }
    func getBuildPreReleaseVersion(id: String) async throws -> ASCPreReleaseVersionResource {
        try AppStoreFixtures.resource(ASCPreReleaseVersionResource.self, #"{"data":{"id":"train","attributes":{"version":"1.8.0","platform":"IOS"}}}"#)
    }
    func setRemoteBuild(_ value: ASCBuildResource) { build = value }
}

@Suite("Live ASC identity adoption without local upload history")
struct RemoteBuildAdoptionTests {
    static func plan() throws -> ReleasePlan {
        let base = try AppStoreFixtures.authoringPlan()
        var object = try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: base)) as! [String: Any]
        for key in ["steps", "planHash", "predecessor", "remoteBuild"] { object.removeValue(forKey: key) }
        var tf = object["testFlight"] as! [String: Any]; tf["groups"] = []; tf["betaReviewIntent"] = "none"; object["testFlight"] = tf
        var store = object["appStore"] as! [String: Any], readiness = store["readiness"] as! [String: Any]
        readiness["manualGates"] = ((readiness["manualGates"] as! [String]) + ["remote_build_provenance_accepted"]).sorted()
        store["readiness"] = readiness; object["appStore"] = store
        let draft = try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
        let reference = RemoteBuildReference(buildID: "build-1", appID: base.app.id, bundleIdentifier: base.app.bundleIdentifier,
            marketingVersion: base.release.marketingVersion, build: base.release.build, platform: "IOS", uploadedDate: "2026-11-05T00:00:00Z")
        return try ReleasePlanFactory.create(from: draft, predecessor: nil, remoteBuild: reference)
    }
    @Test("adoption re-reads exact build, owning app and version train without an upload lookup")
    func exactReadOnlyAdoption() async throws {
        let plan = try Self.plan(), wire = RemoteBuildWire(), client = ASCClient(transport: wire)
        let adapter = RemoteBuildAdoptionAdapter(client: client)
        let observed = try await adapter.observe(plan: plan, step: plan.steps[0], artifactFingerprint: nil)
        #expect(observed.state == .satisfied && observed.evidence == plan.remoteBuild?.evidence)
        #expect(await wire.calls.count == 3)
        let applied = try await adapter.apply(plan: plan, step: plan.steps[0], attemptID: "unused", artifactFingerprint: nil)
        #expect(applied.state == .unknown)
        #expect(await wire.calls.count == 3)
    }
    @Test("foreign identities and ineligible builds cannot be adopted", arguments: ["app", "version", "platform", "expired", "audience", "processing"])
    func refusesMismatches(_ fault: String) async throws {
        let plan = try Self.plan(), wire = RemoteBuildWire(fault: fault)
        let result = try await RemoteBuildAdoptionAdapter(client: ASCClient(transport: wire))
            .observe(plan: plan, step: plan.steps[0], artifactFingerprint: nil)
        #expect(result.state == .unknown)
        #expect(await wire.calls.allSatisfy { $0.method == "GET" })
    }
    @Test("manual release of a selected build reconciles accepted and ambiguous attempts without an upload ID", arguments: [true, false])
    func manualReleaseReconciliation(_ accepted: Bool) async throws {
        let plan = try Self.plan(), selected = try #require(plan.remoteBuild)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(state: "PENDING_DEVELOPER_RELEASE"),
            submissions: [AppStoreFixtures.submission()], items: [AppStoreFixtures.item()])
        await client.setRemoteBuild(try await ASCClient(transport: RemoteBuildWire()).getBuild(id: selected.buildID))
        await client.setReleaseThrows(!accepted)
        let context = ReleaseObservationContext(sealedPredecessors: ["adopt-remote-build": selected.evidence,
            "create-app-store-version": ["app_store_version_id": "version-1"],
            "submit-app-store-review": ["review_submission_id": "review-1", "review_submission_item_id": "item-1"]])
        let auth = AppStoreReleaseAuthorization(authorizationID: "release-auth", planHash: plan.planHash,
            appStoreVersionID: "version-1", buildUploadID: nil, buildID: selected.buildID, reviewSubmissionID: "review-1",
            releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore), releaseSideEffectsAcknowledged: true,
            authorizedAt: "2026-08-08T00:00:00Z", expiresAt: "2026-08-09T00:00:00Z")
        let step = try #require(plan.steps.first { $0.kind == .requestAppStoreRelease })
        let applied = try await AppStoreReleaseAdapter(client: client, releaseAuthorization: auth, now: { AppStoreFixtures.now })
            .apply(plan: plan, step: step, attemptID: "manual-release-attempt", artifactFingerprint: nil, context: context)
        #expect(applied.state == (accepted ? .accepted : .unknown))
        var evidence: [String: JSONValue] = ["app_store_version_id": "version-1", "remote_build_id": .string(selected.buildID),
            "build_upload_id": .null, "review_submission_id": "review-1", "authorization_id": "release-auth"]
        evidence.merge(applied.evidence) { _, new in new }
        if !accepted { await client.setVersion(try AppStoreFixtures.version(state: "PROCESSING_FOR_DISTRIBUTION")) }
        let observed = try await AppStoreReleaseAdapter(client: client).observe(plan: plan, step: step, artifactFingerprint: nil,
            context: .init(attemptID: "manual-release-attempt", attemptEvidence: evidence, sealed: context.sealed, lastApplicationAccepted: accepted))
        #expect(observed.state == .satisfied)
        #expect(observed.evidence["release_request_correlation"] == .string(accepted ? "exact_release_request_id" : "exact_version_state_transition"))
        #expect(await client.writeCount() == 1)
    }
    @Test("readiness and submission authorization use explicitly acknowledged remote selection, without inventing TestFlight or upload records")
    func remoteReadinessAndAuthorization() async throws {
        let plan = try Self.plan(), wire = RemoteBuildWire(), asc = ASCClient(transport: wire)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setRemoteBuild(try await asc.getBuild(id: "build-1"))
        let selected = try #require(plan.remoteBuild)
        let context = ReleaseObservationContext(sealedPredecessors: ["adopt-remote-build": selected.evidence,
            "create-app-store-version": ["app_store_version_id": "version-1"]])
        let step = try #require(plan.steps.first { $0.kind == .checkAppStoreReadiness })
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now })
            .observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(result.state == .satisfied)
        #expect(result.evidence["build_upload_id"] == .null)
        #expect(result.evidence["testflight_terminal_step_id"] == "adopt-remote-build")
        #expect(result.evidence["readiness_blockers"] == .array([]))
        let snapshot = try JSONDecoder().decode(AppStoreReadinessSnapshot.self, from: CanonicalJSON.data(for: try #require(result.evidence["readiness_snapshot"])))
        let terminal = try #require(snapshot.testFlightTerminalEvidence)
        let formatter = ISO8601DateFormatter()
        let auth = AppStoreSubmissionAuthorization(authorizationID: "remote-selection-consent", planHash: plan.planHash,
            snapshot: snapshot, releasePolicyHash: try CanonicalJSON.sha256(of: plan.appStore),
            acknowledgedManualGates: snapshot.manualGates, baselineReviewSubmissionIDs: [], firstProductionSubmissionAcknowledged: true,
            testFlightTerminalEvidence: terminal, authorizedAt: formatter.string(from: AppStoreFixtures.now),
            expiresAt: formatter.string(from: AppStoreFixtures.now.addingTimeInterval(600)))
        try auth.validate(plan: plan, now: AppStoreFixtures.now)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journalStore = ReleaseJournalStore(url: directory.appendingPathComponent("journal.jsonl"))
        _ = try journalStore.start(plan: plan, runID: UUID().uuidString.lowercased(), at: AppStoreFixtures.now)
        for priorStep in plan.steps {
            let evidence: [String: JSONValue]
            switch priorStep.kind {
            case .adoptRemoteBuild: evidence = selected.evidence
            case .createAppStoreVersion: evidence = ["app_store_version_id": "version-1", "marketing_version": .string(plan.release.marketingVersion), "platform": "IOS", "version_record_origin": "adopted_existing"]
            default: evidence = [:]
            }
            if priorStep.kind == .adoptRemoteBuild || priorStep.kind == .createAppStoreVersion {
                _ = try journalStore.append(.init(kind: .stepSucceeded, stepID: priorStep.id, evidence: evidence), boundTo: plan, at: AppStoreFixtures.now)
            } else { break }
        }
        let journal = try journalStore.load(boundTo: plan)
        let binding = try JSONDecoder().decode(ReleaseAuthorizationArtifact.Binding.self,
            from: Data(#"{"buildID":"build-1","appStoreVersionID":"version-1"}"#.utf8))
        let entry = ReleaseAuthorizationArtifact.Entry(authorizationID: "bind-selected-build", action: .bindAppStoreBuild,
            stepIDs: ["bind-app-store-build"], confirmationText: "Bind exact ASC build-1; local source and artifact provenance are unverified.",
            authorizedAt: formatter.string(from: AppStoreFixtures.now), expiresAt: formatter.string(from: AppStoreFixtures.now.addingTimeInterval(600)), binding: binding)
        let bundle = try ReleaseAuthorizationBundle.validated(artifact: .init(planHash: plan.planHash, runID: journal.runID, authorizations: [entry]),
            plan: plan, journalEvents: journal.events, now: { AppStoreFixtures.now })
        let bind = try #require(plan.steps.first { $0.kind == .bindAppStoreBuild })
        #expect(bundle.authorize(plan: plan, step: bind, artifactFingerprint: nil, journalEvents: journal.events).allowed)
        let wrong = try JSONDecoder().decode(ReleaseAuthorizationArtifact.Binding.self,
            from: Data(#"{"buildID":"other-build","appStoreVersionID":"version-1"}"#.utf8))
        #expect(throws: (any Error).self) {
            try ReleaseAuthorizationBundle.validated(artifact: .init(planHash: plan.planHash, runID: journal.runID, authorizations: [
                .init(authorizationID: "wrong-build", action: .bindAppStoreBuild, stepIDs: [bind.id], confirmationText: "Wrong selection",
                      authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt, binding: wrong)]),
                plan: plan, journalEvents: journal.events, now: { AppStoreFixtures.now })
        }
        #expect(await client.writeCount() == 0)
        let submissionAdapter = AppStoreReleaseAdapter(client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now })
        var sealed: [(stepID: String, evidence: [String: JSONValue])] = [("adopt-remote-build", selected.evidence), ("create-app-store-version", ["app_store_version_id": "version-1"])]
        sealed.append((step.id, result.evidence))
        for kind in [ReleasePlan.StepKind.createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem, .submitAppStoreReview] {
            let submissionStep = try #require(plan.steps.first { $0.kind == kind })
            let applied = try await submissionAdapter.apply(plan: plan, step: submissionStep, attemptID: UUID().uuidString,
                artifactFingerprint: nil, context: .init(sealed: .init(predecessors: sealed)))
            #expect(applied.state == .accepted, "\(kind): \(applied.message ?? "")")
            sealed.append((submissionStep.id, applied.evidence))
        }
        #expect(await client.writeCount() == 3)
    }
}
