import PellarASC
import PellarCore
import PellarExecution
import Foundation
import Testing

private actor ReviewPromotionWire: ASCTransporting {
    var requests: [ASCRequest] = []
    func send(_ request: ASCRequest) -> ASCResponse {
        requests.append(request)
        return .init(statusCode: 200, headers: ["content-type": "application/json"], body: Data(#"{"data":null}"#.utf8))
    }
}

@Suite("App review, experiment promotion and Game Center retain native protection", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct ReviewPromotionProtectionTests {
    private static let relationships: [String: [String: String]] = [
        "appStoreVersionPromotions": ["appStoreVersion": "appStoreVersions", "appStoreVersionExperimentTreatment": "appStoreVersionExperimentTreatments"],
        "gameCenterAchievementReleases": ["gameCenterDetail": "gameCenterDetails", "gameCenterAchievement": "gameCenterAchievements"],
        "gameCenterLeaderboardReleases": ["gameCenterDetail": "gameCenterDetails", "gameCenterLeaderboard": "gameCenterLeaderboards"],
        "gameCenterLeaderboardSetReleases": ["gameCenterDetail": "gameCenterDetails", "gameCenterLeaderboardSet": "gameCenterLeaderboardSets"],
        "gameCenterActivityVersionReleases": ["gameCenterDetail": "gameCenterDetails", "version": "gameCenterActivityVersions"],
        "gameCenterChallengeVersionReleases": ["gameCenterDetail": "gameCenterDetails", "version": "gameCenterChallengeVersions"],
    ]
    @Test("exact grants for all eleven promotion and Game Center release operations dispatch nothing")
    func rawGrantsCannotSubmitPromoteOrRelease() async throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let account = APICredentialIdentity.team(issuerID: "synthetic-issuer", keyID: "SYNTHKEY01")
        let now = Date(timeIntervalSince1970: 1_790_000_000), formatter = ISO8601DateFormatter()
        var exercised = Set<String>()
        for (resource, relationships) in Self.relationships.sorted(by: { $0.key < $1.key }) {
            let methods = resource.hasPrefix("gameCenter") ? ["POST", "DELETE"] : ["POST"]
            for method in methods {
                let path = "/v1/" + resource + (method == "DELETE" ? "/{id}" : "")
                let operation = try #require(catalog.operations.first { $0.method == method && $0.path == path })
                exercised.insert(operation.operationID)
                let body: JSONValue? = method == "DELETE" ? nil : ["data": ["type": .string(resource),
                    "relationships": .object(relationships.mapValues { ["data": ["type": .string($0), "id": "synthetic-target"]] })]]
                let input = APIOperationInput(operationID: operation.operationID, path: method == "DELETE" ? ["id": "synthetic-release"] : [:], body: body)
                let plan = try APIMutationPlan.create(input: input, account: account, at: now, builder: builder)
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let store = APIMutationJournalStore(url: directory.appendingPathComponent("journal.jsonl"), builder: builder)
                let journal = try store.start(plan: plan, at: now)
                let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID, authorizationID: "synthetic-consent",
                    confirmationText: "Exact synthetic operation", authorizedAt: formatter.string(from: now), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
                let wire = ReviewPromotionWire()
                let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog, now: { now })
                await #expect(throws: OpsError.self) { _ = try await engine.apply(plan: plan, authorization: grant, store: store) }
                #expect(await wire.requests.isEmpty)
                #expect(try store.load(plan: plan).head == journal.head)
                #expect(operation.universalAccess == "native_workflow_required")
                #expect(operation.integration == (resource == "appStoreVersionPromotions" ? "workflow_available" : "not_integrated"))
            }
        }
        #expect(exercised.count == 11)
    }
    @Test("request schemas expose no unprotected inline or alias release/submission payload")
    func requestSchemaAliasesCannotBypassProtection() throws {
        let catalog = try OfficialAPICatalog.bundled()
        let data = try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"])))
        let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let paths = try #require(document["paths"] as? [String: [String: Any]])
        let schemas = try #require((document["components"] as? [String: Any])?["schemas"] as? [String: Any])
        let protectedTypes = Set(Self.relationships.keys).union(["inAppPurchaseSubmissions", "subscriptionSubmissions", "subscriptionGroupSubmissions"])
        func hasEffectType(_ value: Any, visited: Set<String> = []) -> Bool {
            if let object = value as? [String: Any] {
                if let values = object["enum"] as? [String], !protectedTypes.isDisjoint(with: values) { return true }
                if let reference = object["$ref"] as? String, !visited.contains(reference),
                   let schema = schemas[String(reference.split(separator: "/").last ?? "")],
                   hasEffectType(schema, visited: visited.union([reference])) { return true }
                return object.filter { $0.key != "$ref" }.values.contains { hasEffectType($0, visited: visited) }
            }
            return (value as? [Any])?.contains { hasEffectType($0, visited: visited) } ?? false
        }
        var checked = Set<String>()
        for (path, item) in paths {
            for method in ["post", "patch", "delete"] {
                guard let operation = item[method] as? [String: Any], let body = operation["requestBody"], hasEffectType(body),
                      let id = operation["operationId"] as? String else { continue }
                checked.insert(id)
                let route = try OfficialAPIMutationPolicy.route(operationID: id, catalog: catalog)
                let standalone = ["inAppPurchaseSubmissions_createInstance", "subscriptionSubmissions_createInstance",
                    "subscriptionGroupSubmissions_createInstance"].contains(id)
                #expect(route.kind == (standalone ? "exact_plan" : "native_workflow_required"), "Unexpected effect route: \(method) \(path)")
            }
        }
        #expect(checked.count == 9)
        // The same review boundary through review items is protected independently.
        for id in ["reviewSubmissionItems_createInstance", "reviewSubmissions_updateInstance"] {
            #expect(try OfficialAPIMutationPolicy.route(operationID: id, catalog: catalog).kind == "native_workflow_required")
        }
    }
}
