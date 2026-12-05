import Foundation
import PellarASC
import PellarCore

/// A match describes the current remote result; it does not attribute creation
/// to a particular POST.
public enum OfficialMutationObservation {
    public static let operations = APIMutationPlan.observedCreationOperations

    public static func read(plan: APIMutationPlan, identity: APICredentialIdentity, transport: any ASCTransporting,
                            catalog: OfficialAPICatalog) async throws -> [String: JSONValue] {
        guard plan.draft.account == identity else {
            throw OpsError(code: .authorizationError, message: "Observe the API plan with its original signing identity.")
        }
        let input = plan.draft.input
        guard operations.contains(input.operationID) else {
            throw OpsError(code: .usageError, message: "This operation has no operation-specific business readback.")
        }
        var facts: [String: JSONValue] = ["operationID": .string(input.operationID), "state": "unknown", "writes": 0]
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
