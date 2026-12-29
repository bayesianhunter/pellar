import PellarCore
import CryptoKit
import Foundation
import Testing

@Suite("Official API inventory and scoped coverage")
struct OfficialAPICatalogTests {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func resources() throws -> (Data, Data) {
        let directory = root.appendingPathComponent("Sources/PellarCore/Resources/OfficialAPI")
        return (try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"]))), try Data(contentsOf: directory.appendingPathComponent("coverage.json")))
    }
    @Test("all official methods/paths and schemas are present, including entirely unsupported scenarios", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func completeInventory() throws {
        let catalog = try OfficialAPICatalog.bundled()
        #expect(catalog.operations.count == 1342)
        #expect(try catalog.schemaNames(search: nil).count == 1517)
        #expect(catalog.scenarios.count == 19)
        #expect(try catalog.filtered(scenario: "game_center").allSatisfy { $0.integration == "not_integrated" })
        #expect(try !catalog.filtered(scenario: "xcode_cloud").isEmpty)
        #expect(try catalog.filtered(scenario: "testflight").contains { $0.path == "/v1/apps/{id}/betaGroups" })
        #expect(try catalog.filtered(scenario: "performance").contains { $0.path == "/v1/apps/{id}/performanceOverviews" && $0.integration == "workflow_available" })
        let create = try #require(try catalog.filtered(resource: "betaGroups", method: "POST").first)
        #expect(create.integration == "workflow_available" && create.verification == "synthetic")
        let unsupportedDelete = try #require(try catalog.filtered(resource: "betaGroups", method: "DELETE").first)
        #expect(unsupportedDelete.integration == "not_integrated" && unsupportedDelete.verification == "not_recorded")
        #expect(try catalog.filtered(verification: "production_verified").isEmpty)
    }
    @Test("workflow references only verify explicitly exercised operations")
    func scopedSyntheticEvidence() throws {
        let catalog = try OfficialAPICatalog.bundled()
        let expected: [String: Set<String>] = [
            "Tests/PellarExecutionTests/ProtectedAPIExecutionTests.swift": Set(ProtectedAPIAction.allCases.map(\.operationID)),
            "Tests/PellarCLITests/CPPDistributionTests.swift": [
                "apps_searchKeywords_getToManyRelated", "appStoreVersionLocalizations_searchKeywords_getToManyRelated",
                "appCustomProductPageLocalizations_searchKeywords_getToManyRelated",
                "appCustomProductPageLocalizations_searchKeywords_createToManyRelationship",
                "appCustomProductPageLocalizations_searchKeywords_deleteToManyRelationship",
                "appCustomProductPages_updateInstance",
            ],
            "Tests/PellarExecutionTests/BetaDescriptionTests.swift": [
                "betaAppLocalizations_getCollection", "betaAppLocalizations_getInstance",
                "betaAppLocalizations_createInstance", "betaAppLocalizations_updateInstance",
            ],
            "Tests/PellarExecutionTests/PhasedMutationDispatchTests.swift": [
                "appStoreVersionPhasedReleases_createInstance", "appStoreVersionPhasedReleases_updateInstance", "appStoreVersionPhasedReleases_deleteInstance",
            ],
            "Tests/PellarExecutionTests/BetaGroupManagementTests.swift": [
                "apps_betaGroups_getToManyRelated", "betaGroups_getInstance",
                "betaGroups_createInstance", "betaGroups_updateInstance",
            ],
            "Tests/PellarExecutionTests/RetentionMessageWorkflowTests.swift": [
                "retentionMessageVersions_getInstance", "apps_retentionMessages_getToManyRelated",
                "retentionMessageVersions_localizations_getToManyRelated", "retentionMessages_subscriptions_getToManyRelated",
                "subscriptions_retentionMessageOffers_getToManyRelated", "retentionOffers_getInstance", "retentionOffers_prices_getToManyRelated",
                "retentionMessages_createInstance", "retentionMessageVersions_createInstance", "retentionMessageLocalizations_createInstance",
                "subscriptions_retentionMessage_updateToOneRelationship", "reviewSubmissions_createInstance", "reviewSubmissionItems_createInstance", "reviewSubmissions_updateInstance",
            ],
        ]
        let synthetic = try catalog.filtered(verification: "synthetic")
        #expect(synthetic.count == expected.values.reduce(0) { $0 + $1.count })
        for (reference, ids) in expected {
            let recorded = Set(synthetic.filter { $0.evidence.contains { $0.reference == reference } }.map(\.operationID))
            #expect(recorded == ids)
        }
        for operation in synthetic {
            #expect(operation.evidence.allSatisfy { evidence in
                evidence.operationID == operation.operationID && expected[evidence.reference]?.contains(operation.operationID) == true
            })
        }
        let unverified = try catalog.filtered(integration: "workflow_available", verification: "not_recorded")
        for (path, workflow) in [
            ("/v1/apps/{id}/betaAppLocalizations", "beta_descriptions"),
            ("/v1/betaGroups/{id}/relationships/builds", "beta_groups"),
            ("/v1/apps/{id}", "app_identity"),
        ] {
            let operation = try #require(unverified.first { $0.method == "GET" && $0.path == path })
            #expect(operation.workflowIDs.contains(workflow) && operation.evidence.isEmpty)
            #expect(!synthetic.contains { $0.operationID == operation.operationID })
            let context = try #require(catalog.workflows.first { $0.id == workflow })
            #expect(!context.evidence.isEmpty)
        }
    }
    @Test("singular, versioned and metric subresources filter by their functional scenario")
    func nestedScenarioFilters() throws {
        let catalog = try OfficialAPICatalog.bundled()
        let cases = [
            ("/v1/apps/{id}/appAvailabilityV2", "pricing"),
            ("/v1/apps/{id}/relationships/appAvailabilityV2", "pricing"),
            ("/v1/apps/{id}/appPriceSchedule", "pricing"),
            ("/v1/apps/{id}/betaLicenseAgreement", "testflight"),
            ("/v1/apps/{id}/relationships/betaLicenseAgreement", "testflight"),
            ("/v1/apps/{id}/metrics/betaTesterUsages", "testflight"),
            ("/v1/betaGroups/{id}/metrics/publicLinkUsages", "testflight"),
            ("/v1/builds/{id}/metrics/betaBuildUsages", "testflight"),
            ("/v1/apps/{id}/gameCenterDetail", "game_center"),
            ("/v1/apps/{id}/relationships/gameCenterDetail", "game_center"),
            ("/v1/apps/{id}/ciProduct", "xcode_cloud"),
            ("/v1/apps/{id}/relationships/ciProduct", "xcode_cloud"),
            ("/v1/apps/{id}/inAppPurchasesV2", "iap"),
            ("/v1/apps/{id}/subscriptionGracePeriod", "subscriptions"),
            ("/v1/apps/{id}/alternativeDistributionKey", "distribution"),
            ("/v1/apps/{id}/marketplaceSearchDetail", "distribution"),
        ]
        for (path, scenario) in cases {
            let matching = try catalog.filtered(scenario: scenario, method: "GET")
            #expect(matching.contains { $0.path == path })
            #expect(try !catalog.filtered(scenario: "metadata", method: "GET").contains { $0.path == path })
        }
        let summaries = try catalog.scenarios.map { try catalog.filtered(scenario: $0.id) }
        #expect(summaries.reduce(0) { $0 + $1.count } == 1342)
        #expect(Set(summaries.flatMap { $0.map(\.operationID) }).count == 1342)
    }
    @Test("exact query schemas distinguish app-scoped lists from global include support", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func queryContracts() throws {
        let catalog = try OfficialAPICatalog.bundled()
        func parameters(_ path: String) throws -> [JSONValue] {
            let data = try catalog.detail(method: "GET", path: path)
            guard case .object(let operation)? = data["officialOperation"], case .array(let parameters)? = operation["parameters"] else { Issue.record("Missing official parameters"); return [] }
            return parameters
        }
        let include: JSONValue = "include"
        func has(_ name: JSONValue, in parameters: [JSONValue]) -> Bool {
            parameters.contains { if case .object(let item) = $0 { return item["name"] == name }; return false }
        }
        #expect(!has(include, in: try parameters("/v1/apps/{id}/betaAppLocalizations")))
        #expect(has(include, in: try parameters("/v1/betaAppLocalizations")))
        #expect(has("filter[app]", in: try parameters("/v1/betaAppLocalizations")))
        #expect(try catalog.schema(name: "BetaGroupCreateRequest")["schema"] != nil)
    }
    @Test("filters reject misspelled statuses and cannot turn absence into unsupported assertions")
    func filters() throws {
        let catalog = try OfficialAPICatalog.bundled()
        #expect(throws: OpsError.self) { _ = try catalog.filtered(scenario: "typo") }
        #expect(throws: OpsError.self) { _ = try catalog.filtered(integration: "verified") }
        #expect(throws: OpsError.self) { _ = try catalog.filtered(verification: "implemented") }
        #expect(throws: OpsError.self) { _ = try catalog.detail(method: "DELETE", path: "/v1/reviewSubmissions/{id}") }
        #expect(try !catalog.filtered(search: "betaAppLocalizations", scenario: "testflight").isEmpty)
        #expect(try catalog.filtered(method: "HEAD").isEmpty)
    }
    @Test("source and test references are bound to the generated snapshot")
    func snapshotFreshness() throws {
        let catalog = try OfficialAPICatalog.bundled()
        for (path, expected) in catalog.sourceFilesSHA256 {
            let bytes = try Data(contentsOf: root.appendingPathComponent(path))
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            #expect(hash == expected, "Regenerate the coverage snapshot after editing \(path)")
        }
        for operation in catalog.operations where operation.integration == "workflow_available" {
            #expect(!operation.clientReferences.isEmpty && !operation.workflowIDs.isEmpty)
        }
    }
    @Test("tampering, missing operations and unscoped production claims fail closed", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func integrity() throws {
        let (spec, coverage) = try resources()
        let manifest = try Data(contentsOf: root.appendingPathComponent("Sources/PellarCore/Resources/OfficialAPI/universal-verification-policy.json"))
        #expect(try OfficialAPICatalog(specData: spec, coverageData: coverage, universalPolicyData: manifest).operations.count == 1342)
        #expect(throws: OpsError.self) { _ = try OfficialAPICatalog(specData: spec + Data(" ".utf8), coverageData: coverage, universalPolicyData: manifest) }
        var object = try #require(try JSONSerialization.jsonObject(with: coverage) as? [String: Any])
        var operations = try #require(object["operations"] as? [[String: Any]])
        operations[0]["verification"] = "production_verified"; object["operations"] = operations
        #expect(throws: OpsError.self) { _ = try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: object), universalPolicyData: manifest) }
        let original = try #require(try JSONSerialization.jsonObject(with: coverage) as? [String: Any])
        var scoped = try #require(original["operations"] as? [[String: Any]])
        let index = try #require(scoped.firstIndex { $0["verification"] as? String == "synthetic" })
        var records = try #require(scoped[index]["evidence"] as? [[String: Any]])
        records[0]["operationID"] = "unrelated-operation"
        scoped[index]["evidence"] = records
        var mismatched = original; mismatched["operations"] = scoped
        #expect(throws: OpsError.self) { _ = try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: mismatched), universalPolicyData: manifest) }
        operations.removeLast(); object["operations"] = operations
        #expect(throws: OpsError.self) { _ = try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: object), universalPolicyData: manifest) }
    }
}
