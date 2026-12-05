import Foundation

/// Exact dynamic refData snapshot from Apple's library API, including fields
/// we do not interpret. Its hash changes when Apple changes a specification.
public struct AssetLibraryReference: Codable, Equatable, Sendable {
    public let id: String
    public let attributes: [String: JSONValue]
    public init(id: String, attributes: [String: JSONValue]) { self.id = id; self.attributes = attributes }

    public func hasIndependentCreativeSlots(target: AssetLibraryPlan.Target, files: [AssetLibraryPlan.File]) throws -> Bool {
        _ = try group(target.selection)
        let removed = Set(target.remove ?? [])
        var types = target.baseline.filter { !removed.contains($0.id) }.map(\.placementType)
        for member in target.order {
            if let fileID = member.fileID {
                guard let file = files.first(where: { $0.id == fileID }) else { return false }
                types.append(file.selection.placementType)
            } else if member.assetID != nil { types.append(target.placementType) }
        }
        guard !types.isEmpty, Set(types).count == types.count,
              (Set(types).isSubset(of: ["PRODUCT_PAGE_HEADER_ASSET", "APP_STORE_SEARCH_RESULTS_ASSET"])
                || (target.feature == "RETENTION_MESSAGING" && types == ["RETENTION_MESSAGE_ASSET"])) else { return false }
        let feature = try unique(objects("features"), key: "featureId", value: target.feature)
        for type in types {
            let policy = try unique(Self.objects(feature["placementPolicies"]), key: "placementType", value: type)
            let limits = Self.objects(policy["groupLimits"]).filter { Self.strings($0["groupIds"]).contains(target.placementGroup) }
            guard !limits.isEmpty, limits.allSatisfy({ Self.integer($0["maxCount"]) == 1 }) else { return false }
        }
        return true
    }
    public func validateCount(target: AssetLibraryPlan.Target, files: [AssetLibraryPlan.File],
        assets: [AssetLibraryPlan.LibraryAsset] = []) throws {
        _ = try group(target.selection)
        let feature = try unique(objects("features"), key: "featureId", value: target.feature)
        var counts: [String: Int] = [:]
        // Limits apply to the page after the explicitly listed removals.
        let removed = Set(target.remove ?? [])
        for baseline in target.baseline where !removed.contains(baseline.id) { counts[baseline.placementType, default: 0] += 1 }
        for member in target.order {
            if let fileID = member.fileID, let file = files.first(where: { $0.id == fileID }) {
                counts[file.selection.placementType, default: 0] += 1
            }
            if let assetID = member.assetID, assets.contains(where: { $0.id == assetID }) {
                counts[target.placementType, default: 0] += 1
            }
        }
        for (type, count) in counts {
            let policy = try unique(Self.objects(feature["placementPolicies"]), key: "placementType", value: type)
            let limits = Self.objects(policy["groupLimits"]).filter { Self.strings($0["groupIds"]).contains(target.placementGroup) }
            guard !limits.isEmpty, limits.allSatisfy({
                guard let maximum = Self.integer($0["maxCount"]), maximum > 0 else { return false }
                return count <= maximum
            }) else { throw AssetLibraryPlan.invalid("Selected group's per-type count exceeds or lacks a dynamic feature limit.") }
        }
    }
    public func validate(file: AssetLibraryPlan.File, selection: AssetLibraryPlan.Selection) throws {
        _ = try group(selection)
        let feature = try unique(objects("features"), key: "featureId", value: selection.feature)
        let policy = try unique(Self.objects(feature["placementPolicies"]), key: "placementType", value: selection.placementType)
        guard Self.objects(policy["groupLimits"]).contains(where: {
            Self.strings($0["groupIds"]).contains(selection.placementGroup)
                && (Self.integer($0["maxCount"]) ?? 0) > 0
        }) else { throw AssetLibraryPlan.invalid("The feature does not authorize this dynamic placement type/group.") }
        let type = try unique(objects("placementTypes"), key: "placementTypeId", value: selection.placementType)
        let mapping = try unique(Self.objects(type["specMappings"]), key: "placementGroupId", value: selection.placementGroup)
        guard Self.strings(type["acceptsAssetCategories"]).contains(file.category),
              Self.strings(mapping["specs"]).contains(file.specID) else {
            throw AssetLibraryPlan.invalid("Media category/spec is not accepted by this dynamic placement group.")
        }
        let spec = try unique(objects(file.mediaType == "IMAGE" ? "imageSpecs" : "videoSpecs"), key: "specId", value: file.specID)
        let meta = file.metadata
        guard Self.strings(spec["compatiblePlacementTypes"]).contains(selection.placementType),
              Self.strings(spec["fileExtensions"]).map({ $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
                .contains(URL(fileURLWithPath: file.path).pathExtension.lowercased()),
              Self.strings(spec["mimeTypes"]).contains(meta.mimeType),
              let maximumBytes = Self.integer(spec["maxFileSize"]), file.fileSize <= maximumBytes,
              case .object(let dimensions)? = spec["dimensions"],
              let minWidth = Self.integer(dimensions["minWidth"]), let maxWidth = Self.integer(dimensions["maxWidth"]),
              let minHeight = Self.integer(dimensions["minHeight"]), let maxHeight = Self.integer(dimensions["maxHeight"]),
              minWidth > 0, minHeight > 0, maxWidth >= minWidth, maxHeight >= minHeight,
              (minWidth...maxWidth).contains(meta.width), (minHeight...maxHeight).contains(meta.height)
        else { throw AssetLibraryPlan.invalid("Media dimensions, format or size do not satisfy the selected dynamic spec.") }
        // Pixel bounds are the only shape condition. Apple's `aspectRatio` is
        // a rounded display label (1320x2868 is "6:13", 422x514 is "3:4") and
        // is deliberately not interpreted.
        if file.mediaType == "IMAGE" {
            guard case .bool(let alphaAllowed)? = spec["alphaAllowed"], let alpha = meta.alpha,
                  alphaAllowed || !alpha else { throw AssetLibraryPlan.invalid("Image alpha is unknown or forbidden by the selected spec.") }
        } else {
            guard let duration = meta.durationSeconds, duration.isFinite, duration > 0,
                  let fps = meta.framesPerSecond, fps.isFinite, fps > 0,
                  let hasAudio = meta.hasAudio, case .bool(let audioRequired)? = spec["audioRequired"],
                  !audioRequired || hasAudio,
                  Self.objects(spec["frameRates"]).contains(where: {
                      guard let minimum = Self.integer($0["minFps"]), let maximum = Self.integer($0["maxFps"]) else { return false }
                      return Double(minimum) <= fps && fps <= Double(maximum)
                  }), case .object(let bounds)? = spec["duration"],
                  let minimum = Self.string(bounds["min"]).flatMap(Self.duration),
                  let maximum = Self.string(bounds["max"]).flatMap(Self.duration),
                  minimum <= duration, duration <= maximum else {
                throw AssetLibraryPlan.invalid("Video duration, frame rate or audio does not satisfy the dynamic spec.")
            }
        }
    }
    /// An existing asset can join a group only if the group's display class
    /// and platform match the target, the placement type accepts its
    /// category, and its sealed spec is one the group maps.
    public func validate(asset: AssetLibraryPlan.LibraryAsset, selection: AssetLibraryPlan.Selection) throws {
        _ = try group(selection)
        let feature = try unique(objects("features"), key: "featureId", value: selection.feature)
        let policy = try unique(Self.objects(feature["placementPolicies"]), key: "placementType", value: selection.placementType)
        guard Self.objects(policy["groupLimits"]).contains(where: {
            Self.strings($0["groupIds"]).contains(selection.placementGroup) && (Self.integer($0["maxCount"]) ?? 0) > 0
        }) else { throw AssetLibraryPlan.invalid("The feature does not authorize this dynamic placement type/group.") }
        let type = try unique(objects("placementTypes"), key: "placementTypeId", value: selection.placementType)
        let mapping = try unique(Self.objects(type["specMappings"]), key: "placementGroupId", value: selection.placementGroup)
        let spec = try unique(objects(asset.mediaType == "IMAGE" ? "imageSpecs" : "videoSpecs"), key: "specId", value: asset.specID)
        guard Self.strings(type["acceptsAssetCategories"]).contains(asset.category),
              Self.strings(mapping["specs"]).contains(asset.specID),
              Self.strings(spec["compatiblePlacementTypes"]).contains(selection.placementType) else {
            throw AssetLibraryPlan.invalid("Existing asset \(asset.id) has a spec or category this display class group does not accept.")
        }
    }
    private func group(_ target: AssetLibraryPlan.Selection) throws -> [String: JSONValue] {
        guard AssetLibraryPlan.validID(id) else { throw AssetLibraryPlan.invalid("Missing reference data identity.") }
        let group = try unique(objects("placementProfileGroups"), key: "placementProfileGroupId", value: target.placementGroup)
        guard Self.string(group["displayClassId"]) == target.displayClass,
              Self.string(group["platform"]) == target.platform else {
            throw AssetLibraryPlan.invalid("Display class/platform must exactly match the selected dynamic group.")
        }
        _ = try unique(objects("displayClasses"), key: "displayClassId", value: target.displayClass)
        return group
    }
    private func objects(_ key: String) -> [[String: JSONValue]] { Self.objects(attributes[key]) }
    private func unique(_ values: [[String: JSONValue]], key: String, value: String) throws -> [String: JSONValue] {
        let matched = values.filter { Self.string($0[key]) == value }
        guard matched.count == 1 else { throw AssetLibraryPlan.invalid("Dynamic reference \(key)=\(value) is missing or ambiguous.") }
        return matched[0]
    }
    public static func objects(_ value: JSONValue?) -> [[String: JSONValue]] {
        guard case .array(let values)? = value else { return [] }
        return values.compactMap { if case .object(let object) = $0 { return object }; return nil }
    }
    public static func strings(_ value: JSONValue?) -> [String] {
        guard case .array(let values)? = value else { return [] }
        return values.compactMap { string($0) }
    }
    public static func string(_ value: JSONValue?) -> String? { if case .string(let text)? = value { return text }; return nil }
    public static func integer(_ value: JSONValue?) -> Int? { if case .int(let value)? = value { return value }; return nil }
    /// ISO 8601 day/time duration. Calendar years/months cannot describe an
    /// absolute video duration and are deliberately rejected.
    public static func duration(_ value: String) -> Double? {
        let expression = try! NSRegularExpression(pattern: #"^P(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$"#)
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = expression.firstMatch(in: value, range: range), value != "P", value != "PT" else { return nil }
        let factors = [86400.0, 3600, 60, 1]
        var total = 0.0
        for index in 1...4 {
            if let range = Range(match.range(at: index), in: value), let amount = Double(value[range]) { total += amount * factors[index - 1] }
        }
        return total.isFinite ? total : nil
    }
}
