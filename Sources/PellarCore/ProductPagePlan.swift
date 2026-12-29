import Foundation

/// Store-content writes: custom pages, v2 experiments and isolated asset review.
/// Each action is independently authorized; review
/// submission and experiment start/stop are separate actions and never ride
/// on a create grant. Storefront screenshot placements belong to the Asset
/// Library lane; parent review screenshots are separately granted uploads.
public enum ProductPageAction: String, Codable, CaseIterable, Sendable {
    case submitProductVersions = "submit_product_versions_for_review"
    case uploadProductReviewScreenshot = "upload_product_review_screenshot"
    case createPage = "create_custom_product_page"
    case createPageVersion = "create_custom_product_page_version"
    case createPageLocalization = "create_custom_product_page_localization"
    case addPageKeywords = "add_custom_product_page_keywords"
    case removePageKeywords = "remove_custom_product_page_keywords"
    case pageVisibility = "set_custom_product_page_visibility"
    case updatePageLocalization = "update_custom_product_page_localization"
    case submitPageVersion = "submit_custom_product_page_version"
    case createExperiment = "create_product_page_experiment"
    case createTreatment = "create_product_page_experiment_treatment"
    case setTreatmentIcon = "set_product_page_experiment_icon"
    case createTreatmentLocalization = "create_product_page_experiment_treatment_localization"
    case submitExperiment = "submit_product_page_experiment"
    case submitLibraryAssets = "submit_asset_library_assets"
    case submitRetentionMessage = "submit_retention_message_version"
    case startExperiment = "start_product_page_experiment"
    case stopExperiment = "stop_product_page_experiment"

    /// Resource kind an operation produces (and the evidence key carrying it).
    public var produces: ProductPagePlan.ResourceKind? {
        switch self {
        case .createPage: return .page
        case .createPageVersion: return .pageVersion
        case .createPageLocalization: return .pageLocalization
        case .createExperiment: return .experiment
        case .createTreatment: return .treatment
        case .createTreatmentLocalization: return .treatmentLocalization
        case .addPageKeywords, .removePageKeywords, .pageVisibility, .setTreatmentIcon, .submitProductVersions, .uploadProductReviewScreenshot, .updatePageLocalization, .submitPageVersion, .submitExperiment, .submitLibraryAssets, .submitRetentionMessage, .startExperiment, .stopExperiment: return nil
        }
    }
}

public struct ProductPagePlan: Codable, Equatable, Sendable {
    public static let schemaVersion = PellarSchemaVersion.v1
    /// Apple's documented App Store promotional text limit.
    public static let promotionalTextLimit = 170

