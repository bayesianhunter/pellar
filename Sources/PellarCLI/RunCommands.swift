import ArgumentParser
import PellarCore
import PellarExecution
import Foundation

public struct RunCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Create and inspect plan-bound recoverable release runs.",
        subcommands: [
            RunStartCommand.self, RunStatusCommand.self, RunCancelPreparedCommand.self, RunReconcileCommand.self,
            RunResumeCommand.self, RunAuthorizationTemplateCommand.self,
            RunAuthorizationValidateCommand.self, RunRecoverExportCommand.self, RunRecoverBetaCopyCommand.self,
        ]
    )

    @OptionGroup public var global: GlobalOptions

    public init() {}
}

public struct RunCancelPreparedCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "cancel-prepared",
        abstract: "Permanently close an untouched prepared release locally, before any observation or execution.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.") var planPath: String
    @Option(name: .customLong("journal"), help: "Exact prepared release journal JSONL path.") var journalPath: String
    @Option(name: .customLong("run-id"), help: "Exact run UUID shown for the preparation.") var runID: String
    public init() {}
    public func run() async throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
            let store = ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
            let journal = try await store.cancelPrepared(plan: plan, runID: runID, at: Date())
            ASCCommandSupport.emit(subcommand: "run cancel-prepared", data: ["runID": .string(journal.runID),
                "planHash": .string(plan.planHash), "status": "cancelled", "remoteWrites": false],
                human: ["Cancelled prepared release " + journal.runID + "."])
        } catch { throw CommandFailure.map(error, action: "cancel prepared release", style: .run) }
    }
}

public struct RunRecoverExportCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "recover-export",
        abstract: "Seal a successful unresolved export from exact recorded Xcode logs; no ASC call or journal write."
    )
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.")
    var planPath: String
    @Option(name: .customLong("journal"), help: "Original append-only journal JSONL path.")
    var journalPath: String
    public init() {}
    public func run() throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
            let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: journalPath)).load(boundTo: plan)
            ASCCommandSupport.emit(
                subcommand: "run recover-export",
                data: try XcodeExportOutcomeRecovery.recover(plan: plan, journal: journal),
                human: ["Export outcome recovered; reconcile with the original run tool before any upload."]
            )
        } catch { throw CommandFailure.map(error, action: "recover local Xcode export outcome", style: .run) }
    }
}

public struct RunReconcileCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "reconcile",
        abstract: "Observe local and remote truth without calling any apply/write adapter."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup var options: ReleaseRunOptions

    @Flag(
        name: .customLong("reseal-readiness"),
        help: "Re-observe App Store readiness and append a superseding seal (read-only; refused once any later step has apply_started). Earlier submission grants stop matching."
    )
    var resealReadiness = false

    public init() {}

    public mutating func run() async throws {
        do {
            let loaded = try options.load()
            let engine = try loaded.engine()
            try RunCommandSupport.emit(
                subcommand: "run reconcile",
                state: resealReadiness ? try await engine.resealReadiness() : try await engine.reconcile(),
                tasks: try loaded.agentTasks(binding: loaded.resolvedBinding),
                planPath: options.planPath, journalPath: options.journalPath
            )
        } catch { throw CommandFailure.map(error, action: "reconcile release run", style: .run) }
    }
}

