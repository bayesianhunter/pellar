import PellarCore
import CryptoKit
import Foundation
import Testing

@Suite("Universal API proof scopes remain distinct")
struct UniversalAPIEvidenceTests {
    private let manifestPath = "Vendor/pellar-api-universal-verification-policy.json"
    private func files() throws -> (Data, [String: Any], Data) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let spec = try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"])))
        let coverage = try Data(contentsOf: root.appendingPathComponent("Sources/PellarCore/Resources/OfficialAPI/coverage.json"))
        return (spec, try #require(JSONSerialization.jsonObject(with: coverage) as? [String: Any]), try Data(contentsOf: root.appendingPathComponent(manifestPath)))
    }
    @Test("transport evidence covers all reads and active writes without granting native or production evidence")
    func scopes() throws {
        let catalog = try OfficialAPICatalog.bundled()
        #expect(try catalog.filtered(verification: "synthetic").count == 111)
        #expect(try catalog.filtered(verification: "synthetic", verificationStage: "request_construction").count == 1342)
        let wire = try catalog.filtered(verification: "synthetic", verificationStage: "transport_execution")
        let eligible = catalog.operations.filter {
            $0.method == "GET" || !$0.deprecated || $0.operationID == ProductConfiguration.legacyAvailability.rawValue
        }
        #expect(Set(wire.map(\.operationID)) == Set(eligible.map(\.operationID)))
        #expect(wire.count == 1274 && wire.filter { !$0.deprecated }.count == 1183)
        #expect(try catalog.filtered(verification: "production_verified", verificationStage: "transport_execution").isEmpty)
        let reads = try catalog.filtered(access: "read_cli"), writes = try catalog.filtered(access: "write_plan"), protected = try catalog.filtered(access: "native_workflow_required")
        let ownerOnly = try catalog.filtered(access: "owner_action_required")
        #expect(reads.count == 851 && writes.count == 441 && protected.count == 50 && ownerOnly.isEmpty)
        let generic = wire.filter { operation in
            operation.universalEvidence?.contains {
                $0.stage == "transport_execution" && $0.reference == "Tests/PellarExecutionTests/OfficialOperationDispatchTests.swift"
            } == true
        }
        let activeWrites = writes.filter { !$0.deprecated }
        #expect(Set(generic.map(\.operationID)) == Set((reads + activeWrites).map(\.operationID)))
        #expect(activeWrites.count == 386)
        #expect(reads.count + writes.count + protected.count + ownerOnly.count == 1342)
        let gaps = protected.filter { $0.integration != "workflow_available" }
        #expect(gaps.count == 14 && gaps.allSatisfy(\.deprecated))
        let promotion = try #require(protected.first { $0.operationID == "appStoreVersionPromotions_createInstance" })
        #expect(promotion.integration == "workflow_available" && promotion.universalAccess == "native_workflow_required")
        #expect(try OfficialAPIMutationPolicy.route(operationID: promotion.operationID, catalog: catalog).kind == "native_workflow_required")
    }
    @Test("wrong operation, source, stage or official snapshot cannot carry a universal proof", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func forgedRecords() throws {
        let (spec, source, manifest) = try files()
        #expect(try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: source), universalPolicyData: manifest).operations.count == 1342)
        #expect(throws: OpsError.self) { _ = try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: source), universalPolicyData: manifest + Data(" ".utf8)) }
        for (field, value) in [("operationIDs", ["unrelated-operation"] as Any), ("kind", "production"), ("stage", "native_workflow"),
                               ("sourceSHA256", String(repeating: "0", count: 64)), ("specificationSHA256", "unrelated"), ("scope", "")] {
            var policy = try #require(JSONSerialization.jsonObject(with: manifest) as? [String: Any])
            var records = try #require(policy["records"] as? [[String: Any]])
            records[0][field] = value; policy["records"] = records
            let forged = try JSONSerialization.data(withJSONObject: policy)
            var snapshot = source, hashes = try #require(source["sourceFilesSHA256"] as? [String: String])
            hashes[manifestPath] = SHA256.hash(data: forged).map { String(format: "%02x", $0) }.joined()
            snapshot["sourceFilesSHA256"] = hashes
            let coverage = try JSONSerialization.data(withJSONObject: snapshot)
            #expect(throws: OpsError.self, "\(field)") { _ = try OfficialAPICatalog(specData: spec, coverageData: coverage, universalPolicyData: forged) }
        }
    }
    @Test("coverage alone cannot claim universal evidence, even when it carries a valid record", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func coverageCannotClaimEvidence() throws {
        let (spec, source, manifest) = try files()
        var snapshot = source, operations = try #require(source["operations"] as? [[String: Any]])
        let policy = try #require(JSONSerialization.jsonObject(with: manifest) as? [String: Any])
        var claim = try #require((policy["records"] as? [[String: Any]])?.first)
        claim["operationIDs"] = nil; claim["operationID"] = operations[0]["operationID"]
        operations[0]["universalEvidence"] = [claim]
        snapshot["operations"] = operations
        let catalog = try OfficialAPICatalog(specData: spec, coverageData: JSONSerialization.data(withJSONObject: snapshot))
        #expect(try catalog.filtered(verification: "synthetic", verificationStage: "request_construction").isEmpty)
        #expect(try catalog.filtered(verification: "synthetic").count == 111)
    }
}
