import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

/// The run verbs every independent lane (Beta groups, Beta descriptions,
/// Asset Library, product pages) offers over its own ledger.
enum LaneRunVerb: String {
    case start, status, resume, reconcile, cancel
}

/// One lane's ledger and executor behind the shared run verbs.
protocol LaneRun {
    associatedtype Journal
    /// Whether `start` goes on to execute; only with an explicit grant.
    var executesOnStart: Bool { get }
    func start() throws -> Journal
    func load() throws -> Journal
    /// Appends the cancellation, or refuses while a write is unresolved.
    func cancel(_ journal: Journal) throws -> Journal
    /// `started` is the journal `start` just wrote; otherwise the lane reads
    /// its own state, in its own order, before any ASC request.
    func execute(observeOnly: Bool, started: Journal?) async throws -> Journal
    func emit(_ journal: Journal, verb: LaneRunVerb) throws
}

extension LaneRun {
    /// The verbs that never reach ASC: start without a grant, status, cancel.
    func runLocally(_ verb: LaneRunVerb) throws {
        switch verb {
        case .start: try emit(try start(), verb: verb)
        case .status: try emit(try load(), verb: verb)
        case .cancel: try emit(try cancel(try load()), verb: verb)
        case .resume, .reconcile: preconditionFailure("\(verb.rawValue) reaches ASC")
        }
    }

    func run(_ verb: LaneRunVerb) async throws {
        switch verb {
        case .start where executesOnStart:
            try emit(try await execute(observeOnly: false, started: try start()), verb: verb)
        case .resume, .reconcile:
            try emit(try await execute(observeOnly: verb == .reconcile, started: nil), verb: verb)
        case .start, .status, .cancel:
            try runLocally(verb)
        }
    }
}

// MARK: - Beta groups and Beta descriptions

/// The plan/journal options of one Beta lane, plus what differs between them.
protocol BetaLaneRunOptions: ParsableArguments {
    associatedtype Plan: BetaJournalPlan
    associatedtype Authorization: Decodable
    var planPath: String { get }
    var journalPath: String { get }
    static var command: String { get }
    static var label: String { get }
    static var cancelRefusal: String { get }
    static func plan(at url: URL) throws -> Plan
    static func authorization(at url: URL) throws -> Authorization
    static func execute(client: ASCClient, plan: Plan, store: BetaJournalStore<Plan>, authorization: Authorization?, observeOnly: Bool) async throws -> BetaJournal
    static func extraData(_ journal: BetaJournal) -> [String: JSONValue]
}

extension BetaLaneRunOptions {
    func lane(credentials: ASCCredentialOptions? = nil, authorizationPath: String? = nil) throws -> BetaLaneRun<Self> {
        BetaLaneRun(options: self, plan: try Self.plan(at: URL(fileURLWithPath: planPath)),
            store: BetaJournalStore(url: URL(fileURLWithPath: journalPath)), credentials: credentials, authorizationPath: authorizationPath)
    }
}

struct BetaLaneRun<Options: BetaLaneRunOptions>: LaneRun {
    let options: Options
    let plan: Options.Plan
    let store: BetaJournalStore<Options.Plan>
    let credentials: ASCCredentialOptions?
    let authorizationPath: String?
    var executesOnStart: Bool { false }

    func start() throws -> BetaJournal { try store.start(plan: plan, at: Date()) }
    func load() throws -> BetaJournal { try store.load(plan: plan) }