public struct RunResumeCommand: AsyncParsableCommand {
    public static let maximumWaitSeconds = 86_400
    public static let configuration = CommandConfiguration(
        commandName: "resume",
        abstract: "Reconcile first, then apply only exact artifact-authorized steps."
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup var options: ReleaseRunOptions

    @Option(
        name: .customLong("max-wait-seconds"),
        help: "Bounded convergence wait budget (0–86400, default 0)."
    )
    var maxWaitSeconds = 0

    @Option(name: .customLong("reviewed-archive-attempt"),
        help: "Exact failed archive attempt UUID after reviewing the failure and any external build-phase effects.")
    var reviewedArchiveAttemptID: String?

    public init() {}

    public mutating func run() async throws {
        do {
            guard (0...Self.maximumWaitSeconds).contains(maxWaitSeconds) else {
                throw OpsError(
                    code: .usageError,
                    message: "--max-wait-seconds must be between 0 and \(Self.maximumWaitSeconds)."
                )
            }
            // The same hold `release --stage resume` enforces; checked before
            // any checkout, credential or remote access.
            let sealed = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: options.planPath))
            try ReleaseProjectRegistry.requireNoReleaseHold(plan: sealed)
            let loaded = try options.load()
            if options.authorizationPath != nil {
                try await RunResumeSourceCheck.requireArchivableSource(loaded)
            }
            try RunCommandSupport.emit(
                subcommand: "run resume",
                state: try await loaded.engine().resume(maxWaitSeconds: maxWaitSeconds,
                    reviewedArchiveAttemptID: reviewedArchiveAttemptID),
                tasks: try loaded.agentTasks(binding: loaded.resolvedBinding),
                planPath: options.planPath, journalPath: options.journalPath
            )
        } catch { throw CommandFailure.map(error, action: "resume release run", style: .run) }
    }
}

public struct RunAuthorizationTemplateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "authorization-template",
        abstract: "Inspect plan/journal-bound authorization fields without remote calls or writes."
    )

    @OptionGroup public var global: GlobalOptions

    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.")
    var planPath: String

    @Option(name: .customLong("journal"), help: "Append-only journal JSONL path.")
    var journalPath: String

    public init() {}

    public func run() throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
            let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
                .load(boundTo: plan)
            ASCCommandSupport.emit(
                subcommand: "run authorization-template",
                data: [
                    "authorizationTemplate": .object(
                        try ReleaseAuthorizationTemplate.make(plan: plan, journal: journal)
                    ),
                ],
                human: [
                    "authorization template for plan \(plan.planHash) (inspection only; not accepted as authorization)"
                ]
            )
        } catch {
            throw CommandFailure.map(error, action: "inspect authorization template", style: .run)
        }
    }
}

public struct RunAuthorizationValidateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "authorization-validate",
        abstract: "Strictly validate a canonical authorization artifact without any apply or remote call."
    )

    @OptionGroup public var global: GlobalOptions

    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.")
    var planPath: String

    @Option(name: .customLong("authorization"), help: "Canonical 0600 authorization artifact path.")
    var authorizationPath: String

    /// Current Pellar authorization is always bound to its journal.
    @Option(name: .customLong("journal"), help: "Journal JSONL path for the current Pellar run-bound authorization.")
    var journalPath: String?

    public init() {}

    public func run() throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
            var journalEvents: [ReleaseJournalEvent] = []
            if let journalPath {
                journalEvents = try ReleaseJournalStore(
                    url: URL(fileURLWithPath: journalPath)
                ).load(boundTo: plan).events
            }
            let bundle = try ReleaseAuthorizationArtifactFile.read(
                at: URL(fileURLWithPath: authorizationPath),
                plan: plan,
                journalEvents: journalEvents
            )
            ASCCommandSupport.emit(
                subcommand: "run authorization-validate",
                data: [
                    "valid": .bool(true),
                    "schemaVersion": .string(bundle.artifact.schemaVersion),
                    "runID": bundle.artifact.runID.map(JSONValue.string) ?? .null,
                    "planHash": .string(bundle.artifact.planHash),
                    "authorizationCount": .int(bundle.artifact.authorizations.count),
                    "actions": .array(
                        bundle.artifact.authorizations.map {
                            JSONValue.string($0.action.rawValue)
                        }
                    ),
                    "authorizations": .array(
                        try bundle.artifact.authorizations.map { entry in
                            .object([
                                "authorizationID": .string(entry.authorizationID),
                                "action": .string(entry.action.rawValue),
                                "stepIDs": .array(entry.stepIDs.map(JSONValue.string)),
                                "confirmationSHA256": .string(
                                    try CanonicalJSON.sha256(of: entry.confirmationText)
                                ),
                            ])
                        }
                    ),
                ],
                human: [
                    "valid authorization artifact: \(bundle.artifact.authorizations.count) exact grant(s)"
                ]
            )
        } catch {
            throw CommandFailure.map(error, action: "validate authorization artifact", style: .run)
        }
    }
}

