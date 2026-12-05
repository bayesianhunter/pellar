import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

struct ReleaseRunOptions: ParsableArguments {
    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.")
    var planPath: String

    @Option(name: .customLong("journal"), help: "Append-only journal JSONL path.")
    var journalPath: String

    @Option(
        name: .customLong("authorization"),
        help: "Canonical 0600 authorization artifact path; omission authorizes no writes."
    )
    var authorizationPath: String?

    @Option(
        name: .customLong("project-directory"),
        help: "Absolute normalized directory containing the Xcode workspace."
    )
    var projectDirectory: String

    @Option(name: .customLong("workspace"), help: "Absolute Xcode workspace path.")
    var workspacePath: String?

    @Option(name: .customLong("project-path"), help: "Absolute Xcode .xcodeproj path; exclusive with --workspace.")
    var projectPath: String?

    @Option(
        name: .customLong("execution-path"),
        help: "Artifact path: clean_build or prebuilt_adoption (default clean_build)."
    )
    var executionPathRaw = ReleaseArtifactExecutionPath.cleanBuild.rawValue

    @Option(
        name: .customLong("predecessor-plan"),
        help: "Sealed predecessor plan JSON; required by a promotion plan."
    )
    var predecessorPlanPath: String?

    @Option(
        name: .customLong("predecessor-journal"),
        help: "Sealed predecessor journal JSONL; required by a promotion plan."
    )
    var predecessorJournalPath: String?

    @OptionGroup var credentials: ASCCredentialOptions

    func load() throws -> ReleaseRunLoaded {
        let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
        let journal = try store.load(boundTo: plan)
        let now: @Sendable () -> Date = { Date() }
        let authorization: ReleaseAuthorizationBundle
        if let authorizationPath {
            authorization = try ReleaseAuthorizationArtifactFile.read(
                at: URL(fileURLWithPath: authorizationPath),
                plan: plan,
                journalEvents: journal.events,
                now: now
            )
        } else {
            authorization = .empty(planHash: plan.planHash, now: now)
        }
        guard let executionPath = ReleaseArtifactExecutionPath(rawValue: executionPathRaw) else {
            throw OpsError(
                code: .usageError,
                message: "--execution-path must be clean_build or prebuilt_adoption."
            )
        }
        return ReleaseRunLoaded(
            plan: plan,
            store: store,
            authorization: authorization,
            projectDirectory: projectDirectory,
            workspacePath: workspacePath,
            projectPath: projectPath,
            executionPath: executionPath,
            predecessorPlanPath: predecessorPlanPath,
            predecessorJournalPath: predecessorJournalPath,
            credentials: credentials,
            credentialProject: try ReleaseProjectRegistry.project(bundleIdentifier: plan.app.bundleIdentifier)?.id
        )
    }
}

struct ReleaseRunLoaded {
    let plan: ReleasePlan
    let store: ReleaseJournalStore
    let authorization: ReleaseAuthorizationBundle
    let projectDirectory: String
    let workspacePath: String?
    let projectPath: String?
    let executionPath: ReleaseArtifactExecutionPath
    let predecessorPlanPath: String?
    let predecessorJournalPath: String?
    let credentials: ASCCredentialOptions
    /// The project whose local credential profile applies; nil uses the
    /// executable's default profile.
    var credentialProject: String? = nil
    var xcodeBuildOverrides: XcodeBuildOverrides? = nil

    /// Re-read after the engine ran, so tasks reflect what it just recorded.
    func agentTasks(binding: ReleaseProjectBinding?) throws -> [ReleaseAgentTask] {
        ReleaseAgentTasks.derive(plan: plan, journal: try store.load(boundTo: plan), binding: binding)
    }

    /// The project binding for this run's plan, resolved by bundle ID.
    var resolvedBinding: ReleaseProjectBinding? {
        get throws { try ReleaseProjectRegistry.project(bundleIdentifier: plan.app.bundleIdentifier)?.binding }
    }

