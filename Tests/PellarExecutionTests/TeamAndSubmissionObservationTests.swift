import Foundation
@testable import PellarASC
import PellarCore
@testable import PellarExecution
import Testing

private struct TeamAndSubmissionWire: ASCTransporting {
    let input: APIOperationInput
    let method: String
    let path: String
    var reads: [String: JSONValue]
    var missing = false

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method == "GET" {
            if missing && request.path == path {
                return .init(statusCode: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND"}]}"#.utf8))
            }
            let data = try #require(reads[request.path])
            return try configurationReadResponse(data)
        }
        #expect(request.method == method && request.path == path)
        let sent = try request.body.map { try CanonicalJSON.value(from: $0) }
        #expect(sent == input.body)
        if method == "DELETE" || path.contains("/relationships/") { return .init(statusCode: 204) }
        let type = try #require(input.body?["data"]?["type"])
        let receipt: JSONValue = ["data": ["type": type, "id": "target"]]
        return .init(statusCode: method == "POST" ? 201 : 200, body: try CanonicalJSON.data(for: receipt))
    }

    func matches(createdID: String? = "target") async throws -> Bool {
        let reader = try ProtectedAPIReader(transport: self, catalog: .bundled(), requirePageEvidence: true)
        return try await keyAuthorizedMatches(input, reader: reader, createdID: createdID)
    }
}

private struct VisibleAppsPages: ASCTransporting {
    let scenario: String

    func send(_ request: ASCRequest) throws -> ASCResponse {
        if request.method == "DELETE" {
            #expect(request.path == "/v1/users/target/relationships/visibleApps")
            return .init(statusCode: 204)
        }
        #expect(request.method == "GET")
        if request.path == "/v1/users/target" {
            return try configurationReadResponse(["type": "users", "id": "target", "attributes": ["allAppsVisible": false]])
        }
        #expect(request.path == "/v1/users/target/visibleApps")
        let path = "https://api.appstoreconnect.apple.com" + request.path
        let next = path + "?cursor=A%2BB"
        let document: JSONValue
        if request.preparedTarget?.query?.contains("cursor=") == true {
            #expect(request.preparedTarget?.query?.contains("cursor=A%2BB") == true)
            document = ["data": [], "links": ["self": .string(scenario == "wrong-tail" ? path : next)]]
        } else {
            switch scenario {
            case "tail-as-first":
                document = ["data": [], "links": ["self": .string(next)]]
            case "wrong-resource-with-total":
                document = ["data": [], "links": ["self": .string(path + "/other")], "meta": ["paging": ["total": 0]]]
            case "duplicate":
                document = ["data": [], "links": ["self": .string(next + "&cursor=more")]]
            default:
                let declared: JSONValue = scenario == "conflict" ? "different" : "A+B"
                document = ["data": [["type": "apps", "id": "other"]], "links": ["self": .string(path), "next": .string(next)],
                            "meta": ["paging": ["limit": 200, "nextCursor": declared]]]
            }
        }
        return .init(statusCode: 200, body: try CanonicalJSON.data(for: document))
    }
}

@Suite("Team access and standalone product submissions", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil,
    "Requires the pinned external Apple schema"))
struct TeamAndSubmissionObservationTests {
    private let app: JSONValue = ["type": "apps", "id": "app"]
    private let other: JSONValue = ["type": "apps", "id": "other"]

    @Test("Access removal requires a consistent chain of pages", arguments: [
        "matching", "conflict", "wrong-tail", "tail-as-first", "wrong-resource-with-total", "duplicate",
    ])
    func removalPages(_ scenario: String) async throws {
        let input = APIOperationInput(operationID: "users_visibleApps_deleteToManyRelationship",
            path: ["id": "target"], body: ["data": [app]])
        let wire = VisibleAppsPages(scenario: scenario)
        if scenario == "matching" {
            let facts = try await applyProductConfiguration(input, transport: wire)
            #expect(facts["state"] == "matched")
        } else {
            await #expect(throws: OpsError.self) { _ = try await applyProductConfiguration(input, transport: wire) }
        }
    }

