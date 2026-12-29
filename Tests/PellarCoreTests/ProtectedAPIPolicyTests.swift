import PellarCore
import Foundation
import Testing

@Suite("Fixed protected operation input and raw-route boundaries")
struct ProtectedAPIPolicyTests {
    private func input(_ action: ProtectedAPIAction, ids: [String] = ["member-1"], query: [String: JSONValue] = [:]) -> APIOperationInput {
        if action == .createInternalTester {
            let groups: [JSONValue] = ids.map { ["id": .string($0), "type": "betaGroups"] }
            return .init(operationID: action.operationID, query: query, body: ["data": ["type": "betaTesters",
                "attributes": ["email": "synthetic@example.invalid"], "relationships": ["betaGroups": ["data": .array(groups)]]]])
        }
        if action == .createDraftVersion {
            let target = try! AppStoreDraftTarget(appID: "app-1", marketingVersion: "1.1", platform: "IOS")
            let value = target.operationInput()
            return .init(operationID: value.operationID, query: query, body: value.body)
        }
        let body: JSONValue?
        if let type = action.relationshipType {
            let members: [JSONValue] = ids.map { ["id": .string($0), "type": .string(type)] }
            body = ["data": action == .bindAppClip || action == .bindAppClipVersion ? members[0] : .array(members)]
        } else { body = nil }
        return .init(operationID: action.operationID, path: ["id": "target-1"], query: query, body: body)
    }
    @Test("ordinary grants cannot enter any fixed protected operation", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"), arguments: ProtectedAPIAction.allCases)
    func routes(_ action: ProtectedAPIAction) throws {
        let catalog = try OfficialAPICatalog.bundled(), value = input(action)
        _ = try catalog.requestBuilder().prepare(value)
        #expect(try OfficialAPIMutationPolicy.route(input: value, catalog: catalog).kind == "native_workflow_required")
        #expect(throws: OpsError.self) { try OfficialAPIMutationPolicy.requireGenericExecution(input: value, catalog: catalog) }
        #expect(throws: OpsError.self) { _ = try action.resourceIDs(input: input(action, query: ["limit": 1])) }
    }
    @Test("first invitation accepts only one email and one group with no inline changes")
    func invitationScope() throws {
        let action = ProtectedAPIAction.createInternalTester
        let value = input(action)
        #expect(try action.resourceIDs(input: value) == ["member-1"])
        for ids in [[], ["one", "two"], ["bad/id"]] {
            #expect(throws: OpsError.self) { _ = try action.resourceIDs(input: input(action, ids: ids)) }
        }
        guard case .object(let root)? = value.body, case .object(let data)? = root["data"] else { Issue.record("missing invitation"); return }
        for email in ["", "a@b,c@d", "two@@example.invalid", "first last@example.invalid", "a@b\n"] {
            var invalid = data
            invalid["attributes"] = ["email": .string(email)]
            #expect(throws: OpsError.self) { _ = try InternalTesterInvitation(input: .init(operationID: action.operationID, body: ["data": .object(invalid)])) }
        }
        for key in ["attributes", "relationships"] {
            var invalid = data
            guard case .object(var nested)? = data[key] else { Issue.record("missing object"); return }
            if key == "attributes" { nested["firstName"] = "Unexpected" }
            else { nested["builds"] = ["data": [["type": "builds", "id": "build-1"]]] }
            invalid[key] = .object(nested)
            #expect(throws: OpsError.self) { _ = try InternalTesterInvitation(input: .init(operationID: action.operationID, body: ["data": .object(invalid)])) }
        }
    }
    @Test("relationship members cannot hide new resources, duplicate IDs or changed ordering", arguments: [ProtectedAPIAction.addGroupTesters, .addTesterGroups, .addTesterBuilds, .addBuildGroups, .addBuildTesters])
    func relationshipMembers(_ action: ProtectedAPIAction) throws {
        #expect(throws: OpsError.self) { _ = try action.resourceIDs(input: input(action, ids: ["same", "same"])) }
        #expect(throws: OpsError.self) { _ = try action.resourceIDs(input: input(action, ids: ["b", "a"])) }
        let body: JSONValue = ["data": [["type": .string(action.relationshipType!), "id": "member", "attributes": ["name": "Inline"]]]]
        #expect(throws: OpsError.self) { _ = try action.resourceIDs(input: .init(operationID: action.operationID, path: ["id": "target"], body: body)) }
    }
    @Test("App Clip inline binding and clearing cannot bypass the version gate", arguments: [false, true])
    func inlineAppClip(clearing: Bool) throws {
        let catalog = try OfficialAPICatalog.bundled()
        let linkage: JSONValue = clearing ? .null : ["type": "appStoreVersions", "id": "version-1"]
        let value = APIOperationInput(operationID: "appClipDefaultExperiences_createInstance", body: ["data": ["type": "appClipDefaultExperiences",
            "relationships": ["appClip": ["data": ["type": "appClips", "id": "clip-1"]], "releaseWithAppStoreVersion": ["data": linkage]]]])
        #expect(throws: OpsError.self) { try OfficialAPIMutationPolicy.requireGenericExecution(input: value, catalog: catalog) }
        let separate = APIOperationInput(operationID: "appClipDefaultExperiences_createInstance", body: ["data": ["type": "appClipDefaultExperiences", "relationships": ["appClip": ["data": ["type": "appClips", "id": "clip-1"]]]]])
        try OfficialAPIMutationPolicy.requireGenericExecution(input: separate, catalog: catalog)
    }
}

@Suite("Standalone App Store draft payload scope")
struct AppStoreDraftTargetTests {
    @Test("malformed version strings are refused before credential or network access", arguments: ["", "1.2.3.4", "next", "1.9.3\n", "1.9.3/other"])
    func invalidVersion(_ number: String) {
        #expect(throws: OpsError.self) { _ = try AppStoreDraftTarget(appID: "app-1", marketingVersion: number, platform: "IOS") }
    }

    private func object(_ value: JSONValue?) -> [String: JSONValue]? { if case .object(let object)? = value { return object }; return nil }
    @Test("release policy, build binding and inline authoring cannot enter draft creation", arguments: ["build", "releaseType", "earliestReleaseDate", "appStoreVersionLocalizations"])
    func extraFields(_ key: String) throws {
        let target = try AppStoreDraftTarget(appID: "app-1", marketingVersion: "1.9.3", platform: "IOS")
        let input = target.operationInput()
        var root = try #require(object(input.body))
        var data = try #require(object(root["data"]))
        if key == "build" || key == "appStoreVersionLocalizations" {
            var rels = try #require(object(data["relationships"])); rels[key] = ["data": ["id": "other", "type": "builds"]]; data["relationships"] = .object(rels)
        } else {
            var attrs = try #require(object(data["attributes"])); attrs[key] = "MANUAL"; data["attributes"] = .object(attrs)
        }
        root["data"] = .object(data)
        #expect(throws: OpsError.self) { _ = try AppStoreDraftTarget(input: .init(operationID: input.operationID, body: .object(root))) }
    }
}
