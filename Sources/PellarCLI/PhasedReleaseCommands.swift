import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

/// The port reloads the actual selected registry at every gate. No plan boolean
/// or cached descriptor is substituted for the caller's current policy.
struct CurrentReleaseProjectPolicyProvider: ReleaseProjectPolicyProviding {
    let registryDirectory: String?
    func currentPolicy(projectID: String) async throws -> ReleaseProjectPolicySnapshot {
        let descriptor = try ReleaseProjectRegistry.load(id: projectID, from: ReleaseProjectRegistry.directories(registryDirectory))
        return .init(projectID: descriptor.id, expectedBundleIdentifier: descriptor.expectedBundleIdentifier,
            expectedTeamID: descriptor.expectedTeamID, ascAppID: descriptor.ascAppID, releaseEnabled: descriptor.releaseEnabled)
    }
}

public struct PhasedReleasesCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "phased-releases", abstract: "Prepare independent, gated phased rollout actions; initial public release still uses the release workflow.", subcommands: [PhasedReleasesPrepareCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct PhasedReleasesPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "prepare", abstract: "Read current policy/app/version/build/phase and seal one exact action; performs no ASC write.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Registered project ID from the project registry; its current policy gates the action.") public var project: String
    @Option(name: .customLong("app"), help: "Exact ASC app ID; defaults only to the registered ascAppID.") public var app: String?
    @Option(name: .customLong("version-id"), help: "Exact App Store version resource ID, not a marketing version string.") public var versionID: String
    @Option(name: .customLong("action"), help: "Phased rollout action to seal: configure_inactive, pause, resume, complete or cancel_unstarted.") var action: PhasedReleaseActionOption
    @Option(name: .customLong("registry-directory"), help: "Absolute directory holding trusted registered project JSON files.") public var registryDirectory: String?
    @Option(name: .customLong("output"), help: "New private exact API plan; review it before a separate grant.") public var output: String
    public init() {}
    public func run() async throws {
        guard let action = PhasedReleaseAction(rawValue: action.rawValue), PhasedReleasePolicyContext.validResourceID(versionID),
              app.map(PhasedReleasePolicyContext.validResourceID) ?? true else {
            throw OpsError(code: .usageError, message: "Use a supported phased action and exact single-segment ASC resource IDs.")
        }
        let provider = CurrentReleaseProjectPolicyProvider(registryDirectory: registryDirectory)
        let policy = try await provider.currentPolicy(projectID: project)
        guard policy.releaseEnabled else { throw OpsError(code: .authorizationError, message: "This project is on a rollout hold; phased actions cannot bypass it.") }
        let operation: String
        switch action {
        case .configureInactive: operation = "appStoreVersionPhasedReleases_createInstance"
        case .cancelUnstarted: operation = "appStoreVersionPhasedReleases_deleteInstance"
        default: operation = "appStoreVersionPhasedReleases_updateInstance"
        }
        let flags = try credentials.flags(project: project, capability: KeyCapability(rawValue: operation)), identity = try ASCCredentialsResolver.identity(flags: flags)
        let client: ASCClient
        if let transport = ASCOverrides.transport { client = .init(transport: transport) }
        else {
            let resolved = try ASCCredentialsResolver.resolve(flags: flags)
            guard resolved.identity == identity else {
                throw OpsError(code: .authorizationError, message: "Credential identity changed during phased preparation.")
            }
            client = .init(transport: URLSessionASCTransport(tokenProvider: ASCTokenProvider(credentials: resolved)))
        }
        let context = try await PhasedReleaseExecution(client: client, projectPolicy: provider)
            .prepare(projectID: project, appID: app, versionID: versionID, action: action)
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        let plan = try APIMutationPlan.create(input: context.operationInput(), account: identity,
            policyContext: .phasedRelease(context), at: Date(), builder: builder)
        try APIMutationFiles.writePlan(plan, builder: builder, to: URL(fileURLWithPath: output))
        ASCCommandSupport.emit(subcommand: "phased-releases prepare", data: ["planHash": .string(plan.planHash), "output": .string(output),
            "project": .string(project), "context": try JSONValue.fromEncodable(context), "effect": .string(action.effectDescription),
            "requiresDirectConfirmation": true, "remoteWrites": false, "initialPublicReleaseAllowed": false],
            human: [action.effectDescription, "Prepared exact phased action for \(context.bundleID) \(context.marketingVersion) (\(context.buildNumber)).", "Review api plan show, then start a journal and authorize independently."])
    }
}
