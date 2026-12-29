import Foundation
import Darwin

/// One saved `prepare --output`: the exact files and their single target.
public struct AssetLibraryPrepared: Codable, Equatable, Sendable {
    public let files: [AssetLibraryPlan.File]
    public let target: AssetLibraryPlan.Target
    /// Existing library assets the target's `assetID` members place.
    public let assets: [AssetLibraryPlan.LibraryAsset]?
    public init(files: [AssetLibraryPlan.File], target: AssetLibraryPlan.Target, assets: [AssetLibraryPlan.LibraryAsset]? = nil) {
        self.files = files; self.target = target; self.assets = (assets?.isEmpty ?? true) ? nil : assets
    }

    /// The plan's targets. Header and Search share one display group but are
    /// prepared one placement type at a time, so their independent slots on the
    /// same page become one target. Any other repeated page and group is refused.
    public static func mergedTargets(_ parts: [AssetLibraryPrepared]) throws -> [AssetLibraryPlan.Target] {
        var merged: [AssetLibraryPlan.Target] = []
        for next in parts.map(\.target) {
            guard let index = merged.firstIndex(where: { $0.localizationID == next.localizationID && $0.placementGroup == next.placementGroup }) else {
                merged.append(next); continue
            }
            let first = merged[index]
            func placesAsset(_ target: AssetLibraryPlan.Target) -> Bool { target.order.contains { $0.assetID != nil } }
            guard first.orderingPolicy == .independentSlots, next.orderingPolicy == .independentSlots,
                  first.placementType != next.placementType, first.locale == next.locale, first.feature == next.feature,
                  first.displayClass == next.displayClass, first.platform == next.platform, first.baseline == next.baseline,
                  first.remove == nil, next.remove == nil else {
                throw OpsError(code: .configurationError, message: "Two prepared files target the same page and group \(next.placementGroup). Prepare files of one placement type together in one prepare command. Header and Search slots are combined only when both add images to the same baseline and neither removes one. Otherwise seal them as two plans, reading a fresh baseline for the second.")
            }
            // Existing assets are checked against the target's own placement
            // type, so only one side can carry them and it must lead.
            guard !(placesAsset(first) && placesAsset(next)) else {
                throw OpsError(code: .configurationError, message: "Header and Search both reuse existing library assets in group \(next.placementGroup). Seal them as two plans, reading a fresh baseline for the second.")
            }
            let (lead, other) = placesAsset(next) ? (next, first) : (first, next)
            merged[index] = .init(id: lead.id, localizationID: lead.localizationID, locale: lead.locale, feature: lead.feature,
                placementType: lead.placementType, placementGroup: lead.placementGroup, displayClass: lead.displayClass,
                platform: lead.platform, baseline: lead.baseline,
                order: lead.order + other.order.filter { $0.placementID == nil }, orderingPolicy: .independentSlots)
        }
        return merged
    }

    /// The plan-wide existing assets of several prepared targets. One library
    /// asset placed on several pages (en-US and zh-Hans, say) arrives once per
    /// prepared file; identical identities are one asset. The same ID with a
    /// different identity means the files were read at different times or
    /// edited, and is refused rather than resolved.
    public static func mergedAssets(_ parts: [AssetLibraryPrepared]) throws -> [AssetLibraryPlan.LibraryAsset] {
        var merged: [AssetLibraryPlan.LibraryAsset] = []
        for asset in parts.flatMap({ $0.assets ?? [] }) {
            if let existing = merged.first(where: { $0.id == asset.id }) {
                guard existing == asset else {
                    throw OpsError(code: .configurationError,
                        message: "Prepared targets disagree about library asset \(asset.id); prepare them again from one read.")
                }
                continue
            }
            merged.append(asset)
        }
        return merged
    }
}

