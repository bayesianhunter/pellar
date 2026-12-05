import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("official build upload adapter")
struct AppStoreBuildUploadAdapterTests {
    @Test("reserve 429 resumes on the same exact Build Upload")
    func resumeRejectedReservation() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let api = try fixtureAPI(createdState: "AWAITING_UPLOAD")
        await api.setReserveError(OpsError(code: .rateLimited, message: "rate limit", details: ["retryAfterSeconds": .int(0)]))
        let uploader = DirectBuildUploadAPIUploader(api: api, binaryTransport: FakeBuildUploadBinaryTransport(), observer: ASCClientRemoteBuildObserver(client: api))
        let adapter = AppStoreBuildUploadAdapter(client: uploader, authorization: authorization(plan: plan, fingerprint: fingerprint), artifactVerifier: PassingArtifactVerifier())
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let first = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: fingerprint)
        #expect(first.state == .unknown)
        await api.setListed([try BuildUploadFixtures.upload(id: "build-upload-created", state: "AWAITING_UPLOAD")])
        await api.setReserveError(nil)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: first.evidence)
        let observed = try await adapter.observe(plan: plan, step: step, artifactFingerprint: fingerprint, context: context)
        #expect(observed.recoveryProof?.attemptID == "attempt")
        let second = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: fingerprint, context: context)
        #expect(second.state == .accepted)
        let counts = await api.counts()
        #expect(counts.create == 1 && counts.reserve == 2 && counts.commit == 1)
        #expect(second.evidence["build_upload_id"] == "build-upload-created")
    }
    @Test("data-plane 429 honors Retry-After without exposing signed URLs")
    func binaryRateLimitClassification() throws {
        let url = try #require(URL(string: "https://example.invalid/upload?signature=secret"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "17"]))
        let error = URLSessionBuildUploadBinaryTransport.rateLimitError(response)
        #expect(error.code == .rateLimited)
        #expect(error.details?["retryAfterSeconds"] == .int(17))
        #expect(!error.localizedDescription.contains("secret"))
        let dateResponse = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"]))
        let date = try #require(ISO8601DateFormatter().date(from: "2015-10-21T07:27:40Z"))
        #expect(URLSessionBuildUploadBinaryTransport.rateLimitError(dateResponse, now: date).details?["retryAfterSeconds"] == .int(20))
        let huge = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "999999999999999999999999999999999"]))
        #expect(URLSessionBuildUploadBinaryTransport.rateLimitError(huge).details?["retryAfterSeconds"] == .int(Int.max))
    }
    @Test("reserve 429 retains the exact created parent and retry evidence")
    func reserve429RetainsParent() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let api = try fixtureAPI(createdState: "AWAITING_UPLOAD")
        await api.setReserveError(OpsError(code: .rateLimited, message: "rate limit", details: ["httpStatus": .int(429), "retryAfterSeconds": .int(17)]))
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let uploader = DirectBuildUploadAPIUploader(api: api, binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: ASCClientRemoteBuildObserver(client: api), now: { clock })
        let result = await uploader.upload(plan: plan, fingerprint: fingerprint, attemptID: "attempt")
        #expect(result.state == .unknown)
        #expect(result.evidence["build_upload_id"] == "build-upload-created")
        #expect(result.evidence["reserve_definitively_rejected"] == true)
        #expect(result.evidence["resume_after_epoch"] == .double(1_800_000_017))
        await api.setListed([try BuildUploadFixtures.upload(id: "build-upload-created", state: "AWAITING_UPLOAD")])
        var receipt = result.evidence
        receipt["authorization_id"] = "explicit-user-gate-1"
        let adapter = AppStoreBuildUploadAdapter(client: uploader, authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: PassingArtifactVerifier(), now: { clock.addingTimeInterval(5) })
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let waiting = try await adapter.observe(plan: plan, step: step, artifactFingerprint: fingerprint, context: .init(attemptID: "attempt", attemptEvidence: receipt))
        #expect(waiting.state == .waiting)
        #expect(waiting.retryAfterSeconds == 12)
        receipt["resume_after_epoch"] = .double(0)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: receipt)
        #expect(try await uploader.pendingReserve(plan: plan, fingerprint: fingerprint, context: context) == "build-upload-created")
        let ready = try await adapter.observe(plan: plan, step: step, artifactFingerprint: fingerprint, context: context)
        #expect(ready.recoveryProof?.attemptID == "attempt")
        await api.setReserveError(OpsError(code: .transportError, message: "timeout"))
        let timeout = await uploader.upload(plan: plan, fingerprint: fingerprint, attemptID: "attempt", existingBuildUploadID: "build-upload-created")
        #expect(timeout.state == .unknown)
        #expect(timeout.evidence["reserve_definitively_rejected"] == false)
        receipt.merge(timeout.evidence) { _, newer in newer }
        #expect(try await uploader.pendingReserve(plan: plan, fingerprint: fingerprint, context: .init(attemptID: "attempt", attemptEvidence: receipt)) == nil)
        #expect(await api.counts().create == 1)
    }
    private let observedAt = "2026-08-08T01:00:00Z"

    private func absent(
        confidence: ReleaseObservationConfidence = .definitive
    ) -> OfficialRemoteBuildObservation {
        .init(state: .absent, observedAt: observedAt, confidence: confidence)
    }

    private func authorization(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint
    ) -> UploadAuthorization {
        .init(
            authorizationID: "explicit-user-gate-1",
            planHash: plan.planHash,
            artifactSHA256: fingerprint.sha256
        )
    }

    private func fixtureAPI(
        createdState: String = "PROCESSING",
        listed: [PellarASC.ASCBuildUploadResource] = [],
        uploadsByID: [String: PellarASC.ASCBuildUploadResource] = [:],
        buildsByID: [String: PellarASC.ASCBuildResource] = [:],
        fileSize: Int64 = 6,
        operations: [[String: Any]] = [[
            "method": "PUT",
            "url": "https://upload.example.invalid/part?secret=must-not-persist",
            "offset": 0,
            "length": 6,
            "partNumber": 1,
            "requestHeaders": [["name": "Content-Type", "value": "application/octet-stream"]],
        ]]
    ) throws -> FakeBuildUploadAPIClient {
        let created = try BuildUploadFixtures.upload(id: "build-upload-created", state: createdState)
        let file = try BuildUploadFixtures.file(fileSize: fileSize, operations: operations)
        return FakeBuildUploadAPIClient(
            listed: listed,
            uploadsByID: uploadsByID,
            buildsByID: buildsByID,
            created: created,
            reserved: file,
            committed: file
        )
    }

    @Test("remote write is unreachable until user authorization binds plan and bytes")
    func explicitUserGate() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let fingerprint = try BuildPipelineTestSupport.fingerprint(
            plan: plan, sha256: String(repeating: "a", count: 64)
        )
        let client = FakeOfficialBuildUploader(remote: absent())
        let adapter = AppStoreBuildUploadAdapter(
            client: client,
            authorization: nil,
            artifactVerifier: PassingArtifactVerifier()
        )
        let uploadStep = try #require(plan.steps.first { $0.kind == .upload })
        let observation = try await adapter.observe(
            plan: plan, step: uploadStep, artifactFingerprint: fingerprint
        )
        #expect(observation.state == .notSatisfied)
        #expect(observation.message?.contains("eligible write") == true)
        let counts = await client.counts()
        #expect(counts.validation == 0)
        #expect(counts.upload == 0)
    }

    @Test("validated typed bytes upload once through a replaceable pending seam")
    func success() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let fingerprint = try BuildPipelineTestSupport.fingerprint(
            plan: plan, sha256: String(repeating: "a", count: 64)
        )
        let client = FakeOfficialBuildUploader(remote: absent())
        let adapter = AppStoreBuildUploadAdapter(
            client: client,
            authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: PassingArtifactVerifier()
        )
        let uploadStep = try #require(plan.steps.first { $0.kind == .upload })
        let observation = try await adapter.observe(
            plan: plan, step: uploadStep, artifactFingerprint: fingerprint
        )
        #expect(observation.state == .notSatisfied)
        let application = try await adapter.apply(
            plan: plan,
            step: uploadStep,
            attemptID: "attempt-1",
            artifactFingerprint: fingerprint
        )
        #expect(application.state == .accepted)
        #expect(application.evidence["validation_state"] == .string("validated"))
        #expect(application.evidence["official_upload_seam"] == .string("build_upload_api"))
        #expect(
            application.evidence["official_upload_seam_status"]
                == .string("live_verification_pending")
        )
        #expect(!String(describing: application.evidence).contains("production_verified"))
        let counts = await client.counts()
        #expect(counts.validation == 1)
        #expect(counts.upload == 1)
    }

    @Test("validation rejection and fingerprint mismatch never call upload")
    func validationAndMismatch() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let fingerprint = try BuildPipelineTestSupport.fingerprint(
            plan: plan, sha256: String(repeating: "a", count: 64)
        )
        let rejectedClient = FakeOfficialBuildUploader(
            validation: .init(state: .rejected, message: "invalid bundle"),
            remote: absent()
        )
        let rejectedAdapter = AppStoreBuildUploadAdapter(
            client: rejectedClient,
            authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: PassingArtifactVerifier()
        )
        let uploadStep = try #require(plan.steps.first { $0.kind == .upload })
        #expect(
            try await rejectedAdapter.apply(
                plan: plan,
                step: uploadStep,
                attemptID: "attempt-rejected",
                artifactFingerprint: fingerprint
            ).state == .failed
        )
        #expect(await rejectedClient.counts().upload == 0)

        let mismatchClient = FakeOfficialBuildUploader(remote: absent())
        let mismatchAdapter = AppStoreBuildUploadAdapter(
            client: mismatchClient,
            authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: RejectingArtifactVerifier(message: "bytes changed")
        )
        await #expect(throws: ReleasePlanValidationError.self) {
            _ = try await mismatchAdapter.apply(
                plan: plan,
                step: uploadStep,
                attemptID: "attempt-mismatch",
                artifactFingerprint: fingerprint
            )
        }
        #expect(await mismatchClient.counts().validation == 0)
        #expect(await mismatchClient.counts().upload == 0)
    }

    @Test("upload timeout or partial result reconciles remote build without duplicate write")
    func timeoutThenReconcile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-reconcile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try Data("ipa".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let client = FakeOfficialBuildUploader(
            submission: .init(
                state: .unknown,
                evidence: [
                    "command_termination_reason": .string("timed_out"),
                    "partial_bytes_sent": .bool(true),
                ]
            ),
            remote: absent()
        )
        let uploadAdapter = AppStoreBuildUploadAdapter(
            client: client,
            authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: PassingArtifactVerifier()
        )
        let adapters = try ReleaseAdapterSet([
            AlwaysSatisfiedBuildAdapter(fingerprint: fingerprint), uploadAdapter,
            AlwaysWaitingDistributionAdapter(),
        ])
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        let engine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: adapters,
            artifactVerifier: PassingArtifactVerifier()
        )
        _ = try engine.start(runID: "11111111-2222-3333-4444-555555555555")
        let ambiguous = try await engine.resume()
        #expect(ambiguous.status == .unknown)
        #expect(await client.counts().upload == 1)

        await client.setRemote(
            .init(
                state: .processing,
                buildUploadID: "build-upload-1",
                buildID: "remote-build-1",
                buildUploadState: "PROCESSING",
                processingState: "PROCESSING",
                createdDate: "2026-08-08T00:59:59Z",
                correlationStrength: .exactBuildUploadID,
                observedAt: observedAt,
                confidence: .definitive,
                retryAfterSeconds: 30
            )
        )
        let reconciled = try await engine.resume()
        #expect(reconciled.status == .waiting)
        #expect(reconciled.currentStepID == "wait-for-build-processing")
        #expect(await client.counts().upload == 1)
        #expect(
            await client.lastObservationContext().sealed
                .nearest("build_upload_id")?["build_upload_id"] == "build-upload-1"
        )

        await client.setRemote(
            .init(
                state: .valid,
                buildUploadID: "build-upload-1",
                buildID: "remote-build-1",
                buildUploadState: "COMPLETE",
                processingState: "VALID",
                createdDate: "2026-08-08T00:59:59Z",
                uploadedDate: "2026-08-08T01:03:00Z",
                correlationStrength: .exactBuildUploadID,
                observedAt: "2026-08-08T01:04:00Z",
                confidence: .definitive
            )
        )
        let afterProcessing = try await engine.resume()
        #expect(afterProcessing.status == .waiting)
        #expect(afterProcessing.currentStepID == "distribute-internal-testflight")

        await client.setRemote(
            .init(
                state: .valid,
                buildUploadID: "build-upload-1",
                buildID: "remote-build-1",
                buildUploadState: "COMPLETE",
                processingState: "VALID",
                createdDate: "2026-08-08T00:59:59Z",
                uploadedDate: "2026-08-08T01:03:00Z",
                correlationStrength: .exactBuildUploadID,
                observedAt: "2026-08-08T01:05:00Z",
                confidence: .definitive
            )
        )
        let repeated = try await engine.reconcile()
        #expect(repeated.status == .waiting)
        #expect(repeated.currentStepID == "distribute-internal-testflight")
        #expect(await client.counts().upload == 1)
    }

    @Test("processing poll distinguishes eventual success, terminal invalid, and unknown")
    func processingPoll() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let fingerprint = try BuildPipelineTestSupport.fingerprint(
            plan: plan, sha256: String(repeating: "a", count: 64)
        )
        let client = FakeOfficialBuildUploader(
            remote: .init(
                state: .processing,
                buildID: "build-1",
                processingState: "PROCESSING",
                observedAt: observedAt,
                confidence: .definitive,
                retryAfterSeconds: 30
            )
        )
        let adapter = AppStoreBuildUploadAdapter(
            client: client,
            authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: PassingArtifactVerifier()
        )
        let waitStep = try #require(plan.steps.first { $0.kind == .waitForBuildProcessing })
        #expect(
            try await adapter.observe(
                plan: plan, step: waitStep, artifactFingerprint: fingerprint
            ).state == .waiting
        )
        await client.setRemote(
            .init(
                state: .valid,
                buildID: "build-1",
                processingState: "VALID",
                observedAt: observedAt,
                confidence: .definitive
            )
        )
        #expect(
            try await adapter.observe(
                plan: plan, step: waitStep, artifactFingerprint: fingerprint
            ).state == .satisfied
        )
        await client.setRemote(
            .init(
                state: .invalid,
                buildID: "build-1",
                processingState: "INVALID",
                observedAt: observedAt,
                confidence: .definitive
            )
        )
        #expect(
            try await adapter.observe(
                plan: plan, step: waitStep, artifactFingerprint: fingerprint
            ).state == .failed
        )
        await client.setRemote(
            .init(
                state: .unknown,
                buildID: "build-1",
                processingState: "NEW_APPLE_STATE",
                observedAt: observedAt,
                confidence: .unknown
            )
        )
        #expect(
            try await adapter.observe(
                plan: plan, step: waitStep, artifactFingerprint: fingerprint
            ).state == .unknown
        )
    }

    @Test("official CLI command uses absolute xcrun and persists no credentials")
    func officialCLICommandBoundary() throws {
        struct Observer: ASCRemoteBuildObserving {
            func observe(
                plan: ReleasePlan,
                context: ReleaseObservationContext,
                authorizedAdoptionBuildUploadID: String?
            ) async throws -> OfficialRemoteBuildObservation {
                .init(
                    state: .absent,
                    observedAt: "2026-08-08T00:00:00Z",
                    confidence: .definitive
                )
            }
        }
        let uploader = XcrunAltoolBuildUploader(
            runner: ScriptedCommandRunner([]),
            observer: Observer(),
            issuerID: "issuer-id",
            keyID: "key-id",
            workingDirectory: FileManager.default.temporaryDirectory.standardized.path,
            environment: [:]
        )
        let command = try uploader.command(action: "--upload-app", path: "/tmp/PellarSample.ipa")
        #expect(command.executable == .absolutePath("/usr/bin/xcrun"))
        #expect(!String(describing: command.safeEvidence).contains("issuer-id"))
        #expect(!String(describing: command.safeEvidence).contains("key-id"))
        #expect(command.safeEvidence["command_argv"] == nil)
    }

    @Test("altool spawn/configuration failure remains unknown and runtime verification pending")
    func officialCLIRuntimePending() async throws {
        struct Observer: ASCRemoteBuildObserving {
            func observe(
                plan: ReleasePlan,
                context: ReleaseObservationContext,
                authorizedAdoptionBuildUploadID: String?
            ) async throws -> OfficialRemoteBuildObservation {
                .init(
                    state: .absent,
                    observedAt: "2026-08-08T00:00:00Z",
                    confidence: .definitive
                )
            }
        }
        let runner = ScriptedCommandRunner([
            .init(
                standardError: "Defaults.properties could not be opened",
                durationMilliseconds: 1,
                terminationReason: .spawnFailed
            )
        ])
        let uploader = XcrunAltoolBuildUploader(
            runner: runner,
            observer: Observer(),
            issuerID: "issuer-id",
            keyID: "key-id",
            workingDirectory: FileManager.default.temporaryDirectory.standardized.path,
            environment: [:]
        )
        let plan = try BuildPipelineTestSupport.plan()
        let fingerprint = try BuildPipelineTestSupport.fingerprint(
            plan: plan, sha256: String(repeating: "a", count: 64)
        )
        let result = await uploader.validate(
            plan: plan, fingerprint: fingerprint, attemptID: "attempt-cli"
        )
        #expect(result.state == .unknown)
        #expect(
            result.evidence["official_cli_runtime_status"]
                == .string("live_verification_pending")
        )
        #expect(!String(describing: result.evidence).contains("production_verified"))
    }

    @Test("resume finishes only the recorded pending build upload file without creating or reserving again")
    func resumeExactPendingIPA() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let parent = try BuildUploadFixtures.upload(id: "reserved", state: "AWAITING_UPLOAD")
        let api = try fixtureAPI(listed: [parent], uploadsByID: [parent.id: parent])
        let transport = FakeBuildUploadBinaryTransport()
        let adapter = AppStoreBuildUploadAdapter(client: DirectBuildUploadAPIUploader(api: api, binaryTransport: transport,
            observer: ASCClientRemoteBuildObserver(client: api)), authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: PassingArtifactVerifier())
        let context = ReleaseObservationContext(attemptID: "original", attemptStartedAt: "2000-01-01T00:00:00.000Z",
            attemptEvidence: ["build_upload_id": .string(parent.id), "build_upload_file_id": "build-upload-file-1",
                "checksum_sha256": .string(fingerprint.sha256), "authorization_id": "explicit-user-gate-1",
                "failure_phase": "upload_or_commit"])
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let observation = try await adapter.observe(plan: plan, step: step, artifactFingerprint: fingerprint, context: context)
        #expect(observation.recoveryProof?.attemptID == "original")
        let result = try await adapter.apply(plan: plan, step: step, attemptID: "original", artifactFingerprint: fingerprint, context: context)
        #expect(result.state == .accepted)
        let counts = await api.counts()
        #expect(counts.create == 0 && counts.reserve == 0 && counts.commit == 1)
        #expect(await transport.recorded().map(\.bytes) == [Data("abcdef".utf8)])
    }

    @Test("preferred direct API reserves chunks, uses exact descriptors, commits SHA-256, and redacts URLs")
    func directBuildUploadVertical() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("direct-build-upload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let operations: [[String: Any]] = [
            [
                "method": "PUT",
                "url": "https://upload.example.invalid/one?token=secret-one",
                "offset": 0,
                "length": 3,
                "partNumber": 1,
                "requestHeaders": [["name": "X-Apple-Part", "value": "one"]],
            ],
            [
                "method": "PUT",
                "url": "https://upload.example.invalid/two?token=secret-two",
                "offset": 3,
                "length": 3,
                "partNumber": 2,
                "requestHeaders": [["name": "X-Apple-Part", "value": "two"]],
            ],
        ]
        let api = try fixtureAPI(fileSize: 6, operations: operations)
        let binary = FakeBuildUploadBinaryTransport()
        let observer = ASCClientRemoteBuildObserver(
            client: api,
            now: { ISO8601DateFormatter().date(from: "2026-08-08T01:01:00Z")! }
        )
        let uploader = DirectBuildUploadAPIUploader(
            api: api, binaryTransport: binary, observer: observer
        )

        let validation = await uploader.validate(
            plan: plan, fingerprint: fingerprint, attemptID: "attempt-direct"
        )
        #expect(validation.state == .validated)
        #expect(validation.evidence["validation_scope"] == .string("local_typed_artifact_preflight"))
        let result = await uploader.upload(
            plan: plan, fingerprint: fingerprint, attemptID: "attempt-direct"
        )
        #expect(result.state == .accepted)
        #expect(result.evidence["build_upload_id"] == .string("build-upload-created"))
        #expect(result.evidence["build_upload_file_id"] == .string("build-upload-file-1"))
        #expect(result.evidence["checksum_sha256"] == .string(fingerprint.sha256))
        let rendered = String(describing: result.evidence)
        #expect(!rendered.contains("upload.example.invalid"))
        #expect(!rendered.contains("secret-one"))
        #expect(!rendered.contains("secret-two"))

        let calls = await binary.recorded()
        #expect(calls.map(\.method) == ["PUT", "PUT"])
        #expect(calls.map(\.offset) == [0, 3])
        #expect(calls.map(\.length) == [3, 3])
        #expect(calls.map(\.bytes) == [Data("abc".utf8), Data("def".utf8)])
        #expect(calls.allSatisfy { $0.headerNames == ["X-Apple-Part"] })
        #expect(await api.counts().create == 1)
        #expect(await api.counts().reserve == 1)
        #expect(await api.counts().commit == 1)
    }

    @Test("pre-existing same build is not adopted as the local artifact without explicit authorization")
    func preexistingBuildFailsClosed() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let fingerprint = try BuildPipelineTestSupport.fingerprint(
            plan: plan, sha256: String(repeating: "a", count: 64)
        )
        let preexisting = try BuildUploadFixtures.upload(
            id: "older-different-bytes",
            createdDate: "2026-08-07T20:00:00Z"
        )
        let api = try fixtureAPI(listed: [preexisting])
        let observer = ASCClientRemoteBuildObserver(
            client: api,
            now: { ISO8601DateFormatter().date(from: "2026-08-08T01:02:00Z")! }
        )
        let client = DirectBuildUploadAPIUploader(
            api: api,
            binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: observer
        )
        let adapter = AppStoreBuildUploadAdapter(
            client: client,
            authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: PassingArtifactVerifier()
        )
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let result = try await adapter.observe(
            plan: plan,
            step: step,
            artifactFingerprint: fingerprint,
            context: .none
        )
        #expect(result.state == .unknown)
        #expect(result.evidence["preexisting_build_upload_ids"] == .array([.string("older-different-bytes")]))
        #expect(result.evidence["artifact_sha256"] == nil)
        #expect(result.evidence["upload_request_id"] == nil)
    }

    /// Recreates what a real Xcode 26 export leaves on disk: the distribution
    /// log plus the sealed sidecar the upload step is required to honour.
    @discardableResult
    private func sealReservation(plan: ReleasePlan, id: String) throws -> String {
        let root = URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent()
        let logs = root.appendingPathComponent("PellarSample.xcdistributionlogs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try Data("Received buildUploads ID: \(id)\n".utf8).write(
            to: logs.appendingPathComponent("ContentDelivery.log")
        )
        let exportAttemptID = UUID().uuidString.lowercased()
        try XcodeExportBuildUploadReservation.prepareForExport(
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )
        _ = try XcodeExportBuildUploadReservation.capture(
            commandEvidence: [
                "command_stderr": .string("Created bundle at path \"\(logs.path)\".")
            ],
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: exportAttemptID
        )
        return id
    }

    @Test("authorized Xcode export reservation is reused instead of creating a duplicate")
    func reusesXcodeExportReservation() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let id = try sealReservation(plan: plan, id: "xcode-export-reservation")
        let reservation = try BuildUploadFixtures.upload(
            id: id, state: "AWAITING_UPLOAD"
        )
        let api = try fixtureAPI(
            listed: [reservation], uploadsByID: [id: reservation]
        )
        let observer = ASCClientRemoteBuildObserver(client: api)
        let uploader = DirectBuildUploadAPIUploader(
            api: api,
            binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: observer
        )
        let authorization = UploadAuthorization(
            authorizationID: "reuse-xcode-reservation",
            planHash: plan.planHash,
            artifactSHA256: fingerprint.sha256,
            adoptExistingBuildUploadID: id
        )
        let adapter = AppStoreBuildUploadAdapter(
            client: uploader,
            authorization: authorization,
            artifactVerifier: PassingArtifactVerifier()
        )
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let observation = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: fingerprint
        )
        #expect(observation.state == .notSatisfied)
        // apply_started already sealed this identity; later path drift must not change it.
        try XcodeExportBuildUploadReservation.prepareForExport(
            artifactPath: plan.artifact.path,
            plan: plan,
            attemptID: UUID().uuidString.lowercased()
        )
        let attemptID = UUID().uuidString.lowercased()
        let application = try await adapter.apply(
            plan: plan,
            step: step,
            attemptID: attemptID,
            artifactFingerprint: fingerprint,
            context: .init(
                attemptID: attemptID,
                attemptEvidence: [
                    "xcode_export_build_upload_id": .string(id),
                    "xcode_export_attempt_id": .string(UUID().uuidString.lowercased()),
                    "xcode_export_artifact_sha256": .string(fingerprint.sha256),
                ]
            )
        )
        #expect(application.state == .accepted)
        #expect(application.evidence["build_upload_id"] == .string(id))
        #expect(application.evidence["build_upload_reused"] == .bool(true))
        let counts = await api.counts()
        #expect(counts.create == 0)
        #expect(counts.reserve == 1)
        #expect(counts.commit == 1)
    }

    @Test("an upload authorization that ignores the sealed reservation cannot create a duplicate")
    func sealedReservationMustBeAdopted() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let id = try sealReservation(plan: plan, id: "xcode-export-reservation")
        let api = try fixtureAPI()
        let uploader = DirectBuildUploadAPIUploader(
            api: api,
            binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: ASCClientRemoteBuildObserver(client: api)
        )
        // The template would have prefilled the binding; this artifact omits it.
        let adapter = AppStoreBuildUploadAdapter(
            client: uploader,
            authorization: UploadAuthorization(
                authorizationID: "upload-without-adoption",
                planHash: plan.planHash,
                artifactSHA256: fingerprint.sha256
            ),
            artifactVerifier: PassingArtifactVerifier()
        )
        let step = try #require(plan.steps.first { $0.kind == .upload })
        // The engine records apply intent before apply, so the gate must hold while observing.
        let observation = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: fingerprint
        )
        #expect(observation.state == .unknown)
        #expect(observation.message?.contains(id) == true)
        let application = try await adapter.apply(
            plan: plan,
            step: step,
            attemptID: UUID().uuidString.lowercased(),
            artifactFingerprint: fingerprint
        )
        // A direct caller's mismatch stays repairable, never terminal.
        #expect(application.state == .unknown)
        #expect(application.message?.contains(id) == true)
        #expect(application.recoverySuggestion?.isEmpty == false)
        let counts = await api.counts()
        #expect(counts.create == 0)
        #expect(counts.reserve == 0)
    }

    @Test("an upload authorization naming a different reservation is refused")
    func adoptedReservationMustMatchTheSealedOne() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        try sealReservation(plan: plan, id: "xcode-export-reservation")
        let foreign = "someone-elses-empty-reservation"
        let api = try fixtureAPI(
            uploadsByID: [
                foreign: try BuildUploadFixtures.upload(id: foreign, state: "AWAITING_UPLOAD")
            ]
        )
        let uploader = DirectBuildUploadAPIUploader(
            api: api,
            binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: ASCClientRemoteBuildObserver(client: api)
        )
        let adapter = AppStoreBuildUploadAdapter(
            client: uploader,
            authorization: UploadAuthorization(
                authorizationID: "upload-adopting-a-stranger",
                planHash: plan.planHash,
                artifactSHA256: fingerprint.sha256,
                adoptExistingBuildUploadID: foreign
            ),
            artifactVerifier: PassingArtifactVerifier()
        )
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let observation = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: fingerprint
        )
        #expect(observation.state == .unknown)
        let application = try await adapter.apply(
            plan: plan,
            step: step,
            attemptID: UUID().uuidString.lowercased(),
            artifactFingerprint: fingerprint
        )
        #expect(application.state == .unknown)
        #expect(application.recoverySuggestion?.isEmpty == false)
        let counts = await api.counts()
        #expect(counts.create == 0)
        #expect(counts.reserve == 0)
    }

    @Test("an AWAITING_UPLOAD reservation that already carries a build stays ambiguous")
    func linkedAwaitingUploadReservationIsNotReadyToUpload() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let id = "xcode-export-reservation"
        let reservation = try BuildUploadFixtures.upload(
            id: id, state: "AWAITING_UPLOAD", buildID: "build-1"
        )
        let api = try fixtureAPI(
            listed: [reservation],
            uploadsByID: [id: reservation],
            buildsByID: ["build-1": try BuildUploadFixtures.build(id: "build-1")]
        )
        let uploader = DirectBuildUploadAPIUploader(
            api: api,
            binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: ASCClientRemoteBuildObserver(client: api)
        )
        let adapter = AppStoreBuildUploadAdapter(
            client: uploader,
            authorization: UploadAuthorization(
                authorizationID: "reuse-xcode-reservation",
                planHash: plan.planHash,
                artifactSHA256: fingerprint.sha256,
                adoptExistingBuildUploadID: id
            ),
            artifactVerifier: PassingArtifactVerifier()
        )
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let observation = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: fingerprint
        )
        #expect(observation.state == .unknown)
        #expect(observation.confidence == .unknown)
    }

    @Test("a reservation belonging to another app is refused before any byte is sent")
    func foreignAppReservationIsRefused() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let id = try sealReservation(plan: plan, id: "xcode-export-reservation")
        let reservation = try BuildUploadFixtures.upload(
            id: id, state: "AWAITING_UPLOAD", appID: "another-app"
        )
        let api = try fixtureAPI(listed: [reservation], uploadsByID: [id: reservation])
        let uploader = DirectBuildUploadAPIUploader(
            api: api,
            binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: ASCClientRemoteBuildObserver(client: api)
        )
        let adapter = AppStoreBuildUploadAdapter(
            client: uploader,
            authorization: UploadAuthorization(
                authorizationID: "reuse-xcode-reservation",
                planHash: plan.planHash,
                artifactSHA256: fingerprint.sha256,
                adoptExistingBuildUploadID: id
            ),
            artifactVerifier: PassingArtifactVerifier()
        )
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let application = try await adapter.apply(
            plan: plan,
            step: step,
            attemptID: UUID().uuidString.lowercased(),
            artifactFingerprint: fingerprint
        )
        #expect(application.state != .accepted)
        let counts = await api.counts()
        #expect(counts.create == 0)
        #expect(counts.reserve == 0)
    }

    @Test("foreign same-identity uploads appearing hours or days later never satisfy an ambiguous attempt")
    func ambiguousAttemptNeverAdoptsByTime() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let fingerprint = try BuildPipelineTestSupport.fingerprint(
            plan: plan, sha256: String(repeating: "a", count: 64)
        )
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let cases = [
            ("foreign-hours-later", "2026-08-08T04:00:00Z", "2026-08-08T04:01:00Z"),
            ("foreign-days-later", "2026-08-10T01:00:00Z", "2026-08-10T01:01:00Z"),
        ]

        for (id, createdDate, observationDate) in cases {
            let foreign = try BuildUploadFixtures.upload(id: id, createdDate: createdDate)
            let api = try fixtureAPI(listed: [foreign])
            let observer = ASCClientRemoteBuildObserver(
                client: api,
                now: { ISO8601DateFormatter().date(from: observationDate)! }
            )
            let adapter = AppStoreBuildUploadAdapter(
                client: DirectBuildUploadAPIUploader(
                    api: api,
                    binaryTransport: FakeBuildUploadBinaryTransport(),
                    observer: observer
                ),
                authorization: authorization(plan: plan, fingerprint: fingerprint),
                artifactVerifier: PassingArtifactVerifier()
            )
            let result = try await adapter.observe(
                plan: plan,
                step: step,
                artifactFingerprint: fingerprint,
                context: .init(
                    attemptID: "attempt-1",
                    attemptStartedAt: "2026-08-08T01:00:00.000Z",
                    attemptEvidence: ["partial_bytes_sent": .bool(true)]
                )
            )
            #expect(result.state == .unknown)
            #expect(
                result.evidence["unlinked_matching_build_upload_ids"]
                    == .array([.string(id)])
            )
            #expect(result.evidence["exact_build_upload_id_required"] == .bool(true))
            #expect(result.evidence["build_upload_id"] == nil)
            #expect(result.evidence["correlation_strength"] == nil)
            let counts = await api.counts()
            #expect(counts.create == 0)
            #expect(counts.reserve == 0)
            #expect(counts.commit == 0)
        }
    }

    @Test("ambiguous attempt without a candidate waits only for a fixed five-minute visibility grace")
    func ambiguousAttemptVisibilityGraceIsBounded() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let context = ReleaseObservationContext(
            attemptID: "attempt-1",
            attemptStartedAt: "2026-08-08T01:00:00.000Z",
            attemptEvidence: ["partial_bytes_sent": .bool(true)]
        )
        let api = try fixtureAPI()
        let beforeDeadline = try await ASCClientRemoteBuildObserver(
            client: api,
            now: { ISO8601DateFormatter().date(from: "2026-08-08T01:04:59Z")! }
        ).observe(
            plan: plan,
            context: context,
            authorizedAdoptionBuildUploadID: nil
        )
        #expect(beforeDeadline.state == .absent)
        #expect(beforeDeadline.confidence == .eventuallyConsistent)
        #expect(beforeDeadline.retryAfterSeconds == 30)

        let atDeadline = try await ASCClientRemoteBuildObserver(
            client: api,
            now: { ISO8601DateFormatter().date(from: "2026-08-08T01:05:00Z")! }
        ).observe(
            plan: plan,
            context: context,
            authorizedAdoptionBuildUploadID: nil
        )
        #expect(atDeadline.state == .unknown)
        #expect(atDeadline.evidence["exact_build_upload_id_required"] == .bool(true))
        #expect(
            atDeadline.evidence["reconciliation_deadline"]
                == .string("2026-08-08T01:05:00Z")
        )
    }

    @Test("a same-tuple Build Upload created one second before durable intent is pre-existing")
    func clockSkewDoesNotAuthorizeAdoption() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let early = try BuildUploadFixtures.upload(
            id: "one-second-early",
            createdDate: "2026-08-08T00:59:59Z"
        )
        let api = try fixtureAPI(listed: [early])
        let observer = ASCClientRemoteBuildObserver(
            client: api,
            now: { ISO8601DateFormatter().date(from: "2026-08-08T01:02:00Z")! }
        )
        let result = try await observer.observe(
            plan: plan,
            context: .init(
                attemptID: "attempt-1",
                attemptStartedAt: "2026-08-08T01:00:00.000Z"
            ),
            authorizedAdoptionBuildUploadID: nil
        )
        #expect(result.state == .unknown)
        #expect(
            result.evidence["unlinked_matching_build_upload_ids"]
                == .array([.string("one-second-early")])
        )
        #expect(result.evidence["exact_build_upload_id_required"] == .bool(true))
    }

    @Test("duplicate or missing marketing-version Build Upload candidates fail closed")
    func duplicateAndMalformedCandidates() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let first = try BuildUploadFixtures.upload(id: "duplicate-1")
        let second = try BuildUploadFixtures.upload(id: "duplicate-2", createdDate: "2026-08-08T01:00:02Z")
        let duplicateAPI = try fixtureAPI(listed: [first, second])
        let fixedNow = try #require(ISO8601DateFormatter().date(from: "2026-08-08T01:02:00Z"))
        let duplicateObserver = ASCClientRemoteBuildObserver(
            client: duplicateAPI, now: { fixedNow }
        )
        let context = ReleaseObservationContext(
            attemptID: "attempt-1",
            attemptStartedAt: "2026-08-08T01:00:00.000Z"
        )
        let duplicate = try await duplicateObserver.observe(
            plan: plan, context: context, authorizedAdoptionBuildUploadID: nil
        )
        #expect(duplicate.state == .unknown)
        #expect(duplicate.evidence["matching_build_upload_ids"] != nil)

        let malformed = try BuildUploadFixtures.upload(
            id: "missing-marketing-version", marketingVersion: nil
        )
        let malformedAPI = try fixtureAPI(listed: [malformed])
        let malformedObserver = ASCClientRemoteBuildObserver(
            client: malformedAPI, now: { fixedNow }
        )
        let missingVersion = try await malformedObserver.observe(
            plan: plan, context: context, authorizedAdoptionBuildUploadID: nil
        )
        #expect(missingVersion.state == .unknown)
        #expect(missingVersion.evidence["malformed_build_upload_ids"] != nil)
    }

    @Test("a real Build Upload ID from attempt evidence restores exact build linkage")
    func exactBuildUploadLinkage() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let upload = try BuildUploadFixtures.upload(
            id: "real-build-upload-id",
            state: "COMPLETE",
            buildID: "linked-build-id"
        )
        let build = try BuildUploadFixtures.build(
            id: "linked-build-id", processingState: "VALID"
        )
        let api = try fixtureAPI(
            uploadsByID: [upload.id: upload],
            buildsByID: [build.id: build]
        )
        let observer = ASCClientRemoteBuildObserver(client: api)
        let result = try await observer.observe(
            plan: plan,
            context: .init(
                attemptID: "attempt-1",
                attemptStartedAt: "2026-08-08T01:00:00.000Z",
                attemptEvidence: [
                    "build_upload_id": .string("real-build-upload-id"),
                    "build_upload_file_id": .string("real-file-id"),
                ]
            ),
            authorizedAdoptionBuildUploadID: nil
        )
        #expect(result.state == .valid)
        #expect(result.buildID == "linked-build-id")
        #expect(result.correlationStrength == .exactBuildUploadID)
        #expect(result.evidence["build_upload_file_id"] == .string("real-file-id"))
    }

    @Test("trusted success evidence keeps the exact Build Upload identity across later polls")
    func trustedBuildUploadLinkage() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let upload = try BuildUploadFixtures.upload(
            id: "trusted-build-upload-id",
            state: "COMPLETE",
            buildID: "trusted-build-id"
        )
        let build = try BuildUploadFixtures.build(
            id: "trusted-build-id", processingState: "VALID"
        )
        let api = try fixtureAPI(
            uploadsByID: [upload.id: upload],
            buildsByID: [build.id: build]
        )
        let result = try await ASCClientRemoteBuildObserver(client: api).observe(
            plan: plan,
            context: .init(
                ownSealed: [
                    "build_upload_id": .string("trusted-build-upload-id"),
                    "correlation_strength": .string("exact_build_upload_id"),
                ]
            ),
            authorizedAdoptionBuildUploadID: nil
        )
        #expect(result.state == .valid)
        #expect(result.buildID == "trusted-build-id")
        #expect(result.correlationStrength == .exactBuildUploadID)
    }

    @Test("pre-existing Build Upload adoption requires exact ID and plan-artifact authorization identity")
    func explicitPreexistingAdoption() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        let fingerprint = try BuildPipelineTestSupport.fingerprint(
            plan: plan, sha256: String(repeating: "a", count: 64)
        )
        let upload = try BuildUploadFixtures.upload(id: "explicit-adoption")
        let api = try fixtureAPI(listed: [upload])
        let observer = ASCClientRemoteBuildObserver(client: api)
        let client = DirectBuildUploadAPIUploader(
            api: api,
            binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: observer
        )
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let invalidAuthorization = UploadAuthorization(
            authorizationID: "misbound-adoption",
            planHash: plan.planHash,
            artifactSHA256: String(repeating: "b", count: 64),
            adoptExistingBuildUploadID: upload.id
        )
        let invalid = try await AppStoreBuildUploadAdapter(
            client: client,
            authorization: invalidAuthorization,
            artifactVerifier: PassingArtifactVerifier()
        ).observe(
            plan: plan,
            step: step,
            artifactFingerprint: fingerprint,
            context: .none
        )
        #expect(invalid.state == .unknown)
        #expect(invalid.message?.contains("artifact SHA-256 mismatch") == true)

        let validAuthorization = UploadAuthorization(
            authorizationID: "exact-adoption",
            planHash: plan.planHash,
            artifactSHA256: fingerprint.sha256,
            adoptExistingBuildUploadID: upload.id
        )
        let result = try await AppStoreBuildUploadAdapter(
            client: client,
            authorization: validAuthorization,
            artifactVerifier: PassingArtifactVerifier()
        ).observe(
            plan: plan,
            step: step,
            artifactFingerprint: fingerprint,
            context: .none
        )
        #expect(result.state == .satisfied)
        #expect(result.evidence["build_upload_id"] == .string(upload.id))
        #expect(
            result.evidence["correlation_strength"]
                == .string("explicit_authorized_adoption")
        )
    }

    @Test("an unresolved attempt cannot be reinterpreted by a later adoption authorization")
    func unresolvedAttemptRejectsLaterAdoptionAuthorization() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-adoption-reconcile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try Data("ipa".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let firstClient = FakeOfficialBuildUploader(
            submission: .init(
                state: .unknown,
                evidence: ["partial_bytes_sent": .bool(true)]
            ),
            remote: absent()
        )
        let firstAdapter = AppStoreBuildUploadAdapter(
            client: firstClient,
            authorization: authorization(plan: plan, fingerprint: fingerprint),
            artifactVerifier: PassingArtifactVerifier()
        )
        let store = ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
        let firstEngine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                AlwaysSatisfiedBuildAdapter(fingerprint: fingerprint),
                firstAdapter,
                AlwaysWaitingDistributionAdapter(),
            ]),
            artifactVerifier: PassingArtifactVerifier()
        )
        _ = try firstEngine.start(runID: "11111111-2222-3333-4444-555555555555")
        let ambiguous = try await firstEngine.resume()
        #expect(ambiguous.status == .unknown)
        #expect(await firstClient.counts().upload == 1)

        let foreign = try BuildUploadFixtures.upload(
            id: "later-explicit-adoption",
            createdDate: "2026-08-10T01:00:00Z"
        )
        let api = try fixtureAPI(listed: [foreign])
        let laterAuthorization = UploadAuthorization(
            authorizationID: "changed-adoption-authorization",
            planHash: plan.planHash,
            artifactSHA256: fingerprint.sha256,
            adoptExistingBuildUploadID: foreign.id
        )
        let laterAdapter = AppStoreBuildUploadAdapter(
            client: DirectBuildUploadAPIUploader(
                api: api,
                binaryTransport: FakeBuildUploadBinaryTransport(),
                observer: ASCClientRemoteBuildObserver(
                    client: api,
                    now: { ISO8601DateFormatter().date(from: "2026-08-10T01:01:00Z")! }
                )
            ),
            authorization: laterAuthorization,
            artifactVerifier: PassingArtifactVerifier()
        )
        let laterEngine = ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                AlwaysSatisfiedBuildAdapter(fingerprint: fingerprint),
                laterAdapter,
                AlwaysWaitingDistributionAdapter(),
            ]),
            artifactVerifier: PassingArtifactVerifier()
        )
        let reconciled = try await laterEngine.reconcile()
        #expect(reconciled.status == .unknown)
        #expect(reconciled.currentStepID == "upload")
        let journal = try store.load(boundTo: plan)
        #expect(
            !journal.events.contains {
                $0.kind == .stepSucceeded && $0.stepID == "upload"
            }
        )
        let counts = await api.counts()
        #expect(counts.create == 0)
        #expect(counts.reserve == 0)
        #expect(counts.commit == 0)
    }
}

