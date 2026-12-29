import Foundation
import PellarASC
import PellarCore

extension AdsAccount {
    package static func storefrontLanguage(_ locale: String, country: String) -> JSONValue {
        let choices = StorefrontLanguages.languages(country: country)?.map(\.locale)
        let supported = choices?.contains(locale)
        let message = supported == true
            ? "Listed for this storefront. Verify the intended first asset. Locale selection does not set ad language targeting."
            : "Storefront language compatibility is unverified. Choose a supported approved localization before enabling."
        return ["locale": .string(locale), "country": .string(country),
                "supported": supported.map(JSONValue.bool) ?? .null,
                "supportedLocales": choices.map { .array($0.map(JSONValue.string)) } ?? .null,
                "notice": .string(message)]
    }

    package func pageInventory(_ binding: AdsPage, asc: ASCClient) async throws -> AdsFields {
        var data = header
        data.merge(try await eligibility()) { _, new in new }
        data["customPage"] = try await verifyPage(binding, asc: asc, app: data)
        data["deepLinkNotice"] = .string(Self.deepLinkNotice(data["customPage"]?[ads: "deepLink"]))
        data["storefrontLanguage"] = Self.storefrontLanguage(binding.page.locale, country: scope.market.country)
        data["asc"] = try CanonicalJSON.value(from: CanonicalJSON.data(for: binding))
        let id = try binding.page.publicID(app: scope.market.appID)
        let rows = try await list(.creatives, filters: [Self.filter("creativeType", "CUSTOM_PRODUCT_PAGE")])
        data["matchingCreatives"] = .array(rows.filter { customID($0) == id })
        data["observedAt"] = .string(ISO8601DateFormatter().string(from: api.http.now()))
        data["deliveryVerified"] = false
        return data
    }

    /// The ASC sharing URL supplies the public UUID. Never identify an Ads
    /// destination by a matching label or by a localization/version ID.
    func verifyPage(_ binding: AdsPage, asc: ASCClient?, app: AdsFields) async throws -> JSONValue {
        let page = binding.page
        let id = try page.publicID(app: scope.market.appID)
        let changed = Self.blocked("The approved ASC version, locale, page visibility, URL or storefront changed.")
        guard let asc, page.visible, app["available"] == true, let adam = Int(scope.market.appID) else { throw changed }
        let approved = try await asc.approvedDestination(app: scope.market.appID, page: page.id, locale: page.locale)
        guard approved.page == page else { throw changed }
        let detail = try await api.platform("product-pages/" + id, account: scope.account, method: "GET")[ads: "result"]
        guard detail[ads: "id"].adsString?.lowercased() == id, detail[ads: "adamId"] == .int(adam),
              detail[ads: "state"] == "VISIBLE", detail[ads: "name"] == .string(page.name) else {
            throw Self.blocked("Apple Ads cannot confirm this app's visible product page by UUID.")
        }
        let rows = try await pages("product-pages/locale-details", body: ["filters": [Self.filter("productPageId", .string(id))]])
        let matches = rows.filter { $0[ads: "languageCode"] == .string(page.locale) }
        guard rows.allSatisfy({ $0[ads: "productPageId"].adsString?.lowercased() == id && $0[ads: "adamId"] == .int(adam) }),
              matches.count == 1, let locale = matches.first,
              (locale[ads: "promotionalText"] == .null || locale[ads: "promotionalText"].adsString != nil),
              (locale[ads: "promotionalText"].adsString ?? "") == (page.promotionalText ?? ""),
              let devices = locale[ads: "deviceClasses"].adsArray, let assets = locale[ads: "assetsByDevice"].adsObject else {
            throw Self.blocked("Missing or inconsistent Apple Ads localized assets or promotional text.")
        }
        var ordered: AdsFields = [:]
        for (key, group) in assets {
            guard let values = group[ads: "assets"].adsArray else { throw Self.blocked("Incomplete device assets.") }
            let ids = values.compactMap { $0[ads: "assetId"].adsString }
            guard ids.count == values.count, ids.allSatisfy(AssetLibraryPlan.validID) else { throw Self.blocked("Missing asset ID.") }
            if !ids.isEmpty { ordered[key] = .array(ids.map(JSONValue.string)) }
        }
        let eligible = try Self.eligibleDevices(app)
        guard eligible.allSatisfy({ device in
            guard devices.contains(.string(device)) else { return false }
            return ordered.keys.contains { key in
                // DeviceAssetGroup also names the tablet model without an underscore.
                let model = key.lowercased()
                return (device == "IPAD" && model == "ipadpro") || model.hasPrefix(device.lowercased() + "_")
            }
        }) else {
            throw Self.blocked("Require localized assets for each eligible phone or tablet class in this storefront.")
        }
        return ["productPageId": .string(id), "languageCode": .string(page.locale), "state": detail[ads: "state"],
                "assetsByDevice": .object(ordered), "modificationTime": detail[ads: "modificationTime"],
                "deepLink": Self.deepLinks(asc: approved.deepLink, ads: detail.adsObject?["deepLink"], page: id, app: scope.market.appID),
                "deviceClasses": .array(devices.sorted { ($0.adsString ?? "") < ($1.adsString ?? "") })]
    }