    public enum ResourceKind: String, Codable, Sendable {
        case page, pageVersion, pageLocalization, experiment, treatment, treatmentLocalization
        public var evidenceKey: String {
            switch self {
            case .page: return "page_id"
            case .pageVersion: return "version_id"
            case .pageLocalization: return "localization_id"
            case .experiment: return "experiment_id"
            case .treatment: return "treatment_id"
            case .treatmentLocalization: return "treatment_localization_id"
            }
        }
    }
    /// Exactly one of an existing ASC ID or an earlier operation in this plan.
    public struct Ref: Codable, Equatable, Sendable {
        public let id: String?
        public let operation: String?
        public init(id: String) { self.id = id; self.operation = nil }
        public init(operation: String) { self.id = nil; self.operation = operation }
    }
    public struct LocalizationCopy: Codable, Equatable, Sendable {
        public let locale: String
        public let promotionalText: String?
        public init(locale: String, promotionalText: String? = nil) { self.locale = locale; self.promotionalText = promotionalText }
    }
    public struct Operation: Codable, Equatable, Sendable {
        public let id: String
        public let action: ProductPageAction
        public let name: String?
        public let deepLink: String?
        public let localizations: [LocalizationCopy]?
        public let page: Ref?
        public let version: Ref?
        public let localizationID: String?
        public let experiment: Ref?
        public let treatment: Ref?
        public let locale: String?
        public let promotionalText: String?
        /// Sealed current value for an update; nil means ASC reported none.
        public let baselinePromotionalText: String?
        public let platform: String?
        public let trafficProportion: Int?
        public let libraryID: String?
        public let reviewVersionID: String?
        public let reviewAssets: [AssetLibraryPlan.LibraryAsset]?
        public let productReview: ProductReviewOperation?
        public let reviewScreenshot: ProductReviewScreenshot?
        public let retentionReview: RetentionReviewSnapshot?
        public let distribution: CPPChange?
        public let icon: PPOIconSelection?
        /// An existing never-submitted review draft a store-page submit adopts
        /// instead of creating one; its contents are re-proven before any write.
        public let submissionID: String?
        public init(id: String, action: ProductPageAction, name: String? = nil, deepLink: String? = nil,
            localizations: [LocalizationCopy]? = nil, page: Ref? = nil, version: Ref? = nil, localizationID: String? = nil,
            experiment: Ref? = nil, treatment: Ref? = nil, locale: String? = nil, promotionalText: String? = nil,
            baselinePromotionalText: String? = nil, platform: String? = nil, trafficProportion: Int? = nil,
            libraryID: String? = nil, reviewVersionID: String? = nil, reviewAssets: [AssetLibraryPlan.LibraryAsset]? = nil, retentionReview: RetentionReviewSnapshot? = nil, productReview: ProductReviewOperation? = nil, reviewScreenshot: ProductReviewScreenshot? = nil, icon: PPOIconSelection? = nil, submissionID: String? = nil, distribution: CPPChange? = nil) {
            self.distribution = distribution
            self.icon = icon; self.submissionID = submissionID
            self.productReview = productReview; self.reviewScreenshot = reviewScreenshot
            self.id = id; self.action = action; self.name = name; self.deepLink = deepLink
            self.localizations = localizations; self.page = page; self.version = version
            self.localizationID = localizationID; self.experiment = experiment; self.treatment = treatment
            self.locale = locale; self.promotionalText = promotionalText
            self.baselinePromotionalText = baselinePromotionalText; self.platform = platform
            self.trafficProportion = trafficProportion
            self.libraryID = libraryID; self.reviewVersionID = reviewVersionID; self.reviewAssets = reviewAssets; self.retentionReview = retentionReview
        }
        /// Keys this operation actually carries, for exact per-action shape checks.
        var presentKeys: Set<String> {
            var keys: Set<String> = []
            if distribution != nil { keys.insert("distribution") }
            if icon != nil { keys.insert("icon") }
            if productReview != nil { keys.insert("productReview") }; if reviewScreenshot != nil { keys.insert("reviewScreenshot") }
            if name != nil { keys.insert("name") }; if deepLink != nil { keys.insert("deepLink") }
            if localizations != nil { keys.insert("localizations") }; if page != nil { keys.insert("page") }
            if version != nil { keys.insert("version") }; if localizationID != nil { keys.insert("localizationID") }
            if experiment != nil { keys.insert("experiment") }; if treatment != nil { keys.insert("treatment") }
            if locale != nil { keys.insert("locale") }; if promotionalText != nil { keys.insert("promotionalText") }
            if baselinePromotionalText != nil { keys.insert("baselinePromotionalText") }
            if platform != nil { keys.insert("platform") }; if trafficProportion != nil { keys.insert("trafficProportion") }
            if libraryID != nil { keys.insert("libraryID") }; if reviewVersionID != nil { keys.insert("reviewVersionID") }
            if reviewAssets != nil { keys.insert("reviewAssets") }; if retentionReview != nil { keys.insert("retentionReview") }
            if submissionID != nil { keys.insert("submissionID") }
            return keys
        }
    }
    public struct Draft: Codable, Equatable, Sendable {
        public let schemaVersion: String
        public let createdAt: String
        public let appID: String
        public let operations: [Operation]
        public init(createdAt: String, appID: String, operations: [Operation], schemaVersion: String = ProductPagePlan.schemaVersion) {
            self.schemaVersion = schemaVersion; self.createdAt = createdAt; self.appID = appID; self.operations = operations
        }
    }
    public let draft: Draft
    public let planHash: String
    private init(draft: Draft, planHash: String) { self.draft = draft; self.planHash = planHash }

