import ArgumentParser
import Foundation
import PellarASC
import PellarCore
import PellarExecution

public struct PPOIconPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "icon-prepare",
        abstract: "Read a draft treatment's exact icon baseline and prepare one independent native icon change; no ASC writes.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .long, help: "Exact ASC app ID owning the experiment.") public var app: String
    @Option(name: .long, help: "Exact existing v2 experiment resource ID.") public var experiment: String
    @Option(name: .long, help: "Exact existing treatment resource ID in the experiment.") public var treatment: String
    @Option(name: .customLong("icon-name"), help: "Exact alternate icon name to select from the published app binary.") public var iconName: String
    @Option(name: .long, help: "Optional registered project for credential capability routing.") public var project: String?
    @Option(name: .long, help: "Optional explicit new private plan path; otherwise use managed product-pages artifacts.") public var output: String?
    public init() {}
    public func run() async throws {
        guard [app, experiment, treatment].allSatisfy(PhasedReleasePolicyContext.validResourceID) else {
            throw OpsError(code: .usageError, message: "Select exact app, experiment and treatment IDs.")
        }
        let capability = KeyCapability(rawValue: "appStoreVersionExperimentTreatments_updateInstance")
        let flags = try credentials.flags(project: project, capability: capability)
        let identity = try ASCCredentialsResolver.identity(flags: flags)
        let route = try NativeOperationRouting(credentials: credentials, project: project, app: app,
                                               fallbackCapability: capability, lockedIdentity: identity)
        let client = ASCClient(transport: route)
        let resource = try await client.experimentV2(id: experiment)
        try PPOIconWorkflow.requireDraft(resource, appID: app, experimentID: experiment)
        let existing = try await client.experimentTreatment(id: treatment)
        guard existing.type == "appStoreVersionExperimentTreatments", existing.id == treatment,
              existing.relationshipID("appStoreVersionExperimentV2") == experiment else {
            throw OpsError(code: .interactionRequired, message: "The exact treatment does not belong to the selected experiment.")
        }
        let icon = PPOIconSelection(name: iconName, baselineName: existing.attribute("appIconName"), identity: identity, projectID: project)
        try icon.validate()
        let binary = try await PPOIconWorkflow.binaryCheck(client: client, appID: app, experimentID: experiment, name: icon.name)
        let plan = try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: Date()), appID: app,
            operations: [.init(id: "set-icon", action: .setTreatmentIcon, experiment: .init(id: experiment), treatment: .init(id: treatment), icon: icon)]))
        let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project))
        ASCCommandSupport.emit(subcommand: "experiments icon-prepare", data: ["planHash": .string(plan.planHash),
            "artifacts": location.json, "iconBinaryCheck": .object(binary), "customerVisibility": "not_verified",
            "preview": .array(ProductPagePreview.lines(plan).map(JSONValue.string)), "remoteWrites": false,
            "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .productPages, group: "plan", verb: "show", location: location))],
            human: ProductPagePreview.lines(plan) + ["No ASC write occurred. Confirm the exact icon effect independently before product-pages run."])
    }
}
