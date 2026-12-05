import PellarASC
import PellarCore
import PellarExecution
import Foundation

enum ExportReservationLogFixture: String, CaseIterable, Sendable {
    case valid, duplicate, empty, unrelated, missingColon, missingToken, underscore, punctuation
    case trailingText, splitToken, validAndMalformed, validAndEmpty, validAndMissingColon, conflicting, unterminated

    static var invalid: [Self] { allCases.filter { !$0.isValid } }
    var isValid: Bool { self == .valid || self == .duplicate }
    var contents: String {
        switch self {
        case .valid: "2026-10-07 15:00:00 +0800 [ContentDelivery] INFO: Received buildUploads ID: exact-reservation\n"
        case .duplicate: "[ContentDelivery] Received buildUploads ID: exact-reservation  \r\n[Delivery] INFO: Received buildUploads ID:\texact-reservation\n"
        case .empty: ""
        case .unrelated: "[ContentDelivery] Exporting archive\n"
        case .missingColon: "Received buildUploads ID exact-reservation\n"
        case .missingToken: "Received buildUploads ID: \n"
        case .underscore: "Received buildUploads ID: bad_id\n"
        case .punctuation: "Received buildUploads ID: exact-reservation!\n"
        case .trailingText: "Received buildUploads ID: exact-reservation unrelated\n"
        case .splitToken: "Received buildUploads ID:\nexact-reservation\n"
        case .validAndMalformed: "Received buildUploads ID: exact-reservation\nReceived buildUploads ID: @invalid\n"
        case .validAndEmpty: "Received buildUploads ID: exact-reservation\nReceived buildUploads ID: \n"
        case .validAndMissingColon: "Received buildUploads ID: exact-reservation\nReceived buildUploads ID other-reservation\n"
        case .conflicting: "Received buildUploads ID: exact-reservation\nReceived buildUploads ID: other-reservation\n"
        case .unterminated: "Received buildUploads ID: exact-reservation"
        }
    }
}

enum BuildPipelineTestSupport {
    static let commit = "0123456789abcdef0123456789abcdef01234567"

    static func plan(
        root: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("s3a-\(UUID().uuidString)", isDirectory: true),
        build: String = "12",
        groupID: String = "internal-beta",
        crashSymbols: ReleasePlan.CrashSymbolsRequirement? = nil,
        generatedOptionsSHA256: String? = nil
    ) throws -> ReleasePlan {
        try ReleasePlanFactory.create(
            from: ReleasePlanDraft(
                createdAt: "2026-08-08T00:00:00Z",
                app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
                release: .init(marketingVersion: "1.8.0", build: build),
                build: .init(scheme: "PellarSample", configuration: "Release"),
                archive: .init(path: root.appendingPathComponent("PellarSample.xcarchive").path),
                export: .init(
                    optionsPath: root.appendingPathComponent("InputExportOptions.plist").path,
                    generatedOptionsSHA256: generatedOptionsSHA256
                ),
                source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: commit, dirty: false),
                artifact: .init(
                    path: root.appendingPathComponent("PellarSample.ipa").path,
                    sourceCommit: commit,
                    bundleIdentifier: "com.example.SampleApp",
                    marketingVersion: "1.8.0",
                    build: build
                ),
                testFlight: .init(
                    groups: [
                        .init(id: groupID, audience: .internal, distribution: .automatic)
                    ],
                    betaReviewIntent: .none
                ),
                crashSymbols: crashSymbols
            )
        )
    }

    static func fingerprint(plan: ReleasePlan, sha256: String? = nil) throws
        -> ReleaseArtifactFingerprint
    {
        ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: try sha256 ?? ArtifactHashing.sha256(of: URL(fileURLWithPath: plan.artifact.path)),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )
    }

    static func buildEvidence(
        plan: ReleasePlan,
        executionPath: ReleaseArtifactExecutionPath = .cleanBuild,
        build: String? = nil,
        includesIPA: Bool = true,
        exportOptionsSHA256: String = String(repeating: "d", count: 64),
        xcodeExportBuildUploadID: String? = nil,
        xcodeExportAttemptID: String? = nil
    ) -> ReleaseBuildArtifactEvidence {
        let resolvedExportAttemptID = xcodeExportAttemptID
            ?? (xcodeExportBuildUploadID == nil
                ? nil
                : "3ca47abd-7f26-45bc-b499-10bef9236b07")
        return ReleaseBuildArtifactEvidence(
            executionPath: executionPath,
            archivePath: plan.archive.path,
            archiveSHA256: String(repeating: "a", count: 64),
            ipaPath: includesIPA ? plan.artifact.path : nil,
            ipaSHA256: includesIPA ? String(repeating: "b", count: 64) : nil,
            dSYMPath: plan.archive.path + "/dSYMs",
            dSYMSHA256: String(repeating: "c", count: 64),
            exportOptionsPath: plan.export.optionsPath,
            exportOptionsSHA256: exportOptionsSHA256,
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: build ?? plan.release.build,
            planHash: plan.planHash,
            xcodeExportBuildUploadID: xcodeExportBuildUploadID,
            xcodeExportAttemptID: resolvedExportAttemptID,
            xcodeExportArtifactSHA256: resolvedExportAttemptID == nil
                ? nil : String(repeating: "b", count: 64)
        )
    }
}

