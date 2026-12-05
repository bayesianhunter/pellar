import PellarASC
import PellarCore
import PellarExecution
import Foundation

/// Fixtures for post-upload TestFlight promotion runs. Every promotion test
/// drives the real `ReleaseExecutionEngine` against a real on-disk journal;
/// only App Store Connect and the clock are faked.
enum PromotionFixtures {
    static let commit = "0123456789abcdef0123456789abcdef01234567"
    static let artifactSHA256 = String(repeating: "b", count: 64)
    static let buildUploadID = "06badd69-upload"
    static let buildID = "06badd69-build"
    static let externalGroupID = "external-beta"

    /// The already-completed run: archive through build processing, all sealed.
    static func predecessorPlan(root: URL) throws -> ReleasePlan {
        try ReleasePlanFactory.create(from: .init(
            createdAt: "2026-08-10T00:00:00Z",
            app: .init(id: "app-1", bundleIdentifier: "com.example.SampleApp"),
            release: .init(marketingVersion: "1.8.0", build: "9"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: root.appendingPathComponent("PellarSample.xcarchive").path),
            export: .init(
                optionsPath: root.appendingPathComponent("InputExportOptions.plist").path
            ),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: commit, dirty: false),
            artifact: .init(
                path: root.appendingPathComponent("PellarSample.ipa").path,
                sourceCommit: commit,
                bundleIdentifier: "com.example.SampleApp",
                marketingVersion: "1.8.0",
                build: "9"
            ),
            testFlight: .init(
                groups: [.init(id: "alpha", audience: .internal, distribution: .automatic)],
                betaReviewIntent: .none
            )
        ))
    }

    /// Seals the predecessor journal through `wait-for-build-processing`, the
    /// point a real run reaches before the What to Test copy is confirmed.
    @discardableResult
    static func sealPredecessor(
        plan: ReleasePlan,
        journalURL: URL,
        runID: String = "11111111-2222-3333-4444-555555555555"
    ) throws -> ReleaseJournal {
        let store = ReleaseJournalStore(url: journalURL)
        var journal = try store.start(plan: plan, runID: runID, at: Date(timeIntervalSince1970: 0))
        for step in plan.steps where step.kind != .distributeTestFlight {
            journal = try store.append(
                .init(kind: .stepSucceeded, stepID: step.id, evidence: evidence(step, plan: plan)),
                boundTo: plan,
                at: Date(timeIntervalSince1970: 1)
            )
        }
        return journal
    }

    static func evidence(
        _ step: ReleasePlan.ReleaseStep,
        plan: ReleasePlan
    ) -> [String: JSONValue] {
        switch step.kind {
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
            return ReleaseArtifactFingerprint(
                path: plan.artifact.path,
                sha256: artifactSHA256,
                sourceCommit: plan.source.commit,
                bundleIdentifier: plan.app.bundleIdentifier,
                marketingVersion: plan.release.marketingVersion,
                build: plan.release.build,
                planHash: plan.planHash
            ).evidence
        case .upload:
            return [
                "build_upload_id": .string(buildUploadID),
                "correlation_strength": .string("exact_build_upload_id"),
                "remote_identity_kind": .string("build_upload"),
            ]
        case .waitForBuildProcessing:
            return [
                "build_upload_id": .string(buildUploadID),
                "remote_build_id": .string(buildID),
                "processing_state": .string("VALID"),
                "observed_at": .string("2026-08-10T01:00:00Z"),
            ]
        default:
            return [:]
        }
    }

    /// The promotion intent the owner only settled on *after* the build was
    /// already VALID: What to Test, Beta App Review, and one external group.
    static func promotionPlan(
        root: URL,
        predecessor: ReleasePlan.PromotionPredecessor,
        whatToTest: String = "Try the new statistics tab.",
        demoAccountRequired: Bool = false
    ) throws -> ReleasePlan {
        try ReleasePlanFactory.create(
            from: .init(
                createdAt: "2026-08-10T02:00:00Z",
                app: .init(id: "app-1", bundleIdentifier: "com.example.SampleApp"),
                release: .init(marketingVersion: "1.8.0", build: "9"),
                build: .init(scheme: "PellarSample", configuration: "Release"),
                archive: .init(path: root.appendingPathComponent("PellarSample.xcarchive").path),
                export: .init(
                    optionsPath: root.appendingPathComponent("InputExportOptions.plist").path
                ),
                source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: commit, dirty: false),
                artifact: .init(
                    path: root.appendingPathComponent("PellarSample.ipa").path,
                    sourceCommit: commit,
                    bundleIdentifier: "com.example.SampleApp",
                    marketingVersion: "1.8.0",
                    build: "9"
                ),
                testFlight: .init(
                    groups: [
                        .init(id: externalGroupID, audience: .external, distribution: .manual)
                    ],
                    betaReviewIntent: .submit,
                    reviewNotes: "Promoting the already-uploaded build to external testers.",
                    reviewContact: .init(
                        firstName: "PellarSample", lastName: "Team",
                        email: "release@example.com", phone: "+1-555-0100"
                    ),
                    whatToTest: [.init(locale: "en-US", text: whatToTest)],
                    reviewAccess: demoAccountRequired
                        ? .init(
                            demoAccountRequired: true,
                            demoAccountName: demoAccountName,
                            runtimeLogin: ReleasePlan.TestFlightIntent.ReviewAccess
                                .keychainLocator(for: "com.example.SampleApp")
                        )
                        : .init(demoAccountRequired: false)
                )
            ),
            predecessor: predecessor
        )
    }

    /// Non-secret demo account name for plans that require a review login.
    static let demoAccountName = "review@example.com"

    static func assignAuthorization(plan: ReleasePlan) -> UserAuthorization {
        .init(
            authorizationID: "auth-assign",
            action: .assignBetaGroups,
            planHash: plan.planHash,
            buildUploadID: buildUploadID,
            buildID: buildID,
            targetIDs: [externalGroupID],
            authorizedAt: "2026-08-10T02:00:00Z"
        )
    }

    static func reviewAuthorization(plan: ReleasePlan) -> UserAuthorization {
        .init(
            authorizationID: "auth-review",
            action: .submitBetaReview,
            planHash: plan.planHash,
            buildUploadID: buildUploadID,
            buildID: buildID,
            targetIDs: [plan.app.id, buildID].sorted(),
            authorizedAt: "2026-08-10T02:00:00Z"
        )
    }

    static func metadataAuthorization(plan: ReleasePlan) throws -> UserAuthorization {
        .init(
            authorizationID: "auth-review-metadata",
            action: .syncBetaReviewMetadata,
            planHash: plan.planHash,
            buildUploadID: buildUploadID,
            buildID: buildID,
            targetIDs: [plan.app.id, buildID].sorted(),
            metadataSHA256: try CanonicalJSON.sha256(of: plan.testFlight),
            authorizedAt: "2026-08-10T02:00:00Z"
        )
    }

    static func resource<T: Decodable & Sendable>(_ data: [String: Any]) throws -> T {
        try JSONDecoder().decode(
            ASCSingleDocument<T>.self,
            from: JSONSerialization.data(withJSONObject: ["data": data])
        ).data
    }
}

