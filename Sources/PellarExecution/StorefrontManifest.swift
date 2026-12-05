import PellarASC
import PellarCore
import Foundation

/// Evidence, not a binding: grants bind the readiness snapshot and storefront
/// hashes. A count and hash alone would hide a missing screenshot set until after the seal.
public enum StorefrontManifest {
    public static let schemaVersion = PellarSchemaVersion.v1

    public static func locale(
        _ localization: ASCAppStoreVersionLocalizationResource,
        screenshots: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])],
        previews: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])]
    ) -> JSONValue {
        let copy = localization.attributes
        func text(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        func groups(
            _ sets: [(set: ASCAppStoreAssetSetResource, assets: [ASCAppStoreAssetResource])],
            type: (ASCAppStoreAssetSetResource) -> String?
        ) -> JSONValue {
            .array(sets.sorted { (type($0.set) ?? "", $0.set.id) < (type($1.set) ?? "", $1.set.id) }.map { group in
                .object([
                    "displayType": text(type(group.set)),
                    "setID": .string(group.set.id),
                    "count": .int(group.assets.count),
                    // Apple's listing order is the storefront order.
                    "assets": .array(group.assets.enumerated().map { index, asset in
                        .object([
                            "position": .int(index + 1),
                            "id": .string(asset.id),
                            "fileName": text(asset.attributes?.fileName),
                        ])
                    }),
                ])
            })
        }
        return .object([
            "locale": text(copy?.locale),
            "localizationID": .string(localization.id),
            "copy": .object([
                "description": text(copy?.description),
                "keywords": text(copy?.keywords),
                "promotionalText": text(copy?.promotionalText),
                "supportUrl": text(copy?.supportUrl),
                "marketingUrl": text(copy?.marketingUrl),
                "whatsNew": text(copy?.whatsNew),
            ]),
            "screenshotSets": groups(screenshots) { $0.attributes?.screenshotDisplayType },
            "previewSets": groups(previews) { $0.attributes?.previewType },
        ])
    }
}
