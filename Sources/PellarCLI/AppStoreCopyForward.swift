import PellarASC
import PellarCore
import PellarExecution
import Foundation

/// Seals every copy field of every locale, because inheritance on version creation is
/// not established, and the screenshot and preview sets in storefront order.
struct AppStoreCopyForward {
    let sourceVersion: String
    let sourceVersionID: String
    let sourceState: String?
    let localizations: [ReleasePlan.AppStoreIntent.Localization]
    let manifest: [JSONValue]
    let sealed: ReleasePlan.AppStoreIntent.CopyForward

    static func read(client: ASCClient, appID: String, version: String, platform: String = "IOS") async throws -> Self {
        let versions = try await client.listAppStoreVersions(appID: appID, marketingVersion: version, platform: platform)
            .filter { $0.attributes?.versionString == version }
        guard versions.count == 1, let source = versions.first else {
            throw OpsError(code: .remoteStateError,
                message: "Expected exactly one \(platform) App Store version \(version) to copy forward, found \(versions.count).")
        }
        var localizations: [ReleasePlan.AppStoreIntent.Localization] = []
        var manifest: [JSONValue] = []
        var screenshotSets: [ReleasePlan.AppStoreIntent.CopyForward.AssetSet] = []
        var previewSets: [ReleasePlan.AppStoreIntent.CopyForward.AssetSet] = []
        func sealed(
            _ sets: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])], locale: String,
            type: (ASCAppStoreAssetSetResource) -> String?
        ) throws -> [ReleasePlan.AppStoreIntent.CopyForward.AssetSet] {
            try sets.map { group in
                guard let displayType = type(group.set), !displayType.isEmpty else {
                    throw OpsError(code: .remoteStateError,
                        message: "Version \(version) \(locale) has an asset set \(group.set.id) without a display type.")
                }
                return .init(locale: locale, displayType: displayType,
                    assets: group.assets.map { .init(id: $0.id, fileName: $0.attributes?.fileName) })
            }.sorted { ($0.locale, $0.displayType) < ($1.locale, $1.displayType) }
        }
        let sources = try await client.listAppStoreVersionLocalizations(versionID: source.id)
            .sorted { ($0.attributes?.locale ?? "") < ($1.attributes?.locale ?? "") }
        for localization in sources {
            guard let copy = localization.attributes, let locale = copy.locale, !locale.isEmpty else {
                throw OpsError(code: .remoteStateError, message: "Version \(version) has a localization without a locale.")
            }
            localizations.append(.init(locale: locale, whatsNew: copy.whatsNew, description: copy.description,
                keywords: copy.keywords, promotionalText: copy.promotionalText,
                supportURL: copy.supportUrl, marketingURL: copy.marketingUrl))
            var screenshots: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])] = []
            for set in try await client.listAppScreenshotSets(localizationID: localization.id) {
                screenshots.append((set, try await client.listAppScreenshots(setID: set.id)))
            }
            var previews: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])] = []
            for set in try await client.listAppPreviewSets(localizationID: localization.id) {
                previews.append((set, try await client.listAppPreviews(setID: set.id)))
            }
            manifest.append(StorefrontManifest.locale(localization, screenshots: screenshots, previews: previews))
            screenshotSets += try sealed(screenshots, locale: locale) { $0.attributes?.screenshotDisplayType }
            previewSets += try sealed(previews, locale: locale) { $0.attributes?.previewType }
        }
        guard !localizations.isEmpty else {
            throw OpsError(code: .remoteStateError, message: "Version \(version) has no localizations to copy forward.")
        }
        return .init(sourceVersion: version, sourceVersionID: source.id,
            sourceState: source.attributes?.appVersionState ?? source.attributes?.appStoreState,
            localizations: localizations, manifest: manifest,
            sealed: .init(sourceVersion: version, sourceVersionID: source.id,
                screenshotSets: screenshotSets, previewSets: previewSets))
    }

    func preview(stated: [ReleasePlan.AppStoreIntent.Localization]) -> JSONValue {
        let statedLocales = Set(stated.compactMap { $0.whatsNew == nil ? nil : $0.locale })
        return .object([
            "schemaVersion": .string(StorefrontManifest.schemaVersion),
            "sourceVersion": .string(sourceVersion),
            "sourceVersionID": .string(sourceVersionID),
            "sourceState": sourceState.map(JSONValue.string) ?? .null,
            "sealedIntoPlan": .array(["description", "keywords", "promotionalText", "supportURL", "marketingURL", "whatsNew",
                "copyForward.screenshotSets", "copyForward.previewSets"].map(JSONValue.string)),
            "whatsNewSource": .object(Dictionary(uniqueKeysWithValues: localizations.map {
                ($0.locale, JSONValue.string(statedLocales.contains($0.locale) ? "stated" : "copied_from_\(sourceVersion)"))
            })),
            "locales": .array(manifest),
        ])
    }
}
