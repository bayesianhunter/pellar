import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

/// High-level, one-project entrypoint. It routes into the SAME typed Pellar
/// scaffold, immutable plan and journal engine; no alternate release script.
/// Inspect and prepare do not invoke any ASC or Xcode write adapter.
public struct ReleaseIntentCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "release",
        abstract: "Select an app and prepare, inspect or advance its authorized release.",
        discussion: """
          --stage preflight aggregates local checks; --probe-xcode and --online enable explicit read probes.
          Default --stage inspect checks source and Xcode identity without writes.
          --stage prepare generates a sealed plan and journal from live ASC truth.
          --stage status / reconcile / resume use that exact run; only resume
          with an accepted exact authorization artifact can apply a step.
          A registered project's releaseEnabled=false blocks resume.
          """)

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("project"), help: "Registered project ID from the project registry.")
    public var project: String

    @Option(name: .customLong("channel"), help: "testflight or app-store; no customer-visible release implied.")
    var channelOption: ReleaseChannelOption = .testflight
    public var channel: String { channelOption.rawValue }

    @Option(name: .customLong("stage"), help: "preflight, inspect, prepare, status, authorization-template, reconcile, or resume.")
    var stageOption: ReleaseStageOption = .inspect
    public var stage: String { stageOption.rawValue }

    @Option(name: .customLong("checkout"), help: "Absolute path to this app's clean git checkout.")
    public var checkout: String?

    @Option(name: .customLong("registry-directory"), help: "Absolute directory holding trusted registered project JSON files.")
    public var registryDirectory: String?

    @Option(name: .customLong("output-directory"), help: "Private run/output directory; prepare defaults to durable per-user release storage.")
    public var outputDirectory: String?

    @Option(name: .customLong("run-id"), help: "Exact durable release run UUID; exclusive with --output-directory and unavailable for prepare.")
    public var selectedRunID: String?
    @Option(name: .customLong("predecessor-run-id"), help: "Exact TestFlight predecessor run UUID; exclusive with predecessor plan/journal paths.")
    public var predecessorRunID: String?

    @Option(name: .customLong("app"), help: "Exact ASC app ID; otherwise resolved by unique matching Bundle ID.")
    public var appID: String?

    @Option(name: .customLong("beta-review"), help: "none or submit; external TestFlight needs submit.")
    var betaReviewOption: BetaReviewOption = .noReview
    public var betaReview: String { betaReviewOption.rawValue }

    @Option(name: .customLong("group"), help: "Repeat exact ASC beta group ID; defaults to the project's declared testFlight.defaultGroups, never to all external groups.")
    public var groups: [String] = []

    @Option(name: .customLong("what-to-test"), help: "Repeat locale=/absolute/text/file for Beta Review.")
    public var whatToTest: [String] = []

    @Option(name: .customLong("whats-new"), help: "Repeat locale=/absolute/text/file for App Store release notes.")
    public var whatsNew: [String] = []

    @Option(name: .customLong("export-compliance"), help: "Explicit true or false for an App Store submission; no inferred legal declaration.")
    public var exportCompliance: String?

    @Option(name: .customLong("authorization"), help: "Exact 0600 run-bound grant file; only valid with --stage resume.")
    public var authorizationPath: String?

    @Option(name: .customLong("reviewed-archive-attempt"),
        help: "Exact failed archive attempt UUID after reviewing the failure and any external build-phase effects; resume only.")
    var reviewedArchiveAttemptID: String?

    @Option(name: .customLong("predecessor-plan"), help: "Sealed TestFlight run plan whose verified build this App Store run submits; prepare, reconcile and resume.")
    public var predecessorPlanPath: String?

    @Option(name: .customLong("predecessor-journal"), help: "Journal of that predecessor run; required with --predecessor-plan.")
    public var predecessorJournalPath: String?

    @Option(name: .customLong("copy-forward-from"), help: "Earlier marketing version whose live store copy is read and sealed into the plan (prepare, app-store).")
    public var copyForwardFrom: String?

    @Option(name: .customLong("existing-build"), help: "Exact ASC build ID to submit without archive/export/upload; prepare, app-store only. Local build provenance remains unverified.")
    public var existingBuildID: String?

    @Flag(name: .customLong("probe-xcode"), help: "Preflight only: start Xcode to verify identity; may resolve packages and write local build caches.")
    public var probeXcode: Bool = false
    @Flag(name: .customLong("online"), help: "Preflight only: load the selected API credentials and perform authenticated Apple app reads; no mutations or Keychain secrets.")
    public var online: Bool = false

    public init() {}

    public func run() async throws {
        if let selectedRunID { return try await runSelectedRun(selectedRunID) }
        if let predecessorRunID { return try await runWithPredecessorRun(predecessorRunID) }
        try validateOptionsForStage()
        switch stageOption {
        case .preflight:
            try await runPreflight()
        case .status, .authorizationTemplate:
            try showExistingRun(target: try loadTarget())
        case .inspect, .prepare, .reconcile, .resume:
            try await runFromCheckout(target: try loadTarget())
        }
    }

    private func runSelectedRun(_ runID: String) async throws {
        guard outputDirectory == nil, stageOption != .prepare, stageOption != .inspect else {
            throw OpsError(code: .usageError, message: "--run-id selects an existing run and is exclusive with --output-directory, inspect, and prepare.")
        }
        let location = try ManagedArtifacts.resolve(lane: .release, runID: runID)
        let directory = URL(fileURLWithPath: location.journalPath).deletingLastPathComponent().path
        let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: Self.planPath(in: directory)))
        guard plan.planHash == location.planHash else {
            throw OpsError(code: .configurationError, message: "The selected release output and durable record disagree.")
        }
        var selected = self
        selected.selectedRunID = nil
        selected.outputDirectory = directory
        try await selected.run()
    }

    private func runWithPredecessorRun(_ runID: String) async throws {
        guard predecessorPlanPath == nil, predecessorJournalPath == nil else {
            throw OpsError(code: .usageError, message: "Select a predecessor run ID or explicit predecessor paths, never both.")
        }
        let location = try ManagedArtifacts.resolve(lane: .release, runID: runID)
        var selected = self
        selected.predecessorRunID = nil
        selected.predecessorPlanPath = location.planPath
        selected.predecessorJournalPath = location.journalPath
        try await selected.run()
    }

    private func validateOptionsForStage() throws {
        guard stageOption == .preflight || (!probeXcode && !online) else {
            throw OpsError(code: .usageError, message: "--probe-xcode and --online apply only to --stage preflight.")
        }
        guard stageOption == .resume || authorizationPath == nil else {
            throw OpsError(code: .usageError, message: "--authorization is accepted only on --stage resume.")
        }
        guard stageOption == .resume || reviewedArchiveAttemptID == nil else {
            throw OpsError(code: .usageError, message: "--reviewed-archive-attempt is accepted only on --stage resume.")
        }
        guard (predecessorPlanPath == nil) == (predecessorJournalPath == nil) else {
            throw OpsError(code: .usageError, message: "--predecessor-plan and --predecessor-journal must be supplied together.")
        }
        guard predecessorPlanPath == nil || [.prepare, .reconcile, .resume].contains(stageOption) else {
            throw OpsError(code: .usageError, message: "A predecessor run is accepted only on --stage prepare, reconcile or resume.")
        }
        guard copyForwardFrom == nil || channelOption == .appStore else {
            throw OpsError(code: .usageError, message: "--copy-forward-from applies only to --channel app-store.")
        }
        let deliversTestFlight = !groups.isEmpty || !whatToTest.isEmpty || betaReviewOption != .noReview
        guard stageOption == .prepare
            || (!deliversTestFlight && whatsNew.isEmpty && exportCompliance == nil && copyForwardFrom == nil) else {
            throw OpsError(code: .usageError,
                message: "Release contents are accepted only during --stage prepare; sealed runs cannot be mutated.")
        }
        guard existingBuildID == nil
            || (stageOption == .prepare && channelOption == .appStore && predecessorPlanPath == nil && !deliversTestFlight) else {
            throw OpsError(code: .usageError, message: "--existing-build is exclusive with predecessor/TestFlight delivery inputs and applies only to App Store prepare.")
        }
    }

    private func runPreflight() async throws {
        let selected = (kind: credentials.keyKind, issuer: credentials.issuerId, key: credentials.keyId,
                        path: credentials.privateKey, profile: credentials.profile)
        let explicitApp = appID
        var read: ReleasePreflight.OnlineRead?
        if online { read = { target in
            var options = try ASCCredentialOptions.parse([])
            options.keyKind = selected.kind
            options.issuerId = selected.issuer; options.keyId = selected.key
            options.privateKey = selected.path; options.profile = selected.profile
            let client = try ASCCommandSupport.makeClient(credentials: options, project: target.id)
            return try await Self.resolveAppID(client: client, expectedBundle: target.expectedBundleIdentifier,
                explicit: explicitApp ?? target.ascAppID)
        } }
        try credentials.validateSetupSelectors()
        let report = await ReleasePreflight(runner: SwiftSubprocessCommandRunner(), onlineRead: read,
                                            credentialArguments: ManagedArtifacts.credentialArguments(credentials))
            .inspect(project: project, channel: channelOption, checkout: checkout, registryDirectory: registryDirectory,
                     outputDirectory: outputDirectory, appID: appID, probeXcode: probeXcode)
        try report.emit()
    }

    private func loadTarget() throws -> ReleaseProjectDescriptor {
        let selected = try ReleaseProjectRegistry.resolve(id: project, from: ReleaseProjectRegistry.directories(registryDirectory))
        if stageOption == .resume { try Self.requireReleaseEnabled(selected.project) }
        if stageOption == .prepare || stageOption == .resume {
            try credentials.validateSetupSelectors()
            let context = ManagedArtifacts.contextArguments(credentials: credentials, registryDirectory: selected.directory)
                + (checkout.map { ["--checkout", $0] } ?? []) + GlobalOptions.continuationArguments
            try selected.project.requireCrashSymbolsReady(goal: channelOption.setupGoal, context: context)
            if stageOption == .prepare { try selected.project.requireCompletionReady(goal: channelOption.setupGoal, context: context) }
        }
        return selected.project
    }

    private static func requireReleaseEnabled(_ target: ReleaseProjectDescriptor) throws {
        guard target.releaseEnabled else {
            throw OpsError(code: .configurationError,
                message: "Release execution is disabled for \(target.id): its registry entry sets releaseEnabled=false. Lift the hold in the reviewed registry before resuming.")
        }
    }

    /// Reading a sealed plan or its authorization template stays possible after
    /// the checkout becomes dirty or unavailable; neither builds, contacts Apple or applies.
    private func showExistingRun(target: ReleaseProjectDescriptor) throws {
        guard let output = outputDirectory else {
            throw OpsError(code: .usageError,
                message: "--output-directory is required to inspect an existing run.")
        }
        try PlanScaffoldInputs.validateOutputDirectory(output)
        let planPath = Self.planPath(in: output)
        let journalPath = Self.journalPath(in: output)
        let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
        try Self.bind(plan: plan, target: target, channel: channel, sourceCommit: nil)
        if let appID, plan.app.id != appID {
            throw OpsError(code: .configurationError,
                message: "ASC app ID differs from sealed plan.")
        }
        let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
            .load(boundTo: plan)
        guard stageOption == .authorizationTemplate else {
            return try emitState(ReleaseMachineProjection.state(for: plan, journal: journal),
                                 tasks: ReleaseAgentTasks.derive(plan: plan, journal: journal, binding: target.binding),
                                 project: target.id)
        }
        let payload = try ReleaseAuthorizationTemplate.make(plan: plan, journal: journal)
        ASCCommandSupport.emit(subcommand: "release", data: [
            "stage": .string("authorization-template"),
            "projectID": .string(target.id),
            "channel": .string(channel),
            "planHash": .string(plan.planHash),
            "acceptedAsAuthorization": .bool(false),
            "authorizationTemplate": .object(payload),
            "artifacts": ManagedArtifacts.Location(lane: .release, planHash: plan.planHash,
                planPath: planPath, journalPath: journalPath, runID: journal.runID).json,
            "nextAction": .object(["kind": "blocked", "reason": "Record direct scoped consent before selecting an exact grant; the template is not authorization."]),
            "continuations": .object(["status": .array(continuation(stage: .status, runID: journal.runID).map(JSONValue.string))]),
        ], human: [
            "Review exact authorization scope for \(target.id) (\(plan.planHash)).",
            "Template is not an authorization; obtain a scoped user confirmation."
        ])
    }

    /// The checkout is anchored to the trusted descriptor and its observed git
    /// identity before anything calls Xcode, ASC or a release adapter.
    private func runFromCheckout(target: ReleaseProjectDescriptor) async throws {
        let worktree = try ReleaseProjectRegistry.checkoutPath(checkout, project: target)
        let container = try target.container(in: worktree)
        let runner = SwiftSubprocessCommandRunner()
        let sourceCommit = try await ReleaseProjectRegistry.verifyCheckout(
            project: target, checkout: worktree, runner: runner,
            requireClean: stageOption != .reconcile)
        let checkout = VerifiedCheckout(
            target: target, worktree: worktree, container: container, runner: runner, sourceCommit: sourceCommit
        )
        if stageOption == .prepare, let existingBuildID {
            return try await prepareFromExistingBuild(existingBuildID, checkout)
        }
        switch stageOption {
        case .inspect, .prepare:
            try await inspectOrPrepare(checkout)
        default:
            try await advanceRun(checkout)
        }
    }

    private struct VerifiedCheckout {
        let target: ReleaseProjectDescriptor
        let worktree: String
        let container: XcodeContainer
        let runner: SwiftSubprocessCommandRunner
        let sourceCommit: String
    }

    private func prepareFromExistingBuild(_ existingBuildID: String, _ checkout: VerifiedCheckout) async throws {
        let target = checkout.target
        let client = try ASCCommandSupport.makeClient(credentials: credentials, project: target.id)
        let app = try await Self.resolveAppID(client: client, expectedBundle: target.expectedBundleIdentifier, explicit: appID ?? target.ascAppID)
        let train = try await client.getBuildPreReleaseVersion(id: existingBuildID)
        guard let version = train.attributes?.version else { throw OpsError(code: .remoteStateError, message: "Selected build has no explicit marketing version.") }
        let selected = try await RemoteBuildIdentity.observe(id: existingBuildID, appID: app, bundleIdentifier: target.expectedBundleIdentifier,
            marketingVersion: version, platform: "IOS", client: client)
        let identity = XcodeIdentity(productName: target.xcode.scheme, teamID: target.expectedTeamID,
                                     marketingVersion: selected.marketingVersion, bundleIdentifier: target.expectedBundleIdentifier)
        try await prepare(target: target, worktree: checkout.worktree, container: checkout.container, identity: identity,
                          sourceCommit: checkout.sourceCommit, remoteBuild: selected)
    }

    private func inspectOrPrepare(_ checkout: VerifiedCheckout) async throws {
        let target = checkout.target
        let inspection = try await XcodeBuildIdentityProbe(
            runner: checkout.runner, projectDirectory: checkout.worktree, container: checkout.container,
            scheme: target.xcode.scheme, configuration: target.xcode.configuration,
            buildOverrides: target.xcode.buildOverrides
        ).inspect()
        let observed = inspection.identity
        try Self.validateXcodeIdentity(observed, target: target)
        guard stageOption == .inspect else {
            return try await prepare(target: target, worktree: checkout.worktree, container: checkout.container,
                                     identity: observed, sourceCommit: checkout.sourceCommit)
        }
        ASCCommandSupport.emit(subcommand: "release", data: [
            "stage": .string("inspect"),
            "channel": .string(channel),
            "project": try ReleaseProjectRegistry.json(target),
            "checkout": .string(checkout.worktree),
            "containerPath": .string(checkout.container.path),
            "buildPaths": .object(inspection.buildPaths.json),
            "sourceCommit": .string(checkout.sourceCommit),
            "observedMarketingVersion": .string(observed.marketingVersion),
            "observedBuild": observed.buildNumber.map(JSONValue.string) ?? .null,
            "observedTeamID": .string(observed.teamID),
            "nextStage": .string("prepare"),
            "remoteWrites": .bool(false),
        ], human: [
            "\(target.id): \(target.expectedBundleIdentifier) \(observed.marketingVersion)",
            "source: \(checkout.sourceCommit)",
            "Xcode: \(checkout.container.kind.rawValue) \(checkout.container.path)",
            "build paths: \(inspection.buildPaths.status); \(inspection.buildPaths.workingPaths.joined(separator: ", "))",
            "package cache: \(inspection.buildPaths.packageCachePath ?? "unknown")",
            "next: prepare a scoped release plan; no writes performed"
        ])
    }

    /// Reconcile or resume the sealed run in `--output-directory`.
    private func advanceRun(_ checkout: VerifiedCheckout) async throws {
        let target = checkout.target
        guard let output = outputDirectory else {
            throw OpsError(code: .usageError, message: "--output-directory is required for this stage.")
        }
        try PlanScaffoldInputs.validateOutputDirectory(output)
        let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: Self.planPath(in: output)))
        try Self.bind(plan: plan, target: target, channel: channel,
                      sourceCommit: stageOption == .reconcile ? nil : checkout.sourceCommit)
        if let appID, plan.app.id != appID {
            throw OpsError(code: .configurationError, message: "ASC app ID differs from sealed plan.")
        }
        let store = ReleaseJournalStore(url: URL(fileURLWithPath: Self.journalPath(in: output)))
        let journal = try store.load(boundTo: plan)

        // A disabled project performs no remote reads or writes.
        if stageOption == .resume {
            try Self.requireReleaseEnabled(target)
            guard authorizationPath != nil else {
                throw OpsError(code: .usageError,
                    message: "Resume requires the exact run-bound --authorization file.")
            }
            try await Self.validateLocalBuildForResume(plan: plan, target: target, runner: checkout.runner,
                                                       worktree: checkout.worktree, container: checkout.container, journal: journal)
        }

        // Re-observe the exact sealed app before building adapters; another key
        // or app is never an implicit fallback.
        let client = try ASCCommandSupport.makeClient(credentials: credentials, project: target.id)
        let app = try await client.getApp(id: plan.app.id)
        guard app.attributes?.bundleId == target.expectedBundleIdentifier else {
            throw OpsError(code: .remoteStateError, message: "ASC app identity drifted from the sealed plan.")
        }

        let grants: ReleaseAuthorizationBundle
        if let authorizationPath {
            grants = try ReleaseAuthorizationArtifactFile.read(
                at: URL(fileURLWithPath: authorizationPath),
                plan: plan, journalEvents: journal.events)
        } else {
            grants = .empty(planHash: plan.planHash, now: { Date() })
        }
        guard plan.predecessor == nil || predecessorPlanPath != nil else {
            throw OpsError(code: .usageError,
                message: "This run adopts a predecessor build; pass the same --predecessor-plan and --predecessor-journal.")
        }
        let container = checkout.container
        let loaded = ReleaseRunLoaded(
            plan: plan, store: store, authorization: grants,
            projectDirectory: checkout.worktree,
            workspacePath: container.kind == .workspace ? container.path : nil,
            projectPath: container.kind == .project ? container.path : nil,
            executionPath: .cleanBuild,
            predecessorPlanPath: predecessorPlanPath, predecessorJournalPath: predecessorJournalPath,
            credentials: credentials, credentialProject: target.id,
            xcodeBuildOverrides: target.xcode.buildOverrides)
        let state = stageOption == .reconcile
            ? try await loaded.engine().reconcile()
            : try await loaded.engine().resume(reviewedArchiveAttemptID: reviewedArchiveAttemptID)
        try emitState(state, tasks: try loaded.agentTasks(binding: target.binding), project: target.id)
    }

    private static func planPath(in directory: String) -> String {
        directory + "/" + ReleaseRecordArchive.planFileName
    }

    private static func journalPath(in directory: String) -> String {
        directory + "/" + ReleaseRecordArchive.journalFileName
    }

    static func requiresLocalXcodeIdentity(plan: ReleasePlan?) -> Bool {
        plan?.remoteBuild == nil
    }

    static func validateLocalBuildForResume(plan: ReleasePlan, target: ReleaseProjectDescriptor,
        runner: any CommandRunning, worktree: String, container: XcodeContainer, journal: ReleaseJournal? = nil) async throws {
        // A local checkout cannot prove the identity of a selected ASC binary.
        guard requiresLocalXcodeIdentity(plan: plan) else { return }
        // Recheck Xcode identity at the write boundary. The clean source
        // SHA alone cannot prove that a different scheme/container did not
        // change the produced Bundle ID, Team or marketing version.
        let observed = try await XcodeBuildIdentityProbe(
            runner: runner, projectDirectory: worktree, container: container,
            scheme: target.xcode.scheme,
            configuration: target.xcode.configuration,
            buildOverrides: target.xcode.buildOverrides
        ).identity()
        try Self.validateXcodeIdentity(observed, target: target, plan: plan)
        if SourceVersionCheck.hasPendingArchive(plan: plan, journal: journal) { try SourceVersionCheck.requireArchiveSource(observed, version: plan.release.marketingVersion) }
    }

    private func prepare(
        target: ReleaseProjectDescriptor, worktree: String,
        container: XcodeContainer, identity: XcodeIdentity, sourceCommit: String, remoteBuild: RemoteBuildReference? = nil
    ) async throws {
        guard let output = outputDirectory ?? ReleaseRecordArchive.root.map({ $0 + "/outputs/" + target.id + "/" + UUID().uuidString.lowercased() }) else {
            throw OpsError(code: .configurationError, message: "No durable release-record directory is configured.")
        }
        try PrivateReleaseOutputPolicy.requireOutsideGitCheckout(output)
        guard authorizationPath == nil else {
            throw OpsError(code: .usageError, message: "Preparing a plan never accepts authorization.")
        }
        let client = try ASCCommandSupport.makeClient(credentials: credentials, project: target.id)
        let resolvedAppID = try await Self.resolveAppID(
            client: client, expectedBundle: target.expectedBundleIdentifier, explicit: appID ?? target.ascAppID)
        // Immutable files must not be overwritten by a repeated prepare.
        let planPath = Self.planPath(in: output)
        let journalPath = Self.journalPath(in: output)
        guard !FileManager.default.fileExists(atPath: planPath),
              !FileManager.default.fileExists(atPath: journalPath) else {
            throw OpsError(code: .configurationError,
                message: "This output directory already contains a sealed plan or journal. Use --stage status.")
        }
        if channelOption == .testflight {
            try await Self.requireTestFlightGroupDecision(client: client, appID: resolvedAppID,
                bundleID: target.expectedBundleIdentifier,
                requestedIDs: groups.isEmpty ? target.testFlight?.defaultGroups ?? [] : groups)
        }
        let predecessor = try Self.predecessor(plan: predecessorPlanPath, journal: predecessorJournalPath,
            repository: target.repository, sourceCommit: sourceCommit)
        let prepared = try await preparation(
            app: resolvedAppID, target: target, worktree: worktree,
            container: container, output: output
        ).prepare(observedIdentity: identity, predecessor: predecessor, remoteBuild: remoteBuild, makeClient: { client })
        let draft = prepared.draft
        guard draft.source.repository == target.repository,
              draft.source.commit == sourceCommit, draft.app.id == resolvedAppID else {
            throw OpsError(code: .integrityError, message: "Release identity changed during planning.")
        }
        try Self.validateDeliveryAudience(channel: channel, groupIDs: draft.testFlight.groups.map(\.id))
        // Attach the registered gate before sealing, without re-reading a draft
        // file. A promotion adopts a build whose run already applied (or did
        // not apply) that gate, so it is not attached twice.
        let plan = try ReleasePlanFactory.create(
            from: predecessor == nil && remoteBuild == nil ? draft.requiringCrashSymbols(target.crashSymbols) : draft,
            predecessor: predecessor?.predecessor, remoteBuild: remoteBuild)
        try predecessor?.verify(matches: plan)
        try Self.bind(plan: plan, target: target, channel: channel, sourceCommit: sourceCommit)
        try prepared.writeFiles()
        try ReleasePlanFile.write(plan, to: URL(fileURLWithPath: planPath))
        let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
            .start(plan: plan, runID: UUID().uuidString.lowercased(), at: Date())
        let machine = ReleaseMachineProjection.state(for: plan, journal: journal)
        let reviewLogins = ReviewLoginSetup.json(for: plan, planPath: planPath)
        ASCCommandSupport.emit(subcommand: "release", data: [
            "stage": .string("prepare"),
            "project": try ReleaseProjectRegistry.json(target),
            "channel": .string(channel),
            "sourceCommit": .string(sourceCommit),
            "sourceVersion": Self.sourceVersion(identity, release: plan.release),
            "marketingVersion": .string(plan.release.marketingVersion),
            "build": .string(plan.release.build),
            "appID": .string(plan.app.id),
            "groupIDs": .array(draft.testFlight.groups.map { .string($0.id) }),
            "artifacts": ManagedArtifacts.Location(lane: .release, planHash: plan.planHash,
                planPath: planPath, journalPath: journalPath, runID: journal.runID).json,
            "planHash": .string(plan.planHash),
            "nextAction": ManagedArtifacts.next(continuation(stage: .reconcile, runID: journal.runID, worktree: worktree)),
            "continuations": .object([
                "status": .array(continuation(stage: .status, runID: journal.runID, worktree: worktree).map(JSONValue.string)),
                "authorizationTemplate": .array(continuation(stage: .authorizationTemplate, runID: journal.runID, worktree: worktree).map(JSONValue.string)),
            ]),
            "reviewLogins": reviewLogins,
            "isPromotion": .bool(plan.isPromotion),
            "remoteBuild": plan.remoteBuild.map { .object($0.evidence) } ?? .null,
            "recordDirectory": ReleaseRecordArchive.root.map(JSONValue.string) ?? .null,
            "copyForward": prepared.copyForwardPreview ?? .null,
            "releaseEnabled": .bool(target.releaseEnabled),
            "remoteWrites": .bool(false),
            "state": .object(try CanonicalJSON.object(from: machine)),
        ], human: [
            "prepared \(target.id) \(channel) \(plan.release.marketingVersion) (\(plan.release.build))",
            "plan: \(planPath)", "journal: \(journalPath)",
        ] + ReviewLoginSetup.humanLines(reviewLogins) + [
            "next: reconcile, inspect exact authorization-template, obtain user approval",
            target.releaseEnabled ? "no release writes performed" : "resume disabled by the registry release hold"
        ])
    }

    /// The sealed predecessor run, which must have built this exact source.
    static func predecessor(plan: String?, journal: String?, repository: RepositoryIdentity,
                            sourceCommit: String) throws -> ResolvedPromotionPredecessor? {
        guard let plan, let journal else { return nil }
        let resolved = try SealedJournalPromotionPredecessorResolver(
            planURL: URL(fileURLWithPath: plan), journalURL: URL(fileURLWithPath: journal)).resolve()
        let (sealed, _) = try ReleasePlanFile.readSealedPredecessorPlan(at: URL(fileURLWithPath: plan))
        guard sealed.source.repository == repository, resolved.repository == repository,
              resolved.predecessor.planHash == sealed.planHash else {
            throw OpsError(code: .integrityError,
                message: "The sealed predecessor repository differs from the selected project or its source records changed; select the exact intended predecessor run.")
        }
        guard sealed.source.commit == sourceCommit else {
            throw OpsError(code: .configurationError, message: """
                The predecessor build came from \(sealed.source.commit); this checkout is at \(sourceCommit). \
                Prepare from a clean checkout of the commit the build was archived from.
                """)
        }
        return resolved
    }

    static func requireTestFlightGroupDecision(client: ASCClient, appID: String, bundleID: String, requestedIDs: [String]) async throws {
        let setup = try await BetaGroupSetup.observe(client: client, appID: appID, bundleID: bundleID, requestedIDs: requestedIDs)
        guard !setup.requiresUserDecision else {
            throw OpsError(code: .interactionRequired,
                message: "Choose TestFlight groups before preparing a delivery. Ask the owner using betaGroupSetup; group changes need their own plan/run grant.",
                details: ["betaGroupSetup": .object(setup.payload)])
        }
    }

    static func validateDeliveryAudience(channel: String, groupIDs: [String]) throws {
        guard channel != "testflight" || !groupIDs.isEmpty else {
            throw OpsError(code: .configurationError,
                message: "No eligible TestFlight audience was selected. Use beta-groups setup to ask the owner, then beta-groups plan/run for separately authorized creation or --group for exact existing IDs. Uploading a build alone does not deliver it to testers.")
        }
    }

    static func sourceVersion(_ identity: XcodeIdentity, release: ReleasePlan.ReleaseIdentity) -> JSONValue {
        .object([
            "marketingVersion": .string(identity.marketingVersion),
            "build": identity.buildNumber.map(JSONValue.string) ?? .null,
            "matchesRelease": .bool(identity.marketingVersion == release.marketingVersion && identity.buildNumber == release.build),
        ])
    }

    static func validateXcodeIdentity(_ identity: XcodeIdentity, target: ReleaseProjectDescriptor, plan: ReleasePlan? = nil) throws {
        guard identity.bundleIdentifier == target.expectedBundleIdentifier else {
            throw OpsError(code: .configurationError,
                message: "Xcode app bundle \(identity.bundleIdentifier) differs from registered \(target.expectedBundleIdentifier).")
        }
        if target.expectedTeamID != identity.teamID {
            throw OpsError(code: .configurationError, message: "Xcode team differs from registered signing team.")
        }
        if let plan, identity.marketingVersion != plan.release.marketingVersion {
            throw OpsError(code: .configurationError, message: "Xcode marketing version differs from the sealed release plan.")
        }
    }

    static func bind(
        plan: ReleasePlan, target: ReleaseProjectDescriptor,
        channel: String, sourceCommit: String?
    ) throws {
        guard plan.app.bundleIdentifier == target.expectedBundleIdentifier,
              plan.source.repository == target.repository,
              sourceCommit.map({ plan.source.commit == $0 }) ?? true,
              plan.build.scheme == target.xcode.scheme,
              plan.build.configuration == target.xcode.configuration,
              (channel == "app-store") == (plan.appStore.submission == .submit)
        else {
            throw OpsError(code: .integrityError,
                message: "Sealed plan does not belong to the selected project, source or release channel.")
        }
    }

    func preparation(
        app: String, target: ReleaseProjectDescriptor, worktree: String,
        container: XcodeContainer, output: String
    ) -> ReleasePreparation {
        ReleasePreparation(
            app: app, scheme: target.xcode.scheme, configuration: target.xcode.configuration,
            projectDirectory: worktree, outputDirectory: output,
            workspace: container.kind == .workspace ? container.path : nil,
            projectPath: container.kind == .project ? container.path : nil,
            betaReview: betaReview, whatToTest: whatToTest,
            group: groups.isEmpty && channelOption == .testflight ? target.testFlight?.defaultGroups ?? [] : groups,
            metadataAuthoring: channelOption == .appStore ? "enabled" : "disabled",
            appStoreSubmission: channelOption == .appStore ? "submit" : "none",
            exportCompliance: exportCompliance, whatsNew: whatsNew, copyForwardFrom: copyForwardFrom, requireSourceMarketingVersion: true)
    }

    static func resolveAppID(
        client: ASCClient, expectedBundle: String, explicit: String?
    ) async throws -> String {
        if let explicit {
            let app = try await client.getApp(id: explicit)
            guard app.id == explicit, app.attributes?.bundleId == expectedBundle else {
                throw OpsError(code: .remoteStateError,
                    message: "Explicit ASC app ID does not match registered Bundle ID.")
            }
            return explicit
        }
        let items: [ASCAppResource]
        let page: ASCPagination
        do { (items, page) = try await client.listApps(limit: 2, cursor: nil, bundleID: expectedBundle) }
        catch let failure as OpsError where failure.code == .remoteStateError && failure.details?["httpStatus"] == nil {
            var details = failure.details ?? [:]
            details["evidenceIncomplete"] = .bool(true)
            throw OpsError(code: failure.code,
                message: "Could not finish the ASC lookup for bundle \(expectedBundle). Supply the exact --app ID or retry.",
                details: details)
        }
        guard items.allSatisfy({ $0.attributes?.bundleId == expectedBundle }) else {
            throw OpsError(code: .remoteStateError,
                message: "ASC returned an app outside the requested Bundle ID filter. Supply the exact --app ID.",
                details: ["evidenceIncomplete": .bool(true)])
        }
        guard items.count == 1, !page.hasMore else {
            throw OpsError(code: .remoteStateError,
                message: "The ASC lookup did not find a unique app for bundle \(expectedBundle). Confirm the selected credential and Bundle ID, or supply the exact --app ID.")
        }
        return items[0].id
    }

    private func continuation(stage: ReleaseStageOption, runID: String, worktree: String? = nil) -> [String] {
        var argv = ["pellar", "release", "--project", project, "--channel", channel, "--stage", stage.rawValue, "--run-id", runID]
        if let path = worktree ?? checkout { argv += ["--checkout", path] }
        if let registryDirectory { argv += ["--registry-directory", registryDirectory] }
        if stage == .reconcile || stage == .resume {
            if let predecessorPlanPath, let predecessorJournalPath { argv += ["--predecessor-plan", predecessorPlanPath, "--predecessor-journal", predecessorJournalPath] }
            argv += ManagedArtifacts.credentialArguments(credentials)
        }
        return argv
    }

    private func emitState(
        _ state: ReleaseMachineState, tasks: [ReleaseAgentTask], project: String
    ) throws {
        let planPath = Self.planPath(in: outputDirectory ?? "")
        let journalPath = Self.journalPath(in: outputDirectory ?? "")
        ASCCommandSupport.emit(subcommand: "release", data: [
            "stage": .string(stage), "projectID": .string(project),
            "channel": .string(channel),
            "state": .object(try CanonicalJSON.object(from: state)),
            "agentTasks": try RunCommandSupport.agentTasksJSON(tasks),
            "artifacts": ManagedArtifacts.Location(lane: .release, planHash: state.planHash,
                planPath: planPath, journalPath: journalPath, runID: state.runID).json,
            "nextAction": state.status == .unknown || state.nextAction == .reconcile || state.nextAction == .wait
                ? ManagedArtifacts.next(continuation(stage: .reconcile, runID: state.runID))
                : state.nextAction == .apply ? ManagedArtifacts.next(continuation(stage: .authorizationTemplate, runID: state.runID))
                : state.nextAction == .none ? .null : .object(["kind": "blocked", "reason": .string(state.recoverySuggestion ?? "Resolve the recorded owner action before continuing this run.")]),
            "continuations": .object(["status": .array(continuation(stage: .status, runID: state.runID).map(JSONValue.string))]),
            "completionCheck": tasks.isEmpty ? .null : .array(([
                "pellar", "completion", "plan", "--project", project,
                "--plan", planPath,
                "--journal", journalPath,
            ] + (checkout.map { ["--checkout", $0] } ?? [])
              + (registryDirectory.map { ["--registry-directory", $0] } ?? [])).map(JSONValue.string)),
        ], human: ["\(project) \(channel): \(state.status.rawValue), next \(state.nextAction.rawValue)"]
            + (state.recoverySuggestion.map { ["recovery: \($0)"] } ?? [])
            + tasks.map { "agent task: \($0.milestone.rawValue) \($0.marketingVersion) (\($0.build))" })
    }
}

