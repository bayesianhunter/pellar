import Foundation
import PellarASC
import PellarCore

public enum RetentionMessageWorkflow {
    static func blocked(_ message: String) -> OpsError { .init(code: .interactionRequired, message: message) }

    static func safe(_ resource: ASCAssetLibraryResource, attributes: Set<String> = [], relationships: Set<String> = []) -> JSONValue {
        .object(["id": .string(resource.id), "type": .string(resource.type),
            "attributes": .object((resource.attributes ?? [:]).filter { attributes.contains($0.key) }),
            "relationships": .object((resource.relationships ?? [:]).filter { relationships.contains($0.key) }.compactMapValues {
                guard case .object(let fields) = $0, let data = fields["data"] else { return nil }; return .object(["data": data])
            })])
    }

    public static func snapshot(client: ASCClient, appID: String, versionID: String,
                                submissionID: String? = nil, itemID: String? = nil,
                                editable: Bool = true) async throws -> RetentionReviewSnapshot {
        let version = try await client.retentionResource("retentionMessageVersions", id: versionID, include: "retentionMessage")
        guard version.type == "retentionMessageVersions", version.id == versionID,
              let messageID = version.relationshipID("retentionMessage"), AssetLibraryPlan.validID(messageID) else {
            throw blocked("Retention version identity or message ownership is missing.")
        }
        if editable {
            let states = submissionID == nil ? ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED"] : ["PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW"]
            guard states.contains(version.attribute("state") ?? "") else { throw blocked("Retention version is not an editable review draft; preserve the approved version and create a new version for changed copy.") }
        }
        let messages = try await client.retentionMessages(appID: appID)
        guard let message = messages.first(where: { $0.id == messageID && $0.type == "retentionMessages" }) else {
            throw blocked("Retention message does not belong to the exact app.")
        }
        let copies = try await client.retentionLocalizations(versionID: versionID)
        let locales = copies.compactMap { $0.attribute("locale") }
        guard !copies.isEmpty, locales.count == copies.count, Set(locales).count == copies.count,
              copies.allSatisfy({ row in
                  row.type == "retentionMessageLocalizations" && row.relationshipID("retentionMessageVersion") == versionID
                  && !(row.attribute("header") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  && !(row.attribute("body") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { throw blocked("Each retention localization must have unique locale, exact version ownership, header and body.") }

        let subscriptions = try await client.retentionSubscriptions(messageID: messageID)
        let groups = subscriptions.isEmpty ? [] : try await client.retentionSubscriptionGroups(appID: appID)
        var targets: [JSONValue] = []
        var currencies: [String: String]?
        for row in subscriptions.sorted(by: { $0.id < $1.id }) {
            let subscription = try await client.retentionSubscription(id: row.id)
            guard subscription.id == row.id, subscription.type == "subscriptions",
                  subscription.relationshipID("retentionMessage") == messageID,
                  let groupID = subscription.relationshipID("group") else { throw blocked("Subscription/message relationship is not proven.") }
            guard groups.contains(where: { $0.type == "subscriptionGroups" && $0.id == groupID }) else {
                throw blocked("Subscription is not in this app's group.")
            }
            var offers: [JSONValue] = []
            var pricePoints: [ASCAssetLibraryResource]?
            for offer in try await client.retentionOffers(subscriptionID: row.id).sorted(by: { $0.id < $1.id }) {
                let current = try await client.retentionResource("retentionOffers", id: offer.id, include: "subscription")
                guard current.type == "retentionOffers", current.id == offer.id,
                      current.relationshipID("subscription") == row.id else { throw blocked("Retention offer belongs to another subscription.") }
                let prices = try await client.retentionOfferPrices(offerID: offer.id)
                guard !prices.isEmpty, prices.allSatisfy({ $0.type == "retentionOfferPrices" }) else { throw blocked("Retention offer pricing evidence is incomplete.") }
                if currencies == nil { currencies = try await client.retentionCurrencies() }
                if pricePoints == nil { pricePoints = try await client.retentionPricePoints(subscriptionID: row.id) }
                var priceFacts: [JSONValue] = []
                for price in prices.sorted(by: { $0.id < $1.id }) {
                    guard let pointID = price.relationshipID("subscriptionPricePoint"), let territory = price.relationshipID("territory") else { throw blocked("Offer price needs its exact territory and price point.") }
                    let point = try await client.retentionPricePoint(id: pointID)
                    guard let currency = currencies?[territory], !currency.isEmpty,
                          point.type == "subscriptionPricePoints", point.id == pointID,
                          pricePoints?.contains(where: { $0.type == "subscriptionPricePoints" && $0.id == pointID }) == true,
                          point.relationshipID("territory") == territory,
                          point.attribute("customerPrice") != nil else { throw blocked("Offer price point ownership or customer price is unproven.") }
                    priceFacts.append(.object(["currency": .string(currency), "price": safe(price, relationships: ["territory", "subscriptionPricePoint"]),
                        "pricePoint": safe(point, attributes: ["customerPrice", "proceeds"], relationships: ["territory"])]))
                }
                offers.append(.object(["offer": safe(current, attributes: ["referenceName", "offerId", "duration", "offerMode", "periodCount", "customerEligibilityPaidSubscriptionDurationInMonths", "customerEligibilityWaitBetweenOffersInMonths", "targetSubscriptionPlanType"]),
                    "prices": .array(priceFacts)]))
            }
            targets.append(.object(["subscription": safe(subscription, attributes: ["name", "productId"], relationships: ["group", "retentionMessage"]), "offers": .array(offers)]))
        }
        var placementFact: JSONValue = .null
        if let placement = try await client.retentionPlacement(versionID: versionID) {
            guard placement.type == "appAssetLibraryPlacements", AssetLibraryExecution.placementReady(placement), placement.relationshipID("retentionMessageVersion") == versionID,
                  let imageID = placement.relationshipID("image"), placement.relationshipID("video") == nil else { throw blocked("Retention placement must identify this version's image.") }
            let library = try await client.getAssetLibrary(appID: appID)
            var cursor: String?, seen = Set<String>(), owned = false
            repeat {
                let page = try await client.listAssetLibraryMedia(libraryID: library.id, mediaType: "IMAGE", limit: 200, cursor: cursor)
                if page.items.contains(where: { $0.id == imageID && $0.type == "appAssetLibraryImages" }) { owned = true; break }
                guard page.pagination.hasMore else { break }
                guard let next = page.pagination.nextCursor, seen.insert(next).inserted else { throw blocked("Image ownership listing is incomplete.") }
                cursor = next
            } while true
            guard owned else { throw blocked("Retention image is not in this app's library.") }
            let image = try await client.getAssetLibraryMedia(id: imageID, mediaType: "IMAGE")
            guard image.type == "appAssetLibraryImages", image.id == imageID,
                  (editable ? ["COMPLETE", "PREPARE_FOR_SUBMISSION", "APPROVED"] : ["COMPLETE", "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "APPROVED", "REJECTED"]).contains(image.attribute("state") ?? "") else { throw blocked("Retention image is not processed and reviewable.") }
            placementFact = .object(["placement": safe(placement, attributes: ["placementType", "placementGroup", "specId"], relationships: ["retentionMessageVersion", "image"]),
                "image": safe(image, attributes: ["fileName", "fileSize", "specId", "category"])])
        }
        let result = RetentionReviewSnapshot(messageID: messageID, versionID: versionID,
            facts: ["app": .string(appID), "message": safe(message, attributes: ["referenceName"]),
                    "localizations": .array(copies.sorted { ($0.attribute("locale") ?? "") < ($1.attribute("locale") ?? "") }.map { safe($0, attributes: ["locale", "header", "body"]) }),
                    "subscriptions": .array(targets), "placement": placementFact], submissionID: submissionID, itemID: itemID)
        try result.validate(); return result
    }

    public static func prepare(client: ASCClient, appID: String, versionID: String, platform: String,
                               submissionID: String? = nil, itemID: String? = nil, at: Date) async throws -> ProductPagePlan {
        let sealed = try await snapshot(client: client, appID: appID, versionID: versionID, submissionID: submissionID, itemID: itemID)
        if let submissionID, let itemID { try await validateDraft(client: client, appID: appID, platform: platform, submissionID: submissionID, itemID: itemID, versionID: versionID) }
        else { try await StandaloneAssetReview.validateNoOpenSubmission(client: client, appID: appID, platform: platform) }
        return try ProductPagePlan.create(.init(createdAt: ISO8601DateFormatter().string(from: at), appID: appID,
            operations: [.init(id: "retention-review", action: .submitRetentionMessage, platform: platform, retentionReview: sealed)]))
    }

    public static func validate(client: ASCClient, appID: String, sealed: RetentionReviewSnapshot, editable: Bool = true) async throws {
        let current = try await snapshot(client: client, appID: appID, versionID: sealed.versionID,
            submissionID: sealed.submissionID, itemID: sealed.itemID, editable: editable)
        guard current == sealed else { throw blocked("Retention text, subscription, image or offer facts changed; prepare and confirm a new exact plan.") }
    }

    public static func onlyItem(client: ASCClient, submissionID: String, itemID: String, versionID: String) async throws -> Bool {
        let items = try await client.listReviewSubmissionStorePageItems(submissionID: submissionID, includeRetention: true)
        guard items.count == 1, let item = items.first, item.type == "reviewSubmissionItems", item.id == itemID,
              item.relationshipID("retentionMessageVersion") == versionID else { return false }
        for (key, value) in item.relationships ?? [:] where !["reviewSubmission", "retentionMessageVersion"].contains(key) {
            if case .object(let fields) = value, let data = fields["data"], data != .null, data != .array([]) { return false }
        }
        return true
    }
    public static func validateDraft(client: ASCClient, appID: String, platform: String, submissionID: String, itemID: String, versionID: String) async throws {
        let submission = try await client.getReviewSubmission(id: submissionID, includeApp: true)
        guard submission.type == "reviewSubmissions", submission.id == submissionID,
              submission.relationshipID("app") == appID, submission.attribute("platform") == platform,
              submission.attribute("state") == "READY_FOR_REVIEW",
              submission.attributes?["submittedDate"] == nil || submission.attributes?["submittedDate"] == .null,
              try await onlyItem(client: client, submissionID: submissionID, itemID: itemID, versionID: versionID) else {
            throw blocked("Recovery needs the exact never-submitted READY_FOR_REVIEW draft containing only this retention version.")
        }
    }
}
