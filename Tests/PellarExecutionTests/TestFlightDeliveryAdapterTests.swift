import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

private enum TestFlightFixtures {
    static let commit = "0123456789abcdef0123456789abcdef01234567"

    static func plan(
        groups: [ReleasePlan.TestFlightIntent.BetaGroup],
        review: ReleasePlan.TestFlightIntent.BetaReviewIntent = .none,
        whatToTest: [ReleasePlan.TestFlightIntent.WhatToTest]? = nil
    ) throws -> ReleasePlan {
        try ReleasePlanFactory.create(from: .init(
            createdAt: "2026-08-08T00:00:00Z",
            app: .init(id: "app-1", bundleIdentifier: "com.example.SampleApp"),
            release: .init(marketingVersion: "1.8.0", build: "12"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: "/tmp/PellarSample.xcarchive"),
            export: .init(optionsPath: "/tmp/InputExportOptions.plist"),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: commit, dirty: false),
            artifact: .init(
                path: "/tmp/PellarSample.ipa",
                sourceCommit: commit,
                bundleIdentifier: "com.example.SampleApp",
                marketingVersion: "1.8.0",
                build: "12"
            ),
            testFlight: .init(
                groups: groups,
                betaReviewIntent: review,
                reviewNotes: review == .submit ? "Review this build." : nil,
                reviewContact: review == .submit
                    ? .init(
                        firstName: "PellarSample", lastName: "Team",
                        email: "release@example.com", phone: "+1-555-0100"
                    ) : nil,
                whatToTest: review == .submit
                    ? whatToTest ?? [.init(locale: "en-US", text: "Exercise the release candidate.")] : [],
                reviewAccess: review == .submit ? .init(demoAccountRequired: false) : nil
            )
        ))
    }

    static func resource<T: Decodable & Sendable>(
        _ data: [String: Any], as: T.Type = T.self
    ) throws -> T {
        try JSONDecoder().decode(
            ASCSingleDocument<T>.self,
            from: JSONSerialization.data(withJSONObject: ["data": data])
        ).data
    }

    static func upload(buildID: String = "build-1") throws -> ASCBuildUploadResource {
        try resource([
            "type": "buildUploads", "id": "upload-1",
            "attributes": [
                "cfBundleShortVersionString": "1.8.0",
                "cfBundleVersion": "12",
                "platform": "IOS",
                "state": ["state": "COMPLETE"],
            ],
            "relationships": ["build": ["data": ["type": "builds", "id": buildID]]],
        ])
    }

    static func build(
        audience: String = "APP_STORE_ELIGIBLE",
        expired: Bool = false
    ) throws -> ASCBuildResource {
        try resource([
            "type": "builds", "id": "build-1",
            "attributes": [
                "version": "12", "processingState": "VALID", "expired": expired,
                "buildAudienceType": audience,
            ],
        ])
    }

    static func group(
        id: String,
        internal isInternal: Bool,
        automatic: Bool?
    ) throws -> ASCBetaGroupResource {
        var attributes: [String: Any] = [
            "name": id,
            "isInternalGroup": isInternal,
        ]
        if let automatic { attributes["hasAccessToAllBuilds"] = automatic }
        return try resource([
            "type": "betaGroups", "id": id,
            "attributes": attributes,
            "relationships": ["app": ["data": ["type": "apps", "id": "app-1"]]],
        ])
    }

    static func submission(state: String) throws -> ASCBetaAppReviewSubmissionResource {
        try resource([
            "type": "betaAppReviewSubmissions", "id": "review-1",
            "attributes": [
                "betaReviewState": state,
                "submittedDate": "2026-08-08T01:00:00Z",
            ],
            "relationships": ["build": ["data": ["type": "builds", "id": "build-1"]]],
        ])
    }

    static func detail(
        notes: String = "Review this build.",
        demoAccountRequired: Bool = false,
        demoAccountName: String? = nil
    ) throws
        -> ASCBetaAppReviewDetailResource
    {
        var attributes: [String: Any] = [
            "contactFirstName": "PellarSample", "contactLastName": "Team",
            "contactEmail": "release@example.com", "contactPhone": "+1-555-0100",
            "notes": notes, "demoAccountRequired": demoAccountRequired,
        ]
        if let demoAccountName { attributes["demoAccountName"] = demoAccountName }
        if demoAccountRequired { attributes["demoAccountPassword"] = "masked" }
        return try resource([
            "type": "betaAppReviewDetails", "id": "detail-1",
            "attributes": attributes,
        ])
    }

    static func buildLocalization(
        id: String = "what-1",
        locale: String = "en-US",
        whatsNew: String = "Exercise the release candidate."
    ) throws -> ASCBetaBuildLocalizationResource {
        try resource([
            "type": "betaBuildLocalizations", "id": id,
            "attributes": ["locale": locale, "whatsNew": whatsNew],
        ])
    }

    static func appLocalization() throws -> ASCBetaAppLocalizationResource {
        try resource([
            "type": "betaAppLocalizations", "id": "description-1",
            "attributes": ["locale": "en-US", "description": "Sample beta."],
        ])
    }

    static let context = ReleaseObservationContext(sealedByEarlierSteps: [
        "build_upload_id": .string("upload-1"),
        "remote_build_id": .string("build-1"),
    ])

    static func metadataAuthorization(plan: ReleasePlan) throws -> UserAuthorization {
        UserAuthorization(
            authorizationID: "metadata-auth",
            action: .syncBetaReviewMetadata,
            planHash: plan.planHash,
            buildUploadID: "upload-1",
            buildID: "build-1",
            targetIDs: ["app-1", "build-1"],
            metadataSHA256: try CanonicalJSON.sha256(of: plan.testFlight),
            authorizedAt: "2026-08-08T01:00:00Z"
        )
    }
}

