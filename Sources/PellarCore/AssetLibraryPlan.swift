import Foundation

/// An independent material plan. It carries no release/build identity and
/// cannot submit review or modify a binary release plan. It can take a
/// placement off one page only when the target lists that exact sealed
/// baseline placement ID in `remove`, and delete a library asset only when
/// `deletions` names its exact sealed identity.
public struct AssetLibraryPlan: Codable, Equatable, Sendable {
    public static let schemaVersion = PellarSchemaVersion.v1
    public struct Draft: Codable, Equatable, Sendable {
        public let schemaVersion: String
        public let createdAt: String
        public let appID: String
        public let libraryID: String
        public let reference: AssetLibraryReference
        public let files: [File]
        public let targets: [Target]
        /// Assets already in this library that `assetID` members place. Nil
        /// is omitted, so every existing plan hash is unchanged.
        public let assets: [LibraryAsset]?
        /// Unplaced library assets this plan deletes, each by exact identity.
        public let deletions: [LibraryAsset]?
        public init(createdAt: String, appID: String, libraryID: String,
            reference: AssetLibraryReference, files: [File], targets: [Target],
            assets: [LibraryAsset]? = nil, deletions: [LibraryAsset]? = nil,
            schemaVersion: String = AssetLibraryPlan.schemaVersion) {
            self.schemaVersion = schemaVersion; self.createdAt = createdAt
            self.appID = appID; self.libraryID = libraryID; self.reference = reference
            self.files = files; self.targets = targets
            self.assets = (assets?.isEmpty ?? true) ? nil : assets
            self.deletions = (deletions?.isEmpty ?? true) ? nil : deletions
        }
    }
    /// One existing library image or video, as read from ASC when the plan
    /// was made. Uploaded assets that were never placed can only be reused or
    /// cleaned up through this record.
    public struct LibraryAsset: Codable, Equatable, Sendable {
        public let id: String
        public let mediaType: String
        public let fileName: String
        public let fileSize: Int
        public let category: String
        public let specID: String
        public init(id: String, mediaType: String, fileName: String, fileSize: Int, category: String, specID: String) {
            self.id = id; self.mediaType = mediaType; self.fileName = fileName
            self.fileSize = fileSize; self.category = category; self.specID = specID
        }
        var valid: Bool {
            validID(id) && ["IMAGE", "VIDEO"].contains(mediaType) && !fileName.isEmpty
                && !fileName.contains(where: \.isNewline) && fileSize > 0 && validID(category) && validID(specID)
        }
    }
    public struct File: Codable, Equatable, Sendable {
        public let id: String
        public let path: String
        public let fileName: String
        public let sha256: String
        public let fileSize: Int
        public let mediaType: String
        public let category: String
        public let specID: String
        public let metadata: Metadata
        public let selection: Selection
        public init(id: String, path: String, fileName: String, sha256: String, fileSize: Int,
            mediaType: String, category: String, specID: String, metadata: Metadata, selection: Selection) {
            self.id = id; self.path = path; self.fileName = fileName; self.sha256 = sha256
            self.fileSize = fileSize; self.mediaType = mediaType; self.category = category
            self.specID = specID; self.metadata = metadata
            self.selection = selection
        }
    }
    public struct Selection: Codable, Equatable, Sendable {
        public let feature: String
        public let placementType: String
        public let placementGroup: String
        public let displayClass: String
        public let platform: String
        public init(feature: String, placementType: String, placementGroup: String, displayClass: String, platform: String) {
            self.feature = feature; self.placementType = placementType; self.placementGroup = placementGroup
            self.displayClass = displayClass; self.platform = platform
        }
    }
    public struct Metadata: Codable, Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let mimeType: String
        public let alpha: Bool?
        public let durationSeconds: Double?
        public let framesPerSecond: Double?
        public let hasAudio: Bool?
        public init(width: Int, height: Int, mimeType: String, alpha: Bool? = nil,
            durationSeconds: Double? = nil, framesPerSecond: Double? = nil, hasAudio: Bool? = nil) {
            self.width = width; self.height = height; self.mimeType = mimeType; self.alpha = alpha
            self.durationSeconds = durationSeconds; self.framesPerSecond = framesPerSecond; self.hasAudio = hasAudio
        }
    }
    public struct ExistingPlacement: Codable, Equatable, Sendable {
        public let id: String
        public let assetID: String
        public let mediaType: String
        public let placementType: String
        public init(id: String, assetID: String, mediaType: String, placementType: String) {
            self.id = id; self.assetID = assetID; self.mediaType = mediaType
            self.placementType = placementType
        }
    }
    public struct Member: Codable, Equatable, Sendable {
        public let fileID: String?
        public let placementID: String?
        /// An existing library asset from `draft.assets`, placed as new.
        public let assetID: String?
        public init(fileID: String) { self.fileID = fileID; self.placementID = nil; self.assetID = nil }
        public init(placementID: String) { self.fileID = nil; self.placementID = placementID; self.assetID = nil }
        public init(assetID: String) { self.fileID = nil; self.placementID = nil; self.assetID = assetID }
    }
    /// A sealed placement group on another localization (for example the live
    /// previous version) that removal must leave exactly unchanged.
    public struct Witness: Codable, Equatable, Sendable {
        public let localizationID: String
        public let feature: String
        public let placementGroup: String
        public let placements: [ExistingPlacement]
        public init(localizationID: String, feature: String = "APP_STORE_VERSIONS", placementGroup: String,
            placements: [ExistingPlacement]) {
            self.localizationID = localizationID; self.feature = feature
            self.placementGroup = placementGroup; self.placements = placements
        }
    }
    public enum OrderingPolicy: String, Codable, Sendable { case independentSlots = "independent_slots" }
    public struct Target: Codable, Equatable, Sendable {
        public let id: String
        public let localizationID: String
        public let locale: String
        public let feature: String
        public let placementType: String
        public let placementGroup: String
        public let displayClass: String
        public let platform: String
        /// Complete existing group; ordering preserves every baseline member
        /// except the ones explicitly listed in `remove`.
        public let baseline: [ExistingPlacement]
        public let order: [Member]
        /// Nil preserves the sequence contract and hashes of sealed plans.
        public let orderingPolicy: OrderingPolicy?
        /// Exact baseline placement IDs taken off this page before new
        /// placements are created. Omitted (nil) keeps every existing hash.
        public let remove: [String]?
        /// Other localizations' groups that must stay unchanged around removal.
        public let witnesses: [Witness]?
        public var removals: [ExistingPlacement] {
            (remove ?? []).compactMap { id in baseline.first { $0.id == id } }
        }
        public var selection: Selection { .init(feature: feature, placementType: placementType,
            placementGroup: placementGroup, displayClass: displayClass, platform: platform) }
        public init(id: String, localizationID: String, locale: String,
            feature: String = "APP_STORE_VERSIONS", placementType: String,
            placementGroup: String, displayClass: String, platform: String,
            baseline: [ExistingPlacement] = [], order: [Member], remove: [String]? = nil, witnesses: [Witness]? = nil, orderingPolicy: OrderingPolicy? = nil) {
            self.id = id; self.localizationID = localizationID; self.locale = locale
            self.feature = feature; self.placementType = placementType
            self.placementGroup = placementGroup; self.displayClass = displayClass; self.platform = platform
            self.baseline = baseline; self.order = order; self.orderingPolicy = orderingPolicy
            self.remove = (remove?.isEmpty ?? true) ? nil : remove
            self.witnesses = (witnesses?.isEmpty ?? true) ? nil : witnesses
        }
    }
    public let draft: Draft
    public let planHash: String
    private init(draft: Draft, planHash: String) { self.draft = draft; self.planHash = planHash }
    public static func create(_ draft: Draft) throws -> Self {
        try validateDraft(draft)
        return .init(draft: draft, planHash: try CanonicalJSON.sha256(of: draft))
    }
    public func validate() throws {
        try Self.validateDraft(draft)
        guard Set(effects.map(\.id)).count == effects.count else { throw Self.invalid("Material effect IDs must be globally unique.") }
        guard planHash == (try CanonicalJSON.sha256(of: draft)) else {
            throw OpsError(code: .integrityError, message: "Asset Library plan hash does not match its exact intent.")
        }
    }
    public static func validateDraft(_ draft: Draft) throws {
        try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: draft))
        guard draft.schemaVersion == schemaVersion,
              ISO8601DateFormatter().date(from: draft.createdAt) != nil,
              validID(draft.appID), validID(draft.libraryID),
              !draft.files.isEmpty || !draft.targets.isEmpty || draft.deletions != nil,
              draft.assets == nil || !draft.targets.isEmpty, draft.assets != [], draft.deletions != [],
              Set(draft.files.map(\.id)).count == draft.files.count,
              Set(draft.files.map(\.path)).count == draft.files.count,
              Set(draft.targets.map(\.id)).count == draft.targets.count,
              Set(draft.targets.map { "\($0.localizationID)/\($0.placementGroup)" }).count == draft.targets.count
        else { throw invalid("Plan needs unique files and exact localization/group targets.") }
        for file in draft.files {
            let url = URL(fileURLWithPath: file.path)
            guard validID(file.id), file.path.hasPrefix("/"), url.standardized.path == file.path,
                  file.fileName == url.lastPathComponent, !file.fileName.isEmpty,
                  validSHA(file.sha256), file.fileSize > 0, file.fileSize <= 512 * 1_024 * 1_024,
                  ["IMAGE", "VIDEO"].contains(file.mediaType), validID(file.specID),
                  file.metadata.width > 0, file.metadata.height > 0 else { throw invalid("Invalid sealed media file \(file.id).") }
            try draft.reference.validate(file: file, selection: file.selection)
        }
        let assets = draft.assets ?? [], deletions = draft.deletions ?? []
        let placedAssetIDs = Set(draft.targets.flatMap { $0.baseline.map(\.assetID) + ($0.witnesses ?? []).flatMap { $0.placements.map(\.assetID) } })
        guard assets.allSatisfy(\.valid), deletions.allSatisfy(\.valid),
              Set(assets.map(\.id)).count == assets.count, Set(deletions.map(\.id)).count == deletions.count,
              Set(assets.map(\.id)).isDisjoint(with: deletions.map(\.id)),
              Set(deletions.map(\.id)).isDisjoint(with: placedAssetIDs) else {
            throw invalid("Existing library assets must be unique exact identities, and a deleted asset cannot be placed or sealed on any page.")
        }
        var referencedFiles = Set<String>(), referencedAssets = Set<String>()
        for target in draft.targets {
            guard validID(target.id), validID(target.localizationID), validID(target.locale),
                  AssetLibraryParent(feature: target.feature) != nil,
                  !target.order.isEmpty,
                  Set(target.baseline.map(\.id)).count == target.baseline.count else {
                throw invalid("Targets must name an exact App Store version, custom product page or experiment treatment localization.")
            }
            var existing = Set<String>(), newFiles = Set<String>(), newAssets = Set<String>()
            for member in target.order {
                if let assetID = member.assetID {
                    guard member.fileID == nil, member.placementID == nil,
                          let asset = assets.first(where: { $0.id == assetID }), newAssets.insert(assetID).inserted,
                          !target.baseline.contains(where: { $0.assetID == assetID }) else {
                        throw invalid("Existing-asset members must name a unique sealed library asset not already on this page.")
                    }
                    referencedAssets.insert(assetID)
                    try draft.reference.validate(asset: asset, selection: target.selection)
                } else if let fileID = member.fileID, member.placementID == nil {
                    guard let file = draft.files.first(where: { $0.id == fileID }), newFiles.insert(fileID).inserted else {
                        throw invalid("Target members must name unique planned files.")
                    }
                    referencedFiles.insert(fileID)
                    guard file.selection.feature == target.feature, file.selection.placementGroup == target.placementGroup,
                          file.selection.displayClass == target.displayClass, file.selection.platform == target.platform else {
                        throw invalid("Target must match the exact prepared media group, display class and platform.")
                    }
                } else if let placementID = member.placementID, member.fileID == nil {
                    guard target.baseline.contains(where: { $0.id == placementID }), existing.insert(placementID).inserted else {
                        throw invalid("Existing members must name a unique sealed baseline placement.")
                    }
                } else { throw invalid("A member must identify exactly one file or existing placement.") }
            }
            guard target.remove != [], target.witnesses != [] else {
                throw invalid("Omit remove/witnesses instead of sealing empty lists.")
            }
            let removed = target.remove ?? []
            guard Set(removed).count == removed.count, removed.allSatisfy({ id in target.baseline.contains { $0.id == id } }) else {
                throw invalid("Only unique, explicitly listed sealed baseline placement IDs can be removed.")
            }
            if removed.isEmpty {
                guard target.witnesses == nil else { throw invalid("Witness groups are only meaningful for a removal.") }
            } else {
                guard let witnesses = target.witnesses, !witnesses.isEmpty,
                      Set(witnesses.map { "\($0.localizationID)/\($0.placementGroup)" }).count == witnesses.count,
                      witnesses.allSatisfy({ witness in
                          validID(witness.localizationID) && witness.localizationID != target.localizationID
                              && AssetLibraryParent(feature: witness.feature) != nil && validID(witness.placementGroup)
                              && Set(witness.placements.map(\.id)).count == witness.placements.count
                              && witness.placements.allSatisfy { validID($0.id) && validID($0.assetID) && validID($0.placementType) && ["IMAGE", "VIDEO"].contains($0.mediaType) }
                              && Set(witness.placements.map(\.id)).isDisjoint(with: Set(target.baseline.map(\.id)))
                      }) else {
                    throw invalid("A removal needs sealed witness groups on other localizations that must stay unchanged.")
                }
                // The witness is the proof that the live page keeps these
                // assets, so it is only defined where that proof exists: the
                // previous App Store version, same feature and group, holding
                // every asset this removal takes off the new page. Custom
                // product pages and experiments have no such proof yet.
                let witnessAssets = Set(witnesses.flatMap { $0.placements.map(\.assetID) })
                guard target.feature == "APP_STORE_VERSIONS",
                      witnesses.allSatisfy({ $0.feature == target.feature && $0.placementGroup == target.placementGroup }),
                      Set(target.removals.map(\.assetID)).isSubset(of: witnessAssets) else {
                    throw invalid("Removal is only supported on App Store version pages, with same-feature, same-group witnesses that hold every removed asset.")
                }
            }
            guard existing == Set(target.baseline.map(\.id)).subtracting(removed), !newFiles.isEmpty || !newAssets.isEmpty,
                  target.baseline.allSatisfy({ validID($0.id) && validID($0.assetID) && validID($0.placementType) && ["IMAGE", "VIDEO"].contains($0.mediaType) }) else {
                throw invalid("Ordering must preserve every baseline placement not explicitly removed and include new media.")
            }
            try draft.reference.validateCount(target: target, files: draft.files, assets: assets)
            if target.feature == "RETENTION_MESSAGING", target.orderingPolicy != .independentSlots { throw invalid("Retention placement needs reference-proven singleton ordering semantics.") }
            if target.orderingPolicy == .independentSlots {
                guard try draft.reference.hasIndependentCreativeSlots(target: target, files: draft.files) else {
                    throw invalid("Only reference-proven independent single-asset creative slots may omit sequence ordering.")
                }
            }
        }
        guard referencedAssets == Set(assets.map(\.id)) else {
            throw invalid("Every sealed existing asset must be placed by a planned target.")
        }
        // Upload-only plans are deliberate. Their files still carry exact
        // dynamic requirements; uploading never grants placement or ordering.
        if !draft.targets.isEmpty, referencedFiles != Set(draft.files.map(\.id)) {
            throw invalid("Every upload in a placement plan must belong to a planned target.")
        }
    }
    public static func validID(_ value: String) -> Bool {
        !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.contains(where: { "/\\?#".contains($0) || $0.isNewline })
            && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
    public static func validSHA(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased() && value.allSatisfy(\.isHexDigit)
    }
    static func invalid(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
}

/// The placement parent is derived from the target's refData feature, so the
/// sealed plan shape (and every existing planHash) is unchanged. Apple's
/// `AppAssetLibraryPlacementCreateRequest` and ordering request accept exactly
/// these localization parents for the three store-page features.
public enum AssetLibraryParent: String, CaseIterable, Sendable {
    case appStoreVersionLocalization = "APP_STORE_VERSIONS"
    case customProductPageLocalization = "CUSTOM_PRODUCT_PAGES"
    case experimentTreatmentLocalization = "PRODUCT_PAGE_OPTIMIZATIONS"
    case retentionMessageVersion = "RETENTION_MESSAGING"
    public init?(feature: String) { self.init(rawValue: feature) }
    public var feature: String { rawValue }
    /// Relationship key on placements, placement create and ordering requests.
    public var relationshipKey: String {
        switch self {
        case .appStoreVersionLocalization: return "appStoreVersionLocalization"
        case .customProductPageLocalization: return "appCustomProductPageLocalization"
        case .experimentTreatmentLocalization: return "appStoreVersionExperimentTreatmentLocalization"
        case .retentionMessageVersion: return "retentionMessageVersion"
        }
    }
    public var resourceType: String { relationshipKey + "s" }
    public static func require(_ feature: String) throws -> Self {
        guard let parent = Self(feature: feature) else {
            throw OpsError(code: .usageError, message: "Placement feature must be APP_STORE_VERSIONS, CUSTOM_PRODUCT_PAGES, PRODUCT_PAGE_OPTIMIZATIONS or RETENTION_MESSAGING.")
        }
        return parent
    }
}
