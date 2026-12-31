import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

// MARK: Custom page reads and distribution preparation

public struct CustomProductPagesCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "custom-product-pages",
        abstract: "Read custom pages, versions, localizations and media. Prepare keyword and visibility changes.",
        subcommands: [CustomProductPagesListCommand.self, CustomProductPagesShowCommand.self, CustomProductPagesLocalizationCommand.self, CPPDistributionCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct CustomProductPagesListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List the app's custom product pages with name, url and visibility.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID.") public var appID: String
    public init() {}
    public func run() async throws {
        let (items, pagination) = try await ASCCommandSupport.makeClient(credentials: credentials)
            .listCustomProductPages(appID: appID, limit: paging.limit, cursor: paging.cursor)
        ASCCommandSupport.emit(subcommand: "custom-product-pages list", data: ["appId": .string(appID),
            "items": .array(items.map(ProductPageCLI.json)), "pagination": ASCCommandSupport.paginationJSON(pagination)],
            human: items.map { "\($0.id)  \($0.attribute("name") ?? "-")  \($0.attribute("url") ?? "-")" })
    }
}
public struct CustomProductPagesShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one page with every version (state, deepLink) and each version's localizations.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("page"), help: "Exact custom product page ID.") public var pageID: String
    public init() {}
    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let page = try await client.customProductPage(id: pageID)
        let (versions, more) = try await client.listCustomProductPageVersions(pageID: pageID)
        var versionRows: [JSONValue] = []
        var human = ["\(page.id)  \(page.attribute("name") ?? "-")  \(page.attribute("url") ?? "-")"]
        for version in versions {
            let (localizations, localizationMore) = try await client.listCustomProductPageLocalizations(versionID: version.id)
            versionRows.append(.object(["version": ProductPageCLI.json(version),
                "localizations": .array(localizations.map(ProductPageCLI.json)), "localizationsComplete": .bool(!localizationMore.hasMore)]))
            human.append("  version \(version.id) \(version.attribute("state") ?? "-") locales=\(localizations.compactMap { $0.attribute("locale") }.joined(separator: ","))")
        }
        ASCCommandSupport.emit(subcommand: "custom-product-pages show", data: ["page": ProductPageCLI.json(page),
            "versions": .array(versionRows), "versionsComplete": .bool(!more.hasMore),
            "nextAction": .string("read_localization_material_with_custom-product-pages_localization")], human: human)
    }
}
public struct CustomProductPagesLocalizationCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "localization",
        abstract: "Show one page localization: promotional text, Asset Library placements and legacy screenshot sets.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("localization-id"), help: "Exact custom product page localization ID.") public var localizationID: String
    public init() {}
    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let localization = try await client.customProductPageLocalization(id: localizationID)
        try await ProductPageCLI.material(subcommand: "custom-product-pages localization", client: client, localization: localization,
            feature: AssetLibraryParent.customProductPageLocalization.feature,
            screenshotSets: try await client.listCustomProductPageScreenshotSets(localizationID: localizationID))
    }
}

// MARK: Product page optimization (v2 experiments)

