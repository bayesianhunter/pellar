import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

public struct AssetLibraryPlanCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "plan", abstract: "Seal an independent material plan and exact action grants.",
        subcommands: [AssetLibraryPlanCreateCommand.self, AssetLibraryPlanShowCommand.self,
            AssetLibraryAuthorizationTemplateCommand.self, AssetLibraryValidateAuthorizationCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct AssetLibraryPlanCreateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "create", abstract: "Validate a material draft and exclusively publish its immutable plan.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("input"), help: "Complete material draft JSON; exclusive with --prepared, --delete-asset, --reference, --app and --library-id.") public var input: String?
    @Option(name: .customLong("prepared"), parsing: .singleValue, help: "Saved prepare --output; repeat per target. Composes the draft instead of --input.")
    public var prepared: [String] = []
    @Option(name: .customLong("reference"), help: "Saved full reference snapshot; required with --prepared or --delete-asset.") public var reference: String?
    @Option(name: .customLong("app"), help: "Exact app ID sealed into the plan; required with --prepared or --delete-asset.") public var appID: String?
    @Option(name: .customLong("library-id"), help: "Exact Asset Library ID sealed into the plan; required with --prepared or --delete-asset.") public var libraryID: String?
    @Option(name: .customLong("delete-asset"), parsing: .singleValue, help: "Saved `asset-library asset --output` identity of an unplaced library asset to delete; repeat per asset. Own action and grant.")
    public var deleteAssets: [String] = []
    @Option(name: .customLong("output"), help: "Optional sealed plan path; otherwise use private storage keyed by the full plan hash.") public var output: String?
    public init() {}
    public func run() throws {
        let draft: AssetLibraryPlan.Draft
        if let input, prepared.isEmpty, deleteAssets.isEmpty, reference == nil, appID == nil, libraryID == nil {
            draft = try ManagedArtifacts.withInputFile(input, read: AssetLibraryFiles.readDraft)
        } else if input == nil, !prepared.isEmpty || !deleteAssets.isEmpty, let reference, let appID, let libraryID {
            let parts = try prepared.map { try AssetLibraryFiles.readPrepared(URL(fileURLWithPath: $0)) }
            draft = .init(createdAt: ISO8601DateFormatter().string(from: Date()), appID: appID, libraryID: libraryID,
                reference: try AssetLibraryFiles.readReference(URL(fileURLWithPath: reference)),
                files: parts.flatMap(\.files), targets: try AssetLibraryPrepared.mergedTargets(parts), assets: try AssetLibraryPrepared.mergedAssets(parts),
                deletions: try deleteAssets.map { try AssetLibraryFiles.readLibraryAsset(URL(fileURLWithPath: $0)) })
        } else {
            throw OpsError(code: .usageError, message: "Use either --input, or --prepared and/or --delete-asset with --reference, --app and --library-id.")
        }
        let plan = try AssetLibraryPlan.create(draft)
        let location = try ManagedArtifacts.publishPlan(plan, lane: .assetLibrary, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.credentialArguments(credentials))
        ASCCommandSupport.emit(subcommand: "asset-library plan create",
            data: ["artifacts": location.json,
                "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .assetLibrary, group: "plan", verb: "show", location: location)), "effects": try JSONValue.fromEncodable(plan.effects)],
            human: ["Sealed material plan \(plan.planHash). No ASC write performed."])
    }
}
public struct AssetLibraryPlanShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show the exact media, placement and order intent before confirmation.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var selection: ManagedArtifactOptions
    public init() {}
    public func run() throws {
        let location = try selection.resolve(lane: .assetLibrary, context: ManagedArtifacts.credentialArguments(credentials))
        let plan = try AssetLibraryFiles.readPlan(URL(fileURLWithPath: location.planPath))
        ASCCommandSupport.emit(subcommand: "asset-library plan show", data: ["plan": try JSONValue.fromEncodable(plan), "artifacts": location.json,
                "nextAction": try ManagedArtifacts.inspect(location)["nextAction"] ?? .null,
            "effects": try JSONValue.fromEncodable(plan.effects), "requiresDirectConfirmation": .bool(true)], human: [plan.planHash])
    }
}
public struct AssetLibraryAuthorizationTemplateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "authorization-template", abstract: "Derive one exact eligible material action scope; this is not consent.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var selection: ManagedArtifactOptions
    @Option(name: .customLong("action"), help: "The exact next material action awaiting a grant; any other action is refused.")
    var action: KnownActionName<AssetLibraryAction>
    public var actionName: String { action.rawValue }
    public init() {}
    public func run() throws {
        let location = try selection.resolve(lane: .assetLibrary, context: ManagedArtifacts.credentialArguments(credentials))
        let plan = try AssetLibraryFiles.readPlan(URL(fileURLWithPath: location.planPath))
        let journal = try AssetLibraryJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
        guard let action = AssetLibraryAction(rawValue: actionName), !journal.cancelled, !journal.finished,
              let pending = journal.pending(plan: plan), pending.action == action, journal.intent(pending.id) == nil else {
            throw OpsError(code: .interactionRequired, message: "Only the exact next action awaiting authorization can receive a new material grant.")
        }
        if journal.status(plan: plan) == OpsErrorCode.rateLimited.rawValue {
            var location = location
            location.runID = journal.runID
            throw ManagedArtifacts.withRateLimitExit(ZeroWriteClosure.missingDeadline, location: location)
        }
        let artifact: JSONValue = .object(["schemaVersion": .string(AssetLibraryAuthorization.schemaVersion),
            "planHash": .string(plan.planHash), "runID": .string(journal.runID), "entries": .array([.object([
                "authorizationID": .string(UUID().uuidString.lowercased()), "action": .string(action.rawValue),
                "scopeSHA256": .string(try AssetLibraryAuthorization.scope(plan: plan, action: action)),
                "confirmationText": .null, "authorizedAt": .null, "expiresAt": .null,
            ])])])
        ASCCommandSupport.emit(subcommand: "asset-library plan authorization-template", data: ["authorization": artifact, "artifacts": location.json,
            "nextAction": .object(["kind": "blocked", "reason": "Record direct scoped confirmation before supplying an exact grant; the template is not authorization."]),
            "requiresDirectConfirmation": .bool(true), "plannedEffects": try JSONValue.fromEncodable(plan.effects.filter { $0.action == action }),
            "appID": .string(plan.draft.appID), "libraryID": .string(plan.draft.libraryID),
            "confirmationFacts": AssetLibraryConfirmationFacts.facts(plan: plan, action: action),
            "maximumGrantDurationSeconds": .int(7 * 24 * 60 * 60)], human: ["Review \(action.rawValue) and record the user's exact confirmation and bounded original times."])
    }
}
public struct AssetLibraryValidateAuthorizationCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "validate-authorization", abstract: "Validate material grant scope and its current next effect.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var selection: ManagedArtifactOptions
    @Option(name: .customLong("authorization"), help: "Material grant file to check against the plan and journal.") public var authorizationPath: String
    public init() {}
    public func run() throws {
        let location = try selection.resolve(lane: .assetLibrary, context: ManagedArtifacts.credentialArguments(credentials))
        let plan = try AssetLibraryFiles.readPlan(URL(fileURLWithPath: location.planPath))
        let journal = try AssetLibraryJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
        let grant = try AssetLibraryFiles.readAuthorization(URL(fileURLWithPath: authorizationPath))
        try grant.validate(plan: plan, journal: journal)
        if let effect = journal.pending(plan: plan) {
            _ = try grant.authorize(plan: plan, journal: journal, effect: effect, at: Date(), requireIntent: journal.intent(effect.id) != nil)
        }
        ASCCommandSupport.emit(subcommand: "asset-library plan validate-authorization", data: ["valid": .bool(true), "artifacts": location.json,
            "planHash": .string(plan.planHash), "runID": .string(journal.runID)], human: ["Exact material grant validated."])
    }
}

