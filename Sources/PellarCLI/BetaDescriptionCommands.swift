import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

public struct BetaDescriptionsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "beta-descriptions", abstract: "Prepare, create and update app-level localized TestFlight descriptions.",
        subcommands: [BetaDescriptionsPrepareCommand.self, BetaDescriptionsPlanCommand.self, BetaDescriptionsRunCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}

public struct BetaDescriptionsPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "prepare", abstract: "Read an app's exact locale and description baseline; writes only a local draft.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID.") public var app: String
    @Option(name: .customLong("bundle-identifier"), help: "Expected bundle ID; must match the app's ASC record.") public var bundleID: String
    @Option(name: .customLong("input"), help: "Private JSON containing exactly locale and description.") public var input: String
    @Option(name: .customLong("output"), help: "New private path for the description draft.") public var output: String
    public init() {}
    public func run() async throws {
        let attributes = try BetaDescriptionFiles.read([String: JSONValue].self, at: URL(fileURLWithPath: input))
        // Validate the input before constructing a credentialed client or issuing reads.
        _ = try BetaDescriptionPlan.create(.init(createdAt: ISO8601DateFormatter().string(from: Date()), appID: app, bundleID: bundleID, action: .create, attributes: attributes))
        let engine = BetaDescriptionExecution(client: try ASCCommandSupport.makeClient(credentials: credentials))
        let draft = try await engine.prepare(appID: app, bundleID: bundleID, attributes: attributes)
        try AssetLibraryFiles.write(draft, to: URL(fileURLWithPath: output))
        ASCCommandSupport.emit(subcommand: "beta-descriptions prepare", data: ["draft": try JSONValue.fromEncodable(draft), "output": .string(output), "remoteWrites": false], human: ["Saved exact localized description draft; review the full text and seal it."])
    }
}

public struct BetaDescriptionsPlanCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "plan", abstract: "Seal, inspect and derive authorization for an independent beta-description mutation.",
        subcommands: [BetaDescriptionsPlanCreateCommand.self, BetaDescriptionsPlanShowCommand.self, BetaDescriptionsAuthorizationTemplateCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct BetaDescriptionsPlanCreateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "create", abstract: "Seal one exact create/update description draft, without ASC writes.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("input"), help: "Saved `beta-descriptions prepare --output` draft.") public var input: String
    @Option(name: .customLong("output"), help: "New private path for the sealed plan.") public var output: String
    public init() {}
    public func run() throws {
        let plan = try BetaDescriptionPlan.create(BetaDescriptionFiles.read(BetaDescriptionPlan.Draft.self, at: URL(fileURLWithPath: input)))
        try AssetLibraryFiles.write(plan, to: URL(fileURLWithPath: output))
        ASCCommandSupport.emit(subcommand: "beta-descriptions plan create", data: ["planHash": .string(plan.planHash), "output": .string(output), "desired": .object(plan.desired), "remoteWrites": .bool(false)], human: ["Sealed beta-description plan \(plan.planHash)."])
    }
}
public struct BetaDescriptionsPlanShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show exact app, locale, baseline and full description before confirmation.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Sealed beta-description plan JSON path.") public var planPath: String
    public init() {}
    public func run() throws {
        let plan = try BetaDescriptionFiles.plan(at: URL(fileURLWithPath: planPath))
        ASCCommandSupport.emit(subcommand: "beta-descriptions plan show", data: ["plan": try JSONValue.fromEncodable(plan), "desired": .object(plan.desired), "requiresDirectConfirmation": .bool(true)], human: ["\(plan.draft.action.rawValue) beta description for \(plan.draft.appID); independent confirmation required."])
    }
}
public struct BetaDescriptionsAuthorizationTemplateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "authorization-template", abstract: "Derive exact plan/run grant placeholders; never consent.")
    @OptionGroup public var global: GlobalOptions
    @Option(name: .customLong("plan"), help: "Sealed beta-description plan JSON path.") public var planPath: String
    @Option(name: .customLong("journal"), help: "Beta-description run journal path.") public var journalPath: String
    public init() {}
    public func run() throws {
        let plan = try BetaDescriptionFiles.plan(at: URL(fileURLWithPath: planPath))
        let journal = try BetaDescriptionJournalStore(url: URL(fileURLWithPath: journalPath)).load(plan: plan)
        guard journal.status == "awaiting_authorization" else { throw OpsError(code: .interactionRequired, message: "Only an undispatched beta-description action may receive a fresh grant; unknown writes must be reconciled.") }
        ASCCommandSupport.emit(subcommand: "beta-descriptions plan authorization-template", data: [
            "requiresDirectConfirmation": .bool(true), "desired": .object(plan.desired), "appID": .string(plan.draft.appID),
            "bundleID": .string(plan.draft.bundleID), "localizationID": plan.draft.localizationID.map(JSONValue.string) ?? .null,
            "authorization": .object(["schemaVersion": .string(PellarSchemaVersion.v1), "planHash": .string(plan.planHash), "runID": .string(journal.runID),
                "authorizationID": .string(UUID().uuidString.lowercased()), "confirmationText": .null, "authorizedAt": .null, "expiresAt": .null]),
            "maximumGrantDurationSeconds": .int(7 * 24 * 3600),
        ], human: ["Review the exact description mutation and record direct confirmation; this template is not a grant."])
    }
}
public struct BetaDescriptionsRunCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "run", abstract: "Journaled description writes; an unresolved intent is observe-only and never replayed.",
        subcommands: [BetaDescriptionsRunStartCommand.self, BetaDescriptionsRunStatusCommand.self, BetaDescriptionsRunResumeCommand.self, BetaDescriptionsRunReconcileCommand.self, BetaDescriptionsRunCancelCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct BetaDescriptionRunOptions: ParsableArguments {
    @Option(name: .customLong("plan"), help: "Sealed beta-description plan JSON path.") public var planPath: String
    @Option(name: .customLong("journal"), help: "Beta-description run journal path; run start creates it.") public var journalPath: String
    public init() {}
}
public struct BetaDescriptionsRunStartCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "start", abstract: "Start a private beta-description journal; no ASC request.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaDescriptionRunOptions
    public init() {}
    public func run() throws { try options.lane().runLocally(.start) }
}
public struct BetaDescriptionsRunStatusCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "status", abstract: "Read the local description journal; no ASC request.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaDescriptionRunOptions
    public init() {}
    public func run() throws { try options.lane().runLocally(.status) }
}
public struct BetaDescriptionsRunResumeCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "resume", abstract: "Apply one exactly authorized description mutation, or observe an existing intent without replay.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaDescriptionRunOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("authorization"), help: "Private run-bound grant recording direct owner consent for this exact plan and run.") public var authorizationPath: String
    public init() {}
    public func run() async throws { try await options.lane(credentials: credentials, authorizationPath: authorizationPath).run(.resume) }
}
public struct BetaDescriptionsRunReconcileCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "reconcile", abstract: "Observe only the original exact description ID; never resend POST/PATCH or adopt by locale.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaDescriptionRunOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    public init() {}
    public func run() async throws { try await options.lane(credentials: credentials).run(.reconcile) }
}
public struct BetaDescriptionsRunCancelCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "cancel", abstract: "Cancel an undispatched description plan; an unresolved write cannot be hidden by cancel.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var options: BetaDescriptionRunOptions
    public init() {}
    public func run() throws { try options.lane().runLocally(.cancel) }
}