    /// Actions kept in code but closed to new plans until their remote
    /// semantics are verified on real ASC (Apple's Stop Test cannot be undone).
    /// A plan holding one could run its earlier writes and then never finish.
    public static let disabledActions: Set<ProductPageAction> = [.stopExperiment]

    public static func create(_ draft: Draft) throws -> Self { try create(draft, allowDisabledActions: false) }
    /// Tests only (`@testable`): seal a plan that still exercises a disabled action.
    static func create(_ draft: Draft, allowDisabledActions: Bool) throws -> Self {
        try validateDraft(draft)
        if !allowDisabledActions, let op = draft.operations.first(where: { disabledActions.contains($0.action) }) {
            throw invalid("Operation \(op.id): \(op.action.rawValue) is disabled until its remote semantics are verified on real ASC.")
        }
        return .init(draft: draft, planHash: try CanonicalJSON.sha256(of: draft))
    }
    public func validate() throws {
        try Self.validateDraft(draft)
        guard planHash == (try CanonicalJSON.sha256(of: draft)) else {
            throw OpsError(code: .integrityError, message: "Product page plan hash does not match its exact intent.")
        }
    }
    public func operation(_ id: String) -> Operation? { draft.operations.first { $0.id == id } }

    /// Required and optional keys per action; anything else is rejected.
    static func shape(_ action: ProductPageAction) -> (required: Set<String>, optional: Set<String>) {
        switch action {
        case .submitProductVersions: return (["productReview"], [])
        case .uploadProductReviewScreenshot: return (["reviewScreenshot"], [])
        case .addPageKeywords, .removePageKeywords, .pageVisibility: return (["distribution"], [])
        case .createPage: return (["name", "localizations"], ["deepLink"])
        case .createPageVersion: return (["page"], ["deepLink"])
        case .createPageLocalization: return (["version", "locale"], ["promotionalText"])
        // page/version/locale are sealed from a read before the plan, so the
        // confirmation names exactly which page and language goes live.
        case .updatePageLocalization: return (["localizationID", "promotionalText", "page", "version", "locale"], ["baselinePromotionalText"])
        case .submitPageVersion: return (["version"], ["submissionID"])
        case .createExperiment: return (["name", "platform", "trafficProportion"], [])
        case .createTreatment: return (["experiment", "name"], ["icon"])
        case .setTreatmentIcon: return (["experiment", "treatment", "icon"], [])
        case .createTreatmentLocalization: return (["treatment", "locale"], [])
        case .submitExperiment: return (["experiment"], ["submissionID"])
        case .startExperiment, .stopExperiment: return (["experiment"], [])
        case .submitRetentionMessage: return (["platform", "retentionReview"], [])
        case .submitLibraryAssets: return (["libraryID", "reviewVersionID", "reviewAssets", "platform"], ["submissionID"])
        }
    }

