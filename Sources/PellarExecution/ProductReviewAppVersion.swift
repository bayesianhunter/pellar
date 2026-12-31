import Foundation
import PellarASC
import PellarCore

extension ProductReviewWorkflow {
    public static func appVersionChoices(client: ASCClient, appID: String, platform: String) async throws -> [JSONValue] {
        let rows = try await client.productReviewAppVersions(appID: appID, platform: platform, includeBuild: true)
        guard Set(rows.map(\.id)).count == rows.count else { throw blocked("Duplicate app version identity.") }
        return try rows.map { row in
            guard row.type == "appStoreVersions", AssetLibraryPlan.validID(row.id), link(row, "app", type: "apps", id: appID),
                  row.attribute("platform") == platform else { throw blocked("App version ownership or platform is unproven.") }
            return row.publicJSON(extraKeys: ["appVersionState", "releaseType", "earliestReleaseDate"])
        }
    }

    static func verifyAppVersion(_ version: ASCAssetLibraryResource, appID: String, platform: String, target: ProductReviewAppVersion) throws {
        guard version.type == "appStoreVersions", version.id == target.versionID, version.attribute("platform") == platform,
              link(version, "app", type: "apps", id: appID), link(version, "build", type: "builds", id: target.buildID)
        else { throw blocked("The App Store version must already be bound to the exact app, platform and build.") }
    }

    static func appVersionFacts(client: ASCClient, appID: String, platform: String,
                                target: ProductReviewAppVersion, added: Bool, sealed: JSONValue?, readsListing: Bool) async throws -> JSONValue {
        let version = try await client.productReviewAppVersion(id: target.versionID)
        try verifyAppVersion(version, appID: appID, platform: platform, target: target)
        let expected = added ? "READY_FOR_REVIEW" : "PREPARE_FOR_SUBMISSION"
        let states = ["appVersionState", "appStoreState"].compactMap { version.attribute($0) }
        guard !states.isEmpty, states.allSatisfy({ $0 == expected }),
              let number = version.attribute("versionString"), !number.isEmpty, let policy = version.attribute("releaseType") else {
            throw blocked("Joint review requires a version in \(expected) with a known release policy.")
        }
        let build = try await client.productReviewBuild(id: target.buildID)
        guard build.type == "builds", build.id == target.buildID, link(build, "app", type: "apps", id: appID),
              let buildNumber = build.attribute("version"), !buildNumber.isEmpty,
              build.attribute("processingState") == "VALID", build.attribute("buildAudienceType") == "APP_STORE_ELIGIBLE",
              build.attributes?["expired"] == false else {
            throw blocked("Joint review requires a processed, unexpired App Store eligible build belonging to the app.")
        }
        let phasedRelease = try await jointPhasedRelease(client: client, versionID: target.versionID)
        guard phasedRelease == .null || phasedRelease["state"] == "INACTIVE" else {
            throw blocked("Joint review requires an unstarted phased release or verified absence of a phased release.")
        }
        var facts: [String: JSONValue] = ["appID": .string(appID), "platform": .string(platform), "id": .string(target.versionID),
            "versionString": .string(number), "buildID": .string(target.buildID), "buildNumber": .string(buildNumber),
            "releaseType": .string(policy), "earliestReleaseDate": version.attributes?["earliestReleaseDate"] ?? .null,
            "phasedRelease": phasedRelease]
        if let sealed, !readsListing {
            for key in ["locales", "listingSHA256", "promotionalTextSHA256"] { facts[key] = sealed[key] }
        } else {
            facts.merge(try await jointListing(client: client, versionID: target.versionID, sealed: sealed)) { _, new in new }
        }
        return .object(facts)
    }

    static func jointPhasedRelease(client: ASCClient, versionID: String) async throws -> JSONValue {
        let phase: ASCAppStoreVersionPhasedReleaseResource?
        do {
            phase = try await client.getAppStoreVersionPhasedRelease(versionID: versionID)
        } catch let error as OpsError where error.details?["httpStatus"] == 404 {
            guard case .array(let errors)? = error.details?["ascDiagnostics"], !errors.isEmpty,
                  errors.allSatisfy({ $0["status"] == "404" && $0["code"] == "NOT_FOUND" }) else { throw error }
            return .null
        }
        guard let phase else { return .null }
        guard let fields = phase.attributes, let state = fields.phasedReleaseState,
              ["INACTIVE", "ACTIVE", "PAUSED", "COMPLETE"].contains(state),
              (fields.currentDayNumber ?? 0) >= 0, (fields.totalPauseDuration ?? 0) >= 0 else {
            throw blocked("The phased release state is missing or contradictory.")
        }
        if state == "INACTIVE" {
            guard fields.startDate == nil, (fields.currentDayNumber ?? 0) == 0, (fields.totalPauseDuration ?? 0) == 0 else {
                throw blocked("An inactive phased release must be unstarted.")
            }
        }
        return ["id": .string(phase.id), "state": .string(state)]
    }