    func cancel(_ journal: BetaJournal) throws -> BetaJournal {
        guard journal.status == "awaiting_authorization" else { throw OpsError(code: .interactionRequired, message: Options.cancelRefusal) }
        return try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .cancelled)
    }

    func execute(observeOnly: Bool, started: BetaJournal?) async throws -> BetaJournal {
        let grant = try authorizationPath.map { try Options.authorization(at: URL(fileURLWithPath: $0)) }
        guard let credentials else { preconditionFailure("Beta execution needs credentials") }
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        return try await Options.execute(client: client, plan: plan, store: store, authorization: grant, observeOnly: observeOnly)
    }

    func emit(_ journal: BetaJournal, verb: LaneRunVerb) {
        let data: [String: JSONValue] = ["runID": .string(journal.runID), "status": .string(journal.status),
            "resourceID": journal.resourceID.map(JSONValue.string) ?? .null, "journalHead": .string(journal.head),
            "automaticReplayAllowed": .bool(false)]
        ASCCommandSupport.emit(subcommand: "\(Options.command) run \(verb.rawValue)", data: data.merging(Options.extraData(journal)) { $1 },
            human: ["\(Options.label): \(journal.status) \(journal.resourceID ?? "(no correlated ID)")."])
    }
}

extension BetaGroupRunOptions: BetaLaneRunOptions {
    static let command = "beta-groups"
    static let label = "Beta group"
    static let cancelRefusal = "Reconcile unresolved beta-group writes before cancellation."
    static func plan(at url: URL) throws -> BetaGroupPlan { try BetaGroupFiles.plan(at: url) }
    static func authorization(at url: URL) throws -> BetaGroupAuthorization { try BetaGroupFiles.read(BetaGroupAuthorization.self, at: url) }
    static func execute(client: ASCClient, plan: BetaGroupPlan, store: BetaGroupJournalStore, authorization: BetaGroupAuthorization?, observeOnly: Bool) async throws -> BetaJournal {
        try await BetaGroupExecution(client: client).execute(plan: plan, store: store, authorization: authorization, observeOnly: observeOnly)
    }
    static func extraData(_ journal: BetaJournal) -> [String: JSONValue] { ["publicLink": journal.events.last?.evidence["public_link"] ?? .null] }
}

extension BetaDescriptionRunOptions: BetaLaneRunOptions {
    static let command = "beta-descriptions"
    static let label = "Beta description"
    static let cancelRefusal = "Reconcile unresolved beta-description writes before cancellation."
    static func plan(at url: URL) throws -> BetaDescriptionPlan { try BetaDescriptionFiles.plan(at: url) }
    static func authorization(at url: URL) throws -> BetaDescriptionAuthorization { try BetaDescriptionFiles.read(BetaDescriptionAuthorization.self, at: url) }
    static func execute(client: ASCClient, plan: BetaDescriptionPlan, store: BetaDescriptionJournalStore, authorization: BetaDescriptionAuthorization?, observeOnly: Bool) async throws -> BetaJournal {
        try await BetaDescriptionExecution(client: client).execute(plan: plan, store: store, authorization: authorization, observeOnly: observeOnly)
    }
    static func extraData(_ journal: BetaJournal) -> [String: JSONValue] { [:] }
}

// MARK: - Asset Library and product pages

/// The managed-artifact envelope both material lanes emit after every verb.
enum ManagedLaneRunEnvelope {
    static func emit<Effect: Encodable>(subcommand: String, location: ManagedArtifacts.Location, runID: String, status: String,
                                        pending: Effect?, events: [EffectJournalEvent], extra: [String: JSONValue] = [:], human: String) throws {
        var location = location
        location.runID = runID
        let continuation = try ManagedArtifacts.inspect(location)
        let data: [String: JSONValue] = ["artifacts": location.json,
            "nextAction": continuation["nextAction"] ?? .null, "continuations": continuation["continuations"] ?? .object([:]),
            "runID": .string(runID), "status": .string(status),
            "pendingEffect": try pending.map { try JSONValue.fromEncodable($0) } ?? .null,
            "completedEffects": .array(events.filter { $0.kind == .completed }.map { .object($0.evidence) }),
            "reviewApprovalVerified": .bool(false), "storeVisibilityVerified": .bool(false)]
        ASCCommandSupport.emit(subcommand: subcommand, data: data.merging(extra) { $1 }, human: [human])
    }
}

struct AssetLibraryLaneRun: LaneRun {
    let options: AssetLibraryRunOptions
    let location: ManagedArtifacts.Location
    let plan: AssetLibraryPlan
    let store: AssetLibraryJournalStore
    var executesOnStart: Bool { options.authorizationPath != nil }