public struct ExperimentsCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "experiments",
        abstract: "Read product page optimization tests and prepare treatment icons or an irreversible stop.",
        subcommands: [ExperimentsListCommand.self, ExperimentsShowCommand.self, ExperimentsLocalizationCommand.self, PPOIconPrepareCommand.self, PPOStopPrepareCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct ExperimentsListCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "list", abstract: "List the app's v2 experiments with state, platform and traffic proportion.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("app"), help: "Exact ASC app ID.") public var appID: String
    @Option(name: .customLong("state"), help: "Official filter[state] value, e.g. PREPARE_FOR_SUBMISSION, APPROVED, STOPPED.") public var state: String?
    public init() {}
    public func run() async throws {
        let (items, pagination) = try await ASCCommandSupport.makeClient(credentials: credentials)
            .listExperiments(appID: appID, state: state, limit: paging.limit, cursor: paging.cursor)
        ASCCommandSupport.emit(subcommand: "experiments list", data: ["appId": .string(appID),
            "items": .array(items.map(ProductPageCLI.json)), "pagination": ASCCommandSupport.paginationJSON(pagination)],
            human: items.map { "\($0.id)  \($0.attribute("name") ?? "-")  \($0.attribute("state") ?? "-")  traffic=\(AssetLibraryReference.integer($0.attributes?["trafficProportion"]).map(String.init) ?? "-")" })
    }
}
public struct ExperimentsShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one experiment with its treatments and each treatment's localizations.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("experiment"), help: "Exact v2 experiment ID.") public var experimentID: String
    public init() {}
    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let experiment = try await client.experimentV2(id: experimentID)
        let (treatments, more) = try await client.listExperimentTreatments(experimentID: experimentID)
        var rows: [JSONValue] = []
        var human = ["\(experiment.id)  \(experiment.attribute("name") ?? "-")  \(experiment.attribute("state") ?? "-")"]
        for treatment in treatments {
            let (localizations, localizationMore) = try await client.listExperimentTreatmentLocalizations(treatmentID: treatment.id)
            rows.append(.object(["treatment": ProductPageCLI.json(treatment),
                "localizations": .array(localizations.map(ProductPageCLI.json)), "localizationsComplete": .bool(!localizationMore.hasMore)]))
            human.append("  treatment \(treatment.id) \(treatment.attribute("name") ?? "-") locales=\(localizations.compactMap { $0.attribute("locale") }.joined(separator: ","))")
        }
        ASCCommandSupport.emit(subcommand: "experiments show", data: ["experiment": ProductPageCLI.json(experiment),
            "treatments": .array(rows), "treatmentsComplete": .bool(!more.hasMore)], human: human)
    }
}
public struct ExperimentsLocalizationCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "localization",
        abstract: "Show one treatment localization: Asset Library placements and legacy screenshot sets.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("localization-id"), help: "Exact experiment treatment localization ID.") public var localizationID: String
    public init() {}
    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let localization = try await client.experimentTreatmentLocalization(id: localizationID)
        try await ProductPageCLI.material(subcommand: "experiments localization", client: client, localization: localization,
            feature: AssetLibraryParent.experimentTreatmentLocalization.feature,
            screenshotSets: try await client.listExperimentTreatmentScreenshotSets(localizationID: localizationID))
    }
}

enum ProductPageCLI {
    static func json(_ resource: ASCAssetLibraryResource) -> JSONValue { resource.publicJSON(extraKeys: ASCClient.productPagePublicKeys) }
    static func material(subcommand: String, client: ASCClient, localization: ASCAssetLibraryResource, feature: String,
        screenshotSets: [ASCAssetLibraryResource]) async throws {
        let (placements, pagination) = try await client.listAssetLibraryTargetPlacements(localizationID: localization.id,
            feature: feature, limit: 200)
        ASCCommandSupport.emit(subcommand: subcommand, data: ["localization": json(localization), "feature": .string(feature),
            "placements": .array(placements.map(json)), "placementsPagination": ASCCommandSupport.paginationJSON(pagination),
            "legacyScreenshotSets": .array(screenshotSets.map(json)),
            "nextAction": .string("author_material_with_asset-library_feature_\(feature)")],
            human: ["\(localization.id) \(localization.attribute("locale") ?? "-"): \(placements.count) placements, \(screenshotSets.count) legacy screenshot sets"])
    }
}

// MARK: Store-page writes: plan → exact grant → run

