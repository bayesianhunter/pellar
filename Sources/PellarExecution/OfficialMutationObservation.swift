import Foundation
import PellarASC
import PellarCore

/// A match describes the current remote result; it does not attribute creation
/// to a particular POST.
public enum OfficialMutationObservation {
    public static let operations = APIMutationPlan.observedCreationOperations

    package static func resourceLimitation(_ plan: APIMutationPlan, createdID: String?) -> String? {
        guard plan.draft.readback != nil else { return nil }
        if plan.creationReceipt?.required == true && createdID == nil {
            return "No typed creation receipt. Reconcile the private response and parent records. Do not repeat the request."
        }
        let input = plan.draft.input
        if !plan.draft.runtimeBindings.isEmpty || (input.body?["included"] ?? []) != [] {
            return "Runtime values or nested resources require independent verification. Check the original response and related records without resending."
        }
        if input.body?["data"]?["attributes"]?["uploaded"] != nil {
            return "Check asset processing and checksum with api read. Upload acknowledgement alone cannot prove completion. Do not resend."
        }
        if case .manual(let reason) = ResourceMutationObservation.attributeComparison(input) {
            return reason + " Verify the original request manually. Do not resend."
        }
        return nil
    }

    package static func manualVerification(_ input: APIOperationInput, createdID: String? = nil) -> String? {
        if input.keyAuthorizedChange != nil {
            if input.creationReceipt?.required == true && createdID == nil {
                return "No confirmed creation ID. Reconcile the original request with the team's records using api read. Do not repeat the write."
            }
            switch input.operationID {
            case "bundleIdCapabilities_updateInstance", "bundleIdCapabilities_deleteInstance":
                return "Use api read on the original bundle ID's complete bundleIdCapabilities list. Check the requested capability ID and settings or absence. Do not resend."
            case "territoryAvailabilities_updateInstance", "endAppAvailabilityPreOrders_createInstance":
                return "Use api read on the original app availability's territoryAvailabilities. Check each territory ID, sale status, release date and preorder status. Do not resend."
            case "subscriptionIntroductoryOffers_updateInstance", "subscriptionIntroductoryOffers_deleteInstance":
                return "Use api read on the original subscription's introductoryOffers. Check the exact offer ID and end date or absence across all pages. Do not resend."
            case "subscriptionPrices_deleteInstance":
                return "Use api read on all prices of the original subscription and verify the price ID is absent. Do not resend."
            case "subscriptionPromotionalOffers_createInstance", "winBackOffers_createInstance":
                guard case .string? = input.body?["data"]?["attributes"]?["targetSubscriptionPlanType"] else {
                    return "Use api read to verify the offer, plan and prices. Automatic matching requires an explicit subscription plan. Do not resend."
                }
                if input.operationID == "winBackOffers_createInstance",
                   case .array(let prices)? = input.body?["included"], !prices.isEmpty {
                    return "Use api read to verify the win-back offer and all territory prices. Inline price IDs alone cannot establish the terms. Do not resend."
                }
            default: break
            }
            return nil
        }
        switch ProductConfiguration(input: input) {
        case .iapCustomCode, .subscriptionCustomCode:
            return createdID == nil ? "No confirmed custom code ID. Check the original offer and request privately. Do not issue another code." : nil
        case .iapBatch, .subscriptionBatch:
            guard createdID != nil else {
                return "No confirmed batch ID. Inspect the offer's batches and resolve the original request. Never infer issuance from quantity or dates, or generate replacement codes automatically."
            }
            guard case .string? = input.body?["data"]?["attributes"]?["environment"] else {
                return "Verify the batch environment with api read before downloading any codes. Do not repeat issuance."
            }
            return nil
        case .subscriptionOffer:
            guard case .string? = input.body?["data"]?["attributes"]?["targetSubscriptionPlanType"] else {
                return "Check the offer, plan and territory prices with api read. Automatic matching requires an explicit subscription plan. Do not repeat the write."
            }
            return nil
        case .subscriptionPrice, .introductoryOffer, .subscriptionUpdate:
            guard SubscriptionTermsObservation(input: input) == nil else { return nil }
            return "Verify the complete subscription terms with api read. Automatic matching needs an explicit plan and cannot prove incomplete terms or price preservation. Do not repeat the write."
        default: return nil
        }
    }

    /// Dedicated checks return nil when the shared resource comparison is sufficient.
    static func matches(_ change: KeyAuthorizedChange, input: APIOperationInput, reader: ProtectedAPIReader,
                        catalog: OfficialAPICatalog, createdID: String?) async throws -> Bool {
        let dedicated: Bool?
        switch change {
        case .team, .submission: dedicated = try await TeamAndSubmissionObservation.matches(input, reader: reader, createdID: createdID)
        case .signing: dedicated = try await SigningAssetObservation.matches(input, reader: reader, createdID: createdID)
        case .commerce: dedicated = try await CommerceChangeObservation.matches(input, reader: reader, createdID: createdID)
        }
        if let dedicated { return dedicated }
        guard let operation = catalog.operations.first(where: { $0.operationID == input.operationID }) else { return false }
        let target = try APIMutationReadback.route(operation, catalog: catalog)
        return try await ResourceMutationObservation(target: target, input: input, reader: reader).matches(createdID: createdID)
    }

