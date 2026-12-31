import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

public struct PPOStopPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "stop-prepare",
        abstract: "Read a running experiment and prepare an irreversible stop for separate confirmation. Performs no ASC write.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .long, help: "Exact ASC app ID owning the running experiment.") public var app: String
    @Option(name: .long, help: "Exact running v2 experiment resource ID.") public var experiment: String
    @Option(name: .long, help: "Optional registered project for credential routing.") public var project: String?
    @Option(name: .long, help: "New private plan path. Omit to use managed product-pages artifacts.") public var output: String?
    public init() {}
    public func run() async throws {
        guard [app, experiment].allSatisfy(PhasedReleasePolicyContext.validResourceID) else {
            throw OpsError(code: .usageError, message: "Select exact app and experiment IDs.")
        }
        let capability = KeyCapability(rawValue: PPOStopSelection.operationID)
        let flags = try credentials.flags(project: project, capability: capability)
        let identity = try ASCCredentialsResolver.identity(flags: flags)
        let route = try NativeOperationRouting(credentials: credentials, project: project, app: app,
            fallbackCapability: capability, lockedIdentity: identity)
        let selection = try await ProductPageExecution.stopSelection(client: ASCClient(transport: route),
            appID: app, experimentID: experiment, identity: identity, projectID: project, at: Date())
        let plan = try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: Date()), appID: app,
            operations: [.init(id: "stop", action: .stopExperiment, experiment: .init(id: experiment), stop: selection)]))
        let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project))
        ASCCommandSupport.emit(subcommand: "experiments stop-prepare", data: ["planHash": .string(plan.planHash),
            "artifacts": location.json,
            "preview": .array(ProductPagePreview.lines(plan).map(JSONValue.string)), "remoteWrites": false,
            "requiresDirectConfirmation": true,
            "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .productPages, group: "plan", verb: "show", location: location))]
            .merging(ProductPagePreview.visibility(plan.draft.operations)) { _, field in field },
            human: ProductPagePreview.lines(plan) + ["No ASC write occurred. Confirm the irreversible stop separately."])
    }
}