public struct ProductPagesCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "product-pages",
        abstract: "Seal and execute independently authorized store-page writes and prepared standalone asset reviews.",
        subcommands: [ProductPagesPlanCommand.self, ProductPagesRunCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct ProductPagesPlanCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "plan", abstract: "Seal a store-page plan and derive exact per-action grants.",
        subcommands: [ProductPagesPlanCreateCommand.self, ProductPagesPlanShowCommand.self,
            ProductPagesAuthorizationTemplateCommand.self, ProductPagesValidateAuthorizationCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct ProductPagesPlanCreateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "create", abstract: "Validate a store-page draft and exclusively publish its immutable plan.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Original project context for the exact continuation; never inferred from the current directory.") public var project: String?
    @Option(name: .customLong("registry-directory"), help: "Original registry context, preserved for native identity and policy checks.") public var registryDirectory: String?
    @Option(name: .customLong("input"), help: "Private store-page draft, or - for bounded non-terminal stdin.") public var input: String
    @Option(name: .customLong("output"), help: "Optional immutable plan path; otherwise use private storage keyed by the full plan hash.") public var output: String?
    public init() {}
    public func run() throws {
        let draft = try ManagedArtifacts.withInputFile(input, read: ProductPageFiles.readDraft)
        let plan = try ProductPagePlan.create(draft)
        let location = try ManagedArtifacts.publishPlan(plan, lane: .productPages, planHash: plan.planHash, output: output,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory))
        ASCCommandSupport.emit(subcommand: "product-pages plan create", data: ["artifacts": location.json,
            "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .productPages, group: "plan", verb: "show", location: location)), "effects": try JSONValue.fromEncodable(plan.effects),
            "preview": .array(ProductPagePreview.lines(plan).map(JSONValue.string))],
            human: ["Sealed store-page plan \(plan.planHash). No ASC write performed."] + ProductPagePreview.lines(plan))
    }
}
public struct ProductPagesPlanShowCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Show the exact store-page intent and per-action preview before confirmation.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Original project context for the exact continuation; never inferred from the current directory.") public var project: String?
    @Option(name: .customLong("registry-directory"), help: "Original registry context, preserved for native identity and policy checks.") public var registryDirectory: String?
    @OptionGroup public var selection: ManagedArtifactOptions
    public init() {}
    public func run() throws {
        let location = try selection.resolve(lane: .productPages,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory))
        let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
        ASCCommandSupport.emit(subcommand: "product-pages plan show", data: ["plan": try JSONValue.fromEncodable(plan), "artifacts": location.json,
            "nextAction": try ManagedArtifacts.inspect(location)["nextAction"] ?? .null,
            "effects": try JSONValue.fromEncodable(plan.effects), "preview": .array(ProductPagePreview.lines(plan).map(JSONValue.string)),
            "actions": .array(ProductPagePreview.actions(plan).map(JSONValue.string)),
            "requiresDirectConfirmation": .bool(true)].merging(ProductPagePreview.visibility(plan.draft.operations)) { _, field in field },
            human: [plan.planHash] + ProductPagePreview.lines(plan))
    }
}
public struct ProductPagesAuthorizationTemplateCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "authorization-template", abstract: "Derive one exact eligible store-page action scope; this is not consent.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Original project context for the exact continuation; never inferred from the current directory.") public var project: String?
    @Option(name: .customLong("registry-directory"), help: "Original registry context, preserved for native identity and policy checks.") public var registryDirectory: String?
    @OptionGroup public var selection: ManagedArtifactOptions
    @Option(name: .customLong("action"), help: "The exact next store-page action awaiting a grant; any other action is refused.")
    var action: KnownActionName<ProductPageAction>
    public var actionName: String { action.rawValue }
    public init() {}
    public func run() throws {
        let location = try selection.resolve(lane: .productPages,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory))
        let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
        let journal = try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
        guard let action = ProductPageAction(rawValue: actionName), !journal.cancelled, !journal.finished,
              let pending = journal.pending(plan: plan), pending.action == action, journal.intent(pending.id) == nil else {
            throw OpsError(code: .interactionRequired, message: "Only the exact next store-page action awaiting authorization can receive a new grant.")
        }
        if journal.status(plan: plan) == OpsErrorCode.rateLimited.rawValue {
            var location = location
            location.runID = journal.runID
            throw ManagedArtifacts.withRateLimitExit(ZeroWriteClosure.missingDeadline, location: location)
        }
        let artifact: JSONValue = .object(["schemaVersion": .string(ProductPageAuthorization.schemaVersion),
            "planHash": .string(plan.planHash), "runID": .string(journal.runID), "entries": .array([.object([
                "authorizationID": .string(UUID().uuidString.lowercased()), "action": .string(action.rawValue),
                "scopeSHA256": .string(try ProductPageAuthorization.scope(plan: plan, action: action)),
                "confirmationText": .null, "authorizedAt": .null, "expiresAt": .null,
            ])])])
        let operations = plan.draft.operations.filter { $0.action == action }
        ASCCommandSupport.emit(subcommand: "product-pages plan authorization-template", data: ["authorization": artifact, "artifacts": location.json,
            "nextAction": .object(["kind": "blocked", "reason": "Record direct scoped confirmation before supplying a grant; this template authorizes nothing."]),
            "requiresDirectConfirmation": .bool(true), "plannedEffects": try JSONValue.fromEncodable(plan.effects.filter { $0.action == action }),
            "preview": .array(operations.map { .string(ProductPagePreview.line($0)) }),
            "remoteSemantics": "documented",
            "appID": .string(plan.draft.appID), "maximumGrantDurationSeconds": .int(7 * 24 * 60 * 60)]
            .merging(ProductPagePreview.visibility(operations)) { _, field in field },
            human: ["Review \(action.rawValue) and record the user's exact confirmation and bounded original times."]
                + operations.map(ProductPagePreview.line))
    }
}
public struct ProductPagesValidateAuthorizationCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "validate-authorization", abstract: "Validate store-page grant scope and its current next effect.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("project"), help: "Original project context for the exact continuation; never inferred from the current directory.") public var project: String?
    @Option(name: .customLong("registry-directory"), help: "Original registry context, preserved for native identity and policy checks.") public var registryDirectory: String?
    @OptionGroup public var selection: ManagedArtifactOptions
    @Option(name: .customLong("authorization"), help: "Store-page grant file to check against the plan and journal.") public var authorizationPath: String
    public init() {}
    public func run() throws {
        let location = try selection.resolve(lane: .productPages,
            context: ManagedArtifacts.contextArguments(credentials: credentials, project: project, registryDirectory: registryDirectory))
        let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
        let journal = try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
        let grant = try ProductPageFiles.readAuthorization(URL(fileURLWithPath: authorizationPath))
        try grant.validate(plan: plan, journal: journal)
        if let effect = journal.pending(plan: plan) {
            _ = try grant.authorize(plan: plan, journal: journal, effect: effect, at: Date(), requireIntent: journal.intent(effect.id) != nil)
        }
        ASCCommandSupport.emit(subcommand: "product-pages plan validate-authorization", data: ["valid": .bool(true), "artifacts": location.json,
            "planHash": .string(plan.planHash), "runID": .string(journal.runID)], human: ["Exact store-page grant validated."])
    }
}