    public static func read(plan: APIMutationPlan, identity: APICredentialIdentity, transport: any ASCTransporting,
                            catalog: OfficialAPICatalog, createdID: String? = nil,
                            defaultTrial: DefaultTrialReceipt? = nil) async throws -> [String: JSONValue] {
        guard plan.draft.account == identity else {
            throw OpsError(code: .authorizationError, message: "Observe the API plan with its original signing identity.")
        }
        let input = plan.draft.input
        guard plan.supportsAPIObservation else {
            throw OpsError(code: .usageError, message: "This operation has no operation-specific business readback.")
        }
        var facts: [String: JSONValue] = ["operationID": .string(input.operationID), "state": "unknown", "writes": 0]
        if case .phasedRelease(let context)? = plan.draft.policyContext {
            if try await PhasedReleaseExecution.matches(context, transport: transport) { facts["state"] = "matched" }
            facts["creationAttributionVerified"] = false
            return facts
        }
        if case .protectedOperation(let context)? = plan.draft.policyContext, context.action == .addBuildGroups {
            let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: true)
            if try await reader.hasAssignedBuild(context) { facts["state"] = "matched" }
            return facts
        }
        if let target = plan.draft.readback {
            let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: true)
            let observation = ResourceMutationObservation(target: target, input: input, reader: reader)
            facts["creationAttributionVerified"] = false
            facts["scope"] = "resource_state"
            if let reason = resourceLimitation(plan, createdID: createdID) {
                facts["reason"] = .string(reason)
            } else if try await observation.matches(createdID: createdID) {
                facts["state"] = "matched"
                facts["resourceID"] = createdID.map(JSONValue.string) ?? input.path["id"]
            } else {
                facts["reason"] = .string(target.guidance + " The complete requested state could not be confirmed. Do not resend.")
            }
            return facts
        }
        if let change = input.keyAuthorizedChange {
            facts["creationAttributionVerified"] = false
            if let reason = manualVerification(input, createdID: createdID) {
                facts["reason"] = .string(reason)
                return facts
            }
            let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: true)
            if try await matches(change, input: input, reader: reader, catalog: catalog, createdID: createdID) {
                facts["state"] = "matched"
                facts["resourceID"] = createdID.map(JSONValue.string)
            }
            return facts
        }
        if let operation = ProductConfiguration(input: input) {
            facts["creationAttributionVerified"] = false
            let matched: Bool
            switch operation {
            case .appPriceSchedule, .iapPriceSchedule, .iapAvailability:
                matched = try await IAPConfigurationObservation.matches(input: input, transport: transport, catalog: catalog)
            case .iapOffer, .subscriptionOffer, .iapCustomCode, .subscriptionCustomCode, .iapBatch, .subscriptionBatch,
                 .updateIAPOffer, .updateSubscriptionOffer, .updateIAPCustomCode, .updateSubscriptionCustomCode,
                 .updateIAPBatch, .updateSubscriptionBatch:
                if let reason = manualVerification(input, createdID: createdID) {
                    facts["reason"] = .string(reason)
                    return facts
                }
                let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: true)
                let id: String?
                if operation == .iapOffer || operation == .subscriptionOffer {
                    id = try await OfferCodeCampaignObservation.matchedID(input: input, reader: reader, createdID: createdID)
                } else {
                    id = try await OfferCodeObservation.matchedID(input: input, reader: reader, createdID: createdID)
                }
                matched = id != nil
                facts["resourceID"] = id.map(JSONValue.string)
                if let id, operation == .iapBatch || operation == .subscriptionBatch {
                    facts["valuesReadInput"] = [
                        "operationID": .string((operation == .iapBatch ? "inAppPurchase" : "subscription") + "OfferCodeOneTimeUseCodes_values_getToOneRelated"),
                        "path": ["id": .string(id)], "accept": "text/csv",
                    ]
                }
            case .subscriptionPrice, .introductoryOffer, .subscriptionUpdate:
                guard let terms = SubscriptionTermsObservation(input: input) else {
                    facts["reason"] = manualVerification(input).map(JSONValue.string)
                    return facts
                }
                if DefaultTrialReceipt.required(for: input), defaultTrial == nil {
                    facts["reason"] = "Verify the original private 201 using api run observe --response. A list alone cannot verify the assigned date. Do not resend."
                    return facts
                }
                if let defaultTrial, defaultTrial.planHash != plan.planHash || operation != .introductoryOffer { return facts }
                matched = try await terms.matches(transport: transport, catalog: catalog, defaultTrial: defaultTrial)
            case .legacyAvailability, .planAvailability, .updatePlanAvailability, .replaceTerritories:
                let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: true)
                matched = try await reader.matchesSubscriptionAvailability(operation, input: input)
            }
            if matched { facts["state"] = "matched" }
            return facts
        }
        if case .protectedOperation(let context)? = plan.draft.policyContext, context.isInternalEnrollment {
            facts["creationAttributionVerified"] = false
            facts["invitationDeliveryVerified"] = false
            do {
                let reader = try ProtectedAPIReader(transport: transport, catalog: catalog)
                if let ids = try await reader.enrolledTesters(context) {
                    facts["state"] = "matched"
                    facts["testerIDs"] = .array(ids.map(JSONValue.string))
                    facts["appID"] = .string(context.appID)
                } else {
                    facts["reason"] = "The selected app, tester and group membership could not be confirmed."
                }
            } catch let error as OpsError where error.code == .interactionRequired || error.details?["httpStatus"] != nil {
                facts["reason"] = .string(error.message)
            } catch {
                // Transport errors can include the email filter in a URL.
                facts["reason"] = "Membership read failed. Check the network and the original credentials."
            }
            return facts
        }
        if input.operationID == "appStoreVersions_createInstance" {
            let target = try AppStoreDraftTarget(input: input)
            let reader = try ProtectedAPIReader(transport: transport, catalog: catalog)
            let rows = try await reader.list("/v1/apps/{id}/appStoreVersions", id: target.appID, type: "appStoreVersions",
                filters: ["filter[platform]": .array([.string(target.platform)]), "filter[versionString]": .array([.string(target.marketingVersion)])])
            guard rows.count == 1, let row = rows.first, case .object(let attrs)? = row["attributes"],
                  attrs["platform"] == .string(target.platform),
                  attrs["versionString"] == .string(target.marketingVersion) else { return facts }
            facts["resourceID"] = row["id"]
            facts["appVersionState"] = attrs["appVersionState"] ?? attrs["appStoreState"] ?? .null
            facts["state"] = "matched"
            facts["creationAttributionVerified"] = false
            return facts
        }
        guard plan.draft.runtimeBindings.isEmpty,
              case .object(let root)? = input.body, case .object(let data)? = root["data"],
              case .object(let attributes)? = data["attributes"], case .object(let relationships)? = data["relationships"] else { return facts }
        func related(_ name: String, type: String) -> String? {
            guard case .object(let rel)? = relationships[name], case .object(let target)? = rel["data"],
                  target["type"] == .string(type), case .string(let id)? = target["id"], !id.isEmpty else { return nil }
            return id
        }
        let reader = try OfficialAPIReadClient(transport: transport, builder: catalog.requestBuilder())
        if input.operationID == "analyticsReportRequests_createInstance" {
            guard let app = related("app", type: "apps"), case .string(let wanted)? = attributes["accessType"] else { return facts }
            let query = APIOperationInput(operationID: "apps_analyticsReportRequests_getToManyRelated",
                path: ["id": .string(app)], query: ["filter[accessType]": .array([.string(wanted)])])
            let result = try await reader.read(query)
            guard case .object(let page) = try JSONDecoder().decode(JSONValue.self, from: result.response.body),
                  case .object(let links)? = page["links"], links["next"] == nil || links["next"] == .null,
                  case .array(let rows)? = page["data"], rows.count == 1, case .object(let row) = rows[0],
                  row["type"] == "analyticsReportRequests", case .string(let id)? = row["id"], !id.isEmpty,
                  case .object(let attrs)? = row["attributes"], attrs["accessType"] == .string(wanted),
                  attrs["stoppedDueToInactivity"] != true else { return facts }
            facts["resourceID"] = .string(id)
        } else {
            guard let review = related("review", type: "customerReviews"), case .string(let wanted)? = attributes["responseBody"] else { return facts }
            let query = APIOperationInput(operationID: "customerReviews_response_getToOneRelated", path: ["id": .string(review)])
            let result = try await reader.read(query)
            guard case .object(let document) = try JSONDecoder().decode(JSONValue.self, from: result.response.body),
                  case .object(let row)? = document["data"], row["type"] == "customerReviewResponses",
                  case .string(let id)? = row["id"], !id.isEmpty, case .object(let attrs)? = row["attributes"],
                  attrs["responseBody"] == .string(wanted), case .string(let state)? = attrs["state"],
                  ["PENDING_PUBLISH", "PUBLISHED"].contains(state) else { return facts }
            facts["resourceID"] = .string(id)
            facts["publicationState"] = .string(state)
        }
        facts["state"] = "matched"
        return facts
    }
}