@Suite("Build Upload data-plane request construction")
struct BuildUploadBinaryRequestTests {
    @Test("default and custom per-request timeouts are explicit without networking")
    func explicitTimeouts() throws {
        let operation = try fixtureOperation()
        let bytes = Data("abcdef".utf8)

        let defaultRequest = try URLSessionBuildUploadBinaryTransport()
            .makeURLRequest(operation: operation, bytes: bytes)
        #expect(
            defaultRequest.timeoutInterval
                == BuildUploadBinaryTransportConfiguration.defaultRequestTimeoutSeconds
        )
        #expect(defaultRequest.timeoutInterval == 30 * 60)

        let custom = try BuildUploadBinaryTransportConfiguration(requestTimeoutSeconds: 47)
        let customRequest = try URLSessionBuildUploadBinaryTransport(configuration: custom)
            .makeURLRequest(operation: operation, bytes: bytes)
        #expect(customRequest.timeoutInterval == 47)
        #expect(customRequest.httpMethod == "PUT")
        #expect(customRequest.httpBody == bytes)
        #expect(customRequest.value(forHTTPHeaderField: "X-Apple-Part") == "signed-secret")
    }

    @Test("non-positive and non-finite data-plane timeouts fail closed")
    func invalidTimeouts() {
        for invalid in [0, -1, .infinity, -.infinity, .nan] as [TimeInterval] {
            #expect(throws: ReleasePlanValidationError.self) {
                _ = try BuildUploadBinaryTransportConfiguration(
                    requestTimeoutSeconds: invalid
                )
            }
        }
    }

    private func fixtureOperation() throws -> ASCUploadOperation {
        let document = try JSONDecoder().decode(
            ASCSingleDocument<ASCBuildUploadFileResource>.self,
            from: Data(
                #"{"data":{"type":"buildUploadFiles","id":"fixture-file","attributes":{"assetType":"ASSET","fileName":"PellarSample.ipa","fileSize":6,"uti":"com.apple.ipa","uploadOperations":[{"method":"PUT","url":"https://upload.example.invalid/part?token=must-not-enter-evidence","offset":0,"length":6,"partNumber":1,"requestHeaders":[{"name":"X-Apple-Part","value":"signed-secret"}]}]}}}"#.utf8
            )
        )
        return try #require(document.data.attributes?.uploadOperations?.first)
    }
}

