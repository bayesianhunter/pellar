import PellarCore
import Foundation
import Testing

@Suite("Universal API proof scopes remain distinct")
struct UniversalAPIEvidenceTests {
    private func files() throws -> (Data, [String: Any], Data) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PellarCore/Resources/OfficialAPI")
        let spec = try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"])))
        let coverage = try Data(contentsOf: root.appendingPathComponent("coverage.json"))
        return (spec, try #require(JSONSerialization.jsonObject(with: coverage) as? [String: Any]), try Data(contentsOf: root.appendingPathComponent("universal-verification-policy.json")))
    }
    @Test("every construction record is exact while only eighteen wire operations have synthetic execution records")
    func scopes() throws {
        let catalog = try OfficialAPICatalog.bundled()
        #expect(try catalog.filtered(verification: "synthetic").count == 37)
        #expect(try catalog.filtered(verification: "synthetic", verificationStage: "request_construction").count == 1342)
        let wire = try catalog.filtered(verification: "synthetic", verificationStage: "transport_execution")
        #expect(Set(wire.map(\.operationID)) == Set(ProtectedAPIAction.allCases.map(\.operationID)).union(["apps_getCollection", "webhooks_updateInstance", "betaTesters_createInstance", "appStoreVersionPhasedReleases_createInstance", "appStoreVersionPhasedReleases_updateInstance", "appStoreVersionPhasedReleases_deleteInstance"]))
        #expect(try catalog.filtered(verification: "production_verified", verificationStage: "transport_execution").isEmpty)
        let reads = try catalog.filtered(access: "read_cli"), writes = try catalog.filtered(access: "write_plan"), protected = try catalog.filtered(access: "native_workflow_required")
        let ownerOnly = try catalog.filtered(access: "owner_action_required")
        #expect(reads.count == 851 && writes.count == 376 && protected.count == 52 && ownerOnly.count == 63)
        #expect(reads.count + writes.count + protected.count + ownerOnly.count == 1342)
        let gaps = protected.filter { $0.integration != "workflow_available" }
        #expect(gaps.count == 17 && gaps.filter(\.deprecated).count == 14)
        #expect(Set(gaps.filter { !$0.deprecated }.map(\.operationID)) == [
            "inAppPurchaseSubmissions_createInstance", "subscriptionSubmissions_createInstance",
            "subscriptionGroupSubmissions_createInstance",
        ])
        let promotion = try #require(protected.first { $0.operationID == "appStoreVersionPromotions_createInstance" })
        #expect(promotion.integration == "workflow_available" && promotion.universalAccess == "native_workflow_required")
        #expect(try OfficialAPIMutationPolicy.route(operationID: promotion.operationID, catalog: catalog).kind == "native_workflow_required")
    }
    @Test("wrong operation, source, stage or official snapshot cannot carry a universal proof", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func forgedRecords() throws {
        let (spec, source, manifest) = try files()
        let original = try #require(source["operations"] as? [[String: Any]])
        #expect(try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: source), universalPolicyData: manifest).operations.count == 1342)
        #expect(throws: OpsError.self) { _ = try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: source), universalPolicyData: manifest + Data(" ".utf8)) }
        for field in ["operationID", "sourceSHA256", "specificationSHA256", "stage", "valid_stage_swap"] {
            var snapshot = source, operations = original
            var evidence = try #require(operations[0]["universalEvidence"] as? [[String: Any]])
            if field == "valid_stage_swap" { evidence[0]["stage"] = "transport_execution" }
            else { evidence[0][field] = "unrelated-proof" }
            operations[0]["universalEvidence"] = evidence; snapshot["operations"] = operations
            let coverage = try JSONSerialization.data(withJSONObject: snapshot)
            #expect(throws: OpsError.self) { _ = try OfficialAPICatalog(specData: spec, coverageData: coverage, universalPolicyData: manifest) }
        }
    }
    @Test("older catalogs without universal evidence remain readable and do not gain synthetic status", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func oldShape() throws {
        let (spec, source, _) = try files()
        var snapshot = source, operations = try #require(source["operations"] as? [[String: Any]])
        for index in operations.indices { operations[index].removeValue(forKey: "universalEvidence") }
        snapshot["operations"] = operations
        let catalog = try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: snapshot))
        #expect(try catalog.filtered(verification: "synthetic", verificationStage: "request_construction").isEmpty)
        #expect(try catalog.filtered(verification: "synthetic").count == 37)
    }
}