/// Tells the owner which review demo logins to store before resume reads them.
/// Existence only: no value is ever read here.
enum ReviewLoginSetup {
    static func json(for plan: ReleasePlan, planPath: String? = nil) -> JSONValue {
        .array(plan.reviewLoginRequirements.map { need in
            let present = KeychainPresence.exists(service: need.service, account: need.account)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let name = need.demoAccountName
                .flatMap { try? String(decoding: encoder.encode($0), as: UTF8.self) } ?? "\"<demo account name>\""
            return .object([
                "service": .string(need.service), "account": .string(need.account),
                "demoAccountName": need.demoAccountName.map(JSONValue.string) ?? .null,
                "present": .bool(present),
                "action": present ? .null : .object([
                    "kind": .string("create_keychain_item"),
                    "service": .string(need.service), "account": .string(need.account),
                    "valueShape": .string("{\"name\":\(name),\"password\":\"<demo password>\"}"),
                    "setupCommand": .array(["pellar", "plan", "setup-review-logins", "--plan", planPath ?? "<sealed-plan-path>"].map(JSONValue.string)),
                    "instruction": .string("Run the setup command in the owner's local terminal: it shows the plan-bound account, takes hidden password input and stores the JSON automatically. Alternatively create this password item in Keychain Access with exactly this JSON as the password, keeping the name as shown. The password never goes in chat, files or command arguments. Resume reads it only at the review write."),
                ]),
            ])
        })
    }

    static func humanLines(_ value: JSONValue) -> [String] {
        guard case .array(let items) = value else { return [] }
        return items.flatMap { item -> [String] in
            guard case .object(let fields) = item, case .string(let service)? = fields["service"],
                  case .string(let account)? = fields["account"] else { return [] }
            guard fields["present"] == .bool(false), case .object(let action)? = fields["action"] else {
                return ["review login: \(service) / \(account) exists"]
            }
            var lines = ["review login: \(service) / \(account) is missing"]
            if case .array(let command)? = action["setupCommand"] {
                let arguments = command.compactMap { if case .string(let value) = $0 { value } else { nil } }
                lines.append("setup: " + arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " "))
            }
            for key in ["instruction", "valueShape"] {
                if case .string(let value)? = action[key] { lines.append("\(key): \(value)") }
            }
            return lines
        }
    }
}