public enum AssetLibraryFiles {
    public static func readPrepared(_ url: URL) throws -> AssetLibraryPrepared {
        let bytes = try read(url)
        let value = try object(bytes)
        guard Set(value.keys).subtracting(["assets"]) == ["files", "target"] else {
            throw OpsError(code: .configurationError, message: "Prepared material must contain exactly files, target and optional assets.")
        }
        // Reuse the draft's strict nested key checks.
        var draft: [String: Any] = ["schemaVersion": "", "createdAt": "", "appID": "", "libraryID": "",
            "reference": ["id": "", "attributes": [String: Any]()], "files": value["files"] as Any, "targets": [value["target"] as Any]]
        if let assets = value["assets"] { draft["assets"] = assets }
        try AssetLibraryJSONShape.draft(draft)
        return try decode(AssetLibraryPrepared.self, bytes)
    }
    public static func readPlan(_ url: URL) throws -> AssetLibraryPlan {
        let bytes = try read(url)
        try AssetLibraryJSONShape.plan(object(bytes))
        let plan = try decode(AssetLibraryPlan.self, bytes)
        try plan.validate(); return plan
    }
    public static func readDraft(_ url: URL) throws -> AssetLibraryPlan.Draft {
        let bytes = try read(url)
        try AssetLibraryJSONShape.draft(object(bytes))
        let draft = try decode(AssetLibraryPlan.Draft.self, bytes)
        try AssetLibraryPlan.validateDraft(draft); return draft
    }
    public static func readAuthorization(_ url: URL) throws -> AssetLibraryAuthorization {
        let bytes = try read(url)
        try AssetLibraryJSONShape.authorization(object(bytes))
        return try decode(AssetLibraryAuthorization.self, bytes)
    }
    public static func readReference(_ url: URL) throws -> AssetLibraryReference {
        let bytes = try read(url)
        try AssetLibraryJSONShape.reference(object(bytes))
        return try decode(AssetLibraryReference.self, bytes)
    }
    public static func readLibraryAsset(_ url: URL) throws -> AssetLibraryPlan.LibraryAsset {
        let bytes = try read(url)
        guard Set(try object(bytes).keys) == ["id", "mediaType", "fileName", "fileSize", "category", "specID"] else {
            throw OpsError(code: .configurationError, message: "A library asset must contain exactly id/mediaType/fileName/fileSize/category/specID.")
        }
        return try decode(AssetLibraryPlan.LibraryAsset.self, bytes)
    }
    public static func readBaseline(_ url: URL) throws -> [AssetLibraryPlan.ExistingPlacement] {
        let bytes = try read(url)
        guard let values = try JSONSerialization.jsonObject(with: bytes) as? [[String: Any]],
              values.allSatisfy({ Set($0.keys).subtracting(["id", "assetID", "mediaType", "placementType"]).isEmpty }) else {
            throw OpsError(code: .configurationError, message: "Baseline must contain exact id/assetID/mediaType/placementType records.")
        }
        return try decode([AssetLibraryPlan.ExistingPlacement].self, bytes)
    }
    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try CanonicalJSON.data(for: value)
        try SecretScanner.rejectSecrets(in: data)
        try prepareDirectory(url.deletingLastPathComponent())
        guard try SecureLocalFile.publishPrivate(data, at: url.path, replacingExisting: false) else {
            throw OpsError(code: .configurationError, message: "Refusing to overwrite an existing sealed material artifact.")
        }
    }
    public static func prepareDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else {
            throw OpsError(code: .configurationError, message: "Material artifact output requires a real directory, not a symlink.")
        }
    }
    private static func read(_ url: URL) throws -> Data {
        do {
            guard let bytes = try SecureLocalFile.readBoundedRegularFileIfPresent(at: url.path,
                maximumBytes: 16 * 1_024 * 1_024, requiresPrivateOwnership: true, subject: "Asset Library artifact") else {
                throw OpsError(code: .configurationError, message: "Asset Library artifact is missing.")
            }
            try SecretScanner.rejectSecrets(in: bytes); return bytes
        } catch let error as OpsError { throw error }
        catch {
            throw OpsError(code: .configurationError, message: "Asset Library artifact must be bounded, private, regular and valid secret-free JSON.")
        }
    }
    private static func decode<T: Decodable>(_ type: T.Type, _ bytes: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: bytes) }
        catch { throw OpsError(code: .configurationError, message: "Asset Library artifact has missing or invalid typed fields.") }
    }
    static func object(_ bytes: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw OpsError(code: .configurationError, message: "Material artifact must be a JSON object.")
        }
        return object
    }
}