extension AppStoreBuildUploadAdapterTests {
    private func uploadRun(_ name: String) throws -> (root: URL, plan: ReleasePlan, fingerprint: ReleaseArtifactFingerprint, store: ReleaseJournalStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let plan = try BuildPipelineTestSupport.plan(root: root)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        return (root, plan, try BuildPipelineTestSupport.fingerprint(plan: plan),
                ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl")))
    }

    private func uploadEngine(
        plan: ReleasePlan, fingerprint: ReleaseArtifactFingerprint, store: ReleaseJournalStore,
        api: FakeBuildUploadAPIClient, authorization: UploadAuthorization
    ) throws -> ReleaseExecutionEngine {
        let uploader = DirectBuildUploadAPIUploader(
            api: api, binaryTransport: FakeBuildUploadBinaryTransport(),
            observer: ASCClientRemoteBuildObserver(client: api)
        )
        return ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: try ReleaseAdapterSet([
                AlwaysSatisfiedBuildAdapter(fingerprint: fingerprint),
                AppStoreBuildUploadAdapter(client: uploader, authorization: authorization,
                                           artifactVerifier: PassingArtifactVerifier()),
                AlwaysWaitingDistributionAdapter(),
            ]),
            artifactVerifier: PassingArtifactVerifier()
        )
    }

