import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

/// Narrow entry point for the same journal-claimed recovery used by resume.
public struct RunRecoverBetaCopyCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "recover-beta-copy",
        abstract: "Complete an interrupted metadata intent using existing locale PATCHes only; preserves review credentials."
    )
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("plan"), help: "Original immutable plan JSON path.") var planPath: String
    @Option(name: .customLong("journal"), help: "Original hash-chain journal path.") var journalPath: String
    @Option(name: .customLong("authorization"), help: "Same canonical authorization consumed by the pending attempt.") var authorizationPath: String
    @Option(name: .customLong("attempt-id"), help: "Exact pending metadata attempt UUID after reviewed recovery.") var attemptID: String
    public init() {}

    public func run() async throws {
        do {
            let plan = try ReleasePlanFile.readPlan(at: URL(fileURLWithPath: planPath))
            try ReleaseProjectRegistry.requireNoReleaseHold(plan: plan)
            let store = ReleaseJournalStore(url: URL(fileURLWithPath: journalPath))
            let journal = try store.load(boundTo: plan)
            let state = ReleaseMachineProjection.state(for: plan, journal: journal)
            guard let step = plan.steps.first(where: { $0.kind == .syncBetaReviewMetadata }),
                  state.status == .unknown, state.currentStepID == step.id,
                  let intent = journal.events.last(where: { $0.stepID == step.id && $0.kind == .applyStarted }),
                  intent.attemptID == attemptID else {
                throw OpsError(code: .interactionRequired, message: "Recovery requires the exact unresolved metadata attempt in this run.")
            }
            let bundle = try ReleaseAuthorizationArtifactFile.read(at: URL(fileURLWithPath: authorizationPath), plan: plan, journalEvents: journal.events)
            try Self.validateOriginalGrant(bundle: bundle, plan: plan, step: step,
                journal: journal, intent: intent, now: Date())
            let project = try ReleaseProjectRegistry.project(bundleIdentifier: plan.app.bundleIdentifier)?.id
            let (client, routing) = try ASCCommandSupport.releaseClient(credentials: credentials, project: project, app: plan.app.id)
            guard intent.evidence["_ops_signing_identity"] == (routing?.binding(for: step.kind) ?? .null) else {
                throw OpsError(code: .authorizationError, message: "Recover with the original ASC identity recorded in the pending attempt.")
            }
            let adapter = BetaReviewAdapter(client: ASCTestFlightAPIClient(client: client),
                authorizations: bundle.testFlightAuthorizations, secretVault: OpsContext.current.secretVault)
            let engine = ReleaseExecutionEngine(plan: plan, journal: store,
                adapters: try ReleaseAdapterSet([adapter]), applyAuthorizer: bundle,
                stepSigningEvidence: routing.map { route in { @Sendable kind in route.binding(for: kind) } })
            let result = try await engine.resumeRecovery(stepID: step.id, attemptID: attemptID)
            ASCCommandSupport.emit(subcommand: "run recover-beta-copy",
                data: ["planHash": .string(plan.planHash), "runID": .string(journal.runID),
                    "attemptID": .string(attemptID), "state": .string(result.status.rawValue),
                    "evidence": .object(result.latestEvidence[step.id] ?? [:]),
                    "nextAction": .string(result.nextAction.rawValue)],
                human: [result.recoverySuggestion ?? "Reconcile the original run."])

        } catch let error as ReleaseJournalError where error.fault == .conflict {
            throw OpsError(code: .interactionRequired,
                message: "The journal changed during recovery; reconcile the exact original attempt before continuing.")
        } catch { throw CommandFailure.map(error, action: "recover exact Beta copy remainder", style: .run) }
    }

    static func validateOriginalGrant(bundle: ReleaseAuthorizationBundle,
        plan: ReleasePlan, step: ReleasePlan.ReleaseStep, journal: ReleaseJournal,
        intent: ReleaseJournalEvent, now: Date) throws {
        try validatePendingIntent(plan: plan, step: step, journal: journal, intent: intent)
        let decision = bundle.authorize(plan: plan, step: step, artifactFingerprint: journal.artifactFingerprint, journalEvents: journal.events)
        guard decision.allowed, let authorizationID = decision.authorizationID,
                  intent.evidence["authorization_id"] == .string(authorizationID),
                  let entry = bundle.artifact.authorizations.first(where: { $0.stepIDs.contains(step.id) }),
                  entry.action == .syncBetaReviewMetadata,
                  GrantWindow(authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt)?.isCurrent(at: now) == true,
                  ["authorization_action", "authorization_binding_sha256", "authorization_confirmation_sha256", "authorization_schema_version", "authorization_step_ids"].allSatisfy({
                      intent.evidence[$0] != nil && intent.evidence[$0] == decision.authorizationEvidence[$0]
                  }) else {
                throw OpsError(code: .authorizationError, message: "Recovery needs the same unexpired exact grant recorded by the pending \(step.id) attempt.")
            }
    }

    private static func validatePendingIntent(plan: ReleasePlan, step: ReleasePlan.ReleaseStep,
        journal: ReleaseJournal, intent: ReleaseJournalEvent) throws {
        let state = ReleaseMachineProjection.state(for: plan, journal: journal)
        guard state.status == .unknown, state.currentStepID == step.id,
              intent.kind == .applyStarted, intent.stepID == step.id,
              intent == journal.events.last(where: { $0.stepID == step.id && $0.kind == .applyStarted }),
              intent.evidence["replaySafety"] == .string("observe_only_after_ambiguous_write"),
              !journal.events.contains(where: {
                  $0.stepID == step.id && $0.sequence > intent.sequence
                      && ([.stepSucceeded, .stepFailed].contains($0.kind)
                          || ($0.kind == .stepWaiting && $0.attemptID == intent.attemptID))
              }) else {
            throw OpsError(code: .interactionRequired, message: "The recorded \(step.id) attempt is already resolved; recovery cannot reinterpret historical intent.")
        }
    }
}