public struct ProductPagesRunCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "run", abstract: "Use an independent store-page journal; ambiguous writes are observe-only.",
        subcommands: [ProductPagesRunStartCommand.self, ProductPagesRunResumeCommand.self,
            ProductPagesRunReconcileCommand.self, ProductPagesRunStatusCommand.self, ProductPagesRunCancelCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct ProductPagesRunOptions: ParsableArguments {
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var selection: ManagedArtifactOptions
    @Option(name: .customLong("project"), help: "Original project context; native sealed project bindings are never replaced.") public var project: String?
    @Option(name: .customLong("registry-directory"), help: "Original native registry context; local status does not access it.") public var registryDirectory: String?
    @Option(name: .customLong("authorization"), help: "Private run-bound grant recording direct owner consent; read by start, resume and reconcile. Omission authorizes no writes.") public var authorizationPath: String?
    public init() {}
}
public struct ProductPagesRunStartCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "start", abstract: "Start a store-page journal; execute only directly confirmed exact grants.")
    @OptionGroup public var options: ProductPagesRunOptions
    public init() {}
    public func run() async throws { try await ProductPageRunSupport.run(.start, options: options) }
}
public struct ProductPagesRunResumeCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "resume", abstract: "Observe pending effects, then execute independently granted next store-page actions.")
    @OptionGroup public var options: ProductPagesRunOptions
    public init() {}
    public func run() async throws { try await ProductPageRunSupport.run(.resume, options: options) }
}
public struct ProductPagesRunReconcileCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "reconcile", abstract: "Observe only exact journal-recorded IDs; never replay an ambiguous store-page write.")
    @OptionGroup public var options: ProductPagesRunOptions
    public init() {}
    public func run() async throws { try await ProductPageRunSupport.run(.reconcile, options: options) }
}
public struct ProductPagesRunStatusCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "status", abstract: "Read the local store-page journal without credentials or network.")
    @OptionGroup public var options: ProductPagesRunOptions
    public init() {}
    public func run() async throws { try await ProductPageRunSupport.run(.status, options: options) }
}
public struct ProductPagesRunCancelCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "cancel", abstract: "Revoke further store-page writes while preserving all recorded effects.")
    @OptionGroup public var options: ProductPagesRunOptions
    public init() {}
    public func run() async throws { try await ProductPageRunSupport.run(.cancel, options: options) }
}

enum ProductPageRunSupport {
    /// Managed product-pages runs (store pages, product review, retention and
    /// asset review) that sealed or recorded a review submission. A run kept
    /// at an explicit path outside managed storage is not seen.
    /// Any unreadable run fails the whole scan, naming its directory.
    static let managedDraftLedger: ProductPageExecution.DraftLedger = { submissionID in
        try ManagedArtifacts.locations(.productPages).filter { $0.runID != nil }.flatMap { location -> [ReviewDraftReference] in
            try ManagedArtifacts.naming(URL(fileURLWithPath: location.planPath).deletingLastPathComponent().path) {
                let plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
                let journal = try ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath)).load(plan: plan)
                return journal.draftReferences(plan: plan, submissionID: submissionID)
            }
        }
    }
    static func run(_ verb: LaneRunVerb, options: ProductPagesRunOptions) async throws {
        do { try await ProductPageLaneRun(options).run(verb) } catch { throw CommandFailure.map(error, action: "\(verb.rawValue) store-page run", style: .run) }
    }
}

