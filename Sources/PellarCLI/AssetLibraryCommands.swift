import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

public struct AssetLibraryCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "asset-library",
        abstract: "Read, prepare and execute independently authorized Asset Library material plans.",
        subcommands: [AssetLibraryShowCommand.self, AssetLibraryReferenceCommand.self,
            AssetLibraryImagesCommand.self, AssetLibraryVideosCommand.self, AssetLibraryAssetCommand.self, AssetLibraryPlacementsCommand.self,
            AssetLibraryTargetPlacementsCommand.self, AssetLibraryPrepareCommand.self,
            AssetLibraryPlanCommand.self, AssetLibraryRunCommand.self,
            AssetLibraryReviewPrepareCommand.self, AssetLibraryReviewStatusCommand.self])
    @OptionGroup public var global: GlobalOptions
    public init() {}
}
public struct AssetLibraryShowCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "show", abstract: "Read the exact app's Asset Library.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact app ID whose Asset Library is read.") public var appID: String
    public init() {}
    public func run() async throws {
        let item = try await ASCCommandSupport.makeClient(credentials: credentials).getAssetLibrary(appID: appID)
        ASCCommandSupport.emit(subcommand: "asset-library show", data: ["library": item.publicJSON], human: [item.id])
    }
}
public struct AssetLibraryReferenceCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "reference", abstract: "Read current dynamic display groups, specifications and limits.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("reference-id"), help: "Exact refData ID; cannot be combined with the reference filters.") public var referenceID: String?
    @Option(name: .customLong("feature"), help: "Discovery filter: placement feature, e.g. APP_STORE_VERSIONS.") public var feature: String?
    @Option(name: .customLong("placement-type"), help: "Discovery filter: placement type.") public var placementType: String?
    @Option(name: .customLong("placement-group"), help: "Discovery filter: dynamic display group.") public var placementGroup: String?
    @Option(name: .customLong("spec-id"), help: "Discovery filter: dynamic specification ID.") public var specID: String?
    @Option(name: .customLong("output"), help: "Optional private snapshot path; a single full unfiltered snapshot is automatically saved for preparation.") public var output: String?
    @Option(name: .customLong("app"), help: "Exact app ID; with --library-id, verified to own that library.") public var appID: String?
    @Option(name: .customLong("library-id"), help: "Exact Asset Library ID; resolved from --app when omitted.") public var libraryID: String?
    public init() {}
    public func run() async throws {
        guard referenceID == nil || [feature, placementType, placementGroup, specID].allSatisfy({ $0 == nil }) else {
            throw OpsError(code: .usageError, message: "--reference-id cannot be combined with reference filters.")
        }
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        // Reference data is not library-scoped, but a stated --app/--library-id pair is still verified.
        let library = appID == nil && libraryID == nil ? nil
            : try await AssetLibraryCLI.libraryID(app: appID, libraryID: libraryID, client: client)
        let items = try await client.assetLibraryReferenceData(
            referenceID: referenceID, feature: feature, placementType: placementType, placementGroup: placementGroup, specID: specID)
        let snapshots = items.compactMap(\.snapshot)
        guard snapshots.count == items.count, items.allSatisfy({ $0.type == "appAssetLibraryRefData" }) else {
            throw OpsError(code: .integrityError, message: "Reference data is missing its typed attributes.")
        }
        let complete = snapshots.count == 1 && [feature, placementType, placementGroup, specID].allSatisfy({ $0 == nil })
        if output != nil && !complete {
            throw OpsError(code: .usageError, message: "Save one full unfiltered snapshot for preparation; filters are discovery-only.")
        }
        let saved = try complete ? ManagedArtifacts.saveAuxiliary(snapshots[0], role: .reference, output: output) : nil
        var data: [String: JSONValue] = ["references": .array(try snapshots.map { .object(try CanonicalJSON.object(from: $0)) }),
            "specificationsSource": .string("live_asc_refData"),
            "nextAction": .object(["kind": "blocked", "reason": "Select the exact target, group and local media before preparation."])]
        if snapshots.count == 1 { data["reference"] = .object(try CanonicalJSON.object(from: snapshots[0])) }
        if let saved { data["artifacts"] = .object(["lane": "asset-library", "outputPath": .string(saved), "context": .array(ManagedArtifacts.credentialArguments(credentials).map(JSONValue.string))]) }
        if let library { data["libraryID"] = .string(library) }
        ASCCommandSupport.emit(subcommand: "asset-library reference", data: data, human: ["\(snapshots.count) reference snapshots."])
    }
}
public struct AssetLibraryImagesCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "images", abstract: "Read library images and processing/review states.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("library-id"), help: "Exact Asset Library ID; resolved from --app when omitted.") public var libraryID: String?
    @Option(name: .customLong("app"), help: "Exact app ID; with --library-id, verified to own that library.") public var appID: String?
    public init() {}
    public func run() async throws { try await AssetLibraryCLI.media("IMAGE", app: appID, libraryID: libraryID, credentials: credentials, paging: paging) }
}
public struct AssetLibraryVideosCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "videos", abstract: "Read library videos and processing/review states.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("library-id"), help: "Exact Asset Library ID; resolved from --app when omitted.") public var libraryID: String?
    @Option(name: .customLong("app"), help: "Exact app ID; with --library-id, verified to own that library.") public var appID: String?
    public init() {}
    public func run() async throws { try await AssetLibraryCLI.media("VIDEO", app: appID, libraryID: libraryID, credentials: credentials, paging: paging) }
}
public struct AssetLibraryAssetCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "asset", abstract: "Read one exact library asset, its library membership and all placements; never writes ASC.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact app ID; with --library-id, verified to own that library.") public var appID: String?
    @Option(name: .customLong("library-id"), help: "Exact Asset Library ID; resolved from --app when omitted.") public var libraryID: String?
    @Option(name: .customLong("asset-id"), help: "Exact library image or video ID.") public var assetID: String
    @Option(name: .customLong("media-type"), help: "IMAGE or VIDEO; the asset's media type.") public var mediaType: String
    @Option(name: .customLong("output"), help: "Optional private path for the automatically saved exact asset identity.")
    public var output: String?
    public init() {}
    public func run() async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let library = try await AssetLibraryCLI.libraryID(app: appID, libraryID: libraryID, client: client)
        let media = try await client.getAssetLibraryMedia(id: assetID, mediaType: mediaType)
        var cursor: String?, member = false
        repeat {
            let page = try await client.listAssetLibraryMedia(libraryID: library, mediaType: mediaType, limit: 200, cursor: cursor)
            member = member || page.items.contains { $0.id == assetID }
            cursor = page.pagination.hasMore ? page.pagination.nextCursor : nil
        } while cursor != nil && !member
        var placements: [ASCAssetLibraryResource] = []
        cursor = nil
        repeat {
            let page = try await client.listAssetLibraryPlacements(assetID: assetID, mediaType: mediaType, limit: 200, cursor: cursor)
            placements += page.items
            cursor = page.pagination.hasMore ? page.pagination.nextCursor : nil
        } while cursor != nil
        guard member, media.id == assetID, let fileName = media.attribute("fileName"),
              let fileSize = AssetLibraryReference.integer(media.attributes?["fileSize"]),
              let category = media.attribute("category"), let specID = media.attribute("specId") else {
            throw OpsError(code: .configurationError, message: "Asset \(assetID) is not a complete \(mediaType) of library \(library).")
        }
        let sealed = AssetLibraryPlan.LibraryAsset(id: assetID, mediaType: mediaType, fileName: fileName,
            fileSize: fileSize, category: category, specID: specID)
        var data: [String: JSONValue] = ["asset": try JSONValue.fromEncodable(sealed), "state": media.attributes?["state"] ?? .null,
            "libraryID": .string(library), "libraryMember": .bool(member), "placementCount": .int(placements.count),
            "placements": .array(placements.map(\.publicJSON))]
        let saved = try ManagedArtifacts.saveAuxiliary(sealed, role: .asset, output: output)
        data["artifacts"] = .object(["lane": "asset-library", "outputPath": .string(saved), "context": .array(ManagedArtifacts.credentialArguments(credentials).map(JSONValue.string))])
        data["nextAction"] = .object(["kind": "blocked", "reason": "Select the exact placement target or explicit unplaced-asset deletion scope before creating a plan."])
        ASCCommandSupport.emit(subcommand: "asset-library asset", data: data,
            human: ["\(assetID) \(media.attribute("state") ?? "-") placements=\(placements.count); no ASC write performed."])
    }
}
public struct AssetLibraryPlacementsCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "placements", abstract: "Read placements of one exact library image or video.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: .customLong("asset-id"), help: "Exact library image or video ID.") public var assetID: String
    @Option(name: .customLong("media-type"), help: "IMAGE or VIDEO; the asset's media type.") public var mediaType: String
    public init() {}
    public func run() async throws {
        let (items, pagination) = try await ASCCommandSupport.makeClient(credentials: credentials)
            .listAssetLibraryPlacements(assetID: assetID, mediaType: mediaType, limit: paging.limit, cursor: paging.cursor)
        ASCCommandSupport.emit(subcommand: "asset-library placements", data: ["items": .array(items.map(\.publicJSON)),
            "pagination": ASCCommandSupport.paginationJSON(pagination)], human: items.map(\.id))
    }
}
public struct AssetLibraryTargetPlacementsCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "target-placements", abstract: "Read a version, custom product page or treatment localization's ordered placements and prepare its baseline.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @OptionGroup public var paging: PagingOptions
    @Option(name: [.customLong("localization-id"), .customLong("parent-id")], help: "Exact version, custom product page or treatment localization ID, matching --feature.") public var localizationID: String
    @Option(name: .customLong("feature"), help: "APP_STORE_VERSIONS (default), CUSTOM_PRODUCT_PAGES, PRODUCT_PAGE_OPTIMIZATIONS or RETENTION_MESSAGING; selects the parent.")
    var featureOption: AssetLibraryFeatureOption = .appStoreVersions
    public var feature: String { featureOption.rawValue }
    @Option(name: .customLong("placement-group"), help: "Exact display group to read; a complete first-page group is automatically saved as a baseline.") public var placementGroup: String?
    @Option(name: .customLong("output"), help: "Privately save the ordered baseline for prepare --baseline; needs --placement-group and the complete group in one page.") public var output: String?
    public init() {}
    public func run() async throws {
        _ = try AssetLibraryParent.require(feature)
        let (items, pagination) = try await ASCCommandSupport.makeClient(credentials: credentials)
            .listAssetLibraryTargetPlacements(localizationID: localizationID, feature: feature, group: placementGroup, limit: paging.limit, cursor: paging.cursor)
        let baseline = try items.map { item -> AssetLibraryPlan.ExistingPlacement in
            guard let mediaType = item.attribute("mediaType"), ["IMAGE", "VIDEO"].contains(mediaType),
                  let assetID = item.relationshipID(mediaType == "IMAGE" ? "image" : "video"),
                  let placementType = item.attribute("placementType") else {
                throw OpsError(code: .integrityError, message: "Placement cannot supply its exact typed baseline identity.")
            }
            return .init(id: item.id, assetID: assetID, mediaType: mediaType, placementType: placementType)
        }
        let complete = placementGroup != nil && !pagination.hasMore && paging.cursor == nil
        if output != nil && !complete {
            throw OpsError(code: .usageError, message: "Saving a baseline requires the complete exact placement group, not a pagination suffix.")
        }
        var data: [String: JSONValue] = ["items": .array(items.map(\.publicJSON)),
            "baseline": try JSONValue.fromEncodable(baseline), "pagination": ASCCommandSupport.paginationJSON(pagination),
            "nextAction": .object(["kind": "blocked", "reason": "Select the media and intended placement changes before preparing material."])]
        if complete {
            let saved = try ManagedArtifacts.saveAuxiliary(baseline, role: .baseline, output: output)
            data["artifacts"] = .object(["lane": "asset-library", "outputPath": .string(saved), "context": .array(ManagedArtifacts.credentialArguments(credentials).map(JSONValue.string))])
        }
        ASCCommandSupport.emit(subcommand: "asset-library target-placements", data: data, human: items.map(\.id))
    }
}
public struct AssetLibraryPrepareCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(commandName: "prepare", abstract: "Decode and hash local media against an explicit full refData snapshot; never upload.")
    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions
    @Option(name: .customLong("app"), help: "Exact owning app ID for the returned plan-create continuation; supply with --library-id.") public var appID: String?
    @Option(name: .customLong("library-id"), help: "Exact library ID for the returned plan-create continuation; supply with --app.") public var libraryID: String?
    @Option(name: .customLong("reference"), help: "Saved full `asset-library reference --output` snapshot the media is checked against.") public var reference: String
    @Option(name: .customLong("feature"), help: "APP_STORE_VERSIONS (default), CUSTOM_PRODUCT_PAGES, PRODUCT_PAGE_OPTIMIZATIONS or RETENTION_MESSAGING; selects the target parent.") public var feature: String = "APP_STORE_VERSIONS"
    @Option(name: .customLong("placement-type"), help: "Placement type of the selected reference group.") public var placementType: String
    @Option(name: .customLong("placement-group"), help: "Dynamic display group in the reference snapshot.") public var placementGroup: String
    @Option(name: .customLong("display-class"), help: "Display class of the selected reference group.") public var displayClass: String
    @Option(name: .customLong("platform"), help: "Platform of the selected reference group.") public var platform: String
    @Option(name: .customLong("media-type"), help: "IMAGE or VIDEO media type of every --file.") public var mediaType: String = "IMAGE"
    @Option(name: .customLong("category"), help: "Asset Library category of every --file.") public var category: String = "APP_SCREENSHOTS_AND_PREVIEWS"
    @Option(name: .customLong("spec-id"), help: "Pin one dynamic spec, or omit to match each file uniquely against the selected group's reference specs.")
    public var specID: String?
    @Option(name: .customLong("file"), parsing: .singleValue, help: "Local media file to decode and hash; repeat per file. Never uploaded by this command.") public var paths: [String] = []
    @Option(name: .customLong("asset"), parsing: .singleValue, help: "Saved `asset-library asset --output` identity of an existing library asset to place; repeat per asset.")
    public var assetPaths: [String] = []
    @Option(name: .customLong("locale"), help: "Target localization's locale; with --localization-id, also prepares the placement target.") public var locale: String?
    @Option(name: [.customLong("localization-id"), .customLong("parent-id")], help: "Exact target localization ID; with --locale, also prepares the placement target.") public var localizationID: String?
    @Option(name: .customLong("baseline"), help: "Saved target-placements baseline of the target group; its placements stay in order unless removed.") public var baselinePath: String?
    @Option(name: .customLong("remove"), parsing: .singleValue, help: "Exact baseline placement ID to take off this page; repeat per ID. There is no wildcard.")
    public var removeIDs: [String] = []
    @Option(name: .customLong("witness-localization-id"), help: "Another localization (for example the live previous version) whose same group must stay unchanged.")
    public var witnessLocalizationID: String?
    @Option(name: .customLong("witness-feature"), help: "Witness localization's parent: APP_STORE_VERSIONS (default), CUSTOM_PRODUCT_PAGES, PRODUCT_PAGE_OPTIMIZATIONS or RETENTION_MESSAGING.") public var witnessFeature: String = AssetLibraryParent.appStoreVersionLocalization.feature
    @Option(name: .customLong("witness-baseline"), help: "Saved target-placements baseline of the witness localization's group.")
    public var witnessBaselinePath: String?
    @Option(name: .customLong("output"), help: "Optional private path; complete placement preparation is automatically saved for plan create.")
    public var output: String?
    public init() {}
    public func run() async throws {
        guard (appID == nil) == (libraryID == nil) else { throw OpsError(code: .usageError, message: "The plan continuation needs both --app and --library-id.") }
        let snapshot = try AssetLibraryFiles.readReference(URL(fileURLWithPath: reference))
        let selection = AssetLibraryPlan.Selection(feature: feature, placementType: placementType,
            placementGroup: placementGroup, displayClass: displayClass, platform: platform)
        let assets = try assetPaths.map { try AssetLibraryFiles.readLibraryAsset(URL(fileURLWithPath: $0)) }
        for asset in assets { try snapshot.validate(asset: asset, selection: selection) }
        let files = paths.isEmpty && !assets.isEmpty ? [] : try await AssetLibraryPreparation.prepare(reference: snapshot, selection: selection,
            mediaType: mediaType, category: category, specID: specID, paths: paths)
        var data: [String: JSONValue] = ["files": try JSONValue.fromEncodable(files),
            "referenceSHA256": .string(try CanonicalJSON.sha256(of: snapshot)),
            "localPropertiesVerified": .bool(true), "ascProcessingVerified": .bool(false),
            "reviewApproved": .bool(false), "storeVisibilityVerified": .bool(false),
            "nextAction": .object(["kind": "blocked", "reason": "Select a locale and exact target localization to prepare a placement plan."])]
        if let locale, let localizationID {
            let baseline = try baselinePath.map { try AssetLibraryFiles.readBaseline(URL(fileURLWithPath: $0)) } ?? []
            guard Set(removeIDs).count == removeIDs.count, removeIDs.allSatisfy({ id in baseline.contains { $0.id == id } }) else {
                throw OpsError(code: .usageError, message: "Every --remove must name a unique placement ID from --baseline.")
            }
            var witnesses: [AssetLibraryPlan.Witness] = []
            if let witnessLocalizationID, let witnessBaselinePath {
                _ = try AssetLibraryParent.require(witnessFeature)
                witnesses = [.init(localizationID: witnessLocalizationID, feature: witnessFeature, placementGroup: placementGroup,
                    placements: try AssetLibraryFiles.readBaseline(URL(fileURLWithPath: witnessBaselinePath)))]
            } else if witnessLocalizationID != nil || witnessBaselinePath != nil {
                throw OpsError(code: .usageError, message: "A witness needs both --witness-localization-id and --witness-baseline.")
            }
            guard removeIDs.isEmpty == witnesses.isEmpty else {
                throw OpsError(code: .usageError, message: "--remove requires a witness group, and a witness is only used with --remove.")
            }
            let removed = Set(removeIDs)
            var target = AssetLibraryPlan.Target(id: "\(localizationID)-\(placementGroup)", localizationID: localizationID,
                locale: locale, feature: feature, placementType: placementType, placementGroup: placementGroup,
                displayClass: displayClass, platform: platform, baseline: baseline,
                order: baseline.filter { !removed.contains($0.id) }.map { .init(placementID: $0.id) } + files.map { .init(fileID: $0.id) }
                    + assets.map { .init(assetID: $0.id) },
                remove: removeIDs, witnesses: witnesses)
            if try snapshot.hasIndependentCreativeSlots(target: target, files: files) {
                target = .init(id: target.id, localizationID: target.localizationID, locale: target.locale, feature: target.feature,
                    placementType: target.placementType, placementGroup: target.placementGroup, displayClass: target.displayClass,
                    platform: target.platform, baseline: target.baseline, order: target.order, remove: target.remove,
                    witnesses: target.witnesses, orderingPolicy: .independentSlots)
            }
            _ = try AssetLibraryParent.require(feature)
            try snapshot.validateCount(target: target, files: files, assets: assets)
            data["target"] = .object(try CanonicalJSON.object(from: target))
            if !assets.isEmpty { data["assets"] = try JSONValue.fromEncodable(assets) }
            let saved = try ManagedArtifacts.saveAuxiliary(AssetLibraryPrepared(files: files, target: target, assets: assets), role: .prepared, output: output)
            data["artifacts"] = .object(["lane": "asset-library", "outputPath": .string(saved), "context": .array(ManagedArtifacts.credentialArguments(credentials).map(JSONValue.string))])
            if let appID, let libraryID {
                data["nextAction"] = ManagedArtifacts.next(["pellar", "asset-library", "plan", "create", "--prepared", saved,
                    "--reference", reference, "--app", appID, "--library-id", libraryID] + ManagedArtifacts.credentialArguments(credentials))
            } else {
                data["nextAction"] = .object(["kind": "blocked", "reason": "Select the owning app and exact library before creating this prepared plan."])
            }
        } else if locale != nil || localizationID != nil || baselinePath != nil || !removeIDs.isEmpty || !assets.isEmpty
            || witnessLocalizationID != nil || witnessBaselinePath != nil || output != nil {
            throw OpsError(code: .usageError, message: "Placement preparation (and --remove, witnesses or --output) needs both --locale and --localization-id.")
        }
        ASCCommandSupport.emit(subcommand: "asset-library prepare", data: data, human: ["Prepared \(files.count) exact media files and \(assets.count) existing assets; no upload or review performed."])
    }
}

