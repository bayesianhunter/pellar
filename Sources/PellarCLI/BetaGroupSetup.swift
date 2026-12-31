import ArgumentParser
import PellarASC
import PellarCore
import Foundation

/// Read-only decision support. Empty groups trigger setup; existing groups are
/// choices, never implicit consent to create groups or broaden a delivery.
struct BetaGroupSetup: Sendable {
    let appID: String
    let bundleID: String
    let groups: [ASCBetaGroupResource]
    let requestedIDs: [String]
    var eligibleIDs: Set<String> { Set(groups.filter { BetaGroupEligibility.classify($0).planEligibility == "eligible" }.map(\.id)) }
    var unavailableIDs: [String] { requestedIDs.filter { !eligibleIDs.contains($0) }.sorted() }
    var requiresUserDecision: Bool { requestedIDs.isEmpty || !unavailableIDs.isEmpty }
    var state: String {
        if !unavailableIDs.isEmpty { return "selected_groups_unavailable" }
        if groups.isEmpty { return "setup_needed" }
        if eligibleIDs.isEmpty { return "no_eligible_groups" }
        return requiresUserDecision ? "selection_needed" : "ready"
    }
    static func readGroups(client: ASCClient, appID: String) async throws -> [ASCBetaGroupResource] {
        let result = try await client.listBetaGroups(appID: appID, limit: 1000, cursor: nil)
        guard !result.pagination.hasMore else { throw OpsError(code: .remoteStateError, message: "Beta-group listing is incomplete; no setup/selection inference is safe.") }
        try ASCCommandSupport.requireUnique(result.items.map(\.id), noun: "beta group")
        for group in result.items {
            guard group.type == "betaGroups", AssetLibraryPlan.validID(group.id) else { throw OpsError(code: .remoteStateError, message: "Invalid beta-group resource identity.") }
            try ASCCommandSupport.validateBetaGroupScope(group, appID: appID, relationshipRequired: false)
        }
        return result.items.sorted { $0.id < $1.id }
    }
    static func observe(client: ASCClient, appID: String, bundleID: String, requestedIDs: [String]) async throws -> Self {
        guard AssetLibraryPlan.validID(appID), AssetLibraryPlan.validID(bundleID), bundleID.contains("."),
              Set(requestedIDs).count == requestedIDs.count, requestedIDs.allSatisfy(AssetLibraryPlan.validID) else {
            throw OpsError(code: .usageError, message: "Setup requires exact app/bundle identity and distinct resource IDs.")
        }
        let app = try await client.getApp(id: appID)
        guard app.id == appID, app.attributes?.bundleId == bundleID else { throw OpsError(code: .remoteStateError, message: "Setup app/bundle identity does not match ASC.") }
        return try await .init(appID: appID, bundleID: bundleID, groups: readGroups(client: client, appID: appID), requestedIDs: requestedIDs)
    }
    var payload: [String: JSONValue] {
        ["appID": .string(appID), "bundleID": .string(bundleID), "state": .string(state),
         "requiresUserDecision": .bool(requiresUserDecision), "acceptedAsAuthorization": false, "remoteWrites": false,
         "mutationsRequireSeparateGrant": true,
         "existingGroups": .array(groups.map { ASCCommandSupport.betaGroupJSON($0, scopedAppID: appID, appScopeEvidence: "request_path") }),
         "selectedGroupIDs": .array(requiresUserDecision ? [] : requestedIDs.sorted().map(JSONValue.string)),
         "unavailableRequestedIDs": .array(unavailableIDs.map(JSONValue.string)),
         "questions": .array(requiresUserDecision ? questions : []),
         "nextCommandPaths": requiresUserDecision ? ["beta-groups plan create", "beta-groups prepare", "beta-groups run"] : ["release", "beta-groups prepare", "beta-groups plan create"],
        ]
    }
    private var questions: [JSONValue] {
        var choices: [JSONValue] = ["create_internal", "create_external", "create_both", "defer"]
        if !eligibleIDs.isEmpty { choices.insert("reuse_existing_exact_ids", at: 0) }
        return [
            ["id": "group_choice", "prompt": "Which existing group IDs should be used, or should we create internal, external, or both groups?", "options": .array(choices), "answer": nil],
            ["id": "internal_settings", "whenGroupChoice": ["create_internal", "create_both"], "prompt": "Choose the internal group name and explicitly confirm automatic access to all existing and future builds for release delivery. Manual internal assignment requires a separate operation.", "name": nil, "automaticAllBuildsConfirmed": nil],
            ["id": "external_settings", "whenGroupChoice": ["create_external", "create_both"], "prompt": "Choose the external group name, closed/invitation-only or public-link access, and the exact public-link cap (1-10000) or explicitly unbounded access.", "name": nil, "accessOptions": ["closed_group", "public_link"], "access": nil, "limitEnabled": nil, "limit": nil],
        ]
    }
}

public struct BetaGroupsSetupCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "setup", abstract: "Read group setup/selection facts and questions for the caller; no creation or implicit defaults.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID.") public var app: String
    @Option(name: .customLong("bundle-identifier"), help: "Expected bundle ID; must match the app's ASC record.") public var bundleID: String
    @Option(name: .customLong("group"), help: "Repeat exact already-selected group IDs; valid selections avoid asking again.") public var groups: [String] = []
    public init() {}
    public func run() async throws {
        let setup = try await BetaGroupSetup.observe(client: ASCCommandSupport.makeClient(credentials: credentials), appID: app, bundleID: bundleID, requestedIDs: groups)
        ASCCommandSupport.emit(subcommand: "beta-groups setup", data: setup.payload,
            human: ["TestFlight groups: \(setup.state)." , setup.requiresUserDecision ? "Ask the owner; no names, audience, automatic distribution or public access have been selected." : "Existing exact group selection verified. No groups were created or changed."])
    }
}