    init(_ options: AssetLibraryRunOptions) throws {
        self.options = options
        location = try options.selection.resolve(lane: .assetLibrary, context: ManagedArtifacts.credentialArguments(options.credentials))
        plan = try AssetLibraryFiles.readPlan(URL(fileURLWithPath: location.planPath))
        store = AssetLibraryJournalStore(url: URL(fileURLWithPath: location.journalPath))
    }

    func start() throws -> AssetLibraryJournal {
        try AssetLibraryFiles.prepareDirectory(store.url.deletingLastPathComponent())
        return try store.start(plan: plan, at: Date())
    }
    func load() throws -> AssetLibraryJournal { try store.load(plan: plan) }

    func cancel(_ journal: AssetLibraryJournal) throws -> AssetLibraryJournal {
        guard !journal.cancelled, !journal.finished else { return journal }
        // Cancelling over an open intent (in flight, unknown or crashed) would
        // end the journal with the write unresolved.
        if journal.hasUnresolvedWrite(plan: plan) {
            throw OpsError(code: .interactionRequired,
                message: "A material write is unresolved; reconcile it before cancelling the run.",
                details: ["artifacts": location.json,
                    "nextAction": ManagedArtifacts.next(ManagedArtifacts.command(lane: .assetLibrary, group: "run", verb: "reconcile", location: location))])
        }
        return try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .cancelled)
    }

    func execute(observeOnly: Bool, started: AssetLibraryJournal?) async throws -> AssetLibraryJournal {
        var location = location
        location.runID = try (started ?? load()).runID
        let authorization = try options.authorizationPath.map { try AssetLibraryFiles.readAuthorization(URL(fileURLWithPath: $0)) }
        let client = try ASCCommandSupport.makeClient(credentials: options.credentials)
        do {
            return try await AssetLibraryExecution(client: client, binaryTransport: URLSessionBuildUploadBinaryTransport())
                .execute(plan: plan, store: store, authorization: authorization, observeOnly: observeOnly)
        } catch { throw ManagedArtifacts.withRateLimitExit(error, location: location) }
    }

    func emit(_ journal: AssetLibraryJournal, verb: LaneRunVerb) throws {
        let status = journal.status(plan: plan)
        try ManagedLaneRunEnvelope.emit(subcommand: "asset-library run \(verb.rawValue)", location: location, runID: journal.runID, status: status,
            pending: journal.pending(plan: plan), events: journal.events,
            extra: ["orderingResolutions": .array(journal.orderingResolutions.map { .object($0.evidence) })],
            human: "Material run \(status); review approval and store visibility remain separate.")
    }
}

struct ProductPageLaneRun: LaneRun {
    let options: ProductPagesRunOptions
    let location: ManagedArtifacts.Location
    let plan: ProductPagePlan
    let store: ProductPageJournalStore
    var executesOnStart: Bool { options.authorizationPath != nil }

    init(_ options: ProductPagesRunOptions) throws {
        self.options = options
        location = try options.selection.resolve(lane: .productPages,
            context: ManagedArtifacts.contextArguments(credentials: options.credentials, project: options.project, registryDirectory: options.registryDirectory))
        plan = try ProductPageFiles.readPlan(URL(fileURLWithPath: location.planPath))
        store = ProductPageJournalStore(url: URL(fileURLWithPath: location.journalPath))
    }

    func start() throws -> ProductPageJournal {
        try AssetLibraryFiles.prepareDirectory(store.url.deletingLastPathComponent())
        return try store.start(plan: plan, at: Date())
    }
    func load() throws -> ProductPageJournal { try store.load(plan: plan) }