enum AssetLibraryCLI {
    static func media(_ type: String, app: String?, libraryID: String?, credentials: ASCCredentialOptions, paging: PagingOptions) async throws {
        let client = try ASCCommandSupport.makeClient(credentials: credentials)
        let library = try await Self.libraryID(app: app, libraryID: libraryID, client: client)
        let (items, pagination) = try await client
            .listAssetLibraryMedia(libraryID: library, mediaType: type, limit: paging.limit, cursor: paging.cursor)
        ASCCommandSupport.emit(subcommand: "asset-library \(type == "IMAGE" ? "images" : "videos")",
            data: ["items": .array(items.map(\.publicJSON)), "pagination": ASCCommandSupport.paginationJSON(pagination),
                "libraryID": .string(library)], human: items.map(\.id))
    }

    /// Either the ID alone, or both, in which case the app must own exactly that library.
    static func libraryID(app: String?, libraryID: String?, client: ASCClient) async throws -> String {
        switch (app, libraryID) {
        case (nil, nil):
            throw OpsError(code: .usageError, message: "Use --app, --library-id, or both.")
        case (nil, let library?):
            return library
        case (let app?, let library):
            let owned = try await client.getAssetLibrary(appID: app).id
            if let library, library != owned {
                throw OpsError(code: .configurationError,
                    message: "Asset Library \(library) is not the library of app \(app) (\(owned)).")
            }
            return owned
        }
    }
}
extension JSONValue {
    static func fromEncodable<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: CanonicalJSON.data(for: value))
    }
}