actor ScriptedCommandRunner: CommandRunning {
    private var results: [CommandResult]
    private var received: [CommandSpec] = []
    private let origin: String

    init(_ results: [CommandResult], origin: String = "https://github.com/owner/app.git") {
        self.results = results
        self.origin = origin
    }

    func run(_ spec: CommandSpec) async -> CommandResult {
        received.append(spec)
        if Array(spec.arguments.suffix(4)) == ["remote", "get-url", "--all", "origin"] {
            return .init(standardOutput: origin, exitCode: 0, durationMilliseconds: 0, terminationReason: .exited)
        }
        if results.isEmpty {
            return CommandResult(
                standardError: "no scripted result",
                durationMilliseconds: 0,
                terminationReason: .spawnFailed
            )
        }
        return results.removeFirst()
    }

    func commands() -> [CommandSpec] { received }
}

struct FixedBuildInspector: ReleaseBuildArtifactInspecting {
    let evidence: ReleaseBuildArtifactEvidence

    func inspect(
        plan: ReleasePlan,
        executionPath: ReleaseArtifactExecutionPath,
        requiresIPA: Bool
    ) async throws -> ReleaseBuildArtifactEvidence {
        evidence
    }
}

struct FailingBuildInspector: ReleaseBuildArtifactInspecting {
    let message: String

    func inspect(
        plan: ReleasePlan,
        executionPath: ReleaseArtifactExecutionPath,
        requiresIPA: Bool
    ) async throws -> ReleaseBuildArtifactEvidence {
        throw ReleasePlanValidationError(issues: [message])
    }
}

struct RejectingArtifactVerifier: ReleaseArtifactVerifying {
    let message: String

    func verifyArtifact(
        _ fingerprint: ReleaseArtifactFingerprint,
        against plan: ReleasePlan
    ) throws {
        throw ReleasePlanValidationError(issues: [message])
    }
}

struct PassingArtifactVerifier: ReleaseArtifactVerifying {
    func verifyArtifact(
        _ fingerprint: ReleaseArtifactFingerprint,
        against plan: ReleasePlan
    ) throws {}
}

actor FakeOfficialBuildUploader: OfficialBuildUploading {
    nonisolated let seam: OfficialUploadSeam
    private var validationResult: OfficialUploadValidation
    private var submissionResult: OfficialUploadSubmission
    private var remoteObservation: OfficialRemoteBuildObservation
    private var validationCount = 0
    private var uploadCount = 0
    private var observationCount = 0
    private var latestObservationContext = ReleaseObservationContext.none

    init(
        seam: OfficialUploadSeam = .buildUploadAPIPending,
        validation: OfficialUploadValidation = .init(state: .validated),
        submission: OfficialUploadSubmission = .init(state: .accepted),
        remote: OfficialRemoteBuildObservation
    ) {
        self.seam = seam
        self.validationResult = validation
        self.submissionResult = submission
        self.remoteObservation = remote
    }

    func validate(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        attemptID: String
    ) async -> OfficialUploadValidation {
        validationCount += 1
        return validationResult
    }

    func upload(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        attemptID: String,
        existingBuildUploadID: String?
    ) async -> OfficialUploadSubmission {
        uploadCount += 1
        return submissionResult
    }

    func observe(
        plan: ReleasePlan,
        fingerprint: ReleaseArtifactFingerprint,
        context: ReleaseObservationContext,
        authorizedAdoptionBuildUploadID: String?
    ) async throws -> OfficialRemoteBuildObservation {
        observationCount += 1
        latestObservationContext = context
        return remoteObservation
    }

    func setRemote(_ value: OfficialRemoteBuildObservation) {
        remoteObservation = value
    }

    func setSubmission(_ value: OfficialUploadSubmission) {
        submissionResult = value
    }

    func counts() -> (validation: Int, upload: Int, observation: Int) {
        (validationCount, uploadCount, observationCount)
    }

    func lastObservationContext() -> ReleaseObservationContext {
        latestObservationContext
    }
}

