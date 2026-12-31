import Foundation
import PellarCore
import Testing

@Suite("Native experiment icon intent and consent")
struct PPOIconPlanTests {
    private let identity = APICredentialIdentity.individual(keyID: "synthetic")
    private func plan(name: String = "Blue", baseline: String? = "Old", action: ProductPageAction = .setTreatmentIcon) throws -> ProductPagePlan {
        try .create(.init(createdAt: "2026-11-17T08:00:00Z", appID: "app-1", operations: [
            .init(id: "icon", action: action, name: action == .createTreatment ? "Variant" : nil,
                  experiment: .init(id: "experiment-1"), treatment: action == .setTreatmentIcon ? .init(id: "treatment-1") : nil,
                  icon: .init(name: name, baselineName: baseline, identity: identity))]))
    }
    @Test("a baseline, new icon and signer change the independently authorized scope")
    func scope() throws {
        let blue = try plan(), red = try plan(name: "Red"), changedBaseline = try plan(baseline: "Other")
        #expect(try ProductPageAuthorization.scope(plan: blue, action: .setTreatmentIcon) != ProductPageAuthorization.scope(plan: red, action: .setTreatmentIcon))
        #expect(blue.planHash != changedBaseline.planHash)
        #expect(blue.draft.operations[0].icon?.identity == identity)
    }
    @Test("empty, untrimmed and no-op icon updates are refused", arguments: ["", " Blue", "Old", "Blue\n"])
    func invalidNames(_ name: String) {
        #expect(throws: OpsError.self) { _ = try plan(name: name) }
    }
    @Test("create can select an icon but cannot pretend to replace an existing icon")
    func creation() throws {
        _ = try plan(baseline: nil, action: .createTreatment)
        #expect(throws: OpsError.self) { _ = try plan(action: .createTreatment) }
    }
    @Test("native icon plans retain their exact typed fields through the strict file reader")
    func files() throws {
        let value = try plan(), directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("icon.json")
        try ProductPageFiles.write(value, to: path)
        #expect(try ProductPageFiles.readPlan(path) == value)
    }
    @Test("generic icon authoring stays available while irreversible stop requires the native plan")
    func boundaries() throws {
        let input = APIOperationInput(operationID: "appStoreVersionExperimentTreatments_updateInstance", path: ["id": "treatment-1"],
            body: ["data": ["type": "appStoreVersionExperimentTreatments", "id": "treatment-1", "attributes": ["appIconName": "Blue"]]])
        try OfficialAPIMutationPolicy.requireGenericExecution(input: input, catalog: .bundled())
        let stop = APIOperationInput(operationID: PPOStopSelection.operationID, path: ["id": "experiment-1"],
            body: ["data": ["type": "appStoreVersionExperiments", "id": "experiment-1", "attributes": ["started": false]]])
        #expect(throws: OpsError.self) { try OfficialAPIMutationPolicy.requireGenericExecution(input: stop, catalog: .bundled()) }
    }
}