    public static func validateDraft(_ draft: Draft) throws {
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: draft))
        guard draft.schemaVersion == schemaVersion, ISO8601DateFormatter().date(from: draft.createdAt) != nil,
              AssetLibraryPlan.validID(draft.appID), !draft.operations.isEmpty,
              Set(draft.operations.map(\.id)).count == draft.operations.count else {
            throw invalid("Plan needs a schema, creation time, exact app and uniquely named operations.")
        }
        if draft.operations.contains(where: { $0.action == .submitProductVersions }) {
            guard draft.operations.first?.action == .submitProductVersions else { throw invalid("Product review cannot mix unrelated actions.") }
            try ProductReviewOperation.validate(draft)
        }
        var produced: [String: ResourceKind] = [:]
        func resolve(_ ref: Ref?, _ kind: ResourceKind, _ op: Operation) throws {
            guard let ref else { throw invalid("Operation \(op.id) is missing its \(kind.rawValue) reference.") }
            switch (ref.id, ref.operation) {
            case (let id?, nil): guard AssetLibraryPlan.validID(id) else { throw invalid("Operation \(op.id) names an invalid ID.") }
            case (nil, let earlier?):
                // createPage produces both its page and its first version.
                let kindMatches = produced[earlier] == kind || (kind == .pageVersion && produced[earlier] == .page)
                guard kindMatches else {
                    throw invalid("Operation \(op.id) must reference an earlier operation producing a \(kind.rawValue).")
                }
            default: throw invalid("A reference names exactly one existing id or earlier operation.")
            }
        }
        for op in draft.operations {
            guard AssetLibraryPlan.validID(op.id) else { throw invalid("Operation IDs must be exact, path-safe and nonempty.") }
            let shape = shape(op.action)
            guard shape.required.isSubset(of: op.presentKeys), op.presentKeys.isSubset(of: shape.required.union(shape.optional)) else {
                throw invalid("Operation \(op.id) (\(op.action.rawValue)) must carry exactly \(shape.required.sorted()) plus optional \(shape.optional.sorted()).")
            }
            if let name = op.name { guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { throw invalid("Names must be nonempty and trimmed.") } }
            if let link = op.deepLink { guard let url = URL(string: link), url.scheme != nil else { throw invalid("deepLink must be an absolute URL.") } }
            if let locale = op.locale { guard AssetLibraryPlan.validID(locale) else { throw invalid("Locale must be exact.") } }
            if let submission = op.submissionID { guard AssetLibraryPlan.validID(submission) else { throw invalid("submissionID must be an exact review submission ID.") } }
            for text in [op.promotionalText, op.baselinePromotionalText] + (op.localizations ?? []).map(\.promotionalText) {
                if let text { guard text.count <= promotionalTextLimit, !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }) else {
                    throw invalid("Promotional text exceeds \(promotionalTextLimit) characters or carries control characters.")
                } }
            }
            switch op.action {
            case .submitProductVersions: try op.productReview!.snapshot.validate()
            case .uploadProductReviewScreenshot:
                try op.reviewScreenshot!.validate()
                guard draft.operations.count == 1, op.reviewScreenshot!.appID == draft.appID else { throw invalid("Screenshot upload must be an isolated plan for this app.") }
            case .addPageKeywords, .removePageKeywords, .pageVisibility:
                guard draft.operations.count == 1 else { throw invalid("Prepare one isolated page distribution action.") }
                _ = try op.distribution!.result(op.action)
            case .createPage:
                let locales = (op.localizations ?? []).map(\.locale)
                guard !locales.isEmpty, Set(locales).count == locales.count, locales.allSatisfy(AssetLibraryPlan.validID) else {
                    throw invalid("A new page needs unique exact localizations.")
                }
            case .createPageVersion: try resolve(op.page, .page, op)
            case .createPageLocalization, .submitPageVersion: try resolve(op.version, .pageVersion, op)
            case .updatePageLocalization:
                guard AssetLibraryPlan.validID(op.localizationID ?? ""), op.promotionalText != op.baselinePromotionalText,
                      let page = op.page?.id, AssetLibraryPlan.validID(page), op.page?.operation == nil,
                      let version = op.version?.id, AssetLibraryPlan.validID(version), op.version?.operation == nil else {
                    throw invalid("A promotional text update names an exact existing page, version, locale and localization, and changes its sealed baseline.")
                }
            case .createExperiment:
                // Product page optimization is offered for iOS/iPadOS apps only.
                guard op.platform == "IOS", let proportion = op.trafficProportion, (1...100).contains(proportion) else {
                    throw invalid("An experiment needs platform IOS and a 1...100 traffic proportion.")
                }
            case .createTreatment:
                try resolve(op.experiment, .experiment, op)
                if let icon = op.icon {
                    try icon.validate()
                    guard icon.baselineName == nil else { throw invalid("A new treatment icon cannot carry an existing icon baseline.") }
                }
            case .setTreatmentIcon:
                try resolve(op.experiment, .experiment, op); try resolve(op.treatment, .treatment, op)
                try op.icon!.validate()
                guard op.icon!.name != op.icon!.baselineName else { throw invalid("An icon update must change its exact sealed baseline.") }
            case .createTreatmentLocalization: try resolve(op.treatment, .treatment, op)
            case .submitExperiment, .startExperiment, .stopExperiment: try resolve(op.experiment, .experiment, op)
            case .submitRetentionMessage:
                guard ["IOS", "MAC_OS", "TV_OS", "VISION_OS"].contains(op.platform ?? ""), let snapshot = op.retentionReview else { throw invalid("Retention review requires an exact platform and content snapshot.") }
                try snapshot.validate()
            case .submitLibraryAssets:
                let assets = op.reviewAssets ?? []
                guard AssetLibraryPlan.validID(op.libraryID ?? ""), AssetLibraryPlan.validID(op.reviewVersionID ?? ""),
                      ["IOS", "MAC_OS", "TV_OS", "VISION_OS"].contains(op.platform ?? ""),
                      !assets.isEmpty, assets.count <= 20, assets.allSatisfy(\.valid),
                      Set(assets.map { $0.mediaType + ":" + $0.id }).count == assets.count else {
                    throw invalid("Standalone review needs an exact library, live review version, platform and 1...20 distinct processed assets.")
                }
            }
            if let kind = op.action.produces { produced[op.id] = kind }
        }
        // ASC refuses a new experiment while another is a draft (409
        // STATE_ERROR), so a second create in one plan could only half-run.
        guard draft.operations.filter({ $0.action == .createExperiment }).count <= 1 else {
            throw invalid("A plan creates at most one experiment; ASC refuses a new one while another is a draft.")
        }
        if draft.operations.contains(where: { [.submitLibraryAssets, .submitRetentionMessage].contains($0.action) }), draft.operations.count != 1 {
            throw invalid("A standalone asset review plan cannot mix other operations or submissions.")
        }
        // Apple allows at most three treatments per test. Refusing an
        // over-limit plan here keeps the first POSTs from leaving a partial test.
        var treatments: [String: Int] = [:]
        for op in draft.operations where op.action == .createTreatment {
            treatments[treatmentKey(op.experiment!), default: 0] += 1
        }
        guard treatments.values.allSatisfy({ $0 <= maxTreatmentsPerExperiment }) else {
            throw invalid("An experiment takes at most \(maxTreatmentsPerExperiment) treatments.")
        }
    }
    /// https://developer.apple.com/help/app-store-connect/create-product-page-optimization-tests/create-a-test
    public static let maxTreatmentsPerExperiment = 3
    /// One experiment, named either by existing ID or by its creating operation.
    public static func treatmentKey(_ ref: Ref) -> String { ref.id.map { "id:\($0)" } ?? "op:\(ref.operation ?? "")" }
    static func invalid(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
}