enum BuildUploadFixtures {
    static func upload(
        id: String,
        marketingVersion: String? = "1.8.0",
        buildNumber: String? = "12",
        platform: String? = "IOS",
        state: String? = "PROCESSING",
        createdDate: String? = "2026-08-08T01:00:01Z",
        uploadedDate: String? = nil,
        buildID: String? = nil,
        appID: String? = nil
    ) throws -> ASCBuildUploadResource {
        var attributes: [String: Any] = [:]
        if let marketingVersion { attributes["cfBundleShortVersionString"] = marketingVersion }
        if let buildNumber { attributes["cfBundleVersion"] = buildNumber }
        if let platform { attributes["platform"] = platform }
        if let state { attributes["state"] = ["state": state] }
        if let createdDate { attributes["createdDate"] = createdDate }
        if let uploadedDate { attributes["uploadedDate"] = uploadedDate }
        var data: [String: Any] = [
            "type": "buildUploads", "id": id, "attributes": attributes,
        ]
        var relationships: [String: Any] = [:]
        if let buildID {
            relationships["build"] = ["data": ["type": "builds", "id": buildID]]
        }
        if let appID {
            relationships["app"] = ["data": ["type": "apps", "id": appID]]
        }
        if !relationships.isEmpty { data["relationships"] = relationships }
        return try JSONDecoder().decode(
            ASCSingleDocument<ASCBuildUploadResource>.self,
            from: JSONSerialization.data(withJSONObject: ["data": data])
        ).data
    }

    static func file(
        id: String = "build-upload-file-1",
        fileName: String = "PellarSample.ipa",
        fileSize: Int64,
        operations: [[String: Any]]
    ) throws -> ASCBuildUploadFileResource {
        try JSONDecoder().decode(
            ASCSingleDocument<ASCBuildUploadFileResource>.self,
            from: JSONSerialization.data(withJSONObject: [
                "data": [
                    "type": "buildUploadFiles",
                    "id": id,
                    "attributes": [
                        "assetType": "ASSET",
                        "assetDeliveryState": ["state": "AWAITING_UPLOAD"],
                        "fileName": fileName,
                        "fileSize": fileSize,
                        "uti": "com.apple.ipa",
                        "uploadOperations": operations,
                    ],
                ]
            ])
        ).data
    }

    static func build(
        id: String,
        number: String = "12",
        processingState: String = "PROCESSING"
    ) throws -> ASCBuildResource {
        try JSONDecoder().decode(
            ASCSingleDocument<ASCBuildResource>.self,
            from: JSONSerialization.data(withJSONObject: [
                "data": [
                    "type": "builds",
                    "id": id,
                    "attributes": [
                        "version": number,
                        "processingState": processingState,
                    ],
                ]
            ])
        ).data
    }
}

actor FakeBuildUploadAPIClient: BuildUploadAPIClienting {
    private var listed: [ASCBuildUploadResource]
    private var uploadsByID: [String: ASCBuildUploadResource]
    private var buildsByID: [String: ASCBuildResource]
    private let created: ASCBuildUploadResource
    private let reserved: ASCBuildUploadFileResource
    private let committed: ASCBuildUploadFileResource
    private var createCount = 0
    private var reserveCount = 0
    private var commitCount = 0
    private var hasReservedFile: Bool
    private var reserveError: OpsError?
    func setReserveError(_ error: OpsError?) { reserveError = error }
    private var createError: OpsError?
    func setCreateError(_ error: OpsError?) { createError = error }

    init(
        listed: [ASCBuildUploadResource] = [],
        uploadsByID: [String: ASCBuildUploadResource] = [:],
        buildsByID: [String: ASCBuildResource] = [:],
        created: ASCBuildUploadResource,
        reserved: ASCBuildUploadFileResource,
        committed: ASCBuildUploadFileResource
    ) {
        self.listed = listed
        self.uploadsByID = uploadsByID
        self.buildsByID = buildsByID
        self.created = created
        self.reserved = reserved
        self.committed = committed
        self.hasReservedFile = !uploadsByID.isEmpty
    }

    func createBuildUpload(
        appID: String,
        marketingVersion: String,
        buildNumber: String,
        platform: String
    ) async throws -> ASCBuildUploadResource {
        createCount += 1
        if let createError { throw createError }
        uploadsByID[created.id] = created
        return created
    }

    func reserveBuildUploadFile(
        buildUploadID: String,
        fileName: String,
        fileSize: Int64,
        uti: String,
        assetType: String
    ) async throws -> ASCBuildUploadFileResource {
        reserveCount += 1
        if let reserveError { throw reserveError }
        hasReservedFile = true
        return reserved
    }

    func commitBuildUploadFile(id: String) async throws
        -> ASCBuildUploadFileResource
    {
        commitCount += 1
        return committed
    }

    func listBuildUploads(
        appID: String,
        marketingVersion: String,
        buildNumber: String
    ) async throws -> [ASCBuildUploadResource] { listed }

    func listBuildUploadFiles(uploadID: String) async throws -> [ASCBuildUploadFileResource] {
        uploadsByID[uploadID] == nil || !hasReservedFile ? [] : [reserved]
    }

    func getBuildUpload(id: String) async throws -> ASCBuildUploadResource {
        guard let value = uploadsByID[id] else {
            throw OpsError(code: .remoteStateError, message: "fixture upload missing")
        }
        return value
    }

    func getBuild(id: String) async throws -> ASCBuildResource {
        guard let value = buildsByID[id] else {
            throw OpsError(code: .remoteStateError, message: "fixture build missing")
        }
        return value
    }

    func setListed(_ value: [ASCBuildUploadResource]) { listed = value }

    func counts() -> (create: Int, reserve: Int, commit: Int) {
        (createCount, reserveCount, commitCount)
    }
}