    static func submittedRolloutMatches(client: ASCClient, version: ASCAssetLibraryResource,
                                        complete: Bool, sealed: JSONValue?) async throws -> Bool {
        let current = try await jointPhasedRelease(client: client, versionID: version.id)
        if current == sealed { return true }
        // The same rollout can start while a lost submit response awaits reconciliation.
        guard complete, sealed?["state"] == "INACTIVE", current["id"] == sealed?["id"],
              current["state"] != nil, current["state"] != "INACTIVE" else { return false }
        let modern = version.attribute("appVersionState"), legacy = version.attribute("appStoreState")
        return (modern != nil || legacy != nil) && (modern == nil || modern == "READY_FOR_DISTRIBUTION")
            && (legacy == nil || legacy == "READY_FOR_SALE")
    }

    /// Promotional text has its own digest because owners can change it at any time without review.
    /// Plans sealed without that digest are still checked against their combined one.
    static func jointListing(client: ASCClient, versionID: String, sealed: JSONValue?) async throws -> [String: JSONValue] {
        let combined = sealed != nil && sealed?["promotionalTextSHA256"] == nil
        let copyKeys: Set<String> = ["description", "keywords", "marketingUrl", "supportUrl", "whatsNew"]
        let localizations = try await client.productReviewCollection(
            path: "/v1/appStoreVersions/\(try identifier(versionID))/appStoreVersionLocalizations", requirePageEvidence: true)
        let locales = localizations.compactMap { $0.attribute("locale") }
        guard !locales.isEmpty, !locales.contains(""), Set(locales).count == localizations.count,
              localizations.allSatisfy({ $0.type == "appStoreVersionLocalizations" && PhasedReleasePolicyContext.validResourceID($0.id) }) else {
            throw blocked("Joint review requires the exact version's storefront localizations.")
        }
        var listing: [JSONValue] = []
        for localization in localizations {
            let copy = localization.publicJSON(extraKeys: combined ? copyKeys.union(["promotionalText"]) : copyKeys)
            let screenshots = try await jointMedia(client: client, localizationID: localization.id, prefix: "appScreenshot")
            let previews = try await jointMedia(client: client, localizationID: localization.id, prefix: "appPreview")
            listing.append(["copy": copy, "screenshotSets": screenshots, "previewSets": previews])
        }
        var facts: [String: JSONValue] = ["locales": .array(locales.map(JSONValue.string)), "listingSHA256": .string(try CanonicalJSON.sha256(of: listing))]
        if !combined {
            facts["promotionalTextSHA256"] = .string(try CanonicalJSON.sha256(of: localizations.map { $0.attributes?["promotionalText"] ?? .null }))
        }
        return facts
    }

    private static func jointMedia(client: ASCClient, localizationID: String, prefix: String) async throws -> JSONValue {
        let setType = prefix + "Sets", assetType = prefix + "s"
        let sets = try await client.productReviewCollection(
            path: "/v1/appStoreVersionLocalizations/\(localizationID)/\(setType)", requirePageEvidence: true)
        var groups: [JSONValue] = []
        for set in sets {
            guard set.type == setType, PhasedReleasePolicyContext.validResourceID(set.id) else {
                throw blocked("The storefront media set has an invalid identity.")
            }
            let assets = try await client.productReviewCollection(
                path: "/v1/\(setType)/\(set.id)/\(assetType)", preserveOrder: true, requirePageEvidence: true)
            guard assets.allSatisfy({ $0.type == assetType && AssetLibraryPlan.validID($0.id) }) else {
                throw blocked("Storefront media identity or ordering is unproven.")
            }
            groups.append(["set": set.publicJSON(extraKeys: ["screenshotDisplayType", "previewType"]),
                           "assets": .array(assets.map { $0.publicJSON(extraKeys: ["sourceFileChecksum"]) })])
        }
        return .array(groups)
    }
}