public struct RunStartCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Validate the plan and atomically create an append-only run journal."
    )

    @OptionGroup public var global: GlobalOptions

    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.")
    public var planPath: String

    @Option(name: .customLong("journal"), help: "Append-only journal JSONL path.")
    public var journalPath: String

    @Option(name: .customLong("run-id"), help: "Canonical lowercase UUID; generated when omitted.")
    public var runID: String?

    @Option(
        name: .customLong("predecessor-plan"),
        help: "Sealed predecessor plan JSON of a promotion plan; verified before the journal is created."
    )
    public var predecessorPlanPath: String?

    @Option(
        name: .customLong("predecessor-journal"),
        help: "Sealed predecessor journal JSONL of a promotion plan; verified before the journal is created."
    )
    public var predecessorJournalPath: String?

    public init() {}

    public func run() throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
            // Same flags as reconcile/resume. Verified up front so a run is
            // never created against a predecessor it will later refuse.
            switch (predecessorPlanPath, predecessorJournalPath) {
            case (nil, nil):
                break
            case (let planPath?, let journalPath?):
                guard plan.isPromotion else {
                    throw OpsError(code: .usageError, message: "--predecessor-plan/--predecessor-journal apply only to a promotion plan.")
                }
                try SealedJournalPromotionPredecessorResolver(
                    planURL: URL(fileURLWithPath: planPath),
                    journalURL: URL(fileURLWithPath: journalPath)
                ).resolve().verify(matches: plan)
            default:
                throw OpsError(code: .usageError, message: "--predecessor-plan and --predecessor-journal must be supplied together.")
            }
            // Read the registry before the journal is created, so its failure leaves nothing behind.
            let binding = try ReleaseProjectRegistry.project(bundleIdentifier: plan.app.bundleIdentifier)?.binding
            let store = ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
            let journal = try store.start(
                plan: plan,
                runID: runID ?? UUID().uuidString.lowercased(),
                at: Date()
            )
            try RunCommandSupport.emit(
                subcommand: "run start",
                state: ReleaseMachineProjection.state(for: plan, journal: journal),
                tasks: ReleaseAgentTasks.derive(plan: plan, journal: journal, binding: binding),
                planPath: planPath, journalPath: journalPath
            )
        } catch {
            throw CommandFailure.map(error, action: "start release run", style: .run)
        }
    }
}

public struct RunStatusCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Validate and project stable machine state from an existing journal."
    )

    @OptionGroup public var global: GlobalOptions

    @Option(name: .customLong("plan"), help: "Immutable release plan JSON path.")
    public var planPath: String

    @Option(name: .customLong("journal"), help: "Append-only journal JSONL path.")
    public var journalPath: String

    public init() {}

    public func run() throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
            let journal = try ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
                .load(boundTo: plan)
            try RunCommandSupport.emit(
                subcommand: "run status",
                state: ReleaseMachineProjection.state(for: plan, journal: journal),
                tasks: ReleaseAgentTasks.derive(
                    plan: plan, journal: journal,
                    binding: try ReleaseProjectRegistry.project(bundleIdentifier: plan.app.bundleIdentifier)?.binding),
                planPath: planPath, journalPath: journalPath
            )
        } catch {
            throw CommandFailure.map(error, action: "read release run status", style: .run)
        }
    }
}

