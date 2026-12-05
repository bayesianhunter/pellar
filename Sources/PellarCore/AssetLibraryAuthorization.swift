import Foundation

public struct AssetLibraryAuthorization: Codable, Equatable, Sendable {
    public static let schemaVersion = PellarSchemaVersion.v1
    public struct Entry: Codable, Equatable, Sendable {
        public let authorizationID: String
        public let action: AssetLibraryAction
        public let confirmationText: String
        public let authorizedAt: String
        public let expiresAt: String
        public let scopeSHA256: String
        public init(authorizationID: String, action: AssetLibraryAction, confirmationText: String,
            authorizedAt: String, expiresAt: String, scopeSHA256: String) {
            self.authorizationID = authorizationID; self.action = action; self.confirmationText = confirmationText
            self.authorizedAt = authorizedAt; self.expiresAt = expiresAt; self.scopeSHA256 = scopeSHA256
        }
    }
    public let schemaVersion: String
    public let planHash: String
    public let runID: String
    public let entries: [Entry]
    public init(planHash: String, runID: String, entries: [Entry], schemaVersion: String = Self.schemaVersion) {
        self.schemaVersion = schemaVersion; self.planHash = planHash; self.runID = runID; self.entries = entries
    }
    public static func scope(plan: AssetLibraryPlan, action: AssetLibraryAction) throws -> String {
        struct Scope: Codable {
            let planHash: String; let appID: String; let libraryID: String
            let referenceSHA256: String; let action: AssetLibraryAction; let effects: [AssetLibraryEffect]
        }
        return try CanonicalJSON.sha256(of: Scope(planHash: plan.planHash, appID: plan.draft.appID,
            libraryID: plan.draft.libraryID, referenceSHA256: CanonicalJSON.sha256(of: plan.draft.reference),
            action: action, effects: plan.effects.filter { $0.action == action }))
    }
    public func validate(plan: AssetLibraryPlan, journal: AssetLibraryJournal) throws {
        try plan.validate()
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: self))
        guard schemaVersion == Self.schemaVersion, planHash == plan.planHash, runID == journal.runID,
              !entries.isEmpty, Set(entries.map(\.action)).count == entries.count,
              Set(entries.map(\.authorizationID)).count == entries.count else {
            throw OpsError(code: .authorizationError, message: "Asset Library grants must belong to this exact plan/run with unique actions and IDs.")
        }
        for entry in entries {
            guard AssetLibraryPlan.validID(entry.authorizationID),
                  !entry.confirmationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let window = GrantWindow(authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt),
                  window.duration <= 7 * 24 * 60 * 60,
                  plan.effects.contains(where: { $0.action == entry.action }),
                  entry.scopeSHA256 == (try Self.scope(plan: plan, action: entry.action)) else {
                throw OpsError(code: .authorizationError, message: "Grant needs the exact planned action scope, reviewed confirmation and bounded original times.")
            }
        }
    }
    public func authorize(plan: AssetLibraryPlan, journal: AssetLibraryJournal,
        effect: AssetLibraryEffect, at now: Date, requireIntent: Bool) throws -> Entry {
        try validate(plan: plan, journal: journal)
        guard !journal.cancelled, !journal.finished, journal.pending(plan: plan) == effect,
              journal.completed(effect.id) == nil else {
            throw OpsError(code: .interactionRequired, message: "The material effect was cancelled or resolved; observe its current journal.")
        }
        guard let entry = entries.first(where: { $0.action == effect.action }),
              GrantWindow(authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt)?.isCurrent(at: now) == true else {
            throw OpsError(code: .authorizationError, message: "This exact material action has no current unexpired grant.")
        }
        if requireIntent {
            guard let intent = journal.intent(effect.id),
                  intent.evidence["authorization_id"] == .string(entry.authorizationID),
                  intent.evidence["authorization_sha256"] == .string(try CanonicalJSON.sha256(of: entry)) else {
                throw OpsError(code: .authorizationError, message: "The original intent's grant cannot be replaced, widened or renewed.")
            }
        } else {
            if journal.intent(effect.id) != nil {
                throw OpsError(code: .interactionRequired, message: "An ambiguous material effect cannot be replayed; reconcile its exact recorded IDs.")
            }
            if journal.events.contains(where: { $0.kind == .abortedNoWrite && $0.effectID == effect.id
                && $0.evidence["authorization_id"] == .string(entry.authorizationID) }) {
                throw OpsError(code: .authorizationError, message: "A closed undispatched attempt needs a new directly confirmed grant ID.")
            }
        }
        return entry
    }
}
