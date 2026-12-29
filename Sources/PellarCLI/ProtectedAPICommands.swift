import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

public struct ProtectedAPIPlanPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "prepare",
        abstract: "Read current project/resource proofs and prepare one fixed protected operation; never writes to ASC.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Registered project ID from the project registry; must be release-enabled with an ASC app ID.") public var project: String
    @Option(name: .customLong("input"), help: "Private input for one fixed protected operation, or - for bounded non-terminal stdin; values are not echoed.") public var input: String
    @Option(name: .customLong("output"), help: "Optional sealed plan path; otherwise use private storage keyed by the full plan hash.") public var output: String?
    @Option(name: .customLong("parent-id"), help: "Exact parent review submission ID, required only for review-item removal.") public var parentID: String?
    @Option(name: .customLong("registry-directory"), help: "Absolute directory holding trusted registered project JSON files.") public var registryDirectory: String?
    public init() {}
    public func run() async throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let value = try OfficialAPIInputFile.read(input)
        let action = try ProtectedAPIAction(operationID: value.operationID)
        _ = try action.resourceIDs(input: value)
        _ = try builder.prepare(value)
        guard (action == .removeDraftReviewItem ? parentID.map(PhasedReleasePolicyContext.validResourceID) == true : parentID == nil) else {
            throw OpsError(code: .usageError, message: "Provide --parent-id only for review-item removal, using its exact review submission ID.")
        }
        let provider = CurrentReleaseProjectPolicyProvider(registryDirectory: registryDirectory)
        let policy = try await provider.currentPolicy(projectID: project)
        guard policy.releaseEnabled, policy.ascAppID != nil else {
            throw OpsError(code: .authorizationError, message: "Protected preparation requires an enabled project with a registered ASC app ID.")
        }
        let flags = try credentials.flags(project: project, capability: KeyCapability(rawValue: value.operationID)), identity = try ASCCredentialsResolver.identity(flags: flags)
        let transport: any ASCTransporting
        if let fake = ASCOverrides.transport { transport = fake }
        else {
            let resolved = try ASCCredentialsResolver.resolve(flags: flags)
            guard resolved.identity == identity else {
                throw OpsError(code: .authorizationError, message: "Credential identity changed during protected preparation.")
            }
            transport = URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: resolved))
        }
        let context = try await ProtectedAPIExecution(transport: transport, catalog: catalog, projectPolicy: provider)
            .prepare(projectID: project, input: value, parentID: parentID)
        let plan = try APIMutationPlan.create(input: value, account: identity, policyContext: .protectedOperation(context), at: Date(), builder: builder)
        let location = try ManagedArtifacts.publishPlan(plan, lane: .api, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory))
        var preview = try CanonicalJSON.object(from: context)
        if action == .createInternalTester { preview.removeValue(forKey: "input") }
        ASCCommandSupport.emit(subcommand: "api plan prepare", data: ["artifacts": location.json,
            "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .api, group: "plan", verb: "show", location: location)),
            "project": .string(project), "context": .object(preview), "effect": .string(action.effectDescription),
            "requiresDirectConfirmation": true, "remoteWrites": false],
            human: [action.effectDescription, "Review api plan show, start its journal, then authorize this exact operation independently."])
    }
}
