import Foundation
import PellarCore
import Testing

@Suite("PPO promotion private API artifacts", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct PPOPromotionFilesTests {
    private func fixture() throws -> (APIMutationPlan, OpenAPIRequestBuilder) {
        let snapshot = PPOPromotionSnapshot(projectID: "project", policySHA256: String(repeating: "a", count: 64),
            bundleID: "example.app", appID: "app-1",
            experiment: .init(id: "experiment-1", appID: "app-1", platform: "IOS", state: "APPROVED",
                              treatments: [.init(id: "treatment-1", experimentID: "experiment-1")]),
            treatmentID: "treatment-1", version: .init(id: "version-1", appID: "app-1", platform: "IOS", state: "PREPARE_FOR_SUBMISSION"),
            mediaEffects: [.init(locale: "en-US", displayGroup: "library-iphone", kind: .screenshot,
                                 baseline: [.init(storage: .libraryAsset, value: "old")], replacement: [.init(storage: .libraryAsset, value: "new")])],
            observedAt: "2026-11-17T08:00:00Z")
        let builder = try OfficialAPICatalog.bundled().requestBuilder()
        return (try .create(input: snapshot.operationInput(), account: .individual(keyID: "synthetic"),
                            policyContext: .ppoPromotion(snapshot), at: Date(), builder: builder), builder)
    }

    @Test("the strict API file reader retains the native context and individual identity")
    func roundTrip() throws {
        let (plan, builder) = try fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("plan.json")
        try APIMutationFiles.writePlan(plan, builder: builder, to: path)
        let read = try APIMutationFiles.readPlan(at: path, builder: builder)
        #expect(read == plan)
        #expect(read.draft.account == .individual(keyID: "synthetic"))
    }

    @Test("ignored nested properties cannot survive under the original valid plan hash", arguments: [
        "/draft/policyContext/ppoPromotion/unknown",
        "/draft/policyContext/ppoPromotion/experiment/unknown",
        "/draft/policyContext/ppoPromotion/experiment/treatments/0/unknown",
        "/draft/policyContext/ppoPromotion/version/unknown",
        "/draft/policyContext/ppoPromotion/mediaEffects/0/unknown",
        "/draft/policyContext/ppoPromotion/mediaEffects/0/baseline/0/unknown",
        "/draft/policyContext/ppoPromotion/mediaEffects/0/replacement/0/unknown"
    ])
    func unknownFields(_ pointer: String) throws {
        let (plan, builder) = try fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try AssetLibraryFiles.prepareDirectory(directory)
        let raw = try JSONDecoder().decode(JSONValue.self, from: CanonicalJSON.data(for: plan))
        let parentPointer = String(pointer.dropLast("/unknown".count))
        guard case .object(var parent) = try APIJSONPointer.value(in: raw, at: parentPointer) else {
            Issue.record("Synthetic mutation parent must be an object")
            return
        }
        parent["unknown"] = true
        let mutated = try APIJSONPointer.replacing(in: raw, at: parentPointer, with: .object(parent))
        let path = directory.appendingPathComponent("plan.json")
        #expect(try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: mutated), at: path.path, replacingExisting: false))
        #expect(throws: OpsError.self) { _ = try APIMutationFiles.readPlan(at: path, builder: builder) }
    }
}