    @Test("Invitations and user updates verify roles, flags and exact app access without exposing personal details", arguments: [true, false])
    func member(invitation: Bool) async throws {
        let type = invitation ? "userInvitations" : "users"
        let path = "/v1/" + type + "/target"
        var attributes: [String: JSONValue] = ["roles": ["DEVELOPER", "MARKETING"], "provisioningAllowed": false, "allAppsVisible": false]
        if invitation {
            attributes["firstName"] = "Test"
            attributes["lastName"] = "User"
            attributes["email"] = "synthetic@example.invalid"
        }
        var data: [String: JSONValue] = ["type": .string(type), "attributes": .object(attributes),
            "relationships": ["visibleApps": ["data": [app]]]]
        if !invitation { data["id"] = "target" }
        let input = APIOperationInput(operationID: type + (invitation ? "_createInstance" : "_updateInstance"),
            path: invitation ? [:] : ["id": "target"], body: ["data": .object(data)])
        attributes["roles"] = ["MARKETING", "DEVELOPER"]
        let row: JSONValue = ["type": .string(type), "id": "target", "attributes": .object(attributes)]
        var wire = TeamAndSubmissionWire(input: input, method: invitation ? "POST" : "PATCH", path: invitation ? "/v1/userInvitations" : path,
            reads: [path: row, path + "/visibleApps": [app]])
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched")
        #expect(try !CanonicalJSON.string(for: facts).contains("@"))
        if invitation { #expect(try await !wire.matches(createdID: nil)) }
        for field in attributes.keys {
            wire.reads[path] = try APIJSONPointer.replacing(in: row, at: "/attributes/" + field, with: .null)
            #expect(try await !wire.matches())
        }
        wire.reads[path] = row
        wire.reads[path + "/visibleApps"] = [app, other]
        #expect(try await !wire.matches())
    }

    @Test("User and invitation removal require a not-found result on the exact resource", arguments: ["users", "userInvitations"])
    func removal(_ type: String) async throws {
        let path = "/v1/" + type + "/target"
        let input = APIOperationInput(operationID: type + "_deleteInstance", path: ["id": "target"])
        var wire = TeamAndSubmissionWire(input: input, method: "DELETE", path: path,
            reads: [path: ["type": .string(type), "id": "target"]], missing: true)
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched")
        wire.missing = false
        #expect(try await !wire.matches())
    }

    @Test("Visible app operations check membership, absence or exact replacement and reject global access",
          arguments: [("create", "POST"), ("delete", "DELETE"), ("replace", "PATCH")])
    func visibility(action: String, method: String) async throws {
        let input = APIOperationInput(operationID: "users_visibleApps_" + action + "ToManyRelationship",
            path: ["id": "target"], body: ["data": [app]])
        let user = "/v1/users/target", apps = user + "/visibleApps"
        let row: JSONValue = ["type": "users", "id": "target", "attributes": ["allAppsVisible": false]]
        let visible: JSONValue = action == "create" ? [app, other] : action == "delete" ? [other] : [app]
        var wire = TeamAndSubmissionWire(input: input, method: method, path: user + "/relationships/visibleApps", reads: [user: row, apps: visible])
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched")
        wire.reads[apps] = action == "create" ? [other] : [app, other]
        #expect(try await !wire.matches())
        wire.reads[apps] = visible
        wire.reads[user] = try APIJSONPointer.replacing(in: row, at: "/attributes/allAppsVisible", with: true)
        #expect(try await !wire.matches())
    }

    @Test("Standalone submissions match only a target currently waiting for review or in review",
          arguments: ["inAppPurchase", "subscription", "subscriptionGroup"])
    func submission(_ product: String) async throws {
        let iap = product == "inAppPurchase", group = product == "subscriptionGroup"
        let type = product + "Submissions", relationship = iap ? "inAppPurchaseV2" : product
        let input = APIOperationInput(operationID: type + "_createInstance", body: ["data": [
            "type": .string(type), "relationships": [relationship: ["data": ["type": .string(product + "s"), "id": "item"]]],
        ]])
        let path = (iap ? "/v2/" : "/v1/") + product + "s/item" + (group ? "/versions" : "")
        func row(_ state: String, _ id: String = "item") -> JSONValue {
            ["type": .string(group ? "subscriptionGroupVersions" : product + "s"), "id": .string(id), "attributes": ["state": .string(state)]]
        }
        var wire = TeamAndSubmissionWire(input: input, method: "POST", path: "/v1/" + type,
            reads: [path: group ? [row("IN_REVIEW"), row("APPROVED", "past")] : row("WAITING_FOR_REVIEW")])
        let facts = try await applyProductConfiguration(input, transport: wire)
        #expect(facts["state"] == "matched")
        wire.reads[path] = group ? [row("APPROVED")] : row("APPROVED")
        #expect(try await !wire.matches())
        if group {
            wire.reads[path] = [row("IN_REVIEW"), row("PREPARE_FOR_SUBMISSION", "draft")]
            #expect(try await !wire.matches())
        }
    }
}