public struct ProductPageEffect: Codable, Equatable, Sendable {
    public let id: String
    public let action: ProductPageAction
    public let operationID: String
}

extension ProductPagePlan {
    /// One effect per operation, in plan order.
    public var effects: [ProductPageEffect] {
        draft.operations.map { .init(id: "\($0.action.rawValue):\($0.id)", action: $0.action, operationID: $0.id) }
    }
}

public struct ProductPageAuthorization: Codable, Equatable, Sendable {
    public static let schemaVersion = PellarSchemaVersion.v1
    public typealias Entry = ProductPageGrant
    public let schemaVersion: String
    public let planHash: String
    public let runID: String
    public let entries: [ProductPageGrant]
    public init(planHash: String, runID: String, entries: [ProductPageGrant], schemaVersion: String = Self.schemaVersion) {
        self.schemaVersion = schemaVersion; self.planHash = planHash; self.runID = runID; self.entries = entries
    }
    /// Scope seals the plan, app and the complete operations of one action.
    public static func scope(plan: ProductPagePlan, action: ProductPageAction) throws -> String {
        struct Scope: Codable {
            let planHash: String; let appID: String; let action: ProductPageAction
            let effects: [ProductPageEffect]; let operations: [ProductPagePlan.Operation]
        }
        return try CanonicalJSON.sha256(of: Scope(planHash: plan.planHash, appID: plan.draft.appID, action: action,
            effects: plan.effects.filter { $0.action == action },
            operations: plan.draft.operations.filter { $0.action == action }))
    }
    public func validate(plan: ProductPagePlan, journal: ProductPageJournal) throws {
        try plan.validate()
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: self))
        guard schemaVersion == Self.schemaVersion, planHash == plan.planHash, runID == journal.runID,
              !entries.isEmpty, Set(entries.map(\.action)).count == entries.count,
              Set(entries.map(\.authorizationID)).count == entries.count else {
            throw OpsError(code: .authorizationError, message: "Product page grants must belong to this exact plan/run with unique actions and IDs.")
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
    public func authorize(plan: ProductPagePlan, journal: ProductPageJournal, effect: ProductPageEffect,
        at now: Date, requireIntent: Bool) throws -> ProductPageGrant {
        try validate(plan: plan, journal: journal)
        guard !journal.cancelled, !journal.finished, journal.pending(plan: plan) == effect,
              journal.completed(effect.id) == nil else {
            throw OpsError(code: .interactionRequired, message: "The store-page effect was cancelled or resolved; observe its current journal.")
        }
        guard let entry = entries.first(where: { $0.action == effect.action }),
              GrantWindow(authorizedAt: entry.authorizedAt, expiresAt: entry.expiresAt)?.isCurrent(at: now) == true else {
            throw OpsError(code: .authorizationError, message: "This exact store-page action has no current unexpired grant.")
        }
        if requireIntent {
            guard let intent = journal.intent(effect.id),
                  intent.evidence["authorization_id"] == .string(entry.authorizationID),
                  intent.evidence["authorization_sha256"] == .string(try CanonicalJSON.sha256(of: entry)) else {
                throw OpsError(code: .authorizationError, message: "The original intent's grant cannot be replaced, widened or renewed.")
            }
        } else {
            if journal.intent(effect.id) != nil {
                throw OpsError(code: .interactionRequired, message: "An ambiguous store-page effect cannot be replayed; reconcile its exact recorded IDs.")
            }
            if journal.events.contains(where: { $0.kind == .abortedNoWrite && $0.effectID == effect.id
                && $0.evidence["authorization_id"] == .string(entry.authorizationID) }) {
                throw OpsError(code: .authorizationError, message: "A closed undispatched attempt needs a new directly confirmed grant ID.")
            }
        }
        return entry
    }
}

public struct ProductPageGrant: Codable, Equatable, Sendable {
    public let authorizationID: String
    public let action: ProductPageAction
    public let confirmationText: String
    public let authorizedAt: String
    public let expiresAt: String
    public let scopeSHA256: String
    public init(authorizationID: String, action: ProductPageAction, confirmationText: String,
        authorizedAt: String, expiresAt: String, scopeSHA256: String) {
        self.authorizationID = authorizationID; self.action = action; self.confirmationText = confirmationText
        self.authorizedAt = authorizedAt; self.expiresAt = expiresAt; self.scopeSHA256 = scopeSHA256
    }
}