    func engine() throws -> ReleaseExecutionEngine {
        let adapters: ReleaseAdapterSet
        var routing: NativeOperationRouting?
        if let override = ReleaseRunOverrides.adapterFactory {
            adapters = try override(plan, authorization)
        } else {
            let client: ASCClient
            (client, routing) = try ASCCommandSupport.releaseClient(credentials: credentials, project: credentialProject, app: plan.app.id)
            adapters = try plan.isPromotion ? promotionAdapters(client: client) : productionAdapters(client: client)
        }
        return ReleaseExecutionEngine(
            plan: plan,
            journal: store,
            adapters: adapters,
            applyAuthorizer: authorization,
            stepSigningEvidence: routing.map { route in { @Sendable kind in route.binding(for: kind) } }
        )
    }

    /// A promotion never registers adapters for these kinds, so it cannot
    /// archive, export or upload whatever the engine decides.
    static let promotionForbiddenKinds: Set<ReleasePlan.StepKind> =
        Set(ReleasePlan.StepKind.allCases).subtracting(promotionReachableKinds)

    /// An allow-list: a new step kind stays forbidden in promotions until it is listed here.
    static let promotionReachableKinds: Set<ReleasePlan.StepKind> = [
        .adoptPredecessorBuild, .adoptRemoteBuild, .distributeTestFlight,
        .syncBetaReviewMetadata, .submitBetaReview,
        .createAppStoreVersion, .bindAppStoreBuild, .setAppStoreReleaseSchedule,
        .syncAppStoreLocalizations, .syncAppStoreListing, .syncAppStoreReviewDetail,
        .syncAppStoreScreenshots,
        .setExportCompliance,
        .configurePhasedRelease, .checkAppStoreReadiness,
        .cancelBlockingReviewSubmission,
        .createAppStoreReviewSubmission, .addAppStoreReviewSubmissionItem,
        .submitAppStoreReview, .monitorAppStoreReview,
        .requestAppStoreRelease, .monitorAppStoreRelease,
    ]

    private func productionAdapters(client: ASCClient) throws -> ReleaseAdapterSet {
        let vault = OpsContext.current.secretVault
        let runner = SwiftSubprocessCommandRunner(
            redactor: CommandOutputRedactor { vault.redact($0) },
            pinnedArchiveValues: try xcodeBuildOverrides?.sensitiveValues(in: projectDirectory) ?? []
        )
        let configuration = try XcodeBuildAdapterConfiguration(
            projectDirectory: projectDirectory,
            workspacePath: workspacePath,
            projectPath: projectPath,
            executionPath: executionPath,
            buildOverrides: xcodeBuildOverrides
        )
        let uploadAPI = ASCBuildUploadAPIClient(client: client)
        let uploader = DirectBuildUploadAPIUploader(
            api: uploadAPI,
            binaryTransport: URLSessionBuildUploadBinaryTransport(),
            observer: ASCClientRemoteBuildObserver(client: uploadAPI)
        )
        let testFlight = ASCTestFlightAPIClient(client: client)
        return try ReleaseAdapterSet([
            XcodeBuildExecutionAdapter(
                runner: runner,
                configuration: configuration,
                crashSymbolVerifier: plan.crashSymbols.map { _ in
                    ArchiveCrashSymbolVerifier(runner: runner)
                }
            ),
            AppStoreBuildUploadAdapter(
                client: uploader,
                authorization: authorization.uploadAuthorization
            ),
            TestFlightDistributionAdapter(
                client: testFlight,
                authorizations: authorization.testFlightAuthorizations
            ),
            BetaReviewAdapter(
                client: testFlight,
                authorizations: authorization.testFlightAuthorizations,
                secrets: RuntimeReviewSecretProvider(secretVault: vault),
                secretVault: vault
            ),
            AppStoreReleaseAdapter(
                client: client,
                submissionAuthorization: authorization.appStoreSubmissionAuthorization,
                releaseAuthorization: authorization.appStoreReleaseAuthorization,
                cancelAuthorization: authorization.appStoreCancelAuthorization,
                // Same vault and locator as TestFlight: one Keychain entry for the demo password.
                reviewSecrets: RuntimeReviewSecretProvider(secretVault: vault),
                // Apple publishes a committed screenshot seconds after accepting it, so the read-back polls.
                sleepSeconds: { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                }
            ),
        ])
    }