    func cancel(_ journal: ProductPageJournal) throws -> ProductPageJournal {
        guard !journal.cancelled, !journal.finished else { return journal }
        // Cancelling over an open intent (in flight, unknown or crashed) would
        // end the journal with the write unresolved.
        if journal.hasUnresolvedWrite(plan: plan) {
            throw OpsError(code: .interactionRequired,
                message: "A store-page write is unresolved; reconcile it before cancelling the run.",
                details: ["artifacts": location.json,
                    "nextAction": try ManagedArtifacts.inspect(location)["nextAction"] ?? .null])
        }
        return try store.append(plan: plan, expectedHead: journal.head, at: Date(), kind: .cancelled)
    }

    func execute(observeOnly: Bool, started: ProductPageJournal?) async throws -> ProductPageJournal {
        let journal = try started ?? load()
        if plan.draft.operations.contains(where: { $0.productReview != nil || $0.reviewScreenshot != nil }) {
            var location = location
            location.runID = journal.runID
            var selector = location
            selector.context = []
            let frontend = ["pellar", "product-review", "run", "--stage", "reconcile"]
                + Array(ManagedArtifacts.command(lane: .productPages, group: "run", verb: "status", location: selector).dropFirst(4)) + location.context
            throw OpsError(code: .interactionRequired, message: "This product-review run requires its native locked-identity frontend; no backend write was attempted.",
                details: ["artifacts": location.json, "nextAction": ManagedArtifacts.next(frontend)])
        }
        let authorization = try options.authorizationPath.map { try ProductPageFiles.readAuthorization(URL(fileURLWithPath: $0)) }
        let icons = plan.draft.operations.compactMap(\.icon)
        let client: ASCClient
        let lockedIdentity: APICredentialIdentity?
        if let stop = plan.draft.operations.first?.stop {
            lockedIdentity = stop.identity
            let route = try NativeOperationRouting(credentials: options.credentials, project: stop.projectID, app: plan.draft.appID,
                fallbackCapability: KeyCapability(rawValue: PPOStopSelection.operationID), lockedIdentity: stop.identity)
            if !observeOnly, !journal.hasUnresolvedWrite(plan: plan), let id = plan.draft.operations.first?.experiment?.id {
                try route.validate(.init(method: "PATCH", path: "/v2/appStoreVersionExperiments/\(id)"))
            }
            client = ASCClient(transport: route)
        } else if let change = plan.draft.operations.first?.distribution {
            lockedIdentity = change.before.identity
            client = ASCClient(transport: try NativeOperationRouting(credentials: options.credentials, project: options.project,
                app: plan.draft.appID, lockedIdentity: change.before.identity))
        } else if let first = icons.first {
            guard icons.allSatisfy({ $0.identity == first.identity && $0.projectID == first.projectID }) else {
                throw OpsError(code: .authorizationError, message: "One icon run cannot select conflicting credential identities or project routes.")
            }
            lockedIdentity = first.identity
            let route = try NativeOperationRouting(credentials: options.credentials, project: first.projectID, app: plan.draft.appID,
                fallbackCapability: KeyCapability(rawValue: plan.draft.operations.first(where: { $0.icon != nil })?.action == .createTreatment
                    ? "appStoreVersionExperimentTreatments_createInstance" : "appStoreVersionExperimentTreatments_updateInstance"), lockedIdentity: first.identity)
            client = ASCClient(transport: route)
        } else {
            lockedIdentity = nil
            client = try ASCCommandSupport.makeClient(credentials: options.credentials, project: options.project)
        }
        var location = location
        location.runID = journal.runID
        do {
            return try await ProductPageExecution(client: client, identity: lockedIdentity, draftLedger: ProductPageRunSupport.managedDraftLedger)
                .execute(plan: plan, store: store, authorization: authorization, observeOnly: observeOnly)
        } catch { throw ManagedArtifacts.withRateLimitExit(error, location: location) }
    }

    func emit(_ journal: ProductPageJournal, verb: LaneRunVerb) throws {
        let status = journal.status(plan: plan)
        try ManagedLaneRunEnvelope.emit(subcommand: "product-pages run \(verb.rawValue)", location: location, runID: journal.runID, status: status,
            pending: journal.pending(plan: plan), events: journal.events,
            human: "Store-page run \(status); review approval and storefront visibility remain separate.")
    }
}
