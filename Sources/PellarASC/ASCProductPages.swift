import PellarCore
import Foundation

/// Custom product pages and v2 product page optimization experiments. The
/// deprecated v1 experiment resource is not used: treatments link to the v2
/// experiment through `appStoreVersionExperimentV2`.
extension ASCClient {
    /// Non-secret store-page attributes exposed by read commands.
    public static let productPagePublicKeys: Set<String> = ["name", "url", "visible", "deepLink", "version",
        "promotionalText", "trafficProportion", "reviewRequired", "startDate", "endDate", "appIconName",
        "promotedDate", "screenshotDisplayType", "previewType", "submittedDate"]

    // MARK: Custom product page reads

    public func listCustomProductPages(appID: String, limit: Int, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v1/apps/\(try Self.assetIdentifier(appID))/appCustomProductPages",
            baseQuery: ["include": "app"], limit: limit, cursor: cursor)
    }
    public func listCustomProductPageVersions(pageID: String, limit: Int = 200, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v1/appCustomProductPages/\(try Self.assetIdentifier(pageID))/appCustomProductPageVersions",
            baseQuery: ["include": "appCustomProductPage"], limit: limit, cursor: cursor)
    }
    public func listCustomProductPageLocalizations(versionID: String, limit: Int = 200, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v1/appCustomProductPageVersions/\(try Self.assetIdentifier(versionID))/appCustomProductPageLocalizations",
            baseQuery: ["include": "appCustomProductPageVersion"], limit: limit, cursor: cursor)
    }
    /// Legacy screenshot sets still attached to a page localization. New
    /// material goes through Asset Library placements, never these sets.
    public func listCustomProductPageScreenshotSets(localizationID: String) async throws -> [ASCAssetLibraryResource] {
        try await fetchPages(path: "/v1/appCustomProductPageLocalizations/\(try Self.assetIdentifier(localizationID))/appScreenshotSets",
            baseQuery: [:], limit: 200, cursor: nil).items
    }

    // MARK: Experiment (v2) reads

    public func listExperiments(appID: String, state: String? = nil, limit: Int, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        var query = ["include": "app"]
        if let state { query["filter[state]"] = try Self.assetIdentifier(state) }
        return try await fetchPages(path: "/v1/apps/\(try Self.assetIdentifier(appID))/appStoreVersionExperimentsV2",
            baseQuery: query, limit: limit, cursor: cursor)
    }
    public func listExperimentTreatments(experimentID: String, limit: Int = 200, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v2/appStoreVersionExperiments/\(try Self.assetIdentifier(experimentID))/appStoreVersionExperimentTreatments",
            baseQuery: ["include": "appStoreVersionExperimentV2"], limit: limit, cursor: cursor)
    }
    public func listExperimentTreatmentLocalizations(treatmentID: String, limit: Int = 200, cursor: String? = nil) async throws
        -> (items: [ASCAssetLibraryResource], pagination: ASCPagination) {
        try await fetchPages(path: "/v1/appStoreVersionExperimentTreatments/\(try Self.assetIdentifier(treatmentID))/appStoreVersionExperimentTreatmentLocalizations",
            baseQuery: ["include": "appStoreVersionExperimentTreatment"], limit: limit, cursor: cursor)
    }
    public func listExperimentTreatmentScreenshotSets(localizationID: String) async throws -> [ASCAssetLibraryResource] {
        try await fetchPages(path: "/v1/appStoreVersionExperimentTreatmentLocalizations/\(try Self.assetIdentifier(localizationID))/appScreenshotSets",
            baseQuery: [:], limit: 200, cursor: nil).items
    }

    // MARK: Review submission reads used by the store-page submit steps

    public func getReviewSubmission(id: String, includeApp: Bool = false) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/reviewSubmissions/\(try Self.assetIdentifier(id))", query: includeApp ? ["include": "app"] : [:])
    }
    /// The complete item set; callers compare it exactly, so a partial page fails closed.
    public func listReviewSubmissionStorePageItems(submissionID: String, includeAssets: Bool = false, includeRetention: Bool = false) async throws -> [ASCAssetLibraryResource] {
        try await fetchAll(
            path: "/v1/reviewSubmissions/\(try Self.assetIdentifier(submissionID))/items",
            query: ["include": "appStoreVersion,appCustomProductPageVersion,appStoreVersionExperimentV2" + (includeAssets ? ",appAssetLibraryImage,appAssetLibraryVideo" : "") + (includeRetention ? ",retentionMessageVersion" : "")],
            incomplete: OpsError(code: .remoteStateError, message: "Review submission item list is incomplete; refusing to decide its contents."))
    }

    // MARK: Store-page writes (only reachable through a sealed product-pages plan)

    /// One POST creating the page, its first version and every planned
    /// localization through the documented `included` inline creates. The
    /// page ID is the single correlation; children are read back from it.
    public func createCustomProductPage(appID: String, name: String, deepLink: String?,
        localizations: [(locale: String, promotionalText: String?)]) async throws -> ASCAssetLibraryResource {
        guard !localizations.isEmpty else { throw OpsError(code: .usageError, message: "A custom product page needs at least one localization.") }
        let versionRef = "${pellar-version}"
        let localizationRefs = localizations.indices.map { "${pellar-localization-\($0 + 1)}" }
        var versionAttributes: [String: Any] = [:]
        if let deepLink { versionAttributes["deepLink"] = deepLink }
        var included: [[String: Any]] = [[
            "type": "appCustomProductPageVersions", "id": versionRef, "attributes": versionAttributes,
            "relationships": ["appCustomProductPageLocalizations": ["data": localizationRefs.map {
                ["type": "appCustomProductPageLocalizations", "id": $0] }]],
        ]]
        for (index, localization) in localizations.enumerated() {
            var attributes: [String: Any] = ["locale": try Self.assetIdentifier(localization.locale)]
            if let text = localization.promotionalText { attributes["promotionalText"] = text }
            included.append(["type": "appCustomProductPageLocalizations", "id": localizationRefs[index], "attributes": attributes])
        }
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/appCustomProductPages", body: Self.jsonBody([
            "data": ["type": "appCustomProductPages", "attributes": ["name": name], "relationships": [
                "app": ["data": ["type": "apps", "id": try Self.assetIdentifier(appID)]],
                "appCustomProductPageVersions": ["data": [["type": "appCustomProductPageVersions", "id": versionRef]]]]],
            "included": included,
        ])))
    }
    public func createCustomProductPageVersion(pageID: String, deepLink: String?) async throws -> ASCAssetLibraryResource {
        var data: [String: Any] = ["type": "appCustomProductPageVersions", "relationships": [
            "appCustomProductPage": ["data": ["type": "appCustomProductPages", "id": try Self.assetIdentifier(pageID)]]]]
        if let deepLink { data["attributes"] = ["deepLink": deepLink] }
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/appCustomProductPageVersions",
            body: Self.jsonBody(["data": data])))
    }
    public func createCustomProductPageLocalization(versionID: String, locale: String, promotionalText: String?) async throws -> ASCAssetLibraryResource {
        var attributes: [String: Any] = ["locale": try Self.assetIdentifier(locale)]
        if let promotionalText { attributes["promotionalText"] = promotionalText }
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/appCustomProductPageLocalizations", body: Self.jsonBody([
            "data": ["type": "appCustomProductPageLocalizations", "attributes": attributes, "relationships": [
                "appCustomProductPageVersion": ["data": ["type": "appCustomProductPageVersions", "id": try Self.assetIdentifier(versionID)]]]],
        ])))
    }
    public func updateCustomProductPageLocalization(id: String, promotionalText: String) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "PATCH", path: "/v1/appCustomProductPageLocalizations/\(try Self.assetIdentifier(id))",
            body: Self.jsonBody(["data": ["type": "appCustomProductPageLocalizations", "id": id,
                "attributes": ["promotionalText": promotionalText]]])))
    }
    public func createExperiment(appID: String, name: String, platform: String, trafficProportion: Int) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "POST", path: "/v2/appStoreVersionExperiments", body: Self.jsonBody([
            "data": ["type": "appStoreVersionExperiments",
                "attributes": ["name": name, "platform": try Self.assetIdentifier(platform), "trafficProportion": trafficProportion],
                "relationships": ["app": ["data": ["type": "apps", "id": try Self.assetIdentifier(appID)]]]],
        ])))
    }
    /// `started` is the only lifecycle attribute in
    /// `AppStoreVersionExperimentV2UpdateRequest`. `true` starts; whether
    /// `false` stops an experiment has not been observed.
    public func setExperimentStarted(id: String, started: Bool) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "PATCH", path: "/v2/appStoreVersionExperiments/\(try Self.assetIdentifier(id))",
            body: Self.jsonBody(["data": ["type": "appStoreVersionExperiments", "id": id, "attributes": ["started": started]]])))
    }
    public func createExperimentTreatment(experimentID: String, name: String) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/appStoreVersionExperimentTreatments", body: Self.jsonBody([
            "data": ["type": "appStoreVersionExperimentTreatments", "attributes": ["name": name], "relationships": [
                "appStoreVersionExperimentV2": ["data": ["type": "appStoreVersionExperiments", "id": try Self.assetIdentifier(experimentID)]]]],
        ])))
    }
    public func createExperimentTreatmentLocalization(treatmentID: String, locale: String) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/appStoreVersionExperimentTreatmentLocalizations", body: Self.jsonBody([
            "data": ["type": "appStoreVersionExperimentTreatmentLocalizations", "attributes": ["locale": try Self.assetIdentifier(locale)],
                "relationships": ["appStoreVersionExperimentTreatment": ["data": [
                    "type": "appStoreVersionExperimentTreatments", "id": try Self.assetIdentifier(treatmentID)]]]],
        ])))
    }
    /// Exact review item for a store page, experiment or standalone library asset.
    public func createStorePageReviewSubmissionItem(submissionID: String, relationship: String, resourceID: String) async throws -> ASCAssetLibraryResource {
        let type: String
        switch relationship {
        case "appCustomProductPageVersion": type = "appCustomProductPageVersions"
        case "appStoreVersionExperimentV2": type = "appStoreVersionExperiments"
        case "appAssetLibraryImage": type = "appAssetLibraryImages"
        case "appAssetLibraryVideo": type = "appAssetLibraryVideos"
        case "retentionMessageVersion": type = "retentionMessageVersions"
        default: throw OpsError(code: .usageError, message: "Unsupported store-page review item relationship.")
        }
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/reviewSubmissionItems", body: Self.jsonBody([
            "data": ["type": "reviewSubmissionItems", "relationships": [
                "reviewSubmission": ["data": ["type": "reviewSubmissions", "id": try Self.assetIdentifier(submissionID)]],
                relationship: ["data": ["type": type, "id": try Self.assetIdentifier(resourceID)]]]],
        ])))
    }
}