public struct AssetLibraryRunCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "run", abstract: "Use an independent material journal; ambiguous writes are observe-only.",
        subcommands: [AssetLibraryRunStartCommand.self, AssetLibraryRunResumeCommand.self,
            AssetLibraryRunReconcileCommand.self, AssetLibraryRunStatusCommand.self, AssetLibraryRunCancelCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct AssetLibraryRunOptions: ParsableArguments {
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var selection: ManagedArtifactOptions
    @Option(name: .customLong("authorization"), help: "Private run-bound grant recording direct owner consent; read by start, resume and reconcile. Omission authorizes no writes.") public var authorizationPath: String?
    public init() {}
}
public struct AssetLibraryRunStartCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "start", abstract: "Start a material journal; execute only directly confirmed exact grants.")
    @OptionGroup public var options: AssetLibraryRunOptions
    public init() {}
    public func run() async throws { try await AssetLibraryRunSupport.run(.start, options: options) }
}
public struct AssetLibraryRunResumeCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "resume", abstract: "Observe pending effects, then execute independently granted next material actions.")
    @OptionGroup public var options: AssetLibraryRunOptions
    public init() {}
    public func run() async throws { try await AssetLibraryRunSupport.run(.resume, options: options) }
}
public struct AssetLibraryRunReconcileCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "reconcile", abstract: "Observe only exact journal-recorded IDs; never replay an ambiguous material write.")
    @OptionGroup public var options: AssetLibraryRunOptions
    public init() {}
    public func run() async throws { try await AssetLibraryRunSupport.run(.reconcile, options: options) }
}
public struct AssetLibraryRunStatusCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "status", abstract: "Read the local material journal without credentials or network.")
    @OptionGroup public var options: AssetLibraryRunOptions
    public init() {}
    public func run() async throws { try await AssetLibraryRunSupport.run(.status, options: options) }
}
public struct AssetLibraryRunCancelCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "cancel", abstract: "Revoke further material writes while preserving all recorded effects.")
    @OptionGroup public var options: AssetLibraryRunOptions
    public init() {}
    public func run() async throws { try await AssetLibraryRunSupport.run(.cancel, options: options) }
}
enum AssetLibraryRunSupport {
    static func run(_ verb: LaneRunVerb, options: AssetLibraryRunOptions) async throws {
        do { try await AssetLibraryLaneRun(options).run(verb) } catch { throw CommandFailure.map(error, action: "\(verb.rawValue) Asset Library material run", style: .run) }
    }
}