    private func closedUploadAttempt(_ store: ReleaseJournalStore, plan: ReleasePlan) throws -> Bool {
        let events = try store.load(boundTo: plan).events
        guard let started = events.last(where: { $0.kind == .applyStarted && $0.stepID == "upload" })
        else { return false }
        return events.contains { $0.kind == .stepWaiting && $0.attemptID == started.attemptID }
            && !events.contains { $0.kind == .stepFailed }
    }

    @Test("A-4.4: a 403 on the Build Upload create closes the attempt and the repaired run uploads")
    func forbiddenCreateResumesAfterRoleFix() async throws {
        let run = try uploadRun("upload-403")
        defer { try? FileManager.default.removeItem(at: run.root) }
        let api = try fixtureAPI()
        await api.setCreateError(OpsError(code: .authorizationError, message: "forbidden",
                                          details: ["httpStatus": .int(403)]))
        let engine = try uploadEngine(plan: run.plan, fingerprint: run.fingerprint, store: run.store, api: api,
                                      authorization: authorization(plan: run.plan, fingerprint: run.fingerprint))
        _ = try engine.start(runID: "11111111-2222-3333-4444-555555555555")

        let refused = try await engine.resume()
        #expect(refused.status == .unknown)
        #expect(refused.currentStepID == "upload")
        #expect(refused.recoverySuggestion == ASCWriteRejection.credentialRecovery)
        #expect(try closedUploadAttempt(run.store, plan: run.plan))

        await api.setCreateError(nil)
        let resumed = try await engine.resume()
        #expect(resumed.status == .waiting)
        let counts = await api.counts()
        #expect(counts.create == 2 && counts.reserve == 1 && counts.commit == 1)
        #expect(try run.store.load(boundTo: run.plan).events.contains {
            $0.kind == .stepSucceeded && $0.stepID == "upload"
        })
    }

    @Test("A-4.4: an unlisted 4xx on the Build Upload create closes the attempt and the repaired run uploads")
    func otherCreateRefusalResumes() async throws {
        let run = try uploadRun("upload-410")
        defer { try? FileManager.default.removeItem(at: run.root) }
        let api = try fixtureAPI()
        await api.setCreateError(OpsError(code: .remoteStateError, message: "gone",
                                          details: ["httpStatus": .int(410)]))
        let engine = try uploadEngine(plan: run.plan, fingerprint: run.fingerprint, store: run.store, api: api,
                                      authorization: authorization(plan: run.plan, fingerprint: run.fingerprint))
        _ = try engine.start(runID: "11111111-2222-3333-4444-555555555555")

        let refused = try await engine.resume()
        #expect(refused.status == .unknown)
        #expect(refused.recoverySuggestion?.contains("new plan") == true)
        #expect(try closedUploadAttempt(run.store, plan: run.plan))

        await api.setCreateError(nil)
        let resumed = try await engine.resume()
        #expect(resumed.status == .waiting)
        let counts = await api.counts()
        #expect(counts.create == 2 && counts.reserve == 1 && counts.commit == 1)
    }

    @Test("A-4.4: a conflicting 409 on the Build Upload create resumes only by explicit exact-ID adoption")
    func conflictingCreateResumesByAdoption() async throws {
        let run = try uploadRun("upload-409")
        defer { try? FileManager.default.removeItem(at: run.root) }
        let existing = try BuildUploadFixtures.upload(id: "existing-upload", state: "AWAITING_UPLOAD")
        // The list did not show it yet; Apple's 409 is the first sign.
        let api = try fixtureAPI(createdState: "AWAITING_UPLOAD", uploadsByID: [existing.id: existing])
        await api.setCreateError(OpsError(code: .remoteStateError, message: "conflict",
                                          details: ["httpStatus": .int(409)]))
        let first = try uploadEngine(plan: run.plan, fingerprint: run.fingerprint, store: run.store, api: api,
                                     authorization: authorization(plan: run.plan, fingerprint: run.fingerprint))
        _ = try first.start(runID: "11111111-2222-3333-4444-555555555555")
        let refused = try await first.resume()
        #expect(refused.status == .unknown)
        #expect(refused.recoverySuggestion?.contains("adoptExistingBuildUploadID") == true)
        #expect(try closedUploadAttempt(run.store, plan: run.plan))
        await api.setListed([existing])

        // Without adoption the pre-existing upload stays ambiguous.
        let unadopted = try await first.resume()
        #expect(unadopted.status == .unknown)
        #expect(await api.counts().create == 1)

        let adoption = UploadAuthorization(
            authorizationID: "explicit-adoption-1", planHash: run.plan.planHash,
            artifactSHA256: run.fingerprint.sha256, adoptExistingBuildUploadID: existing.id
        )
        let adopted = try uploadEngine(plan: run.plan, fingerprint: run.fingerprint, store: run.store,
                                       api: api, authorization: adoption)
        _ = try await adopted.resume()
        let counts = await api.counts()
        #expect(counts.create == 1 && counts.reserve == 1 && counts.commit == 1)
        let accepted = try #require(try run.store.load(boundTo: run.plan).events.last {
            $0.kind == .applyAccepted && $0.stepID == "upload"
        })
        #expect(accepted.evidence["build_upload_id"] == .string(existing.id))
    }

    @Test("a create refused for the plan's own identity fails; a lost create stays unknown")
    func createRejectionClasses() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let cases: [(OpsError, OfficialUploadSubmission.State)] = [
            (.init(code: .remoteStateError, message: "invalid", details: ["httpStatus": .int(422)]), .failed),
            (.init(code: .remoteStateError, message: "missing", details: ["httpStatus": .int(404)]), .failed),
            (.init(code: .remoteStateError, message: "gone", details: ["httpStatus": .int(410)]), .rejected),
            (.init(code: .remoteStateError, message: "too large", details: ["httpStatus": .int(413)]), .rejected),
            (.init(code: .remoteStateError, message: "conflict", details: ["httpStatus": .int(409)]), .rejected),
            (.init(code: .authenticationError, message: "expired", details: ["httpStatus": .int(401)]), .rejected),
            (.init(code: .transportError, message: "timeout"), .unknown),
            (.init(code: .transportError, message: "server", details: ["httpStatus": .int(503)]), .unknown),
            (.init(code: .remoteStateError, message: "timeout", details: ["httpStatus": .int(408)]), .unknown),
            (.init(code: .transportError, message: "undecodable", details: ["httpStatus": .int(201)]), .unknown),
        ]
        for (error, expected) in cases {
            let api = try fixtureAPI()
            await api.setCreateError(error)
            let uploader = DirectBuildUploadAPIUploader(api: api, binaryTransport: FakeBuildUploadBinaryTransport(),
                                                        observer: ASCClientRemoteBuildObserver(client: api))
            let result = await uploader.upload(plan: plan, fingerprint: fingerprint, attemptID: "attempt")
            #expect(result.state == expected, "\(error.message)")
        }
    }

    @Test("a 409 on the Build Upload create is classified by Apple's code, never assumed to be an existing upload",
          arguments: [
            (["ENTITY_ERROR.ATTRIBUTE.TYPE"], OfficialUploadSubmission.State.rejected, "adoptExistingBuildUploadID" as String?),
            (["ENTITY_ERROR.RELATIONSHIP.INVALID"], .rejected, "app"),
            (["STATE_ERROR.ENTITY_STATE_INVALID"], .rejected, "adoptExistingBuildUploadID"),
            ([], .rejected, "adoptExistingBuildUploadID"),
          ])
    func createConflictByAppleCode(codes: [String], expected: OfficialUploadSubmission.State, recovery: String?) async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let api = try fixtureAPI()
        await api.setCreateError(ASCRefusalFixtures.classified(409, codes: codes, path: "/v1/buildUploads"))
        let uploader = DirectBuildUploadAPIUploader(api: api, binaryTransport: FakeBuildUploadBinaryTransport(),
                                                    observer: ASCClientRemoteBuildObserver(client: api))
        let result = await uploader.upload(plan: plan, fingerprint: fingerprint, attemptID: "attempt")
        #expect(result.state == expected)
        #expect(result.message?.contains("already exists") == false)
        for code in codes { #expect(result.message?.contains(code) == true) }
        if let recovery { #expect(result.recoverySuggestion?.contains(recovery) == true) }
    }

    @Test("A-4.4: a refused reservation on an adopted Build Upload is never step_failed")
    func adoptedReserveRefusalStaysRecoverable() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let existing = try BuildUploadFixtures.upload(id: "adopted-upload", state: "AWAITING_UPLOAD")
        let cases: [(Int, OpsErrorCode, OfficialUploadSubmission.State)] = [
            (409, .remoteStateError, .unknown),
            (422, .remoteStateError, .unknown),
            (418, .remoteStateError, .unknown),
            (403, .authorizationError, .unknown),
        ]
        for (status, code, expected) in cases {
            let api = try fixtureAPI(listed: [existing], uploadsByID: [existing.id: existing])
            await api.setReserveError(OpsError(code: code, message: "refused", details: ["httpStatus": .int(status)]))
            let uploader = DirectBuildUploadAPIUploader(api: api, binaryTransport: FakeBuildUploadBinaryTransport(),
                                                        observer: ASCClientRemoteBuildObserver(client: api))
            let result = await uploader.upload(plan: plan, fingerprint: fingerprint, attemptID: "attempt",
                                               existingBuildUploadID: existing.id)
            #expect(result.state == expected, "HTTP \(status)")
            #expect(result.evidence["build_upload_reused"] == true)
            #expect(result.evidence["reserve_definitively_rejected"] == true, "HTTP \(status)")
            #expect(result.recoverySuggestion?.isEmpty == false)
            #expect(await api.counts().create == 0)
        }
    }

    @Test("a repeated 403 on the reservation keeps the attempt, the exact parent and its retry proof")
    func forbiddenReserveKeepsParent() async throws {
        let plan = try BuildPipelineTestSupport.plan()
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: plan.artifact.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("abcdef".utf8).write(to: URL(fileURLWithPath: plan.artifact.path))
        let fingerprint = try BuildPipelineTestSupport.fingerprint(plan: plan)
        let api = try fixtureAPI(createdState: "AWAITING_UPLOAD")
        await api.setReserveError(OpsError(code: .authorizationError, message: "forbidden",
                                           details: ["httpStatus": .int(403)]))
        let uploader = DirectBuildUploadAPIUploader(api: api, binaryTransport: FakeBuildUploadBinaryTransport(),
                                                    observer: ASCClientRemoteBuildObserver(client: api))
        let adapter = AppStoreBuildUploadAdapter(client: uploader, authorization: authorization(plan: plan, fingerprint: fingerprint),
                                                 artifactVerifier: PassingArtifactVerifier())
        let step = try #require(plan.steps.first { $0.kind == .upload })
        let refused = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: fingerprint)
        #expect(refused.state == .unknown)
        #expect(refused.recoverySuggestion?.hasPrefix(ASCWriteRejection.credentialRecovery) == true)
        #expect(refused.recoverySuggestion?.contains("new plan") == true)
        #expect(refused.evidence["reserve_definitively_rejected"] == true)
        #expect(refused.evidence["build_upload_id"] == "build-upload-created")

        await api.setListed([try BuildUploadFixtures.upload(id: "build-upload-created", state: "AWAITING_UPLOAD")])
        // The first retry is refused again; the proof must survive it.
        let firstContext = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: refused.evidence)
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: fingerprint,
                                          context: firstContext).recoveryProof?.attemptID == "attempt")
        let again = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: fingerprint, context: firstContext)
        #expect(again.state == .unknown)
        #expect(again.recoverySuggestion?.hasPrefix(ASCWriteRejection.credentialRecovery) == true)
        var merged = refused.evidence
        merged.merge(again.evidence) { _, newer in newer }
        #expect(merged["reserve_definitively_rejected"] == true)

        await api.setReserveError(nil)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: merged)
        let observed = try await adapter.observe(plan: plan, step: step, artifactFingerprint: fingerprint, context: context)
        #expect(observed.recoveryProof?.attemptID == "attempt")
        let repaired = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: fingerprint, context: context)
        #expect(repaired.state == .accepted)
        let counts = await api.counts()
        #expect(counts.create == 1 && counts.reserve == 3 && counts.commit == 1)
    }
}
