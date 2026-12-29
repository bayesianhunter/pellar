import Foundation

public typealias BetaGroupJournalStore = BetaJournalStore<BetaGroupPlan>
public typealias BetaDescriptionJournalStore = BetaJournalStore<BetaDescriptionPlan>

/// A Beta plan: one create or update of one resource, journaled as one effect.
public protocol BetaJournalPlan: Sendable {
    static var journalSchemaVersion: String { get }
    /// How ledger errors name the lane, such as `Beta-group`.
    static var journalSubject: String { get }
    var planHash: String { get }
    var desired: [String: JSONValue] { get }
    /// Every non-cancel event names the plan's action as its effect.
    var journalEffectID: String { get }
    /// The resource an update targets; nil when creating.
    var journalResourceID: String? { get }
    var journalAppID: String { get }
    func validate() throws
}

extension BetaGroupPlan: BetaJournalPlan {
    public static let journalSchemaVersion = "pellar/beta-groups/1.0.0"
    public static let journalSubject = "Beta-group"
    public var journalEffectID: String { draft.action.rawValue }
    public var journalResourceID: String? { draft.groupID }
    public var journalAppID: String { draft.appID }
}

extension BetaDescriptionPlan: BetaJournalPlan {
    public static let journalSchemaVersion = "pellar/beta-descriptions/1.0.0"
    public static let journalSubject = "Beta-description"
    public var journalEffectID: String { draft.action.rawValue }
    public var journalResourceID: String? { draft.localizationID }
    public var journalAppID: String { draft.appID }
}

public struct BetaJournal: EffectLedgerJournal {
    public let events: [EffectJournalEvent]
    public var intent: EffectJournalEvent? {
        guard let event = events.last(where: { $0.kind == .intent }),
              !events.contains(where: { $0.kind == .abortedNoWrite && $0.attemptID == event.attemptID }) else { return nil }
        return event
    }
    public var resourceID: String? {
        guard let intent else { return nil }
        return events.filter { $0.attemptID == intent.attemptID }.reversed().compactMap {
            if case .string(let id)? = $0.evidence["resource_id"] { id } else { nil }
        }.first
    }
    public var status: String {
        if events.last?.kind == .completed { return "complete" }
        if events.last?.kind == .cancelled { return "cancelled" }
        return intent == nil ? "awaiting_authorization" : "unknown"
    }
}

public struct BetaJournalStore<Plan: BetaJournalPlan>: Sendable {
    public let url: URL
    private let file: EffectLedgerFile
    public init(url: URL, fileSystem: any ReleaseJournalFileSystem = LocalReleaseJournalFileSystem(
        maximumReadBytes: 1024 * 1024, requiresPrivateOwnership: true)) {
        self.url = url
        let subject = Plan.journalSubject
        file = .init(url: url, fileSystem: fileSystem, format: .init(schemaVersion: Plan.journalSchemaVersion,
            maximumBytes: 1024 * 1024, startedEvidenceIsExact: true, scansSecrets: true, requiresCanonicalLines: false),
            errors: .uniform(invalid: Self.invalid,
                missing: .init(code: .configurationError, message: "\(subject) journal is missing; start it explicitly."),
                headMoved: .init(code: .interactionRequired, message: "\(subject) journal changed; reload before continuing."),
                concurrentWrite: .init(code: .interactionRequired, message: "\(subject) journal changed concurrently; reload and reconcile."),
                hashMismatch: nil, readFailure: nil))
    }
    public func start(plan: Plan, at: Date) throws -> BetaJournal {
        try plan.validate()
        return try file.start(planHash: plan.planHash, runID: UUID().uuidString.lowercased(), at: at) { try decode($0, plan: plan) }
    }
    public func load(plan: Plan) throws -> BetaJournal {
        try file.load { try decode($0, plan: plan) }
    }
    @discardableResult public func append(plan: Plan, expectedHead: String, at: Date,
        kind: EffectJournalEvent.Kind, attemptID: String? = nil, evidence: [String: JSONValue] = [:]) throws -> BetaJournal {
        try file.append(expectedHead: expectedHead, planHash: plan.planHash, at: at, kind: kind,
            effectID: kind == .cancelled ? nil : plan.journalEffectID, attemptID: attemptID, evidence: evidence) { try decode($0, plan: plan) }
    }
    private static var invalid: OpsError {
        .init(code: .integrityError, message: "\(Plan.journalSubject) journal has an invalid binding, chain or transition.")
    }
    private func decode(_ bytes: Data, plan: Plan) throws -> BetaJournal {
        try plan.validate()
        let invalid = Self.invalid
        var active: EffectJournalEvent?, resourceID: String?
        var attempts = Set<String>(), abortedGrants = Set<String>()
        let events = try file.decode(bytes, planHash: plan.planHash) { event, prior in
            switch event.kind {
            case .started:
                guard prior.isEmpty, event.effectID == nil, event.attemptID == nil else { throw invalid }
            case .intent:
                guard active == nil, event.effectID == plan.journalEffectID,
                      let id = event.attemptID, UUID(uuidString: id)?.uuidString.lowercased() == id, attempts.insert(id).inserted,
                      case .string(let grant)? = event.evidence["authorization_id"], AssetLibraryPlan.validID(grant), !abortedGrants.contains(grant),
                      case .string(let hash)? = event.evidence["authorization_sha256"], AssetLibraryPlan.validSHA(hash),
                      event.evidence["resource_id"] == plan.journalResourceID.map(JSONValue.string) else { throw invalid }
                resourceID = plan.journalResourceID
                active = event
            case .progress, .completed, .unknown:
                guard let active, event.attemptID == active.attemptID, event.effectID == active.effectID else { throw invalid }
                if event.kind == .unknown {
                    guard event.evidence["resource_id"] == nil else { throw invalid }
                    return false
                }
                guard case .string(let id)? = event.evidence["resource_id"], AssetLibraryPlan.validID(id),
                      resourceID == nil || resourceID == id else { throw invalid }
                if event.kind == .completed {
                    if let ads = plan as? AdsPlan, let binding = ads.draft.change.customPage {
                        guard event.evidence["productPageId"] == .string(try binding.page.publicID(app: ads.journalAppID)),
                              event.evidence["deliveryVerified"] == false else { throw invalid }
                    }
                    guard resourceID == id, event.evidence["app_id"] == .string(plan.journalAppID),
                          event.evidence["configuration_sha256"] == .string(try CanonicalJSON.sha256(of: plan.desired)) else { throw invalid }
                    return true
                }
                resourceID = id
            case .abortedNoWrite:
                guard let intent = active, prior.last?.kind == .intent, event.attemptID == intent.attemptID,
                      event.effectID == intent.effectID, event.evidence["first_write_dispatched"] == .bool(false),
                      event.evidence["authorization_id"] == intent.evidence["authorization_id"],
                      event.evidence["authorization_sha256"] == intent.evidence["authorization_sha256"],
                      case .string(let grant)? = event.evidence["authorization_id"] else { throw invalid }
                abortedGrants.insert(grant); active = nil; resourceID = nil
            case .cancelled:
                guard active == nil, event.effectID == nil, event.attemptID == nil else { throw invalid }
                return true
            default: throw invalid
            }
            return false
        }
        return .init(events: events)
    }
}