private actor FakeTestFlightClient: TestFlightASCClienting {
    var upload: ASCBuildUploadResource
    var build: ASCBuildResource
    var groups: [String: ASCBetaGroupResource]
    var buildIDs: [String: [ASCResourceLinkage]]
    var submissions: [ASCBetaAppReviewSubmissionResource]
    var detail: ASCBetaAppReviewDetailResource
    var buildLocalizations: [ASCBetaBuildLocalizationResource]
    var appLocalizations: [ASCBetaAppLocalizationResource]
    var addCalls: [(String, String)] = []
    var assignmentRefusal: (group: String, status: Int)?
    func refuseAssignment(group: String, status: Int) { assignmentRefusal = (group, status) }
    var detailUpdates: [BetaReviewDetailUpdate] = []
    var createSubmissionCount = 0
    var failSubmissionCreate = false
    var submissionRefusal: OpsError?
    var loseSubmissionResponse = false
    var hiddenSubmission: ASCBetaAppReviewSubmissionResource?
    var rateLimitAddAfterSuccessfulWrites: Int?
    var rateLimitSubmission = false
    var rateLimitDetailUpdate = false
    var rateLimitCopy = false
    var detailRefusal: OpsError?
    var copyRefusal: OpsError?
    var ignoreDetailUpdate = false
    var buildLocalizationsAfterDetailUpdate: [ASCBetaBuildLocalizationResource]?
    var buildLocalizationWriteCount = 0
    var convergeCopyUpdates = false
    var afterCopyRead: (@Sendable () -> Void)?
    var afterCopyWrite: (@Sendable () -> Void)?

    init(
        upload: ASCBuildUploadResource,
        build: ASCBuildResource,
        groups: [String: ASCBetaGroupResource] = [:],
        buildIDs: [String: [ASCResourceLinkage]] = [:],
        submissions: [ASCBetaAppReviewSubmissionResource] = [],
        detail: ASCBetaAppReviewDetailResource? = nil
    ) throws {
        self.upload = upload
        self.build = build
        self.groups = groups
        self.buildIDs = buildIDs
        self.submissions = submissions
        self.detail = try detail ?? TestFlightFixtures.detail()
        self.buildLocalizations = [try TestFlightFixtures.buildLocalization()]
        self.appLocalizations = [try TestFlightFixtures.appLocalization()]
    }

    func getBuildUpload(id: String) async throws -> ASCBuildUploadResource { upload }
    func getBuild(id: String) async throws -> ASCBuildResource { build }
    func getBetaGroup(id: String) async throws -> ASCBetaGroupResource {
        guard let group = groups[id] else {
            throw OpsError(code: .remoteStateError, message: "missing group")
        }
        return group
    }
    func listBuildIDs(betaGroupID: String) async throws -> [ASCResourceLinkage] {
        buildIDs[betaGroupID] ?? []
    }
    func addBuild(id: String, toBetaGroupID groupID: String) async throws {
        if let refusal = assignmentRefusal, refusal.group == groupID {
            throw ASCClient.classify(.init(statusCode: refusal.status), path: "/v1/betaGroups/fixture/relationships/builds")
        }
        if let limit = rateLimitAddAfterSuccessfulWrites, addCalls.count >= limit {
            let body = Data(#"{"errors":[{"code":"ENTITY_ERROR","source":{"pointer":"/data/attributes/name"}},{"source":{"pointer":"/data/attributes/feedbackEnabled"}}]}"#.utf8)
            var failure = ASCClient.classify(.init(statusCode: 429, headers: ["retry-after": "17"], body: body),
                path: "/v1/betaGroups/fixture/relationships/builds")
            failure.details?["unreviewedDebug"] = "synthetic private detail"
            failure.message = "synthetic private message"
            throw failure
        }
        addCalls.append((id, groupID))
        buildIDs[groupID, default: []].append(.init(type: "builds", id: id))
    }
    func listBetaReviewSubmissions(buildID: String) async throws
        -> [ASCBetaAppReviewSubmissionResource] { submissions }
    var externalBuildState: String? = "READY_FOR_BETA_SUBMISSION"
    var submissionLinkageNull = true
    var revealSubmissionLinkageAfterRead = false
    var missingLinkageReadNumber: Int?
    var missingBuildDetailReadNumber: Int?
    var linkageReads = 0
    var buildDetailReads = 0
    func setExternalBuildState(_ value: String?) { externalBuildState = value }
    func setSubmissionLinkageNull(_ value: Bool) { submissionLinkageNull = value }
    func showSubmissionLinkageAfterNextRead() { revealSubmissionLinkageAfterRead = true }
    func omitSubmissionLinkage(onRead number: Int) { missingLinkageReadNumber = number }
    func omitBuildDetail(onRead number: Int) { missingBuildDetailReadNumber = number }
    func getBuildBetaDetail(buildID: String) async throws -> ASCBuildBetaDetailResource? {
        buildDetailReads += 1
        if buildDetailReads == missingBuildDetailReadNumber { return nil }
        var attributes: [String: Any] = [:]
        if let externalBuildState { attributes["externalBuildState"] = externalBuildState }
        return try TestFlightFixtures.resource([
            "type": "buildBetaDetails", "id": "detail-build-1", "attributes": attributes,
            "relationships": ["build": ["data": ["type": "builds", "id": buildID]]],
        ])
    }
    func getBetaReviewSubmissionLinkage(buildID: String) async throws -> ASCToOneRelationship? {
        linkageReads += 1
        if linkageReads == missingLinkageReadNumber { return nil }
        let data: Any = submissionLinkageNull ? NSNull() : ["type": "betaAppReviewSubmissions", "id": "review-1"]
        if revealSubmissionLinkageAfterRead {
            submissionLinkageNull = false
            revealSubmissionLinkageAfterRead = false
        }
        return try JSONDecoder().decode(ASCToOneRelationship.self,
            from: JSONSerialization.data(withJSONObject: ["data": data]))
    }
    func createBetaReviewSubmission(buildID: String) async throws
        -> ASCBetaAppReviewSubmissionResource
    {
        createSubmissionCount += 1
        if rateLimitSubmission {
            throw OpsError(
                code: .rateLimited,
                message: "fixture rate limit",
                details: ["httpStatus": .int(429), "retryAfterSeconds": .int(19)]
            )
        }
        if failSubmissionCreate {
            throw OpsError(code: .transportError, message: "fixture timeout")
        }
        if let submissionRefusal { throw submissionRefusal }
        let value = try TestFlightFixtures.submission(state: "WAITING_FOR_REVIEW")
        if loseSubmissionResponse {
            hiddenSubmission = value
            loseSubmissionResponse = false
            throw OpsError(code: .transportError, message: "fixture lost response after commit")
        }
        submissions = [value]
        return value
    }
    func getBetaAppReviewDetail(appID: String) async throws -> ASCBetaAppReviewDetailResource {
        detail
    }
    func updateBetaAppReviewDetail(id: String, update: BetaReviewDetailUpdate) async throws
        -> ASCBetaAppReviewDetailResource
    {
        if let detailRefusal { throw detailRefusal }
        if rateLimitDetailUpdate {
            throw OpsError(
                code: .rateLimited,
                message: "fixture rate limit",
                details: ["httpStatus": .int(429), "retryAfterSeconds": .int(13)]
            )
        }
        detailUpdates.append(update)
        if let next = buildLocalizationsAfterDetailUpdate {
            buildLocalizations = next
            buildLocalizationsAfterDetailUpdate = nil
        }
        if ignoreDetailUpdate { return detail }
        var attributes: [String: Any] = [
            "contactFirstName": update.contactFirstName,
            "contactLastName": update.contactLastName,
            "contactEmail": update.contactEmail,
            "contactPhone": update.contactPhone,
            "notes": update.notes,
            "demoAccountRequired": update.demoAccountRequired,
        ]
        if let name = update.demoAccountName { attributes["demoAccountName"] = name }
        if update.demoAccountRequired, update.demoAccountPassword != nil {
            attributes["demoAccountPassword"] = "masked"
        }
        detail = try TestFlightFixtures.resource([
            "type": "betaAppReviewDetails", "id": id, "attributes": attributes,
        ])
        return detail
    }
    func listBetaBuildLocalizations(buildID: String) async throws
        -> [ASCBetaBuildLocalizationResource] {
        afterCopyRead?()
        return buildLocalizations
    }
    func createBetaBuildLocalization(buildID: String, locale: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource {
        buildLocalizationWriteCount += 1
        return try TestFlightFixtures.buildLocalization()
    }
    func updateBetaBuildLocalization(id: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource {
        if let copyRefusal { throw copyRefusal }
        if rateLimitCopy {
            throw OpsError(code: .rateLimited, message: "fixture rate limit", details: ["retryAfterSeconds": .int(17)])
        }
        buildLocalizationWriteCount += 1
        if convergeCopyUpdates {
            buildLocalizations = try buildLocalizations.map { current in
                current.id == id ? try TestFlightFixtures.buildLocalization(
                    id: id, locale: current.attributes?.locale ?? "", whatsNew: whatsNew
                ) : current
            }
        }
        afterCopyWrite?()
        return try TestFlightFixtures.buildLocalization()
    }
    func listBetaAppLocalizations(appID: String) async throws
        -> [ASCBetaAppLocalizationResource] { appLocalizations }

    func recordedAdds() -> [(String, String)] { addCalls }
    func setRateLimitAdd(afterSuccessfulWrites: Int = 0) {
        rateLimitAddAfterSuccessfulWrites = afterSuccessfulWrites
    }
    func clearRateLimitAdd() { rateLimitAddAfterSuccessfulWrites = nil }
    func setGroupBuildIDs(_ ids: [ASCResourceLinkage], groupID: String) { buildIDs[groupID] = ids }
    func setRateLimitSubmission() { rateLimitSubmission = true }
    func setRateLimitDetailUpdate() { rateLimitDetailUpdate = true }
    func setRateLimitCopy(_ value: Bool) { rateLimitCopy = value }
    func setMetadataRefusal(_ error: OpsError, afterDetail: Bool) {
        if afterDetail { copyRefusal = error } else { detailRefusal = error }
    }
    func submissionWrites() -> Int { createSubmissionCount }
    func recordedDetailUpdates() -> [BetaReviewDetailUpdate] { detailUpdates }
    func setConvergeCopyUpdates() { convergeCopyUpdates = true }
    func setCopyRecoveryHooks(afterRead: (@Sendable () -> Void)? = nil,
        afterWrite: (@Sendable () -> Void)? = nil) {
        afterCopyRead = afterRead
        afterCopyWrite = afterWrite
    }
    func copyWrites() -> Int { buildLocalizationWriteCount }
    func setSubmissionFailure(_ value: Bool) { failSubmissionCreate = value }
    func setSubmissionRefusal(_ value: OpsError?) { submissionRefusal = value }
    func loseNextSubmissionResponse() { loseSubmissionResponse = true }
    func hiddenSubmissionID() -> String? { hiddenSubmission?.id }
    func revealHiddenSubmission() {
        if let hiddenSubmission { submissions = [hiddenSubmission] }
        hiddenSubmission = nil
    }
    func setIgnoreDetailUpdate(_ value: Bool) { ignoreDetailUpdate = value }
    func setSubmissions(_ values: [ASCBetaAppReviewSubmissionResource]) { submissions = values }
    func setBuildLocalizations(_ values: [ASCBetaBuildLocalizationResource]) {
        buildLocalizations = values
    }
    func setAppLocalizations(_ values: [ASCBetaAppLocalizationResource]) { appLocalizations = values }
    func setBuildLocalizationsAfterDetailUpdate(
        _ values: [ASCBetaBuildLocalizationResource]
    ) {
        buildLocalizationsAfterDetailUpdate = values
    }
    func localizationWrites() -> Int { buildLocalizationWriteCount }
}

private final class RecoveryGrantClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    func now() -> Date { lock.withLock { date } }
    func advance(seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}

private struct FixedReviewSecrets: ReviewSecretProviding {
    let name: String
    let password: String

    func reviewAccount(
        for locator: ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator
    ) throws -> (name: String, password: String) { (name, password) }
}

private struct InvalidReviewSecrets: ReviewSecretProviding {
    func reviewAccount(
        for locator: ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator
    ) throws -> (name: String, password: String) {
        throw OpsError(code: .configurationError, message: "invalid review login")
    }
}

private struct CancelledReviewSecrets: ReviewSecretProviding {
    let urlCancellation: Bool
    func reviewAccount(
        for locator: ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator
    ) async throws -> (name: String, password: String) {
        await Task.yield()
        if urlCancellation { throw URLError(.cancelled) }
        throw CancellationError()
    }
}

private struct SealedTestFlightPrefixAdapter: ReleaseExecutionAdapter {
    let supportedKinds: Set<ReleasePlan.StepKind> = [
        .archive, .export, .validateArtifact, .upload, .waitForBuildProcessing,
        .syncBetaReviewMetadata, .submitBetaReview,
    ]
    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety { .safeToRepeat }
    func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepObservation {
        .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Fixture needs journal context.")
    }
    func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
    }
    func apply(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String, artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepApplication {
        .init(state: .failed, message: "Fixture prefix is already sealed.")
    }
}

private struct SealedBetaCopyPrefixAdapter: ReleaseExecutionAdapter {
    let supportedKinds: Set<ReleasePlan.StepKind> = [.archive, .export, .validateArtifact, .upload, .waitForBuildProcessing]
    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety { .safeToRepeat }
    func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepObservation {
        .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Fixture requires journal context.")
    }
    func observe(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, artifactFingerprint: ReleaseArtifactFingerprint?, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        .init(state: .satisfied, confidence: .definitive, evidence: context.sealed.own)
    }
    func apply(plan: ReleasePlan, step: ReleasePlan.ReleaseStep, attemptID: String, artifactFingerprint: ReleaseArtifactFingerprint?) async throws -> ReleaseStepApplication {
        .init(state: .failed, message: "Fixture prefix is sealed.")
    }
}

@Suite("TestFlight delivery reconcile")
struct TestFlightDeliveryAdapterTests {
    @Test("visible internal automatic group is complete without an assignment write")
    func automaticInternalVisible() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "alpha", audience: .internal, distribution: .automatic
        )
        let plan = try TestFlightFixtures.plan(groups: [target])
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(audience: "INTERNAL_ONLY"),
            groups: ["alpha": TestFlightFixtures.group(id: "alpha", internal: true, automatic: true)],
            buildIDs: ["alpha": [.init(type: "builds", id: "build-1")]]
        )
        let step = try #require(plan.steps.first { $0.id == "distribute-internal-testflight" })
        let observed = try await TestFlightDistributionAdapter(client: client).observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )
        #expect(observed.state == .satisfied)
        #expect(observed.evidence["group_visibility"] == .string("visible"))
        #expect(await client.recordedAdds().isEmpty)
    }

    @Test("automatic internal group waits for official visibility and never writes")
    func automaticInternalWaits() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "alpha", audience: .internal, distribution: .automatic
        )
        let plan = try TestFlightFixtures.plan(groups: [target])
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(audience: "INTERNAL_ONLY"),
            groups: ["alpha": TestFlightFixtures.group(id: "alpha", internal: true, automatic: true)]
        )
        let adapter = TestFlightDistributionAdapter(client: client)
        let step = try #require(plan.steps.first { $0.id == "distribute-internal-testflight" })
        let observed = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )
        #expect(observed.state == .waiting)
        #expect(await client.recordedAdds().isEmpty)
    }

    @Test("a sealed manual internal target cannot dispatch through release delivery even with a matching grant")
    func sealedManualInternalGroup() async throws {
        let automatic = try TestFlightFixtures.plan(groups: [.init(id: "alpha", audience: .internal, distribution: .automatic)])
        var object = try CanonicalJSON.object(from: automatic)
        var testFlight = try CanonicalJSON.object(from: automatic.testFlight)
        testFlight["groups"] = [["id": "alpha", "audience": "internal", "distribution": "manual"]]
        object["testFlight"] = .object(testFlight)
        object.removeValue(forKey: "planHash")
        object["planHash"] = .string(try CanonicalJSON.sha256(of: JSONValue.object(object)))
        let sealed = try CanonicalJSON.data(for: JSONValue.object(object))
        #expect(throws: ReleasePlanValidationError.self) { try ReleasePlanFile.decodePlan(sealed) }
        let plan = try JSONDecoder().decode(ReleasePlan.self, from: sealed)
        let step = try #require(plan.steps.first { $0.id == "distribute-internal-testflight" })
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(),
            groups: ["alpha": TestFlightFixtures.group(id: "alpha", internal: true, automatic: false)])
        let auth = UserAuthorization(authorizationID: "consent", action: .assignBetaGroups, planHash: plan.planHash,
            buildUploadID: "upload-1", buildID: "build-1", targetIDs: ["alpha"], authorizedAt: "2026-08-08T01:00:00Z")
        let adapter = TestFlightDistributionAdapter(client: client, authorizations: [auth])
        let observed = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context)
        #expect(observed.state == .failed)
        let applied = await adapter.applyAuthorized(plan: plan, step: step, attemptID: "blocked")
        #expect(applied.state == .failed)
        #expect(await client.recordedAdds().isEmpty)
    }

    @Test("manual assignment recovery requests the full authorized group set when some links already exist")
    func manualRecoveryScope() async throws {
        let targets = ["a", "b"].map { ReleasePlan.TestFlightIntent.BetaGroup(id: $0, audience: .external, distribution: .manual) }
        let plan = try TestFlightFixtures.plan(groups: targets, review: .submit)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(),
            groups: Dictionary(uniqueKeysWithValues: targets.map { ($0.id, try TestFlightFixtures.group(id: $0.id, internal: false, automatic: false)) }),
            buildIDs: ["a": [.init(type: "builds", id: "build-1")]],
            submissions: [TestFlightFixtures.submission(state: "APPROVED")])
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let observed = try await TestFlightDistributionAdapter(client: client).observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context)
        #expect(observed.state == .unknown)
        #expect(observed.recoverySuggestion?.contains("all manual groups a, b") == true)
        #expect(await client.recordedAdds().isEmpty)
    }

    @Test("Apple decides manual assignment and a refusal after partial acceptance stays unresolved", arguments: [("a", 403), ("a", 422), ("b", 422)])
    func manualAssignmentRefusal(group: String, status: Int) async throws {
        let targets = ["a", "b"].map { ReleasePlan.TestFlightIntent.BetaGroup(id: $0, audience: .external, distribution: .manual) }
        let plan = try TestFlightFixtures.plan(groups: targets, review: .submit)
        let auth = UserAuthorization(authorizationID: "consent", action: .assignBetaGroups, planHash: plan.planHash,
            buildUploadID: "upload-1", buildID: "build-1", targetIDs: ["a", "b"], authorizedAt: "2026-08-08T01:00:00Z")
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(),
            groups: Dictionary(uniqueKeysWithValues: targets.map { ($0.id, try TestFlightFixtures.group(id: $0.id, internal: false, automatic: false)) }),
            submissions: [TestFlightFixtures.submission(state: "APPROVED")])
        await client.refuseAssignment(group: group, status: status)
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let adapter = TestFlightDistributionAdapter(client: client, authorizations: [auth])
        let result = await adapter.applyAuthorized(plan: plan, step: step, attemptID: "manual")
        #expect(result.state == (group == "a" ? .abortedBeforeWrite : .unknown))
        #expect(result.evidence["httpStatus"] == .int(status) && result.evidence["refused_group_id"] == .string(group))
        #expect(await client.recordedAdds().count == (group == "a" ? 0 : 1))
    }

    @Test("manual internal targets fail before release, even alongside automatic groups")
    func manualInternalReleaseRejected() {
        #expect {
            _ = try TestFlightFixtures.plan(groups: [
                .init(id: "alpha", audience: .internal, distribution: .automatic),
                .init(id: "beta", audience: .internal, distribution: .manual)
            ])
        } throws: { error in
            guard let validation = error as? ReleasePlanValidationError else { return false }
            return validation.issues.contains { $0.contains("automatic internal distribution") }
        }
    }

    @Test("external groups without review fail at plan creation")
    func impossibleDistributionPlansFailClosed() {
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try TestFlightFixtures.plan(groups: [
                .init(id: "external", audience: .external, distribution: .manual)
            ])
        }
    }

    @Test("external delivery rejects INTERNAL_ONLY builds before review or assignment")
    func externalRequiresEligibleBuild() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "external", audience: .external, distribution: .manual
        )
        let plan = try TestFlightFixtures.plan(groups: [target], review: .submit)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(audience: "INTERNAL_ONLY"),
            groups: ["external": TestFlightFixtures.group(id: "external", internal: false, automatic: false)]
        )
        let adapter = TestFlightDistributionAdapter(client: client)
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let observed = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )
        #expect(observed.state == .failed)
        #expect(observed.evidence["build_audience_type"] == .string("INTERNAL_ONLY"))
    }

    @Test("partial assignment provides proof only for missing groups")
    func partialAssignmentRecoveryProof() async throws {
        let targets = ["external-a", "external-b"].map {
            ReleasePlan.TestFlightIntent.BetaGroup(id: $0, audience: .external, distribution: .manual)
        }
        let plan = try TestFlightFixtures.plan(groups: targets, review: .submit)
        let auth = UserAuthorization(authorizationID: "auth", action: .assignBetaGroups,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: targets.map(\.id), authorizedAt: "2026-08-08T01:00:00Z")
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(),
            groups: Dictionary(uniqueKeysWithValues: targets.map { ($0.id, try TestFlightFixtures.group(id: $0.id, internal: false, automatic: false)) }),
            submissions: [TestFlightFixtures.submission(state: "APPROVED")])
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let adapter = TestFlightDistributionAdapter(client: client, authorizations: [auth], now: clock.now)
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let initial = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context)
        await client.setRateLimitAdd(afterSuccessfulWrites: 1)
        let partial = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil)
        #expect(partial.state == .unknown)
        var attemptEvidence = partial.evidence
        attemptEvidence["attempt_id"] = .string("attempt")
        attemptEvidence["_ops_initial_observation"] = .object(initial.evidence)
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: attemptEvidence,
                                                sealed: TestFlightFixtures.context.sealed)
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: context).state == .waiting)
        clock.advance(17)
        let observed = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(observed.recoveryProof?.attemptID == "attempt")
        await client.clearRateLimitAdd()
        #expect(try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil, context: context).state == .accepted)
        let ids = await client.recordedAdds().map { $0.1 }
        #expect(ids == ["external-a", "external-b"])
    }

    @Test("journal recovery fills only the missing group after a partial 429")
    func journalResumesPartialGroupAssignment() async throws {
        let targets = ["external-a", "external-b"].map {
            ReleasePlan.TestFlightIntent.BetaGroup(id: $0, audience: .external, distribution: .manual)
        }
        let plan = try TestFlightFixtures.plan(groups: targets, review: .submit)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store, until: .syncBetaReviewMetadata)
        let metadata = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let submit = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        _ = try store.append(.init(kind: .stepSucceeded, stepID: metadata.id, evidence: [
            "build_upload_id": .string("upload-1"), "remote_build_id": .string("build-1"),
            "planned_review_metadata_hash": .string(try CanonicalJSON.sha256(of: plan.testFlight)),
            "review_metadata_observation": .string("nonsecret_fields_matched"),
        ]), boundTo: plan, at: AppStoreFixtures.now)
        _ = try store.append(.init(kind: .stepSucceeded, stepID: submit.id, evidence: [
            "build_upload_id": .string("upload-1"), "remote_build_id": .string("build-1"),
            "beta_review_submission_id": .string("review-1"), "beta_review_state": .string("APPROVED"),
            "submitted_at": .string("2026-08-08T01:00:00Z"),
        ]), boundTo: plan, at: AppStoreFixtures.now)
        let auth = UserAuthorization(authorizationID: "auth", action: .assignBetaGroups,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: targets.map(\.id), authorizedAt: "2026-08-08T01:00:00Z")
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(),
            groups: Dictionary(uniqueKeysWithValues: targets.map { ($0.id, try TestFlightFixtures.group(id: $0.id, internal: false, automatic: false)) }),
            submissions: [TestFlightFixtures.submission(state: "APPROVED")])
        await client.setRateLimitAdd(afterSuccessfulWrites: 1)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([
            SealedTestFlightPrefixAdapter(), TestFlightDistributionAdapter(client: client, authorizations: [auth], now: clock.now)
        ]), clock: clock, artifactVerifier: PassingArtifactVerifier())
        #expect(try await engine.resume().status == .unknown)
        let unknown = try #require(store.load(boundTo: plan).events.last { $0.kind == .stepUnknown })
        #expect(unknown.evidence["retryAfterSeconds"] == .int(17))
        #expect(unknown.evidence["path"] == nil && unknown.evidence["unreviewedDebug"] == nil)
        #expect(unknown.evidence["ascDiagnostics"] == .array([["code": "ENTITY_ERROR", "pointer": "/data/attributes/name"]]))
        await client.clearRateLimitAdd()
        #expect(try await engine.resume().status == .waiting)
        #expect(await client.recordedAdds().count == 1)
        clock.advance(17)
        #expect(try await engine.resume().status == .completed)
        #expect(await client.recordedAdds().map { $0.1 } == ["external-a", "external-b"])
        let starts = try store.load(boundTo: plan).events.filter { $0.kind == .applyStarted && $0.stepID == "distribute-testflight" }
        #expect(starts.count == 2)
        #expect(Set(starts.compactMap(\.attemptID)).count == 1)
    }

    @Test("an empty review list after ambiguous POST cannot authorize a repeat")
    func emptyListDoesNotProveSubmissionAbsent() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = UserAuthorization(authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z")
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        let adapter = BetaReviewAdapter(client: client, authorization: auth)
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        let context = ReleaseObservationContext(attemptID: "attempt", attemptStartedAt: "2026-08-08T01:00:00.000Z",
            attemptEvidence: ["attempt_id": .string("attempt")], sealed: TestFlightFixtures.context.sealed)
        let observed = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(observed.state == .unknown || observed.state == .waiting)
        #expect(observed.recoveryProof == nil)
    }

    @Test("a previously visible group disappearing blocks recovery")
    func removedGroupBlocksRecovery() async throws {
        let targets = ["external-a", "external-b"].map {
            ReleasePlan.TestFlightIntent.BetaGroup(id: $0, audience: .external, distribution: .manual)
        }
        let plan = try TestFlightFixtures.plan(groups: targets, review: .submit)
        let auth = UserAuthorization(authorizationID: "auth", action: .assignBetaGroups,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: targets.map(\.id), authorizedAt: "2026-08-08T01:00:00Z")
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(),
            groups: Dictionary(uniqueKeysWithValues: targets.map { ($0.id, try TestFlightFixtures.group(id: $0.id, internal: false, automatic: false)) }),
            buildIDs: ["external-a": [.init(type: "builds", id: "build-1")]],
            submissions: [TestFlightFixtures.submission(state: "APPROVED")])
        let adapter = TestFlightDistributionAdapter(client: client, authorizations: [auth])
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let initial = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context)
        await client.setGroupBuildIDs([], groupID: "external-a")
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: [
            "attempt_id": .string("attempt"), "_ops_initial_observation": .object(initial.evidence)
        ], sealed: TestFlightFixtures.context.sealed)
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: context).recoveryProof == nil)
        #expect(try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil, context: context).state == .unknown)
        #expect(await client.recordedAdds().isEmpty)
    }

    @Test("empty submission list requires explicit null linkage and ready external build state")
    func absentSubmissionNeedsIndependentEvidence() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = UserAuthorization(authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z")
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        let adapter = BetaReviewAdapter(client: client, authorization: auth)
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        await client.setExternalBuildState("WAITING_FOR_BETA_REVIEW")
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context).state == .waiting)
        #expect(try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil).state == .unknown)
        await client.setExternalBuildState("READY_FOR_BETA_SUBMISSION")
        await client.setSubmissionLinkageNull(false)
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context).state == .unknown)
        #expect(try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil).state == .unknown)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("a submission for another build is never accepted as this build's review")
    func mismatchedSubmissionIsNotAccepted() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = UserAuthorization(authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z")
        let wrong: ASCBetaAppReviewSubmissionResource = try TestFlightFixtures.resource([
            "type": "betaAppReviewSubmissions", "id": "review-wrong",
            "attributes": ["betaReviewState": "APPROVED"],
            "relationships": ["build": ["data": ["type": "builds", "id": "other-build"]]],
        ])
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(), submissions: [wrong])
        let adapter = BetaReviewAdapter(client: client, authorization: auth)
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        #expect(try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context).state == .unknown)
        #expect(try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil).state == .unknown)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("ambiguous submission waits then provides exact read-only instructions without POST")
    func ambiguousSubmissionWaitWindow() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = UserAuthorization(authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z")
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        let context = ReleaseObservationContext(attemptID: "attempt", attemptStartedAt: "2026-08-08T01:00:00.000Z",
            attemptEvidence: ["attempt_id": .string("attempt")], sealed: TestFlightFixtures.context.sealed)
        let parser = ISO8601DateFormatter()
        let start = try #require(parser.date(from: "2026-08-08T01:00:00Z"))
        let early = BetaReviewAdapter(client: client, authorization: auth, now: { start.addingTimeInterval(30) })
        let waiting = try await early.observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(waiting.state == .waiting)
        #expect(waiting.retryAfterSeconds == 90)
        let later = BetaReviewAdapter(client: client, authorization: auth, now: { start.addingTimeInterval(121) })
        let unknown = try await later.observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(unknown.state == .unknown)
        #expect(unknown.recoverySuggestion?.contains("pellar run reconcile") == true)
        #expect(unknown.recoverySuggestion?.contains("build-1") == true)
        #expect(try await later.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil, context: context).state == .unknown)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("submission guidance treats absence as inconclusive and retains prior positives", arguments: ["missing", "ready", "observed"])
    func submissionRecoveryGuidance(_ scenario: String) async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        var evidence: [String: JSONValue] = ["attempt_id": .string("pending-attempt")]
        if scenario == "ready" { evidence["external_build_state"] = .string("READY_FOR_BETA_SUBMISSION") }
        if scenario == "observed" { evidence["beta_review_submission_observed"] = .bool(true) }
        let context = ReleaseObservationContext(attemptID: "pending-attempt",
            attemptStartedAt: "2026-08-08T00:00:00.000Z", attemptEvidence: evidence,
            sealed: TestFlightFixtures.context.sealed)
        let observedAt = try #require(ISO8601DateFormatter().date(from: "2026-08-09T00:00:00Z"))
        let adapter = BetaReviewAdapter(client: client, now: { observedAt })
        let observation = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(observation.state == .unknown)
        let guidance = try #require(observation.recoverySuggestion)
        #expect(guidance.contains("build-1") && guidance.contains("Do not resend the POST"))
        #expect(guidance.contains("pellar run reconcile"))
        #expect(guidance.contains(scenario == "observed" ? "already reported a submission" : "original POST may have succeeded"))
        #expect(await client.submissionWrites() == 0)
    }

    enum ReviewReadback: CaseIterable {
        case absent, acceptedButHidden, submissionList, relationship, buildInReview, buildReadyForTesting, relationshipAfterRead
    }

    @Test("ambiguous Beta Review attempts only observe even when every readback reports absence",
          arguments: ReviewReadback.allCases)
    func journalBetaSubmissionRecovery(_ readback: ReviewReadback) async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store, until: .syncBetaReviewMetadata)
        let auth = UserAuthorization(authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z")
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let metadata = try TestFlightFixtures.metadataAuthorization(plan: plan)
        func engine() throws -> ReleaseExecutionEngine {
            ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([
                SealedBetaCopyPrefixAdapter(), BetaReviewAdapter(client: client, authorizations: [metadata, auth],
                    now: clock.now),
            ]), clock: clock, artifactVerifier: PassingArtifactVerifier())
        }
        if readback == .acceptedButHidden { await client.loseNextSubmissionResponse() }
        else { await client.setSubmissionFailure(true) }
        let first = try await engine().resume()
        #expect(first.status == .unknown)
        #expect(first.currentStepID == "submit-beta-review", "\(first.recoverySuggestion ?? "")")
        #expect(first.latestEvidence["submit-beta-review"]?["error_code"] == .string("transport_error"))
        let stepID = "submit-beta-review"
        let attempt = try #require(store.load(boundTo: plan).events.last { $0.kind == .applyStarted }?.attemptID)
        await client.setSubmissionFailure(false)
        clock.advance(121)
        #expect(try await engine().resume().status == .unknown)
        #expect(await client.submissionWrites() == 1)
        func recover() async throws -> ReleaseMachineState {
            try await engine().resumeRecovery(stepID: stepID, attemptID: attempt)
        }

        switch readback {
        case .absent, .acceptedButHidden:
            #expect(await client.hiddenSubmissionID() == (readback == .acceptedButHidden ? "review-1" : nil))
            let result = try await recover()
            #expect(result.status == .unknown)
            #expect(result.latestEvidence[stepID]?["beta_review_state"] != .string("NOT_SUBMITTED"))
            #expect(await client.submissionWrites() == 1)
            if readback == .acceptedButHidden {
                await client.revealHiddenSubmission()
                let appeared = try await engine().reconcile()
                #expect(appeared.status == .waiting)
                #expect(appeared.latestEvidence[stepID]?["beta_review_submission_id"] == .string("review-1"))
                await client.setSubmissions([try TestFlightFixtures.submission(state: "APPROVED")])
                let reconciled = try await engine().reconcile()
                #expect(reconciled.evidence[stepID]?["beta_review_state"] == .string("APPROVED"))
            }
            #expect(await client.submissionWrites() == 1)
            let events = try store.load(boundTo: plan).events.filter { $0.stepID == stepID }
            #expect(events.filter { $0.kind == .applyStarted }.compactMap(\.attemptID) == [attempt])
            #expect(!events.contains { $0.kind == .applyAccepted })
            return
        case .submissionList:
            await client.setSubmissions([try TestFlightFixtures.submission(state: "WAITING_FOR_REVIEW")])
            #expect(try await engine().resume().status == .waiting)
            await client.setSubmissions([])
        case .relationship:
            await client.setSubmissionLinkageNull(false)
            #expect(try await recover().status == .unknown)
            await client.setSubmissionLinkageNull(true)
        case .buildInReview, .buildReadyForTesting:
            let inReview = readback == .buildInReview
            await client.setExternalBuildState(inReview ? "IN_BETA_REVIEW" : "READY_FOR_BETA_TESTING")
            #expect(try await recover().status == (inReview ? .waiting : .unknown))
            await client.setExternalBuildState("READY_FOR_BETA_SUBMISSION")
        case .relationshipAfterRead:
            await client.showSubmissionLinkageAfterNextRead()
            #expect(try await recover().status == .unknown)
            #expect(try await recover().latestEvidence[stepID]?["beta_review_submission_id"] == .string("review-1"))
            await client.setSubmissionLinkageNull(true)
            clock.advance(121)
        }

        #expect(try await engine().resume().status == .unknown)
        let refused = try await recover()
        #expect(refused.status == .unknown)
        #expect(await client.submissionWrites() == 1)
        let evidence = refused.latestEvidence[stepID]
        if readback == .buildInReview || readback == .buildReadyForTesting {
            #expect(evidence?["beta_review_submission_observed"] == .bool(true))
        } else {
            #expect(evidence?["beta_review_submission_id"] == .string("review-1"))
        }
        let events = try store.load(boundTo: plan).events.filter { $0.stepID == stepID }
        #expect(events.filter { $0.kind == .applyStarted }.compactMap(\.attemptID) == [attempt])
        #expect(!events.contains { $0.kind == .applyAccepted })
    }

    enum NoSubmissionEffect: CaseIterable {
        case forbidden, missingLinkage, missingBuildDetail
    }

    @Test("a definite submission refusal or read failure before the POST permits a fresh attempt",
          arguments: NoSubmissionEffect.allCases)
    func betaSubmissionResumesAfterNoEffect(_ failure: NoSubmissionEffect) async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store, until: .syncBetaReviewMetadata)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        switch failure {
        case .forbidden:
            await client.setSubmissionRefusal(ASCClient.classify(.init(statusCode: 403, headers: [:], body: Data()),
                path: "/v1/betaAppReviewSubmissions"))
        case .missingLinkage:
            await client.omitSubmissionLinkage(onRead: 2)
        case .missingBuildDetail:
            await client.omitBuildDetail(onRead: 2)
        }
        let auth = UserAuthorization(authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z")
        let metadata = try TestFlightFixtures.metadataAuthorization(plan: plan)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([
            SealedBetaCopyPrefixAdapter(), BetaReviewAdapter(client: client, authorizations: [metadata, auth], now: clock.now),
        ]), clock: clock, artifactVerifier: PassingArtifactVerifier())

        let stepID = "submit-beta-review"
        let stopped = try await engine.resume()
        #expect(stopped.status == .unknown && stopped.currentStepID == stepID)
        let refusedRequests = failure == .forbidden ? 1 : 0
        #expect(await client.submissionWrites() == refusedRequests)
        let prior = try store.load(boundTo: plan).events.filter { $0.stepID == stepID }
        let closed = try #require(prior.first { $0.kind == .stepWaiting && $0.retryAfterSeconds == 0 })
        let firstID = try #require(prior.first { $0.kind == .applyStarted }?.attemptID)
        #expect(closed.attemptID == firstID)
        #expect(closed.evidence["httpStatus"] == (failure == .forbidden ? .int(403) : nil))

        await client.setSubmissionRefusal(nil)
        #expect(try await engine.resume().status == .waiting)
        #expect(await client.submissionWrites() == refusedRequests + 1)
        let attempts = try store.load(boundTo: plan).events.filter { $0.stepID == stepID && $0.kind == .applyStarted }
        #expect(attempts.count == 2)
        #expect(attempts.last?.attemptID != firstID)
    }

    @Test("approved external group uses authorized idempotent assignment")
    func approvedExternalAssignment() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "external", audience: .external, distribution: .manual
        )
        let plan = try TestFlightFixtures.plan(groups: [target], review: .submit)
        let auth = UserAuthorization(
            authorizationID: "auth-external", action: .assignBetaGroups,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["external"], authorizedAt: "2026-08-08T01:00:00Z"
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            groups: ["external": TestFlightFixtures.group(id: "external", internal: false, automatic: nil)],
            submissions: [TestFlightFixtures.submission(state: "APPROVED")]
        )
        let adapter = TestFlightDistributionAdapter(client: client, authorizations: [auth])
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        #expect((try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )).state == .notSatisfied)
        #expect((try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt-1", artifactFingerprint: nil
        )).state == .accepted)
        #expect((try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt-2", artifactFingerprint: nil
        )).state == .accepted)
        #expect(await client.recordedAdds().count == 1)
        #expect((try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )).state == .satisfied)
    }

    @Test("rate-limited group assignment is deferred with retry evidence")
    func rateLimitedGroupAssignment() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "external", audience: .external, distribution: .manual
        )
        let plan = try TestFlightFixtures.plan(groups: [target], review: .submit)
        let auth = UserAuthorization(
            authorizationID: "auth-external", action: .assignBetaGroups,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["external"], authorizedAt: "2026-08-08T01:00:00Z"
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            groups: [
                "external": TestFlightFixtures.group(
                    id: "external", internal: false, automatic: false
                )
            ],
            submissions: [TestFlightFixtures.submission(state: "APPROVED")]
        )
        await client.setRateLimitAdd()
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let applied = try await TestFlightDistributionAdapter(
            client: client, authorizations: [auth]
        ).apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil)

        #expect(applied.state == .deferred)
        #expect(applied.retryAfterSeconds == 17)
        #expect(applied.evidence["httpStatus"] == .int(429))
        #expect(applied.evidence["path"] == nil && applied.evidence["unreviewedDebug"] == nil)
        #expect(applied.message?.contains("synthetic private message") == false)
        #expect(await client.recordedAdds().isEmpty)
    }

    @Test("rate limit after an earlier group write is ambiguous, never deferred")
    func partialRateLimitedGroupAssignment() async throws {
        let targets = ["external-a", "external-b"].map {
            ReleasePlan.TestFlightIntent.BetaGroup(
                id: $0, audience: .external, distribution: .manual
            )
        }
        let plan = try TestFlightFixtures.plan(groups: targets, review: .submit)
        let auth = UserAuthorization(
            authorizationID: "auth-external", action: .assignBetaGroups,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: targets.map(\.id), authorizedAt: "2026-08-08T01:00:00Z"
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            groups: Dictionary(uniqueKeysWithValues: targets.map {
                ($0.id, try TestFlightFixtures.group(
                    id: $0.id, internal: false, automatic: false
                ))
            }),
            submissions: [TestFlightFixtures.submission(state: "APPROVED")]
        )
        await client.setRateLimitAdd(afterSuccessfulWrites: 1)
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let applied = try await TestFlightDistributionAdapter(
            client: client, authorizations: [auth]
        ).apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil)

        #expect(applied.state == .unknown)
        #expect(applied.evidence["httpStatus"] == .int(429))
        #expect(await client.recordedAdds().count == 1)
    }

    @Test("authorization identity mismatch never writes")
    func authorizationMismatchNoWrite() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "external", audience: .external, distribution: .manual
        )
        let plan = try TestFlightFixtures.plan(groups: [target], review: .submit)
        let bad = UserAuthorization(
            authorizationID: "bad", action: .assignBetaGroups,
            planHash: String(repeating: "0", count: 64),
            buildUploadID: "wrong-upload", buildID: "wrong-build",
            targetIDs: ["other"], authorizedAt: "2026-08-08T01:00:00Z"
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            groups: ["external": TestFlightFixtures.group(id: "external", internal: false, automatic: false)],
            submissions: [TestFlightFixtures.submission(state: "APPROVED")]
        )
        let adapter = TestFlightDistributionAdapter(client: client, authorizations: [bad])
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        #expect((try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )).state == .unknown)
        // A mismatched grant is repairable and nothing was sent, so the attempt closes with its identity.
        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )
        #expect(applied.state == .abortedBeforeWrite)
        #expect(applied.evidence["plan_hash"] == .string(plan.planHash))
        #expect(applied.evidence["target_ids"] == .array([.string("external")]))
        #expect(applied.recoverySuggestion?.isEmpty == false)
        #expect(await client.recordedAdds().isEmpty)
    }

    @Test("missing authorization does not hide an eligible TestFlight assignment")
    func missingAssignmentAuthorizationStillObservesEligibility() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "external", audience: .external, distribution: .manual
        )
        let plan = try TestFlightFixtures.plan(groups: [target], review: .submit)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            groups: [
                "external": TestFlightFixtures.group(
                    id: "external", internal: false, automatic: false
                )
            ],
            submissions: [TestFlightFixtures.submission(state: "APPROVED")]
        )
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let observed = try await TestFlightDistributionAdapter(client: client).observe(
            plan: plan,
            step: step,
            artifactFingerprint: nil,
            context: TestFlightFixtures.context
        )
        // An ungranted assignment must not carry the engine's apply signal; its evidence stays visible.
        #expect(observed.state == .unknown)
        #expect(observed.confidence == .unknown)
        #expect(observed.evidence["group_visibility"] == .string("missing"))
        #expect(observed.evidence["beta_review_state"] == .string("APPROVED"))
        #expect(observed.recoverySuggestion?.contains("assign_beta_groups") == true)
        #expect(await client.recordedAdds().isEmpty)
    }

    @Test("duplicate group linkage fails closed")
    func duplicateGroupLinkage() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "alpha", audience: .internal, distribution: .automatic
        )
        let plan = try TestFlightFixtures.plan(groups: [target])
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(audience: "INTERNAL_ONLY"),
            groups: ["alpha": TestFlightFixtures.group(id: "alpha", internal: true, automatic: true)],
            buildIDs: ["alpha": [
                .init(type: "builds", id: "build-1"), .init(type: "builds", id: "build-1"),
            ]]
        )
        let step = try #require(plan.steps.first { $0.id == "distribute-internal-testflight" })
        #expect((try await TestFlightDistributionAdapter(client: client).observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )).state == .unknown)
    }

    @Test("group identity mismatch fails closed before assignment")
    func groupIdentityMismatch() async throws {
        let target = ReleasePlan.TestFlightIntent.BetaGroup(
            id: "external", audience: .external, distribution: .manual
        )
        let plan = try TestFlightFixtures.plan(groups: [target], review: .submit)
        let wrongAudience = try TestFlightFixtures.group(
            id: "external", internal: true, automatic: false
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(),
            groups: ["external": wrongAudience],
            submissions: [TestFlightFixtures.submission(state: "APPROVED")]
        )
        let step = try #require(plan.steps.first { $0.id == "distribute-testflight" })
        let observed = try await TestFlightDistributionAdapter(client: client).observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )
        #expect(observed.state == .unknown)
        #expect(observed.evidence["identity_mismatch_group_id"] == .string("external"))
    }

    @Test(arguments: [
        ("WAITING_FOR_REVIEW", ReleaseStepObservation.State.waiting),
        ("IN_REVIEW", ReleaseStepObservation.State.waiting),
        ("REJECTED", ReleaseStepObservation.State.failed),
    ])
    func betaReviewNonApprovedStates(raw: String, expected: ReleaseStepObservation.State) async throws {
        let plan = try TestFlightFixtures.plan(
            groups: [.init(id: "external", audience: .external, distribution: .manual)],
            review: .submit
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            submissions: [TestFlightFixtures.submission(state: raw)]
        )
        let adapter = BetaReviewAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        let observed = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )
        #expect(observed.state == expected)
    }

    @Test("approved review is complete without requiring metadata or credentials again")
    func approvedReview() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            submissions: [TestFlightFixtures.submission(state: "APPROVED")]
        )
        let adapter = BetaReviewAdapter(client: client)
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        let observed = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )
        #expect(observed.state == .satisfied)
        #expect(observed.evidence["beta_review_state"] == .string("APPROVED"))
    }

    @Test("expired build and duplicate submissions are terminal or ambiguous without writes")
    func expiredAndDuplicateReview() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        let expiredClient = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(expired: true)
        )
        #expect((try await BetaReviewAdapter(client: expiredClient).observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )).state == .failed)

        let duplicateClient = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build(),
            submissions: [
                TestFlightFixtures.submission(state: "WAITING_FOR_REVIEW"),
                TestFlightFixtures.submission(state: "APPROVED"),
            ]
        )
        #expect((try await BetaReviewAdapter(client: duplicateClient).observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )).state == .unknown)
        #expect(await duplicateClient.submissionWrites() == 0)
    }

    @Test("authorized review submission creates only the submission")
    func authorizedReviewSubmission() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = UserAuthorization(
            authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z"
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        let adapter = BetaReviewAdapter(client: client, authorization: auth)
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        let observed = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )
        #expect(observed.state == .notSatisfied)
        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt-review", artifactFingerprint: nil
        )
        #expect(applied.state == .accepted)
        #expect(await client.submissionWrites() == 1)
        #expect(await client.recordedDetailUpdates().isEmpty)
    }

    @Test("rate-limited Beta Review submission is deferred before any accepted write")
    func rateLimitedReviewSubmission() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = UserAuthorization(
            authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z"
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        await client.setRateLimitSubmission()
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        let applied = try await BetaReviewAdapter(
            client: client, authorization: auth
        ).apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil)

        #expect(applied.state == .deferred)
        #expect(applied.retryAfterSeconds == 19)
        #expect(applied.evidence["httpStatus"] == .int(429))
        #expect(await client.submissionWrites() == 1)
        #expect(await client.recordedDetailUpdates().isEmpty)
    }

    @Test("rate limit before the first Beta Review metadata write is deferred")
    func rateLimitedBeforeReviewMetadataWrite() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = try TestFlightFixtures.metadataAuthorization(plan: plan)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        await client.setRateLimitDetailUpdate()
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let applied = try await BetaReviewAdapter(
            client: client, authorization: auth
        ).apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil)

        #expect(applied.state == .deferred)
        #expect(applied.retryAfterSeconds == 13)
        #expect(applied.evidence["httpStatus"] == .int(429))
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("missing authorization does not hide an eligible Beta Review submission")
    func missingReviewAuthorizationStillObservesEligibility() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        let observed = try await BetaReviewAdapter(client: client).observe(
            plan: plan,
            step: step,
            artifactFingerprint: nil,
            context: TestFlightFixtures.context
        )
        // A missing grant must not carry the engine's submit signal; its evidence stays recorded.
        #expect(observed.state == .unknown)
        #expect(observed.confidence == .unknown)
        #expect(observed.evidence["beta_review_state"] == .string("NOT_SUBMITTED"))
        #expect(observed.recoverySuggestion?.contains("submit_beta_review") == true)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("a partial Beta metadata 429 delays copy recovery without rewriting review detail")
    func betaCopyRecoveryHonorsRateLimit() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store, until: .syncBetaReviewMetadata)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        await client.setBuildLocalizations([try TestFlightFixtures.buildLocalization(whatsNew: "Old copy")])
        await client.setConvergeCopyUpdates()
        await client.setRateLimitCopy(true)
        let clock = AppStoreFlowClock(AppStoreFixtures.now)
        let adapter = BetaReviewAdapter(client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan), now: clock.now)
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([
            SealedBetaCopyPrefixAdapter(), adapter,
        ]), clock: clock, artifactVerifier: PassingArtifactVerifier())
        #expect(try await engine.resume().status == .unknown)
        await client.setRateLimitCopy(false)
        #expect(try await engine.resume().status == .waiting)
        #expect(await client.copyWrites() == 0)
        clock.advance(17)
        let resumed = try await engine.resume()
        #expect(resumed.evidence["sync-beta-review-metadata"] != nil)
        #expect(await client.copyWrites() == 1)
        #expect(await client.recordedDetailUpdates().count == 1)
    }

    @Test("duplicate app-description locales block copy recovery")
    func duplicateDescriptionScopeBlocksRecovery() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        await client.setBuildLocalizations([try TestFlightFixtures.buildLocalization(whatsNew: "Old copy")])
        let adapter = BetaReviewAdapter(client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan))
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let initial = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context)
        #expect(initial.evidence["beta_copy_scope"] != nil)
        let duplicate: ASCBetaAppLocalizationResource = try TestFlightFixtures.resource([
            "type": "betaAppLocalizations", "id": "description-2",
            "attributes": ["locale": "en-US", "description": "Other description"],
        ])
        await client.setAppLocalizations([try TestFlightFixtures.appLocalization(), duplicate])
        let context = ReleaseObservationContext(attemptID: "attempt", attemptEvidence: [
            "attempt_id": .string("attempt"), "_ops_initial_observation": .object(initial.evidence)
        ], sealed: TestFlightFixtures.context.sealed)
        let observed = try await adapter.observe(plan: plan, step: step, artifactFingerprint: nil, context: context)
        #expect(observed.state == .unknown)
        #expect(observed.recoveryProof == nil)
        #expect(await client.copyWrites() == 0)
    }

    @Test("journal recovery patches only the remaining locale after partial convergence")
    func journalCopyRecoveryPatchesOnlyRemainingLocale() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit, whatToTest: [
            .init(locale: "en-US", text: "English planned"),
            .init(locale: "zh-Hans", text: "Chinese planned"),
        ])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReleaseJournalStore(url: root.appendingPathComponent("journal.jsonl"))
        try AppStoreReleaseAdapterTests().seedPrerequisites(plan: plan, store: store, until: .syncBetaReviewMetadata)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        await client.setBuildLocalizations([
            try TestFlightFixtures.buildLocalization(id: "en-id", locale: "en-US", whatsNew: "English old"),
            try TestFlightFixtures.buildLocalization(id: "zh-id", locale: "zh-Hans", whatsNew: "Chinese old"),
        ])
        let adapter = BetaReviewAdapter(client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan))
        let engine = ReleaseExecutionEngine(plan: plan, journal: store, adapters: try ReleaseAdapterSet([
            SealedBetaCopyPrefixAdapter(), adapter,
        ]), clock: AppStoreFlowClock(AppStoreFixtures.now), artifactVerifier: PassingArtifactVerifier())
        #expect(try await engine.resume().status == .unknown)
        #expect(await client.copyWrites() == 2)
        await client.setBuildLocalizations([
            try TestFlightFixtures.buildLocalization(id: "en-id", locale: "en-US", whatsNew: "English planned"),
            try TestFlightFixtures.buildLocalization(id: "zh-id", locale: "zh-Hans", whatsNew: "Chinese old"),
        ])
        await client.setConvergeCopyUpdates()
        let resumed = try await engine.resume()
        #expect(resumed.evidence["sync-beta-review-metadata"] != nil)
        #expect(await client.copyWrites() == 3)
        #expect(await client.recordedDetailUpdates().count == 1)
        let events = try store.load(boundTo: plan).events.filter { $0.stepID == "sync-beta-review-metadata" && $0.kind == .applyStarted }
        #expect(events.count == 2)
        #expect(Set(events.compactMap(\.attemptID)).count == 1)
    }

    @Test("reviewed copy recovery PATCHes existing locales without review-detail or credential writes")
    func recoversCopyOnlyRemainder() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        await client.setBuildLocalizations([try TestFlightFixtures.buildLocalization(whatsNew: "")])
        await client.setConvergeCopyUpdates()
        let adapter = BetaReviewAdapter(client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan))
        let attempt = "2aecdc66-134b-42d5-94de-01d6550181e6"
        let result = await adapter.recoverExistingCopy(plan: plan, attemptID: attempt, beforeWrite: {})
        #expect(result.state == .accepted)
        #expect(result.evidence["copy_patch_count"] == .int(1))
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
        #expect(await adapter.recoverExistingCopy(plan: plan, attemptID: attempt, beforeWrite: {}).state == .accepted)
        #expect(await client.copyWrites() == 1)
    }

    @Test("copy recovery blocks mismatched detail, review, identities or locales", arguments: ["detail", "active", "rejected", "missing-locale", "extra-locale", "duplicate-locale", "wrong-build", "missing-grant"])
    func copyRecoveryFailsClosed(_ fault: String) async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(buildID: fault == "wrong-build" ? "foreign" : "build-1"),
            build: TestFlightFixtures.build(), detail: TestFlightFixtures.detail(notes: fault == "detail" ? "drift" : "Review this build."))
        switch fault {
        case "active": await client.setSubmissions([try TestFlightFixtures.submission(state: "IN_REVIEW")])
        case "rejected": await client.setSubmissions([try TestFlightFixtures.submission(state: "REJECTED")])
        case "missing-locale": await client.setBuildLocalizations([])
        case "extra-locale": await client.setBuildLocalizations([try TestFlightFixtures.buildLocalization(), try TestFlightFixtures.buildLocalization(id: "foreign", locale: "zh-Hans")])
        case "duplicate-locale": await client.setBuildLocalizations([try TestFlightFixtures.buildLocalization(), try TestFlightFixtures.buildLocalization(id: "duplicate")])
        default: break
        }
        let auth = fault == "missing-grant" ? nil : try TestFlightFixtures.metadataAuthorization(plan: plan)
        let result = await BetaReviewAdapter(client: client, authorization: auth).recoverExistingCopy(plan: plan, attemptID: "2aecdc66-134b-42d5-94de-01d6550181e6", beforeWrite: {})
        #expect(result.state == .unknown)
        #expect(await client.copyWrites() == 0)
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("copy recovery without converged readback stays unresolved")
    func copyRecoveryRequiresReadback() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        await client.setBuildLocalizations([try TestFlightFixtures.buildLocalization(whatsNew: "")])
        let result = await BetaReviewAdapter(client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan)).recoverExistingCopy(plan: plan, attemptID: "2aecdc66-134b-42d5-94de-01d6550181e6", beforeWrite: {})
        #expect(result.state == .unknown)
        #expect(result.evidence["copy_patch_count"] == .int(1))
        #expect(await client.submissionWrites() == 0)
    }

    @Test("copy recovery rechecks grant expiry after reads and between locale PATCHes", arguments: ["read", "write"])
    func copyRecoveryStopsAtExpiry(_ boundary: String) async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit, whatToTest: [
            .init(locale: "en-US", text: "Confirmed English copy."),
            .init(locale: "zh-Hans", text: "已确认的测试说明。"),
        ])
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        await client.setBuildLocalizations([
            try TestFlightFixtures.buildLocalization(whatsNew: ""),
            try TestFlightFixtures.buildLocalization(id: "what-2", locale: "zh-Hans", whatsNew: ""),
        ])
        await client.setConvergeCopyUpdates()
        let clock = RecoveryGrantClock(Date(timeIntervalSince1970: 1_750_000_000))
        let expiry = clock.now().addingTimeInterval(60)
        let advance: @Sendable () -> Void = { clock.advance(seconds: 61) }
        await client.setCopyRecoveryHooks(afterRead: boundary == "read" ? advance : nil,
            afterWrite: boundary == "write" ? advance : nil)
        let adapter = BetaReviewAdapter(client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan))
        let result = await adapter.recoverExistingCopy(plan: plan, attemptID: "2aecdc66-134b-42d5-94de-01d6550181e6") {
            guard clock.now() < expiry else {
                throw OpsError(code: .authorizationError, message: "Original recovery grant expired.")
            }
        }
        #expect(result.state == .unknown)
        #expect(result.evidence["copy_patch_count"] == .int(boundary == "read" ? 0 : 1))
        #expect(await client.copyWrites() == (boundary == "read" ? 0 : 1))
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("a definitive metadata refusal closes only when no prior write took effect",
          arguments: [(401, false), (403, false), (404, false), (409, false), (422, false), (409, true)])
    func metadataRefusal(_ fixture: (Int, Bool)) async throws {
        let (status, afterDetail) = fixture
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build())
        await client.setBuildLocalizations([try TestFlightFixtures.buildLocalization(whatsNew: "Stale notes")])
        await client.setMetadataRefusal(ASCRefusalFixtures.classified(status, codes: ["STATE_ERROR"]), afterDetail: afterDetail)
        let adapter = BetaReviewAdapter(client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan))
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let result = try await adapter.apply(plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil)
        #expect(result.state == (afterDetail ? .unknown : .abortedBeforeWrite))
        #expect(result.evidence["httpStatus"] == .int(status))
        #expect(result.evidence["ascDiagnostics"] != nil)
        #expect(await client.recordedDetailUpdates().count == (afterDetail ? 1 : 0))
        #expect(await client.submissionWrites() == 0)
    }

    @Test("accepted metadata write without matching read-back never submits")
    func metadataReadBackMismatchNoSubmission() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = try TestFlightFixtures.metadataAuthorization(plan: plan)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            detail: TestFlightFixtures.detail(notes: "stale notes")
        )
        await client.setIgnoreDetailUpdate(true)
        let adapter = BetaReviewAdapter(client: client, authorization: auth)
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )
        #expect(applied.state == .unknown)
        #expect(applied.evidence["accepted_write_before_failure"] == .bool(true))
        #expect(applied.recoverySuggestion?.contains("Observe the exact metadata") == true)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("localization changes after detail write use a fresh snapshot and stop before locale writes")
    func localizationChangeAfterDetailWriteUsesFreshSnapshot() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let authorization = try TestFlightFixtures.metadataAuthorization(plan: plan)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        await client.setBuildLocalizationsAfterDetailUpdate([
            try TestFlightFixtures.buildLocalization(),
            try TestFlightFixtures.buildLocalization(
                id: "what-extra", locale: "zh-Hans", whatsNew: "Concurrent copy"
            ),
        ])
        let adapter = BetaReviewAdapter(client: client, authorization: authorization)
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })

        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )

        #expect(applied.state == .unknown)
        #expect(applied.evidence["accepted_write_before_failure"] == .bool(true))
        #expect(applied.message?.contains("unplanned What to Test locales (zh-Hans)") == true)
        #expect(applied.message?.contains("may already have been accepted") == true)
        #expect(await client.recordedDetailUpdates().count == 1)
        #expect(await client.localizationWrites() == 0)
    }

    @Test("unplanned What to Test locale blocks before any metadata write")
    func unplannedWhatToTestLocaleBlocksBeforeWrite() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let authorization = try TestFlightFixtures.metadataAuthorization(plan: plan)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        await client.setBuildLocalizations([
            try TestFlightFixtures.buildLocalization(),
            try TestFlightFixtures.buildLocalization(
                id: "what-extra", locale: "zh-Hans", whatsNew: "Unconfirmed copy"
            ),
        ])
        let adapter = BetaReviewAdapter(client: client, authorization: authorization)
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })

        let observed = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil,
            context: TestFlightFixtures.context
        )
        #expect(observed.evidence["review_metadata_observation"] == .string("mismatch"))

        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )
        #expect(applied.state == .abortedBeforeWrite)
        #expect(applied.message?.contains("unplanned What to Test locales (zh-Hans)") == true)
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("stale non-empty demo username after metadata update never submits")
    func staleDemoUsernameNoSubmission() async throws {
        let base = try TestFlightFixtures.plan(groups: [], review: .submit)
        let plan = try ReleasePlanFactory.create(from: .init(
            createdAt: base.createdAt, app: base.app, release: base.release,
            build: base.build, archive: base.archive, export: base.export, source: base.source,
            artifact: base.artifact,
            testFlight: .init(
                groups: [], betaReviewIntent: .submit,
                reviewNotes: base.testFlight.reviewNotes,
                reviewContact: base.testFlight.reviewContact,
                whatToTest: base.testFlight.whatToTest,
                reviewAccess: .init(
                    demoAccountRequired: true,
                    demoAccountName: "authorized-review@example.com",
                    runtimeLogin: .init(scheme: .keychain, identifier: "com.example.appstore-review")
                )
            )
        ))
        let authorization = try TestFlightFixtures.metadataAuthorization(plan: plan)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            detail: TestFlightFixtures.detail(
                demoAccountRequired: true,
                demoAccountName: "stale-review@example.com"
            )
        )
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let observed = try await BetaReviewAdapter(
            client: client,
            authorization: authorization,
            secrets: FixedReviewSecrets(
                name: "authorized-review@example.com",
                password: "very-private-password"
            )
        ).observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )
        #expect(observed.state == .notSatisfied)
        #expect(
            observed.evidence["review_metadata_observation"]
                == .string("mismatch")
        )

        await client.setIgnoreDetailUpdate(true)
        let adapter = BetaReviewAdapter(
            client: client,
            authorization: authorization,
            secrets: FixedReviewSecrets(
                name: "authorized-review@example.com",
                password: "very-private-password"
            )
        )
        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )
        #expect(applied.state == .unknown)
        #expect(applied.evidence["accepted_write_before_failure"] == .bool(true))
        #expect(
            await client.recordedDetailUpdates().first?.demoAccountName
                == "authorized-review@example.com"
        )
        #expect(await client.submissionWrites() == 0)
    }

    @Test("ambiguous review create reconciles exact submission without a duplicate write")
    func ambiguousReviewCreateReconciles() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let auth = UserAuthorization(
            authorizationID: "review-auth", action: .submitBetaReview,
            planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
            targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z"
        )
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        await client.setSubmissionFailure(true)
        let adapter = BetaReviewAdapter(client: client, authorization: auth)
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })
        #expect((try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt-review", artifactFingerprint: nil
        )).state == .unknown)
        #expect(await client.submissionWrites() == 1)
        await client.setSubmissionFailure(false)
        await client.setSubmissions([try TestFlightFixtures.submission(state: "WAITING_FOR_REVIEW")])
        #expect((try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil, context: TestFlightFixtures.context
        )).state == .waiting)
        #expect((try await adapter.apply(
            plan: plan, step: step, attemptID: "must-not-recreate", artifactFingerprint: nil
        )).state == .accepted)
        #expect(await client.submissionWrites() == 1)
    }

    @Test("runtime review login is redacted and never emitted as evidence")
    func runtimeLoginRedacted() async throws {
        let base = try TestFlightFixtures.plan(groups: [], review: .submit)
        let draft = ReleasePlanDraft(
            createdAt: base.createdAt, app: base.app, release: base.release,
            build: base.build, archive: base.archive, export: base.export, source: base.source,
            artifact: base.artifact,
            testFlight: .init(
                groups: [], betaReviewIntent: .submit,
                reviewNotes: base.testFlight.reviewNotes,
                reviewContact: base.testFlight.reviewContact,
                whatToTest: base.testFlight.whatToTest,
                reviewAccess: .init(
                    demoAccountRequired: true,
                    demoAccountName: "authorized-review@example.com",
                    runtimeLogin: .init(scheme: .keychain, identifier: "com.example.appstore-review")
                )
            )
        )
        let plan = try ReleasePlanFactory.create(from: draft)
        let auth = try TestFlightFixtures.metadataAuthorization(plan: plan)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        let vault = SecretVault()
        let adapter = BetaReviewAdapter(
            client: client,
            authorization: auth,
            secrets: FixedReviewSecrets(
                name: "authorized-review@example.com", password: "very-private-password"
            ),
            secretVault: vault
        )
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )
        #expect(applied.state == .accepted)
        #expect(vault.redact("very-private-password") == "[REDACTED]")
        let evidence = String(data: try CanonicalJSON.data(for: applied.evidence), encoding: .utf8)!
        #expect(!evidence.contains("authorized-review@example.com"))
        #expect(!evidence.contains("very-private-password"))
        #expect(!String(data: try CanonicalJSON.data(for: plan), encoding: .utf8)!
            .contains("very-private-password"))
    }

    @Test("short runtime review credentials remain supported and redacted")
    func shortRuntimeLoginSupported() async throws {
        let base = try TestFlightFixtures.plan(groups: [], review: .submit)
        let plan = try ReleasePlanFactory.create(from: .init(
            createdAt: base.createdAt, app: base.app, release: base.release,
            build: base.build, archive: base.archive, export: base.export, source: base.source,
            artifact: base.artifact,
            testFlight: .init(
                groups: [], betaReviewIntent: .submit,
                reviewNotes: base.testFlight.reviewNotes,
                reviewContact: base.testFlight.reviewContact,
                whatToTest: base.testFlight.whatToTest,
                reviewAccess: .init(
                    demoAccountRequired: true,
                    demoAccountName: "authorized-review@example.com",
                    runtimeLogin: .init(scheme: .keychain, identifier: "com.example.appstore-review")
                )
            )
        ))
        let authorization = try TestFlightFixtures.metadataAuthorization(plan: plan)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        let vault = SecretVault()
        let adapter = BetaReviewAdapter(
            client: client,
            authorization: authorization,
            secrets: FixedReviewSecrets(
                name: "authorized-review@example.com", password: "tiny"
            ),
            secretVault: vault
        )
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })

        let result = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )
        #expect(result.state == .accepted)
        #expect(result.evidence["authorization_id"] == .string("metadata-auth"))
        #expect(vault.redact("tiny") == "[REDACTED]")
        #expect(await client.recordedDetailUpdates().count == 1)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("nonsecret equality cannot prove an opaque demo password was accepted")
    func observationIsCredentialFree() async throws {
        let plan = try demoAccountPlan()
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            detail: TestFlightFixtures.detail(
                demoAccountRequired: true,
                demoAccountName: "authorized-review@example.com"
            )
        )
        // No secret provider at all: a report-only machine must still decide.
        let adapter = BetaReviewAdapter(
            client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan)
        )
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })

        let observed = try await adapter.observe(
            plan: plan, step: step, artifactFingerprint: nil,
            context: TestFlightFixtures.context
        )

        #expect(observed.state == .notSatisfied)
        #expect(observed.confidence == .definitive)
        #expect(
            observed.evidence["review_metadata_observation"] == .string("nonsecret_fields_matched")
        )
        #expect(observed.evidence["review_login_revision"] == nil)
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("unreadable review login keeps the real message and writes nothing")
    func invalidRuntimeLoginIsRecoverableAtApply() async throws {
        let plan = try demoAccountPlan()
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        let adapter = BetaReviewAdapter(
            client: client,
            authorization: try TestFlightFixtures.metadataAuthorization(plan: plan),
            secrets: InvalidReviewSecrets()
        )
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })

        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )

        // The login failed before any write, so the attempt closes with a legible reason.
        #expect(applied.state == .abortedBeforeWrite)
        #expect(applied.message == "invalid review login")
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("cancellation while reading a review login closes the unsent attempt",
          arguments: [false, true])
    func cancelledRuntimeLoginClosesAttempt(urlCancellation: Bool) async throws {
        let plan = try demoAccountPlan()
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        let adapter = BetaReviewAdapter(
            client: client,
            authorization: try TestFlightFixtures.metadataAuthorization(plan: plan),
            secrets: CancelledReviewSecrets(urlCancellation: urlCancellation)
        )
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })
        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "cancelled-attempt", artifactFingerprint: nil
        )
        #expect(applied.state == .abortedBeforeWrite)
        #expect(applied.evidence["attempt_id"] == .string("cancelled-attempt"))
        #expect(applied.evidence["review_detail_accepted_id"] == nil)
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("Keychain item for a different account fails closed before any write")
    func swappedDemoAccountFailsClosed() async throws {
        let plan = try demoAccountPlan()
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(), build: TestFlightFixtures.build()
        )
        let adapter = BetaReviewAdapter(
            client: client,
            authorization: try TestFlightFixtures.metadataAuthorization(plan: plan),
            secrets: FixedReviewSecrets(
                name: "someone-else@example.com", password: "review-password"
            )
        )
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })

        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )

        #expect(applied.state == .abortedBeforeWrite)
        #expect(applied.message?.contains("different demo account") == true)
        #expect(await client.recordedDetailUpdates().isEmpty)
        #expect(await client.submissionWrites() == 0)
    }

    @Test("expired build at apply is terminal, not ambiguous")
    func expiredBuildAtApplyIsTerminal() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(expired: true)
        )
        let adapter = BetaReviewAdapter(
            client: client, authorization: try TestFlightFixtures.metadataAuthorization(plan: plan)
        )
        let step = try #require(plan.steps.first { $0.kind == .syncBetaReviewMetadata })

        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )

        #expect(applied.state == .failed)
        #expect(applied.message == "Exact build is not reviewable.")
        #expect(await client.recordedDetailUpdates().isEmpty)
    }

    @Test("metadata drift after the sync step blocks the irreversible submission")
    func metadataDriftAfterSealBlocksSubmission() async throws {
        let plan = try TestFlightFixtures.plan(groups: [], review: .submit)
        // The sync step sealed earlier; ASC was edited out from under it.
        let client = try FakeTestFlightClient(
            upload: TestFlightFixtures.upload(),
            build: TestFlightFixtures.build(),
            detail: TestFlightFixtures.detail(notes: "edited in the ASC web UI")
        )
        let adapter = BetaReviewAdapter(
            client: client,
            authorization: UserAuthorization(
                authorizationID: "review-auth", action: .submitBetaReview,
                planHash: plan.planHash, buildUploadID: "upload-1", buildID: "build-1",
                targetIDs: ["app-1", "build-1"], authorizedAt: "2026-08-08T01:00:00Z"
            )
        )
        let step = try #require(plan.steps.first { $0.kind == .submitBetaReview })

        let applied = try await adapter.apply(
            plan: plan, step: step, attemptID: "attempt", artifactFingerprint: nil
        )

        #expect(applied.state == .failed)
        #expect(applied.message?.contains("drifted from the plan") == true)
        #expect(await client.submissionWrites() == 0)
    }

    private func demoAccountPlan() throws -> ReleasePlan {
        let base = try TestFlightFixtures.plan(groups: [], review: .submit)
        return try ReleasePlanFactory.create(from: .init(
            createdAt: base.createdAt, app: base.app, release: base.release,
            build: base.build, archive: base.archive, export: base.export, source: base.source,
            artifact: base.artifact,
            testFlight: .init(
                groups: [], betaReviewIntent: .submit,
                reviewNotes: base.testFlight.reviewNotes,
                reviewContact: base.testFlight.reviewContact,
                whatToTest: base.testFlight.whatToTest,
                reviewAccess: .init(
                    demoAccountRequired: true,
                    demoAccountName: "authorized-review@example.com",
                    runtimeLogin: ReleasePlan.TestFlightIntent.ReviewAccess
                        .keychainLocator(for: "com.example.SampleApp")
                )
            )
        ))
    }
}