actor FakeBuildUploadBinaryTransport: BuildUploadBinaryTransporting {
    struct Call: Sendable {
        let method: String?
        let offset: Int64?
        let length: Int64?
        let partNumber: Int64?
        let headerNames: [String]
        let bytes: Data
        let url: String?
    }

    private var calls: [Call] = []
    private var limitNext = false
    func rateLimitNextUpload() { limitNext = true }

    func upload(
        operation: ASCUploadOperation,
        bytes: Data
    ) async throws -> BuildUploadBinaryResponse {
        calls.append(
            Call(
                method: operation.method,
                offset: operation.offset,
                length: operation.length,
                partNumber: operation.partNumber,
                headerNames: (operation.requestHeaders ?? []).compactMap(\.name),
                bytes: bytes,
                url: operation.url
            )
        )
        if limitNext {
            limitNext = false
            throw OpsError(code: .rateLimited, message: "rate limit", details: ["retryAfterSeconds": .int(0)])
        }
        return .init(statusCode: 200, entityTag: "fixture-etag")
    }

    func recorded() -> [Call] { calls }
}

struct AlwaysSatisfiedBuildAdapter: ReleaseExecutionAdapter {
    let supportedKinds: Set<ReleasePlan.StepKind> = [.archive, .export, .validateArtifact]
    let fingerprint: ReleaseArtifactFingerprint

    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety { .safeToRepeat }

    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        let evidence: [String: JSONValue]
        switch step.kind {
        case .archive:
            evidence = [
                "execution_path": .string(ReleaseArtifactExecutionPath.cleanBuild.rawValue),
                "source_commit": .string(plan.source.commit),
                "plan_hash": .string(plan.planHash),
            ]
        case .export:
            evidence = [
                "execution_path": .string(ReleaseArtifactExecutionPath.cleanBuild.rawValue),
                "artifact_path": .string(plan.artifact.path),
                "plan_hash": .string(plan.planHash),
            ]
        case .validateArtifact:
            evidence = fingerprint.evidence
        default:
            evidence = [:]
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: evidence)
    }

    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        .init(state: .failed, message: "already satisfied")
    }
}

struct AlwaysWaitingDistributionAdapter: ReleaseExecutionAdapter {
    let supportedKinds: Set<ReleasePlan.StepKind> = [.distributeTestFlight]

    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        .observeOnlyAfterAmbiguousWrite
    }

    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        .init(
            state: .waiting,
            confidence: .eventuallyConsistent,
            message: "Fixture stops after build processing.",
            retryAfterSeconds: 30
        )
    }

    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        .init(state: .failed, message: "Build fixture never distributes")
    }
}

/// Test-only observation context. Production builds `SealedEvidence` from the
/// journal and cannot express an unnamed earlier step; tests need that shape.
extension ReleaseObservationContext {
    /// - Parameters:
    ///   - ownSealed: what *this* step sealed, for exercising the
    ///     "have I already succeeded?" short-circuits.
    ///   - sealedPredecessors: named earlier steps, applied in sorted key order.
    ///   - sealedByEarlierSteps: an unnamed earlier step, applied last and so
    ///     the nearest predecessor.
    init(
        attemptID: String? = nil,
        attemptStartedAt: String? = nil,
        attemptEvidence: [String: JSONValue] = [:],
        ownSealed: [String: JSONValue] = [:],
        sealedByEarlierSteps: [String: JSONValue] = [:],
        sealedPredecessors: [String: [String: JSONValue]] = [:]
    ) {
        var predecessors = sealedPredecessors.sorted { $0.key < $1.key }
            .map { (stepID: $0.key, evidence: $0.value) }
        if !sealedByEarlierSteps.isEmpty {
            predecessors.append((stepID: "earlier-step", evidence: sealedByEarlierSteps))
        }
        self.init(
            attemptID: attemptID,
            attemptStartedAt: attemptStartedAt,
            attemptEvidence: attemptEvidence,
            sealed: .init(own: ownSealed, predecessors: predecessors)
        )
    }
}