    /// The in-app destination each service reports for one page. ASC returns null and Ads an empty string when
    /// none is configured. A field that was not returned proves neither. Apple's Ads example carries the page's
    /// own sharing URL, which names no destination inside the app. The result is sealed and compared exactly,
    /// so it holds facts only. Wording belongs in `deepLinkNotice`.
    static func deepLinks(asc: JSONValue?, ads: JSONValue?, page: String, app: String) -> JSONValue {
        func side(_ value: JSONValue?) -> (state: String, url: String?) {
            guard let url = value?.adsString else { return ("not_returned", nil) }
            if url.isEmpty { return ("none", nil) }
            return ((try? CPPPage.publicID(url, app: app)) == page ? "product_page" : "configured", url)
        }
        let approved = side(asc == .null ? "" : asc), delivered = side(ads)
        let comparison: String
        switch (approved.state, delivered.state) {
        case ("not_returned", _), (_, "not_returned"), ("configured", "product_page"), ("product_page", "configured"):
            comparison = "unverified"
        case ("configured", "configured") where approved.url != delivered.url, ("configured", "none"), ("none", "configured"):
            comparison = "conflict"
        default: comparison = "match"
        }
        func json(_ side: (state: String, url: String?)) -> JSONValue {
            ["state": .string(side.state), "url": side.url.map(JSONValue.string) ?? .null]
        }
        return ["appStoreConnect": json(approved), "appleAds": json(delivered), "comparison": .string(comparison)]
    }

    package static func deepLinkNotice(_ links: JSONValue?) -> String {
        switch links?[ads: "comparison"] {
        case "match": links?[ads: "appStoreConnect"][ads: "state"] == "configured"
            ? "Both services report the same in-app destination." : "Neither service reports an in-app destination."
        case "conflict": "App Store Connect and Apple Ads report different in-app destinations. Activation stays blocked until they agree."
        default: "App Store Connect and Apple Ads do not both report an in-app destination. Test where the ad opens on a device with the app installed."
        }
    }

    private static func eligibleDevices(_ app: AdsFields) throws -> Set<String> {
        let rows = app["eligibility"]?.adsArray ?? []
        let eligible = rows.filter { $0[ads: "state"] == "ELIGIBLE" }
        let devices = Set(eligible.compactMap { $0[ads: "deviceClass"].adsString })
        guard !devices.isEmpty, devices.isSubset(of: ["IPHONE", "IPAD"]),
              eligible.allSatisfy({ $0[ads: "deviceClass"].adsString != nil }),
              !rows.contains(where: { $0[ads: "state"] != "ELIGIBLE" && devices.contains($0[ads: "deviceClass"].adsString ?? "") })
        else { throw blocked("Cannot verify the eligible device classes for this app and market.") }
        return devices
    }

    /// verifyPage has already checked the locale and ordered assets for every eligible class.
    /// Only groups using this custom destination inherit its device restrictions.
    static func verifyDeviceTargets(_ groupIDs: Set<Int>, context: AdsFields) throws {
        let eligible = try eligibleDevices(context)
        let groups = context["adgroups"]?.adsArray ?? []
        for id in groupIDs.sorted() {
            let invalid = OpsError(code: .remoteStateError,
                message: "Check the ad group's device targeting against the app's eligibility and localized page assets.",
                details: ["issue": "device_target_mismatch", "adGroupID": .int(id),
                          "eligibleDevices": .array(eligible.sorted().map(JSONValue.string))])
            guard let group = groups.first(where: { $0[ads: "id"].adsInt == id }) else { throw invalid }
            let targeting = group[ads: "targeting"]
            guard targeting == .null || targeting.adsObject != nil else { throw invalid }
            let devices = targeting[ads: "deviceClass"]
            if devices == .null { continue }
            guard let include = devices[ads: "include"].adsArray, !include.isEmpty,
                  [.null, []].contains(devices[ads: "exclude"]),
                  include.allSatisfy({ eligible.contains($0.adsString ?? "") }) else { throw invalid }
        }
    }
}