enum RunCommandSupport {
    static func emit(subcommand: String, state: ReleaseMachineState, tasks: [ReleaseAgentTask], planPath: String? = nil, journalPath: String? = nil) throws {
        let context = OpsContext.current
        if context.mode.json {
            context.channels.out(
                EnvelopeEncoding.encode(
                    Envelope.success(
                        command: "\(context.toolName) \(subcommand)",
                        data: [
                            "state": .object(try CanonicalJSON.object(from: state)),
                            "agentTasks": try agentTasksJSON(tasks),
                            "completionCheck": !tasks.isEmpty && planPath != nil && journalPath != nil
                                ? .array(["pellar", "completion", "plan", "--plan", planPath!, "--journal", journalPath!].map(JSONValue.string)) : .null,
                        ]
                    )
                )
            )
        } else {
            for task in tasks {
                context.channels.out("agent task: \(task.milestone.rawValue) \(task.marketingVersion) (\(task.build))")
            }
            let step = state.currentStepID.map { " step=\($0)" } ?? ""
            context.channels.out(
                "run \(state.runID) \(state.status.rawValue)\(step) next=\(state.nextAction.rawValue)"
            )
            if let recovery = state.recoverySuggestion {
                context.channels.out("recovery: \(recovery)")
            }
        }
    }

    static func agentTasksJSON(_ tasks: [ReleaseAgentTask]) throws -> JSONValue {
        .array(try tasks.map { try JSONDecoder().decode(JSONValue.self, from: CanonicalJSON.data(for: $0)) })
    }
}

/// The archive adapter re-verifies the source after durable intent; checking
/// here first lets an operator fix the checkout before the step starts.
/// Without a grant nothing can be archived, so only a granted run is checked.
enum RunResumeSourceCheck {
    static func requireArchivableSource(_ loaded: ReleaseRunLoaded) async throws {
        let runner: any CommandRunning
        if let injected = ReleaseRunOverrides.sourceRunner {
            runner = injected
        } else if ReleaseRunOverrides.adapterFactory == nil {
            runner = SwiftSubprocessCommandRunner()
        } else {
            return
        }
        let plan = loaded.plan
        guard !plan.isPromotion, loaded.executionPath == .cleanBuild,
              let archive = plan.steps.first(where: { $0.kind == .archive })
        else { return }
        let journal = try loaded.store.load(boundTo: plan)
        guard wouldDispatch(archive, in: journal, loaded: loaded) else { return }
        guard try await RepositoryObservation.read(runner: runner, directory: loaded.projectDirectory)
                == plan.source.repository else {
            throw OpsError(code: .configurationError,
                message: "--project-directory's Git origin does not match the plan's repository; archive was not started.")
        }
        let git = GitFacts(runner: runner, directory: loaded.projectDirectory)
        let head = try await git.headCommit()
        guard head == plan.source.commit else {
            throw OpsError(code: .configurationError,
                message: "--project-directory is at \(head), not the plan's commit \(plan.source.commit); check out that commit, then resume.")
        }
        guard try await git.porcelainStatus().isEmpty else {
            throw OpsError(code: .configurationError,
                message: "--project-directory has changed or untracked files; the archive must build the plan's exact commit. Commit, stash or remove them so git status is empty, then resume.")
        }
    }

    /// Only a fresh archive dispatch is checked here: an unresolved attempt is
    /// reconciled first, and the adapter's own source gate still guards it.
    private static func wouldDispatch(
        _ archive: ReleasePlan.ReleaseStep, in journal: ReleaseJournal, loaded: ReleaseRunLoaded
    ) -> Bool {
        let events = journal.events.filter { $0.stepID == archive.id }
        if events.contains(where: { [.stepSucceeded, .stepFailed].contains($0.kind) }) { return false }
        if let started = events.last(where: { $0.kind == .applyStarted }),
           !events.contains(where: {
               $0.sequence > started.sequence && $0.kind == .stepWaiting && $0.attemptID == started.attemptID
           }) {
            return false
        }
        return loaded.authorization.authorize(
            plan: loaded.plan, step: archive, artifactFingerprint: nil, journalEvents: journal.events
        ).allowed
    }
}