/// Fake App Store Connect for promotion runs. It models only the resources a
/// promotion touches, and it records every write so tests can prove that a
/// second pass writes nothing.
actor FakePromotionASCClient: TestFlightASCClienting {
    private var uploadBuildID: String
    private var processingState: String
    private var expired: Bool
    private var buildAudienceType: String
    private var groupAccessToAllBuilds: Bool?
    private var groupLinks: [String: [ASCResourceLinkage]]
    private var reviewState: String?
    private var localizations: [(locale: String, whatsNew: String)]
    private var localizationIDPrefix = "what"
    private(set) var buildReadCalls = 0
    private var detailNotes: String
    private var reportsSubmittedDate: Bool
    private var failNextSubmissionCreate = false
    private var failNextDetailUpdate = false
    private var failNextLocalizationUpdate = false
    private var onLocalizationRead: (@Sendable () -> Void)?
    private var demoAccountRequired = false
    private var demoAccountName: String?
    private var demoAccountPassword: String?

    private(set) var addBuildCalls: [(build: String, group: String)] = []
    private(set) var createSubmissionCalls = 0
    private(set) var detailUpdateCalls = 0
    private(set) var localizationWriteCalls = 0

    init(
        uploadBuildID: String = PromotionFixtures.buildID,
        processingState: String = "VALID",
        expired: Bool = false,
        buildAudienceType: String = "APP_STORE_ELIGIBLE",
        groupAccessToAllBuilds: Bool? = false,
        groupLinks: [String: [ASCResourceLinkage]] = [:],
        reviewState: String? = nil,
        localizations: [(locale: String, whatsNew: String)] = [],
        detailNotes: String = "Promoting the already-uploaded build to external testers.",
        reportsSubmittedDate: Bool = true
    ) {
        self.reportsSubmittedDate = reportsSubmittedDate
        self.uploadBuildID = uploadBuildID
        self.processingState = processingState
        self.expired = expired
        self.buildAudienceType = buildAudienceType
        self.groupAccessToAllBuilds = groupAccessToAllBuilds
        self.groupLinks = groupLinks
        self.reviewState = reviewState
        self.localizations = localizations
        self.detailNotes = detailNotes
    }

    func setReviewState(_ value: String?) { reviewState = value }
    func setProcessingState(_ value: String) { processingState = value }
    func setExpired(_ value: Bool) { expired = value }
    func setUploadBuildID(_ value: String) { uploadBuildID = value }
    func setSubmissionCreateFailure(_ value: Bool) { failNextSubmissionCreate = value }
    func setDetailUpdateFailure(_ value: Bool) { failNextDetailUpdate = value }
    func setLocalizationUpdateFailure(_ value: Bool) { failNextLocalizationUpdate = value }
    func setLocalizationReadHook(_ hook: (@Sendable () -> Void)?) { onLocalizationRead = hook }
    func setLocalizations(_ values: [(locale: String, whatsNew: String)]) { localizations = values }
    func setLocalizationIDPrefix(_ value: String) { localizationIDPrefix = value }
    func writeCounts() -> (adds: Int, submissions: Int, details: Int, localizations: Int) {
        (addBuildCalls.count, createSubmissionCalls, detailUpdateCalls, localizationWriteCalls)
    }

    func getBuildUpload(id: String) async throws -> ASCBuildUploadResource {
        try PromotionFixtures.resource([
            "type": "buildUploads", "id": id,
            "attributes": [
                "cfBundleShortVersionString": "1.8.0",
                "cfBundleVersion": "9",
                "platform": "IOS",
                "state": ["state": "COMPLETE"],
            ],
            "relationships": ["build": ["data": ["type": "builds", "id": uploadBuildID]]],
        ])
    }

    func getBuild(id: String) async throws -> ASCBuildResource {
        buildReadCalls += 1
        return try PromotionFixtures.resource([
            "type": "builds", "id": id,
            "attributes": [
                "version": "9",
                "processingState": processingState,
                "expired": expired,
                "buildAudienceType": buildAudienceType,
            ],
        ])
    }

    func getBetaGroup(id: String) async throws -> ASCBetaGroupResource {
        var attributes: [String: Any] = ["name": id, "isInternalGroup": false]
        // ASC omits `hasAccessToAllBuilds` for some external groups; both the
        // explicit-false and omitted shapes are real and must behave the same.
        if let groupAccessToAllBuilds { attributes["hasAccessToAllBuilds"] = groupAccessToAllBuilds }
        return try PromotionFixtures.resource([
            "type": "betaGroups", "id": id,
            "attributes": attributes,
            "relationships": ["app": ["data": ["type": "apps", "id": "app-1"]]],
        ])
    }

    func listBuildIDs(betaGroupID: String) async throws -> [ASCResourceLinkage] {
        groupLinks[betaGroupID] ?? []
    }

    func addBuild(id: String, toBetaGroupID: String) async throws {
        addBuildCalls.append((id, toBetaGroupID))
        groupLinks[toBetaGroupID, default: []].append(.init(type: "builds", id: id))
    }

    func listBetaReviewSubmissions(buildID: String) async throws
        -> [ASCBetaAppReviewSubmissionResource]
    {
        guard let reviewState else { return [] }
        return [try submission(state: reviewState)]
    }

    func getBuildBetaDetail(buildID: String) async throws -> ASCBuildBetaDetailResource? {
        try PromotionFixtures.resource([
            "type": "buildBetaDetails", "id": "detail-1",
            "attributes": ["externalBuildState": "READY_FOR_BETA_SUBMISSION"],
            "relationships": ["build": ["data": ["type": "builds", "id": buildID]]],
        ])
    }

    func getBetaReviewSubmissionLinkage(buildID: String) async throws -> ASCToOneRelationship? {
        try JSONDecoder().decode(ASCToOneRelationship.self, from: Data(#"{"data":null}"#.utf8))
    }

    func createBetaReviewSubmission(buildID: String) async throws
        -> ASCBetaAppReviewSubmissionResource
    {
        createSubmissionCalls += 1
        if failNextSubmissionCreate {
            throw OpsError(code: .transportError, message: "fixture ambiguous timeout")
        }
        reviewState = "WAITING_FOR_REVIEW"
        return try submission(state: "WAITING_FOR_REVIEW")
    }

    func getBetaAppReviewDetail(appID: String) async throws -> ASCBetaAppReviewDetailResource {
        var attributes: [String: Any] = [
            "contactFirstName": "PellarSample", "contactLastName": "Team",
            "contactEmail": "release@example.com", "contactPhone": "+1-555-0100",
            "notes": detailNotes, "demoAccountRequired": demoAccountRequired,
        ]
        if let demoAccountName { attributes["demoAccountName"] = demoAccountName }
        if let demoAccountPassword { attributes["demoAccountPassword"] = demoAccountPassword }
        return try PromotionFixtures.resource([
            "type": "betaAppReviewDetails", "id": "detail-1",
            "attributes": attributes,
        ])
    }

    func updateBetaAppReviewDetail(id: String, update: BetaReviewDetailUpdate) async throws
        -> ASCBetaAppReviewDetailResource
    {
        detailUpdateCalls += 1
        if failNextDetailUpdate {
            failNextDetailUpdate = false
            throw OpsError(code: .transportError, message: "The request timed out.")
        }
        detailNotes = update.notes
        demoAccountRequired = update.demoAccountRequired
        demoAccountName = update.demoAccountName
        demoAccountPassword = update.demoAccountPassword
        return try await getBetaAppReviewDetail(appID: "app-1")
    }

    func listBetaBuildLocalizations(buildID: String) async throws
        -> [ASCBetaBuildLocalizationResource]
    {
        onLocalizationRead?()
        return try localizations.enumerated().map { index, value in
            try PromotionFixtures.resource([
                "type": "betaBuildLocalizations", "id": "\(localizationIDPrefix)-\(index)",
                "attributes": ["locale": value.locale, "whatsNew": value.whatsNew],
            ])
        }
    }

    func createBetaBuildLocalization(buildID: String, locale: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource
    {
        localizationWriteCalls += 1
        localizations.append((locale, whatsNew))
        return try PromotionFixtures.resource([
            "type": "betaBuildLocalizations", "id": "what-new",
            "attributes": ["locale": locale, "whatsNew": whatsNew],
        ])
    }

    func updateBetaBuildLocalization(id: String, whatsNew: String) async throws
        -> ASCBetaBuildLocalizationResource
    {
        localizationWriteCalls += 1
        if failNextLocalizationUpdate {
            failNextLocalizationUpdate = false
            throw OpsError(code: .transportError, message: "The copy response was lost.")
        }
        localizations = localizations.map { ($0.locale, whatsNew) }
        return try PromotionFixtures.resource([
            "type": "betaBuildLocalizations", "id": id,
            "attributes": ["locale": localizations.first?.locale ?? "en-US", "whatsNew": whatsNew],
        ])
    }

    func listBetaAppLocalizations(appID: String) async throws
        -> [ASCBetaAppLocalizationResource]
    {
        [
            try PromotionFixtures.resource([
                "type": "betaAppLocalizations", "id": "description-1",
                "attributes": ["locale": "en-US", "description": "Sample beta."],
            ])
        ]
    }

    private func submission(state: String) throws -> ASCBetaAppReviewSubmissionResource {
        var attributes: [String: Any] = ["betaReviewState": state]
        // Apple returns a null submittedDate on some submissions, including
        // approved ones.
        if reportsSubmittedDate { attributes["submittedDate"] = "2026-08-10T03:00:00Z" }
        return try PromotionFixtures.resource([
            "type": "betaAppReviewSubmissions", "id": "review-1",
            "attributes": attributes,
            "relationships": ["build": ["data": ["type": "builds", "id": PromotionFixtures.buildID]]],
        ])
    }
}

/// Registered for every build/upload step kind a promotion must never reach.
/// Any call at all is a contract violation, so the counters exist to be
/// asserted at zero.
actor ForbiddenBuildAdapterCounter {
    private(set) var observeCalls: [String] = []
    private(set) var applyCalls: [String] = []

    func recordObserve(_ kind: String) { observeCalls.append(kind) }
    func recordApply(_ kind: String) { applyCalls.append(kind) }
    func total() -> Int { observeCalls.count + applyCalls.count }
    func detail() -> (observe: [String], apply: [String]) { (observeCalls, applyCalls) }
}

struct ForbiddenBuildAdapter: ReleaseExecutionAdapter {
    let supportedKinds: Set<ReleasePlan.StepKind> = [
        .archive, .export, .validateArtifact, .upload, .waitForBuildProcessing,
    ]
    let counter: ForbiddenBuildAdapterCounter

    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety { .safeToRepeat }

    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        await counter.recordObserve(step.kind.rawValue)
        return .init(
            state: .unknown,
            confidence: .unknown,
            recoverySuggestion: "A promotion run must never observe a build step."
        )
    }

    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        await counter.recordApply(step.kind.rawValue)
        return .init(
            state: .unknown,
            message: "A promotion run must never apply a build step.",
            recoverySuggestion: "This adapter exists only to prove it is never called."
        )
    }
}

/// Deterministic clock: promotion tests never sleep on wall time.
struct FixedPromotionClock: ReleaseExecutionClock {
    func now() -> Date { Date(timeIntervalSince1970: 1_786_000_000) }
    func sleep(seconds: Int) async throws {}
}

/// Returns exactly what it is given, so a test can inject a predecessor
/// resolution that disagrees with the plan.
struct StubPromotionPredecessorResolver: PromotionPredecessorResolving {
    let result: Result<ResolvedPromotionPredecessor, PromotionPredecessorError>

    func resolve() throws -> ResolvedPromotionPredecessor { try result.get() }
}
