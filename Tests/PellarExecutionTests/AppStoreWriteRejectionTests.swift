import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

extension AppStoreReleaseAdapterTests {
    @Test("A-4.4: a 403 on the review submission create closes the attempt and the repaired run submits")
    func forbiddenSubmissionCreateResumesAfterRoleFix() async throws {
        let plan = try AppStoreFixtures.plan()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-store-403-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        try seedPrerequisites(plan: plan, store: store)
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setCreateError(.init(
            code: .authorizationError, message: "forbidden", details: ["httpStatus": .int(403)]
        ))
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                SealedAppStorePrerequisiteAdapter(),
                AppStoreReleaseAdapter(
                    client: client,
                    submissionAuthorization: try submissionAuth(plan: plan),
                    now: { AppStoreFixtures.now }
                ),
            ]),
            artifactVerifier: PassingArtifactVerifier()
        )
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })

        let refused = try await engine.resume()
        #expect(refused.status == .unknown)
        #expect(refused.currentStepID == create.id)
        #expect(refused.recoverySuggestion?.contains("role") == true)
        let journal = try store.load(boundTo: plan)
        #expect(!journal.events.contains { $0.kind == .stepFailed })
        let started = try #require(journal.events.last { $0.kind == .applyStarted && $0.stepID == create.id })
        #expect(journal.events.contains {
            $0.kind == .stepWaiting && $0.attemptID == started.attemptID
        })

        await client.setCreateError(nil)
        let resumed = try await engine.resume()
        #expect(resumed.status == .waiting)
        #expect(resumed.currentStepID == "monitor-app-store-review")
        #expect(await client.writeCount() == 4)
    }

    @Test("A-1: a 403 on a store-authoring write is repairable, never step_failed")
    func forbiddenAuthoringWriteIsRepairable() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(releaseType: "AFTER_APPROVAL"))
        await client.setAuthoringWriteError(.init(
            code: .authorizationError, message: "forbidden", details: ["httpStatus": .int(403)]
        ))
        let step = authoringStep(.setAppStoreReleaseSchedule)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now }).apply(
            plan: plan, step: step, attemptID: "attempt-schedule", artifactFingerprint: nil,
            context: .init(
                sealedByEarlierSteps: ["build_upload_id": .string("upload-1"), "remote_build_id": .string("build-1")],
                sealedPredecessors: ["create-app-store-version": ["app_store_version_id": .string("version-1")]]
            )
        )
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.recoverySuggestion == ASCWriteRejection.credentialRecovery)
    }

    @Test("a 4xx without a received status, or a decode failure after 2xx, is never failed")
    func unclassifiedWriteErrorsStayUnknown() async throws {
        let plan = try AppStoreFixtures.plan()
        let auth = try submissionAuth(plan: plan)
        let create = try #require(plan.steps.first { $0.kind == .createAppStoreReviewSubmission })
        for error in [
            OpsError(code: .configurationError, message: "token could not be signed"),
            OpsError(code: .transportError, message: "undecodable", details: ["httpStatus": .int(201)]),
            OpsError(code: .remoteStateError, message: "timeout", details: ["httpStatus": .int(408)]),
        ] {
            let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
            await client.setCreateError(error)
            let result = try await AppStoreReleaseAdapter(
                client: client, submissionAuthorization: auth, now: { AppStoreFixtures.now }
            ).apply(
                plan: plan, step: create, attemptID: "attempt-create", artifactFingerprint: nil,
                context: .init(sealed: .init(predecessors: [
                    ("create-app-store-version", ["app_store_version_id": .string("version-1")]),
                    ("check-app-store-readiness", [
                        "readiness_snapshot_hash": .string(try auth.snapshot.canonicalHash()),
                        "app_store_version_id": .string("version-1"),
                        "build_upload_id": .string("upload-1"),
                        "remote_build_id": .string("build-1"),
                        "testflight_terminal_step_id": .string(auth.testFlightTerminalEvidence.sourceStepID),
                        "testflight_terminal_evidence_hash": .string(auth.testFlightTerminalEvidence.sealedEvidenceHash),
                        "readiness_blockers": .array([]),
                    ]),
                ]))
            )
            #expect(result.state == .unknown, "\(error.message)")
            #expect(result.recoverySuggestion?.isEmpty == false)
        }
    }

    @Test("a created version whose read-back 404s stays unknown and keeps its ID")
    func createdVersionReadBackLagIsUnknown() async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version())
        await client.setVersionMissing(true)
        await client.setGetVersionError(.init(
            code: .remoteStateError, message: "not found", details: ["httpStatus": .int(404)]
        ))
        let step = authoringStep(.createAppStoreVersion)
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now }).apply(
            plan: plan, step: step, attemptID: "attempt-version", artifactFingerprint: nil, context: .init()
        )
        #expect(result.state == .unknown)
        #expect(result.evidence["app_store_version_id"] == .string("version-1"))
        #expect(result.recoverySuggestion?.contains("version-1") == true)
        #expect(await client.writeCount() == 1)
    }

    @Test("A-4.4: every 409 on a first authoring write stays repairable, and Apple's code chooses the repair",
          arguments: [
            (["ENTITY_ERROR.ATTRIBUTE.INVALID.INVALID_TEXT.TOO_SHORT"], ASCWriteRejection.attributeRecovery),
            (["ENTITY_ERROR.ATTRIBUTE.REQUIRED", "ENTITY_ERROR.ATTRIBUTE.TYPE"], ASCWriteRejection.attributeRecovery),
            (["ENTITY_ERROR.RELATIONSHIP.INVALID"], ASCWriteRejection.relationshipRecovery),
            (["ENTITY_ERROR.ATTRIBUTE.INVALID", "ENTITY_ERROR.RELATIONSHIP.INVALID"], ASCWriteRejection.relationshipRecovery),
            (["STATE_ERROR.ENTITY_STATE_INVALID"], ASCWriteRejection.conflictRecovery),
            ([], ASCWriteRejection.conflictRecovery),
          ])
    func conflictClassifiedByAppleCode(codes: [String], recovery: String) async throws {
        let plan = try AppStoreFixtures.plan()
        let client = try FakeAppStoreClient(version: AppStoreFixtures.version(releaseType: "AFTER_APPROVAL"))
        await client.setAuthoringWriteError(ASCRefusalFixtures.classified(409, codes: codes))
        let result = try await AppStoreReleaseAdapter(client: client, now: { AppStoreFixtures.now }).apply(
            plan: plan, step: authoringStep(.setAppStoreReleaseSchedule), attemptID: "attempt-schedule", artifactFingerprint: nil,
            context: .init(
                sealedByEarlierSteps: ["build_upload_id": .string("upload-1"), "remote_build_id": .string("build-1")],
                sealedPredecessors: ["create-app-store-version": ["app_store_version_id": .string("version-1")]]
            )
        )
        #expect(result.state == .abortedBeforeWrite)
        #expect(result.recoverySuggestion == recovery)
        for code in codes { #expect(result.message?.contains(code) == true) }
    }

    private func authoringStep(_ kind: ReleasePlan.StepKind) -> ReleasePlan.ReleaseStep {
        .init(
            id: kind.rawValue.replacingOccurrences(of: "_", with: "-"),
            kind: kind, irreversible: false,
            advisoryPreconditions: [], advisoryPostcondition: "",
            requiredEvidence: []
        )
    }
}

/// Apple's error document as App Store Connect sends it, classified by the production client.
enum ASCRefusalFixtures {
    static func classified(_ status: Int, codes: [String], path: String = "/v1/fixture") -> OpsError {
        let errors = codes.map { ["status": String(status), "code": $0, "title": "fixture", "detail": "fixture"] }
        let body = (try? JSONSerialization.data(withJSONObject: ["errors": errors])) ?? Data()
        return ASCClient.classify(.init(statusCode: status, body: body), path: path)
    }
}
