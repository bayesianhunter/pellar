import Foundation
import PellarCore

extension ASCClient {
    public func productReviewCollection(
        path: String, include: String? = nil, preserveOrder: Bool = false, requirePageEvidence: Bool = false
    ) async throws -> [ASCAssetLibraryResource] {
        let incomplete = OpsError(code: .remoteStateError, message: "Product review collection is incomplete or ambiguous.", details: ["evidenceIncomplete": true])
        let items: [ASCAssetLibraryResource] = try await fetchAll(
            path: path, query: include.map { ["include": $0] } ?? [:], bound: 1000,
            requirePageEvidence: requirePageEvidence, incomplete: incomplete)
        guard Set(items.map(\.id)).count == items.count else { throw incomplete }
        return preserveOrder ? items : items.sorted { $0.id < $1.id }
    }
    public func productReviewParent(kind: ProductReviewKind, id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: kind.parentPath + "/" + (try Self.assetIdentifier(id)),
                              query: kind == .subscription ? ["include": "group"] : [:])
    }
    public func productReviewVersions(kind: ProductReviewKind, parentID: String) async throws -> [ASCAssetLibraryResource] {
        try await productReviewCollection(path: kind.parentPath + "/" + (try Self.assetIdentifier(parentID)) + "/versions", include: kind.rawValue)
    }
    public func productReviewVersion(kind: ProductReviewKind, id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/" + kind.versionType + "/" + (try Self.assetIdentifier(id)), query: ["include": kind.rawValue])
    }
    public func productReviewLocalizations(kind: ProductReviewKind, versionID: String) async throws -> [ASCAssetLibraryResource] {
        try await productReviewCollection(path: "/v1/" + kind.versionType + "/" + (try Self.assetIdentifier(versionID)) + "/localizations")
    }
    public func productReviewImages(kind: ProductReviewKind, versionID: String) async throws -> [ASCAssetLibraryResource] {
        guard kind != .subscriptionGroup else { return [] }
        return try await productReviewCollection(path: "/v1/" + kind.versionType + "/" + (try Self.assetIdentifier(versionID)) + "/images")
    }
    public func productReviewScreenshot(kind: ProductReviewKind, parentID: String) async throws -> ASCAssetLibraryResource? {
        guard kind != .subscriptionGroup else { return nil }
        let path = kind.parentPath + "/" + (try Self.assetIdentifier(parentID)) + "/appStoreReviewScreenshot"
        return try await fetchIfPresent(path: path, absentOn: [.notFound, .nullData]) { response in
            OpsError(code: .transportError, message: "Review screenshot response is missing explicit resource data; absence is unproven.",
                details: ["httpStatus": .int(response.statusCode), "path": .string(path)])
        }
    }
    public func productReviewScreenshotByID(kind: ProductReviewKind, id: String) async throws -> ASCAssetLibraryResource {
        guard kind != .subscriptionGroup else { throw OpsError(code: .usageError, message: "Subscription groups have no review screenshot.") }
        return try await fetchSingle(path: "/v1/" + kind.screenshotType + "/" + (try Self.assetIdentifier(id)), query: ["include": kind == .inAppPurchase ? "inAppPurchaseV2" : "subscription"])
    }
    public func reserveProductReviewScreenshot(_ input: ProductReviewScreenshot) async throws -> ASCAssetLibraryResource {
        try input.validate()
        return try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/" + input.kind.screenshotType, body: Self.jsonBody([
            "data": ["type": input.kind.screenshotType, "attributes": ["fileName": input.fileName, "fileSize": input.fileSize],
                     "relationships": [input.kind == .inAppPurchase ? "inAppPurchaseV2" : "subscription": [
                        "data": ["type": input.kind.parentType, "id": input.parentID]]]],
        ])))
    }
    public func commitProductReviewScreenshot(_ input: ProductReviewScreenshot, id: String) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "PATCH", path: "/v1/" + input.kind.screenshotType + "/" + (try Self.assetIdentifier(id)), body: Self.jsonBody([
            "data": ["type": input.kind.screenshotType, "id": id, "attributes": ["uploaded": true, "sourceFileChecksum": input.md5]],
        ])))
    }
    public func productReviewAppVersion(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/appStoreVersions/\(try Self.assetIdentifier(id))", query: ["include": "app,build"])
    }
    public func productReviewBuild(id: String) async throws -> ASCAssetLibraryResource {
        try await fetchSingle(path: "/v1/builds/\(try Self.assetIdentifier(id))", query: ["include": "app"])
    }
    public func productReviewAppVersions(appID: String, platform: String, includeBuild: Bool = false) async throws -> [ASCAssetLibraryResource] {
        let items: [ASCAssetLibraryResource] = try await fetchAll(
            path: "/v1/apps/" + (try Self.assetIdentifier(appID)) + "/appStoreVersions",
            query: ["include": includeBuild ? "app,build" : "app", "filter[platform]": platform], bound: 1000,
            incomplete: OpsError(code: .remoteStateError, message: "Approved app version evidence is incomplete.", details: ["evidenceIncomplete": true]))
        return items.sorted { $0.id < $1.id }
    }
    public func productReviewPriceFacts(kind: ProductReviewKind, parentID: String) async throws -> [String: JSONValue] {
        let root = kind.parentPath + "/" + (try Self.assetIdentifier(parentID))
        if kind == .subscriptionGroup { return [:] }
        if kind == .subscription {
            let prices = try await productReviewCollection(path: root + "/prices", include: "subscriptionPricePoint,territory")
            let availability: ASCAssetLibraryResource = try await fetchSingle(path: root + "/subscriptionAvailability")
            guard !prices.isEmpty else { throw OpsError(code: .interactionRequired, message: "Subscription pricing is missing; prepare its exact pricing API operation separately.") }
            let territories = try await productReviewCollection(path: "/v1/subscriptionAvailabilities/" + (try Self.assetIdentifier(availability.id)) + "/availableTerritories")
            return ["prices": .array(prices.map { $0.publicJSON(extraKeys: ["startDate", "preserveCurrentPrice"]) }), "availability": availability.publicJSON(extraKeys: ["availableInNewTerritories"]), "territories": .array(territories.map(\.publicJSON))]
        }
        let schedule: ASCAssetLibraryResource = try await fetchSingle(path: root + "/iapPriceSchedule", query: ["include": "baseTerritory"])
        let prices = try await productReviewCollection(path: "/v1/inAppPurchasePriceSchedules/" + (try Self.assetIdentifier(schedule.id)) + "/manualPrices", include: "inAppPurchasePricePoint,territory")
        let automatic = try await productReviewCollection(path: "/v1/inAppPurchasePriceSchedules/" + (try Self.assetIdentifier(schedule.id)) + "/automaticPrices", include: "inAppPurchasePricePoint,territory")
        let availability: ASCAssetLibraryResource = try await fetchSingle(path: root + "/inAppPurchaseAvailability")
        let territories = try await productReviewCollection(path: "/v1/inAppPurchaseAvailabilities/" + (try Self.assetIdentifier(availability.id)) + "/availableTerritories")
        guard !prices.isEmpty || !automatic.isEmpty else { throw OpsError(code: .interactionRequired, message: "IAP pricing is missing; prepare its exact pricing API operation separately.") }
        return ["schedule": schedule.publicJSON, "prices": .array(prices.map { $0.publicJSON(extraKeys: ["startDate", "endDate"]) }), "automaticPrices": .array(automatic.map { $0.publicJSON(extraKeys: ["startDate", "endDate"]) }), "availability": availability.publicJSON(extraKeys: ["availableInNewTerritories"]), "territories": .array(territories.map(\.publicJSON))]
    }
    public func productReviewItems(submissionID: String) async throws -> [ASCAssetLibraryResource] {
        try await productReviewCollection(path: "/v1/reviewSubmissions/" + (try Self.assetIdentifier(submissionID)) + "/items",
            include: "appStoreVersion,appCustomProductPageVersion,appStoreVersionExperimentV2,appAssetLibraryImage,appAssetLibraryVideo,retentionMessageVersion,inAppPurchaseVersion,subscriptionVersion,subscriptionGroupVersion", requirePageEvidence: true)
    }
    public func createProductReviewItem(submissionID: String, target: ProductReviewTarget) async throws -> ASCAssetLibraryResource {
        try await sendAndDecodeSingle(.init(method: "POST", path: "/v1/reviewSubmissionItems", body: Self.jsonBody([
            "data": ["type": "reviewSubmissionItems", "relationships": [
                "reviewSubmission": ["data": ["type": "reviewSubmissions", "id": try Self.assetIdentifier(submissionID)]],
                target.kind.relationship: ["data": ["type": target.kind.versionType, "id": try Self.assetIdentifier(target.versionID)]]]],
        ])))
    }
}
