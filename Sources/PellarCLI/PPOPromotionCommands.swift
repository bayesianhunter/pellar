import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

public struct PPOPromotionsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "ppo-promotions",
        abstract: "Prepare and observe exact irreversible treatment media promotions; no automatic winner selection.",
        subcommands: [PPOPromotionPrepareCommand.self, PPOPromotionStatusCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct PPOPromotionPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "prepare",
        abstract: "Read exact non-running experiment, treatment, target version and media effects; save a local plan without ASC writes.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .long, help: "Registered project ID whose current app identity and release policy gate promotion.") public var project: String
    @Option(name: .long, help: "Exact v2 product page experiment resource ID.") public var experiment: String
    @Option(name: .long, help: "Exact treatment resource ID in the selected experiment.") public var treatment: String
    @Option(name: .customLong("version-id"), help: "Exact target App Store version resource ID; never a marketing version string.") public var versionID: String
    @Option(name: .customLong("registry-directory"), help: "Absolute trusted project-registry directory.") public var registryDirectory: String?
    @Option(name: .long, help: "Optional new private plan path; otherwise use managed API artifacts.") public var output: String?
    public init() {}
    public func run() async throws {
        guard [project, experiment, treatment, versionID].allSatisfy(PhasedReleasePolicyContext.validResourceID) else {
            throw OpsError(code: .usageError, message: "Select exact single-segment project and ASC resource IDs.")
        }
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let flags = try credentials.flags(project: project, capability: .init(rawValue: "appStoreVersionPromotions_createInstance"))
        let identity = try ASCCredentialsResolver.identity(flags: flags)
        let transport = try promotionTransport(flags: flags, identity: identity)
        let policy = CurrentReleaseProjectPolicyProvider(registryDirectory: registryDirectory)
        let context = try await PPOPromotionExecution(transport: transport, catalog: catalog, projectPolicy: policy)
            .prepare(projectID: project, experimentID: experiment, treatmentID: treatment, versionID: versionID)
        let plan = try APIMutationPlan.create(input: context.operationInput(), account: identity,
                                            policyContext: .ppoPromotion(context), at: Date(), builder: builder)
        let location = try ManagedArtifacts.publishPlan(plan, lane: .api, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory))
        ASCCommandSupport.emit(subcommand: "ppo-promotions prepare", data: ["planHash": .string(plan.planHash),
            "context": try JSONValue.fromEncodable(context), "effect": .string(PPOPromotionSnapshot.effectDescription),
            "artifacts": location.json, "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .api, group: "plan", verb: "show", location: location)),
            "requiresDirectConfirmation": true, "remoteWrites": false, "customerVisibility": "not_verified"],
            human: [PPOPromotionSnapshot.effectDescription, "Review the exact API plan, start its journal and authorize independently before apply."])
    }
}

public struct PPOPromotionStatusCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "status",
        abstract: "Observe the original promotion plan/run and exact target media; never replay a mutation.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .long, help: "Explicit private promotion API plan path; mutually exclusive with plan-hash and run-id.") public var plan: String?
    @Option(name: .long, help: "Exact journal path, only with explicit plan.") public var journal: String?
    @Option(name: .customLong("plan-hash"), help: "Complete managed API plan hash.") public var planHash: String?
    @Option(name: .customLong("run-id"), help: "Exact existing managed API run UUID.") public var runID: String?
    @Option(name: .customLong("registry-directory"), help: "Absolute trusted project-registry directory for project scope.") public var registryDirectory: String?
    public init() {}
    public func run() async throws {
        let location = try ManagedArtifacts.resolve(lane: .api, planPath: plan, journalPath: journal, planHash: planHash, runID: runID)
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let sealed = try APIMutationFiles.readPlan(at: URL(fileURLWithPath: location.planPath), builder: builder)
        guard case .ppoPromotion(let context)? = sealed.draft.policyContext else {
            throw OpsError(code: .usageError, message: "Select an exact native PPO promotion API plan.")
        }
        let store = APIMutationJournalStore(url: URL(fileURLWithPath: location.journalPath), builder: builder)
        let run = try store.load(plan: sealed)
        guard run.intent != nil else { throw OpsError(code: .interactionRequired, message: "This promotion has no dispatched intent; read its plan before independently authorizing apply.") }
        let flags = try credentials.flags(project: context.projectID, capability: .init(rawValue: sealed.draft.input.operationID))
        let identity = try ASCCredentialsResolver.identity(flags: flags)
        guard identity == sealed.draft.account else { throw OpsError(code: .authorizationError, message: "Promotion observation must use its original exact credential identity.") }
        let transport = try promotionTransport(flags: flags, identity: identity)
        let facts = try await PPOPromotionExecution(transport: transport, catalog: catalog,
            projectPolicy: CurrentReleaseProjectPolicyProvider(registryDirectory: registryDirectory)).observe(plan: sealed, journal: run)
        _ = try store.recordObservation(plan: sealed, journal: run, facts: facts, at: Date())
        var observedLocation = location; observedLocation.runID = run.runID
        ASCCommandSupport.emit(subcommand: "ppo-promotions status", data: ["artifacts": observedLocation.json,
            "journalStatus": .string(run.status), "businessObservation": .object(facts), "remoteWrites": false,
            "nextAction": .null], human: ["Original promotion observed; automatic replay is forbidden and customer visibility remains unverified."])
    }
}

private func promotionTransport(flags: ASCCredentialFlags, identity: APICredentialIdentity) throws -> any ASCTransporting {
    if let transport = ASCOverrides.transport { return transport }
    let resolved = try ASCCredentialsResolver.resolve(flags: flags)
    guard resolved.identity == identity else { throw OpsError(code: .authorizationError, message: "Credential identity changed during promotion setup.") }
    return URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: resolved))
}