/// Human preview lines: the confirmation surface, not hashes or JSON.
enum ProductPagePreview {
    /// The template is offline and cannot see the page version's state, so a
    /// promotional text update counts as visible: on an approved page ASC
    /// applies it to the live page without another review.
    static func customerVisible(_ operation: ProductPagePlan.Operation) -> Bool {
        switch operation.action {
        case .submitProductVersions: return operation.productReview?.snapshot.appVersion != nil
        case .addPageKeywords, .removePageKeywords, .pageVisibility, .submitRetentionMessage,
             .updatePageLocalization, .submitPageVersion, .submitExperiment, .startExperiment, .stopExperiment:
            return true
        case .createPage, .createPageVersion, .createPageLocalization, .createExperiment, .createTreatment,
             .createTreatmentLocalization, .setTreatmentIcon, .uploadProductReviewScreenshot, .submitLibraryAssets:
            return false
        }
    }
    static func visibility(_ operations: [ProductPagePlan.Operation]) -> [String: JSONValue] {
        var fields: [String: JSONValue] = ["customerVisible": .bool(operations.contains(where: customerVisible))]
        if operations.contains(where: { $0.action == .stopExperiment }) {
            fields["irreversible"] = true
            fields["liveVerified"] = false
            fields["remoteSemantics"] = "requires_terminal_readback"
        }
        return fields
    }
    static func actions(_ plan: ProductPagePlan) -> [String] {
        var seen: [String] = []
        for effect in plan.effects where !seen.contains(effect.action.rawValue) { seen.append(effect.action.rawValue) }
        return seen
    }
    static func lines(_ plan: ProductPagePlan) -> [String] {
        ["App \(plan.draft.appID): \(plan.draft.operations.count) operations; each action needs its own confirmation."]
            + plan.draft.operations.map(line)
    }
    static func ref(_ ref: ProductPagePlan.Ref?) -> String {
        guard let ref else { return "-" }
        return ref.id.map { "existing \($0)" } ?? "result of \(ref.operation ?? "-")"
    }
    static func submission(_ op: ProductPagePlan.Operation) -> String {
        op.submissionID.map { "adopts never-submitted draft \($0), which must hold nothing or only this target" } ?? "new review submission"
    }
    static func text(_ value: String?) -> String { value.map { "\"\($0)\"" } ?? "(none)" }
    static func signer(_ identity: APICredentialIdentity) -> String {
        switch identity {
        case .team(let issuerID, let keyID): "team key \(keyID) (issuer \(issuerID))"
        case .individual(let keyID): "individual key \(keyID)"
        }
    }
    static func line(_ op: ProductPagePlan.Operation) -> String {
        let head = "[\(op.id)] \(op.action.rawValue):"
        switch op.action {
        case .submitProductVersions:
            let review = op.productReview!, snapshot = review.snapshot
            let targets = snapshot.targets.map { "\($0.kind.rawValue) parent=\($0.parentID) version=\($0.versionID) type=\($0.productType) group=\($0.groupID ?? "(none)")" }.joined(separator: "; ")
            return "\(head) phase=\(review.phase.rawValue) app=\(snapshot.appID) platform=\(snapshot.platform) identity=\(signer(snapshot.identity)). \(snapshot.reviewScope) Targets \(targets). Sealed metadata, pricing and review images \(snapshot.facts). Recovery submission=\(snapshot.recoverySubmissionID ?? "(none)") items=\(snapshot.recoveryItems) originalRun=\(snapshot.originalRunID ?? "(none)"). One confirmation covers all phases for this exact action."
        case .uploadProductReviewScreenshot:
            let image = op.reviewScreenshot!
            return "\(head) app=\(image.appID) parent=\(image.parentID) kind=\(image.kind.rawValue) identity=\(signer(image.identity)) upload \(image.fileName) size=\(image.fileSize) SHA256=\(image.sha256). One upload grant covers reservation, transfer and commit; no review submission or replacement of an existing image."
        case .setTreatmentIcon:
            let icon = op.icon!
            return "\(head) experiment \(ref(op.experiment)) treatment \(ref(op.treatment)) appIconName \(text(icon.baselineName)) -> \(text(icon.name)); identity=\(signer(icon.identity)). Published-binary availability is checked when readable and otherwise notValidated; Apple validates the field. No default icon change, test start or customer-visibility claim."
        case .createPage:
            let copies = (op.localizations ?? []).map { "\($0.locale) promo=\(text($0.promotionalText))" }.joined(separator: "; ")
            return "\(head) create page \(text(op.name)) deepLink=\(op.deepLink ?? "(none)") locales: \(copies)"
        case .createPageVersion: return "\(head) new editable version of \(ref(op.page)) deepLink=\(op.deepLink ?? "(none)")"
        case .createPageLocalization: return "\(head) add \(op.locale ?? "-") to \(ref(op.version)) promo=\(text(op.promotionalText))"
        case .addPageKeywords, .removePageKeywords, .pageVisibility:
            let change = op.distribution!, before = change.before, page = before.page
            let scope = "\(head) \(page.name) page=\(page.id) approved=\(page.version) \(page.url ?? "(URL unavailable)") signer=\(signer(before.identity))"
            if let visible = change.visible {
                let links = before.publication?.sorted { $0.key < $1.key }.map {
                    "\($0.key) localization=\($0.value.localization) promo=\(text($0.value.promotionalText)) keywords=\($0.value.keywords)"
                }.joined(separator: ", ")
                let impact = visible ? " Copy and search links in effect once visible: \(links ?? "missing, prepare a fresh plan")." : ""
                return "\(scope) visible \(page.visible) -> \(visible) for ALL locales, shared links, search and ads." + impact
            }
            return "\(scope) sourceVersion=\(before.sourceVersion ?? "-") sourceLocalization=\(before.sourceLocalization ?? "-") \(page.locale) localization=\(page.localization) \(before.current) -> \((try? change.result(op.action).current) ?? []) visible=\(page.visible). Search exposure unknown."
        case .updatePageLocalization:
            return "\(head) page \(ref(op.page)) version \(ref(op.version)) locale \(op.locale ?? "-") (localization \(op.localizationID ?? "-")) promo \(text(op.baselinePromotionalText)) -> \(text(op.promotionalText))"
                + " (if this page version is already approved, customers see the new text immediately, without review)"
        case .submitPageVersion: return "\(head) SUBMIT \(ref(op.version)) to App Review (\(submission(op)); customer-visible after approval)"
        case .createExperiment:
            return "\(head) create experiment \(text(op.name)) platform=\(op.platform ?? "-") traffic=\(op.trafficProportion.map(String.init) ?? "-")%"
        case .createTreatment:
            let icon = op.icon.map { " appIconName=\(text($0.name)) identity=\(signer($0.identity)); published-binary availability remains notValidated unless observed" } ?? ""
            return "\(head) add treatment \(text(op.name)) to \(ref(op.experiment))\(icon)"
        case .createTreatmentLocalization: return "\(head) add \(op.locale ?? "-") to treatment \(ref(op.treatment))"
        case .submitExperiment: return "\(head) SUBMIT experiment \(ref(op.experiment)) to App Review (\(submission(op)))"
        case .submitRetentionMessage:
            return "\(head) SUBMIT retention message \(op.retentionReview!.messageID) version \(op.retentionReview!.versionID) on \(op.platform!); approved content may become visible after review. Exact sealed content: \(op.retentionReview!.facts)"
        case .submitLibraryAssets:
            let assets = (op.reviewAssets ?? []).map { "\($0.mediaType) \($0.id) \($0.fileName) (\($0.fileSize) bytes, \($0.category), spec \($0.specID))" }.joined(separator: "; ")
            return "\(head) SUBMIT ONLY these unplaced assets from library \(op.libraryID ?? "-") against live version \(op.reviewVersionID ?? "-") on \(op.platform ?? "-"): \(assets). \(op.submissionID == nil ? "New isolated review submission" : "Adopts empty never-submitted draft \(op.submissionID!)"); no app version submission, placements or customer publication."
        case .startExperiment: return "\(head) START experiment \(ref(op.experiment)) (only once APPROVED; customers begin seeing treatments)"
        case .stopExperiment:
            let stop = op.stop!
            return "\(head) STOP experiment \(ref(op.experiment)) started \(stop.startDate) with started=false, signer=\(signer(stop.identity)). Pellar has not verified this stop on live App Store Connect. If accepted, the test ends for customers and cannot be restarted. Confirm this stop separately."
        }
    }
}