    /// No Xcode or Build Upload adapter exists here, so a promotion can never
    /// rebuild or re-upload; App Store writes remain possible.
    private func promotionAdapters(client: ASCClient) throws -> ReleaseAdapterSet {
        let offending = plan.steps.map(\.kind).filter(Self.promotionForbiddenKinds.contains)
        guard offending.isEmpty else {
            throw OpsError(
                code: .integrityError,
                message: "A promotion plan may not contain build, upload, or App Store steps: \(Set(offending).map(\.rawValue).sorted().joined(separator: ", "))."
            )
        }
        let vault = OpsContext.current.secretVault
        let testFlight = ASCTestFlightAPIClient(client: client)
        return try ReleaseAdapterSet([
            RemoteBuildAdoptionAdapter(client: client),
            PredecessorBuildAdoptionAdapter(
                client: testFlight,
                resolver: SealedJournalPromotionPredecessorResolver(
                    planURL: predecessorPlanPath.map { URL(fileURLWithPath: $0) },
                    journalURL: predecessorJournalPath.map { URL(fileURLWithPath: $0) }
                )
            ),
            TestFlightDistributionAdapter(
                client: testFlight,
                authorizations: authorization.testFlightAuthorizations
            ),
            BetaReviewAdapter(
                client: testFlight,
                authorizations: authorization.testFlightAuthorizations,
                secrets: RuntimeReviewSecretProvider(secretVault: vault),
                secretVault: vault
            ),
            AppStoreReleaseAdapter(
                client: client,
                submissionAuthorization: authorization.appStoreSubmissionAuthorization,
                releaseAuthorization: authorization.appStoreReleaseAuthorization,
                cancelAuthorization: authorization.appStoreCancelAuthorization,
                reviewSecrets: RuntimeReviewSecretProvider(secretVault: vault),
                // Apple publishes a committed screenshot seconds after accepting it, so the read-back polls.
                sleepSeconds: { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                }
            ),
        ])
    }
}

enum ReleaseRunOverrides {
    typealias AdapterFactory = @Sendable (
        _ plan: ReleasePlan,
        _ authorization: ReleaseAuthorizationBundle
    ) throws -> ReleaseAdapterSet

    @TaskLocal static var adapterFactory: AdapterFactory?
    /// Git runner for `run resume`'s source check; injected adapters skip it unless a test supplies one.
    @TaskLocal static var sourceRunner: (any CommandRunning)?
}

extension ReleaseAuthorizationTemplate {
    static func make(plan: ReleasePlan, journal: ReleaseJournal) throws -> [String: JSONValue] {
        let state = ReleaseMachineProjection.state(for: plan, journal: journal)
        let entries = entries(plan: plan, journal: journal, state: state)
        return [
            "schemaVersion": .string(ReleaseAuthorizationArtifact.currentSchemaVersion),
            "runID": .string(journal.runID),
            "planHash": .string(plan.planHash),
            "journalEventCount": .int(journal.events.count),
            "currentStepID": state.currentStepID.map(JSONValue.string) ?? .null,
            "status": .string(state.status.rawValue),
            "nextAction": .string(state.nextAction.rawValue),
            "acceptedAsAuthorization": .bool(false),
            "authorizations": .array(entries),
            "remoteBuildSelection": plan.remoteBuild.map { .object($0.evidence) } ?? .null,
            "testFlightDelivery": .object(try TestFlightDeliveryPreview.make(
                plan: plan, journal: journal, authorizations: entries
            )),
        ]
    }
}