/// What the person confirms for one action. For a removal it names every
/// exact placement, asset, page and witness, and states what is not done.
enum AssetLibraryConfirmationFacts {
    static func facts(plan: AssetLibraryPlan, action: AssetLibraryAction) -> JSONValue {
        if action == .deleteMedia {
            return .object(["deletions": .array((plan.draft.deletions ?? []).map { asset in
                    .object(AssetLibraryPlan.deletionScope(asset)) }),
                "precondition": .string("The asset still has its sealed identity, is listed in this library, and a complete read of its placements returns zero. Otherwise nothing is written."),
                "completion": .string("GET of the asset returns exactly 404. Anything else is unknown, with no retry."),
                "irreversible": .bool(true),
                "notDone": .array(["delete any placed or unlisted asset", "remove any placement",
                    "submit for review", "publish the version"].map(JSONValue.string))])
        }
        guard action == .removePlacements else { return .null }
        let removals: [JSONValue] = plan.effects.filter { $0.action == .removePlacements }.compactMap { effect in
            guard let target = plan.draft.targets.first(where: { $0.id == effect.targetID }),
                  let placement = target.removals.first(where: { $0.id == effect.placementID }) else { return nil }
            return .object(["placementID": .string(placement.id), "assetID": .string(placement.assetID),
                "mediaType": .string(placement.mediaType), "placementType": .string(placement.placementType),
                "localizationID": .string(target.localizationID), "locale": .string(target.locale),
                "feature": .string(target.feature), "placementGroup": .string(target.placementGroup)])
        }
        let targets: [JSONValue] = plan.draft.targets.filter { $0.remove != nil }.map { target in
            let removed = Set(target.remove ?? [])
            return .object(["targetID": .string(target.id), "localizationID": .string(target.localizationID),
                "locale": .string(target.locale), "placementGroup": .string(target.placementGroup),
                "baselineCount": .int(target.baseline.count), "removeCount": .int(removed.count),
                "keptBaselineIDs": .array(target.baseline.filter { !removed.contains($0.id) }.map { .string($0.id) }),
                "newPlacementCount": .int(target.order.filter { $0.fileID != nil }.count),
                "finalCount": .int(target.order.count),
                "witnesses": .array((target.witnesses ?? []).map { .object(["localizationID": .string($0.localizationID),
                    "feature": .string($0.feature), "placementGroup": .string($0.placementGroup),
                    "placementIDs": .array($0.placements.map { .string($0.id) })]) })])
        }
        return .object(["removals": .array(removals), "targets": .array(targets),
            "precondition": .string("Parent localization is PREPARE_FOR_SUBMISSION; the group equals the sealed baseline minus completed removals; every witness is unchanged. Otherwise nothing is written."),
            "completion": .string("Each placement is absent (404) and gone from its group; its library asset is still readable; every witness is unchanged. Otherwise unknown, with no retry."),
            "notDone": .array(["delete library images or videos", "remove any unlisted placement",
                "submit for review", "publish the version"].map(JSONValue.string))])
    }
}