/// Unknown intent keys are errors, while the dynamic reference attributes
/// are retained verbatim and remain covered by the reference/plan digests.
enum AssetLibraryJSONShape {
    static func plan(_ value: [String: Any]) throws {
        try keys(value, ["draft", "planHash"])
        try draft(child(value, "draft"))
    }
    static func reference(_ value: [String: Any]) throws { try keys(value, ["id", "attributes"]) }
    static func draft(_ value: [String: Any]) throws {
        try keys(value, ["schemaVersion", "createdAt", "appID", "libraryID", "reference", "files", "targets", "assets", "deletions"])
        try reference(child(value, "reference"))
        for key in ["assets", "deletions"] where value[key] != nil {
            for asset in try objects(value, key) { try keys(asset, ["id", "mediaType", "fileName", "fileSize", "category", "specID"]) }
        }
        for file in try objects(value, "files") {
            try keys(file, ["id", "path", "fileName", "sha256", "fileSize", "mediaType", "category", "specID", "metadata", "selection"])
            try keys(child(file, "metadata"), ["width", "height", "mimeType", "alpha", "durationSeconds", "framesPerSecond", "hasAudio"])
            try keys(child(file, "selection"), ["feature", "placementType", "placementGroup", "displayClass", "platform"])
        }
        for target in try objects(value, "targets") {
            try keys(target, ["id", "localizationID", "locale", "feature", "placementType", "placementGroup", "displayClass", "platform", "baseline", "order", "remove", "witnesses", "orderingPolicy"])
            for member in try objects(target, "baseline") { try keys(member, ["id", "assetID", "mediaType", "placementType"]) }
            if target["remove"] != nil, !(target["remove"] is [String]) {
                throw OpsError(code: .configurationError, message: "remove must be an array of exact placement IDs.")
            }
            if target["witnesses"] != nil {
                for witness in try objects(target, "witnesses") {
                    try keys(witness, ["localizationID", "feature", "placementGroup", "placements"])
                    for member in try objects(witness, "placements") { try keys(member, ["id", "assetID", "mediaType", "placementType"]) }
                }
            }
            for member in try objects(target, "order") { try keys(member, ["fileID", "placementID", "assetID"]) }
        }
    }
    static func authorization(_ value: [String: Any]) throws {
        try keys(value, ["schemaVersion", "planHash", "runID", "entries"])
        for entry in try objects(value, "entries") {
            try keys(entry, ["authorizationID", "action", "confirmationText", "authorizedAt", "expiresAt", "scopeSHA256"])
        }
    }
    private static func keys(_ value: [String: Any], _ allowed: Set<String>) throws {
        let unknown = Set(value.keys).subtracting(allowed)
        guard unknown.isEmpty else {
            throw OpsError(code: .configurationError, message: "Unknown Asset Library intent keys: \(unknown.sorted().joined(separator: ", ")).")
        }
    }
    private static func child(_ value: [String: Any], _ key: String) throws -> [String: Any] {
        guard let child = value[key] as? [String: Any] else {
            throw OpsError(code: .configurationError, message: "\(key) must be an object.")
        }
        return child
    }
    private static func objects(_ value: [String: Any], _ key: String) throws -> [[String: Any]] {
        guard let values = value[key] as? [[String: Any]] else {
            throw OpsError(code: .configurationError, message: "\(key) must be an array of objects.")
        }
        return values
    }
}
