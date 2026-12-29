import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

public struct BetaGroupsPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "prepare", abstract: "Read an exact group's baseline and seal a PATCH draft; no ASC writes.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID (one resource ID).") public var app: String
    @Option(name: .customLong("bundle-identifier"), help: "Expected bundle ID; must match the app's ASC record.") public var bundleID: String
    @Option(name: .customLong("group"), help: "Exact beta group ID of this app to change (one resource ID).") public var group: String
    @Option(name: .customLong("input"), help: "JSON object of supported fields to change.") public var input: String
    @Option(name: .customLong("output"), help: "New private path for the PATCH draft.") public var output: String
    public init() {}
    public func run() async throws {
        guard AssetLibraryPlan.validID(app), AssetLibraryPlan.validID(group) else { throw OpsError(code: .usageError, message: "App and group IDs must be single resource IDs.") }
        let attributes = try BetaGroupFiles.read([String: JSONValue].self, at: URL(fileURLWithPath: input))
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let identity = try await client.getApp(id: app)
        guard identity.id == app, identity.attributes?.bundleId == bundleID else { throw OpsError(code: .remoteStateError, message: "ASC app/bundle identity does not match.") }
        let resource = try await client.getBetaGroup(id: group)
        try BetaGroupExecution.validateGroup(resource, appID: app, id: group)
        let draft = BetaGroupPlan.Draft(createdAt: ISO8601DateFormatter().string(from: Date()), appID: app, bundleID: bundleID,
            action: .update, groupID: group, baseline: resource.configuration, attributes: attributes)
        _ = try BetaGroupPlan.create(draft)
        try AssetLibraryFiles.write(draft, to: URL(fileURLWithPath: output))
        ASCCommandSupport.emit(subcommand: "beta-groups prepare", data: ["draft": try JSONValue.fromEncodable(draft), "output": .string(output), "remoteWrites": .bool(false)], human: ["Saved exact beta-group baseline; review and seal the draft."])
    }
}
public struct BetaGroupsPlanCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "plan", abstract: "Seal, inspect and derive authorization for an independent beta-group mutation.",
        subcommands: [BetaGroupsPlanCreateCommand.self, BetaGroupsPlanShowCommand.self, BetaGroupsAuthorizationTemplateCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct BetaGroupsPlanCreateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "create", abstract: "Seal one exact create/update group draft, without ASC writes.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("input"), help: "JSON create draft for a new group, including any public link settings, or the update draft from `beta-groups prepare --output`.") public var input: String
    @Option(name: .customLong("output"), help: "New private path for the sealed plan.") public var output: String
    public init() {}
    public func run() throws {
        let plan = try BetaGroupPlan.create(BetaGroupFiles.read(BetaGroupPlan.Draft.self, at: URL(fileURLWithPath: input)))
        try AssetLibraryFiles.write(plan, to: URL(fileURLWithPath: output))
        ASCCommandSupport.emit(subcommand: "beta-groups plan create", data: ["planHash": .string(plan.planHash), "output": .string(output), "desired": .object(plan.desired), "remoteWrites": .bool(false)], human: ["Sealed beta-group plan \(plan.planHash)."])
    }
}
public struct BetaGroupsPlanShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show exact app, group, baseline, mutation and exposure before confirmation.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Sealed beta-group plan JSON path.") public var planPath: String
    public init() {}
    public func run() throws {
        let plan = try BetaGroupFiles.plan(at: URL(fileURLWithPath: planPath))
        ASCCommandSupport.emit(subcommand: "beta-groups plan show", data: ["plan": try JSONValue.fromEncodable(plan), "desired": .object(plan.desired), "requiresDirectConfirmation": .bool(true)], human: ["\(plan.draft.action.rawValue) beta group for \(plan.draft.appID); independent confirmation required."])
    }
}
public struct BetaGroupsAuthorizationTemplateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "authorization-template", abstract: "Derive exact plan/run grant placeholders; never consent.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Sealed beta-group plan JSON path.") public var planPath: String
    @Option(name: .customLong("journal"), help: "Beta-group run journal path.") public var journalPath: String
    public init() {}
    public func run() throws {
        let plan = try BetaGroupFiles.plan(at: URL(fileURLWithPath: planPath))
        let journal = try BetaGroupJournalStore(url: URL(fileURLWithPath: journalPath)).load(plan: plan)
        guard journal.status == "awaiting_authorization" else { throw OpsError(code: .interactionRequired, message: "Only an undispatched beta-group action may receive a fresh grant; unknown writes must be reconciled.") }
        ASCCommandSupport.emit(subcommand: "beta-groups plan authorization-template", data: [
            "requiresDirectConfirmation": .bool(true), "desired": .object(plan.desired), "appID": .string(plan.draft.appID),
            "bundleID": .string(plan.draft.bundleID), "groupID": plan.draft.groupID.map(JSONValue.string) ?? .null,
            "authorization": .object(["schemaVersion": .string(PellarSchemaVersion.v1), "planHash": .string(plan.planHash), "runID": .string(journal.runID),
                "authorizationID": .string(UUID().uuidString.lowercased()), "confirmationText": .null, "authorizedAt": .null, "expiresAt": .null]),
            "maximumGrantDurationSeconds": .int(7 * 24 * 3600),
        ], human: ["Review the exact group mutation and record direct confirmation; this template is not a grant."])
    }
}
public struct BetaGroupsRunCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "run", abstract: "Journaled group writes; an unresolved intent is observe-only and never replayed.",
        subcommands: [BetaGroupsRunStartCommand.self, BetaGroupsRunStatusCommand.self, BetaGroupsRunResumeCommand.self, BetaGroupsRunReconcileCommand.self, BetaGroupsRunCancelCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct BetaGroupRunOptions: ParsableArguments {
    @Option(name: .customLong("plan"), help: "Sealed beta-group plan JSON path.") public var planPath: String
    @Option(name: .customLong("journal"), help: "Beta-group run journal path; run start creates it.") public var journalPath: String
    public init() {}
}
public struct BetaGroupsRunStartCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "start", abstract: "Start a private beta-group journal; no ASC request.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaGroupRunOptions
    public init() {}
    public func run() throws { try options.lane().runLocally(.start) }
}
public struct BetaGroupsRunStatusCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "status", abstract: "Read the local group journal; no ASC request.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaGroupRunOptions
    public init() {}
    public func run() throws { try options.lane().runLocally(.status) }
}
public struct BetaGroupsRunResumeCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "resume", abstract: "Apply one exactly authorized group mutation, or observe an existing intent without replay.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaGroupRunOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("authorization"), help: "Private run-bound grant recording direct owner consent for this exact plan and run.") public var authorizationPath: String
    public init() {}
    public func run() async throws { try await options.lane(credentials: credentials, authorizationPath: authorizationPath).run(.resume) }
}
public struct BetaGroupsRunReconcileCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "reconcile", abstract: "Observe only the original exact group ID; never resend POST/PATCH or adopt by name.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaGroupRunOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    public init() {}
    public func run() async throws { try await options.lane(credentials: credentials).run(.reconcile) }
}
public struct BetaGroupsRunCancelCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "cancel", abstract: "Cancel an undispatched group plan; an unresolved write cannot be hidden by cancel.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaGroupRunOptions
    public init() {}
    public func run() throws { try options.lane().runLocally(.cancel) }
}
