import ArgumentParser
import Foundation
import PellarASC
import PellarCore

struct CPPDistributionCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "distribution",
        abstract: "Read approved iOS keywords and current links, or prepare one page-wide visibility or localized keyword change.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var credentials: ASCCredentialOptions
    @Option(name: .long, help: "Exact ASC app ID.") var app: String
    @Option(name: .long, help: "Exact ASC page ID. Omit for a read-only keyword source check.") var page: String?
    @Option(name: .customLong("source-version-id"), help: "Exact iOS App Store version ID for keywords. Required if several versions qualify.") var sourceVersionID: String?
    @Option(name: .long, help: "Exact locale in the approved version. Visibility applies to the entire page.") var locale: String
    @Option(name: .long, help: "Omit to inspect. Use add, remove, show or hide to prepare a separate plan.") var action: String?
    @Option(name: .long, help: "Repeat an exact Apple keyword ID for each addition or removal.") var keyword: [String] = []
    @Option(name: .long, help: "Repeat an exact keyword entry to check whether it can be linked now. Read-only, without --page.") var term: [String] = []
    @Option(name: .long, help: "New private product-pages plan path. Defaults to managed storage.") var output: String?

    func run() async throws {
        let operation: ProductPageAction?
        switch action {
        case nil: operation = nil
        case "add": operation = .addPageKeywords
        case "remove": operation = .removePageKeywords
        case "show", "hide": operation = .pageVisibility
        default: throw OpsError(code: .usageError, message: "Choose add, remove, show or hide.")
        }
        guard [app, page, locale, sourceVersionID].compactMap({ $0 }).allSatisfy(PhasedReleasePolicyContext.validResourceID),
              (page != nil || operation == nil), (sourceVersionID == nil || operation != .pageVisibility),
              (operation == .addPageKeywords || operation == .removePageKeywords) == !keyword.isEmpty,
              operation != nil || output == nil, term.isEmpty || (page == nil && operation == nil) else {
            throw OpsError(code: .usageError, message: "Changes require --page. Use --keyword only for add and remove and --term only for a check without --page. Visibility has no keyword source. Only a plan accepts --output.")
        }
        let identity = try ASCCredentialsResolver.identity(flags: credentials.flags())
        let client = ASCClient(transport: try NativeOperationRouting(credentials: credentials, project: nil, app: app, lockedIdentity: identity))
        guard let page else {
            var data: AdsFields = ["app": .string(app), "locale": .string(locale), "remoteWrites": false, "searchExposureVerified": false]
            if term.isEmpty {
                data["keywordSource"] = try .fromEncodable(await client.keywordSource(app: app, locale: locale, sourceVersionID: sourceVersionID))
            } else {
                let (source, terms, newer, unordered, pending) = try await client.keywordEligibility(app: app, locale: locale,
                                                                                    sourceVersionID: sourceVersionID, terms: term)
                data["keywordSource"] = try .fromEncodable(source)
                data["newerSourceVersions"] = try .fromEncodable(newer)
                data["unorderedSourceVersions"] = try .fromEncodable(unordered)
                data["pendingVersions"] = try .fromEncodable(pending)
                data["termEligibility"] = try .fromEncodable(terms)
            }
            ASCCommandSupport.emit(subcommand: "custom-product-pages distribution", data: data, human: [try CanonicalJSON.string(for: data)])
            return
        }
        let scope: ASCClient.DistributionScope = action == "show" ? .show : action == "hide" ? .hide : .keywords
        let snapshot = try await client.distribution(app: app, page: page, locale: locale, identity: identity, scope: scope, sourceVersionID: sourceVersionID)
        let publicID = try? snapshot.page.publicID(app: app)
        var data: AdsFields = ["app": .string(app), "approvedPage": try .fromEncodable(snapshot.page),
            "publicPageID": publicID.map(JSONValue.string) ?? .null,
            "shareLinkEnabled": .bool(snapshot.page.visible && publicID != nil), "searchExposureVerified": false, "remoteWrites": false]
        if operation != .pageVisibility {
            data["keywords"] = try .fromEncodable(snapshot)
            var available: [JSONValue] = [], conflicts: [String: JSONValue] = [:]
            for id in Set(snapshot.approved).subtracting(snapshot.current).sorted() {
                let pages = snapshot.conflicts(for: (snapshot.current + [id]).sorted())
                if pages.isEmpty { available.append(.string(id)) }
                else { conflicts[id] = .array(pages.map(JSONValue.string)) }
            }
            data["availableToAdd"] = .array(available)
            data["singleAdditionConflicts"] = .object(conflicts)
            data["currentConflicts"] = .array(snapshot.conflicts(for: snapshot.current).map(JSONValue.string))
            let stale = snapshot.current.filter { !snapshot.approved.containsExactly($0) }
            data["outsideApprovedSource"] = .array(stale.map(JSONValue.string))
            data["searchConfigured"] = snapshot.page.visible && !stale.isEmpty
                ? .null : .bool(snapshot.page.visible && !snapshot.current.isEmpty)
        }
        if let operation {
            // Seal the ID exactly as ASC returned it, even when the typed one is only canonically equal.
            let offered = operation == .addPageKeywords ? snapshot.approved : snapshot.current
            let change = CPPChange(before: snapshot, keywords: keyword.map { id in offered.first { $0 == id } ?? id }, visible: operation == .pageVisibility ? action == "show" : nil)
            let plan = try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: Date()), appID: app,
                operations: [.init(id: "distribution", action: operation, distribution: change)]))
            let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash, output: output,
                context: ManagedArtifacts.contextArguments(credentials: credentials, project: nil))
            data["artifacts"] = location.json
            data["planHash"] = .string(plan.planHash)
            data["preview"] = .array(ProductPagePreview.lines(plan).map(JSONValue.string))
            data["proposed"] = try change.evidence(operation)
            data["nextAction"] = ManagedArtifacts.next(ManagedArtifacts.command(lane: .productPages, group: "plan", verb: "show", location: location))
        }
        ASCCommandSupport.emit(subcommand: "custom-product-pages distribution", data: data, human: [try CanonicalJSON.string(for: data)])
    }
}
