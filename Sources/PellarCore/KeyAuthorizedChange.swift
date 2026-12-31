/// Exact operation IDs keep changes to the pinned API reviewable independently of key permissions.
package enum KeyAuthorizedChange: Sendable {
    case team, signing, commerce, submission

    package static let operations: [String: Self] = [
        "userInvitations_createInstance": .team,
        "userInvitations_deleteInstance": .team,
        "users_deleteInstance": .team,
        "users_updateInstance": .team,
        "users_visibleApps_deleteToManyRelationship": .team,
        "users_visibleApps_replaceToManyRelationship": .team,
        "users_visibleApps_createToManyRelationship": .team,
        "alternativeDistributionKeys_createInstance": .signing,
        "alternativeDistributionKeys_deleteInstance": .signing,
        "bundleIdCapabilities_createInstance": .signing,
        "bundleIdCapabilities_deleteInstance": .signing,
        "bundleIdCapabilities_updateInstance": .signing,
        "bundleIds_createInstance": .signing,
        "bundleIds_deleteInstance": .signing,
        "bundleIds_updateInstance": .signing,
        "certificates_createInstance": .signing,
        "certificates_deleteInstance": .signing,
        "certificates_updateInstance": .signing,
        "devices_createInstance": .signing,
        "devices_updateInstance": .signing,
        "merchantIds_createInstance": .signing,
        "merchantIds_deleteInstance": .signing,
        "merchantIds_updateInstance": .signing,
        "passTypeIds_createInstance": .signing,
        "passTypeIds_deleteInstance": .signing,
        "passTypeIds_updateInstance": .signing,
        "profiles_createInstance": .signing,
        "profiles_deleteInstance": .signing,
        "endAppAvailabilityPreOrders_createInstance": .commerce,
        "subscriptionIntroductoryOffers_deleteInstance": .commerce,
        "subscriptionIntroductoryOffers_updateInstance": .commerce,
        "subscriptionPrices_deleteInstance": .commerce,
        "subscriptionPromotionalOffers_createInstance": .commerce,
        "subscriptionPromotionalOffers_deleteInstance": .commerce,
        "subscriptionPromotionalOffers_updateInstance": .commerce,
        "subscriptions_introductoryOffers_deleteToManyRelationship": .commerce,
        "subscriptions_prices_deleteToManyRelationship": .commerce,
        "territoryAvailabilities_updateInstance": .commerce,
        "winBackOffers_createInstance": .commerce,
        "winBackOffers_deleteInstance": .commerce,
        "winBackOffers_updateInstance": .commerce,
        "appAvailabilitiesV2_createInstance": .commerce,
        "inAppPurchaseSubmissions_createInstance": .submission,
        "subscriptionGroupSubmissions_createInstance": .submission,
        "subscriptionSubmissions_createInstance": .submission,
    ]

    var preview: String {
        switch self {
        case .team:
            "Check the team, member or invitation, role changes and complete app access. Removal can revoke access immediately. Apple checks the signing key."
        case .signing:
            "Check the team, exact asset, relationships and impact on dependent builds and services. Removal or revocation may be irreversible. Apple checks the signing key."
        case .commerce:
            "Check the app, territories, dates, affected subscribers and exact prices or offers. Review removal and preorder effects before dispatch. Apple checks the signing key."
        case .submission:
            "Check the exact product or group, review readiness and any binary requirements. Authorize this submission separately. Apple checks the signing key and eligibility."
        }
    }
}

extension APIOperationInput {
    package var keyAuthorizedChange: KeyAuthorizedChange? { KeyAuthorizedChange.operations[operationID] }

    package var creationReceipt: (type: String, key: String, schema: String, required: Bool)? {
        if let operation = ProductConfiguration(input: self), let type = operation.createdOfferType {
            return (type, "offer_resource_id", "pellar/api-mutations/1.1.0", operation.requiresIssuanceReceipt)
        }
        guard let change = keyAuthorizedChange, change != .submission, operationID.hasSuffix("_createInstance"),
              operationID != "endAppAvailabilityPreOrders_createInstance",
              case .object(let root)? = body, case .object(let data)? = root["data"],
              case .string(let type)? = data["type"] else { return nil }
        return (type, "created_resource_id", "pellar/api-mutations/1.2.0", change == .team || change == .signing)
    }
}
