import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing

private actor EmbeddedRelationshipWire: ASCTransporting {
    let parent: JSONValue
    private(set) var requests: [ASCRequest] = []
    init(_ parent: JSONValue) { self.parent = parent }

    func send(_ request: ASCRequest) throws -> ASCResponse {
        requests.append(request)
        if request.method == "GET" { return try configurationReadResponse(parent) }
        return .init(statusCode: 204)
    }
}

@Suite("Embedded Game Center relationship evidence",
       .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct GameCenterRelationshipObservationTests {
    private func observed(_ operationID: String, path: String, input data: JSONValue,
                          relationship: JSONValue, parentID: String = "parent", parentType: String? = nil) async throws -> Bool {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let name = String(operationID.split(separator: "_")[1])
        let parent: JSONValue = ["type": .string(parentType ?? String(path.split(separator: "/")[1])),
                                 "id": .string(parentID), "relationships": .object([name: relationship])]
        let wire = EmbeddedRelationshipWire(parent)
        let input = APIOperationInput(operationID: operationID, path: ["id": "parent"], body: ["data": data])
        let route = try #require(try APIMutationReadback.resolve(input, catalog: catalog))
        #expect(route.kind == .embeddedRelationship && route.path == path + "/{id}")
        let account = APICredentialIdentity.individual(keyID: "SYNTHKEY01")
        let now = Date(), formatter = ISO8601DateFormatter()
        let plan = try APIMutationPlan.create(input: input, account: account, at: now, builder: builder, readback: route)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = APIMutationJournalStore(url: root.appendingPathComponent("run.jsonl"), builder: builder)
        let run = try store.start(plan: plan, at: now)
        let grant = APIMutationAuthorization(planHash: plan.planHash, runID: run.runID,
            authorizationID: "synthetic-consent", confirmationText: "Apply the synthetic Game Center relationship",
            authorizedAt: formatter.string(from: now), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
        let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog)
        let result = try await engine.apply(plan: plan, authorization: grant, store: store)
        let facts = try await OfficialMutationObservation.read(plan: plan, identity: account, transport: wire, catalog: catalog)
        let journal = try store.recordObservation(plan: plan, journal: result.journal, facts: facts, at: Date())
        let requests = await wire.requests
        #expect(requests.map(\.method) == [route.method, "GET"])
        #expect(requests.map(\.path) == [path + "/parent/relationships/" + name, path + "/parent"])
        var query: [String: JSONValue] = ["include": [.string(name)]]
        if case .array = data { query["limit[\(name)]"] = 50 }
        let read = try #require(catalog.operations.first { $0.method == "GET" && $0.path == route.path })
        let prepared = try builder.prepare(.init(operationID: read.operationID, path: input.path, query: query))
        #expect(try requests.last == ASCRequest(prepared: prepared))
        #expect(journal.businessReadbackVerified == (facts["state"] == "matched"))
        return journal.businessReadbackVerified
    }

    @Test("The updated parent must report the exact to-one linkage", arguments: [
        ("gameCenterAchievementsV2_activity_updateToOneRelationship", "/v2/gameCenterAchievements", "gameCenterActivities"),
        ("gameCenterLeaderboardsV2_activity_updateToOneRelationship", "/v2/gameCenterLeaderboards", "gameCenterActivities"),
        ("gameCenterLeaderboardsV2_challenge_updateToOneRelationship", "/v2/gameCenterLeaderboards", "gameCenterChallenges"),
        ("gameCenterChallenges_leaderboardV2_updateToOneRelationship", "/v1/gameCenterChallenges", "gameCenterLeaderboards"),
    ])
    func single(_ operation: String, path: String, type: String) async throws {
        let item: JSONValue = ["type": .string(type), "id": "one"]
        #expect(try await observed(operation, path: path, input: item, relationship: ["data": item]))
        #expect(try await !observed(operation, path: path, input: item, relationship: ["data": item], parentID: "wrong"))
        #expect(try await !observed(operation, path: path, input: item, relationship: ["data": ["type": .string(type), "id": "wrong"]]))
    }

    @Test("Addition and removal inspect the entire named relationship", arguments: [
        ("achievementsV2", "gameCenterAchievements"), ("leaderboardsV2", "gameCenterLeaderboards"),
    ])
    func membership(name: String, type: String) async throws {
        let item: JSONValue = ["type": .string(type), "id": "one"]
        let other: JSONValue = ["type": .string(type), "id": "other"]
        let path = "/v1/gameCenterActivities"
        let create = "gameCenterActivities_\(name)_createToManyRelationship"
        let delete = "gameCenterActivities_\(name)_deleteToManyRelationship"
        let both: JSONValue = ["data": [other, item], "meta": ["paging": ["total": 2, "limit": 50]]]
        let remaining: JSONValue = ["data": [other], "meta": ["paging": ["total": 1, "limit": 50]]]
        #expect(try await observed(create, path: path, input: [item], relationship: both))
        #expect(try await !observed(create, path: path, input: [item], relationship: remaining))
        #expect(try await observed(delete, path: path, input: [item], relationship: remaining))
        #expect(try await !observed(delete, path: path, input: [item], relationship: both))
    }

    @Test("Replacement needs the exact ordered app versions, including an explicit empty list")
    func replace() async throws {
        let first: JSONValue = ["type": "appStoreVersions", "id": "one"]
        let second: JSONValue = ["type": "appStoreVersions", "id": "two"]
        let path = "/v1/gameCenterDetails"
        let operation = "gameCenterDetails_challengesMinimumPlatformVersions_replaceToManyRelationship"
        let full: JSONValue = ["data": [first, second], "meta": ["paging": ["total": 2, "limit": 50]]]
        let empty: JSONValue = ["data": [], "meta": ["paging": ["total": 0, "limit": 50]]]
        #expect(try await observed(operation, path: path, input: [first, second], relationship: full))
        #expect(try await !observed(operation, path: path, input: [second, first], relationship: full))
        #expect(try await observed(operation, path: path, input: [], relationship: empty))
    }

    @Test("Partial, duplicate or unrelated linkage cannot prove removal")
    func incomplete() async throws {
        let item: JSONValue = ["type": "gameCenterAchievements", "id": "one"]
        let other: JSONValue = ["type": "gameCenterAchievements", "id": "other"]
        let path = "/v1/gameCenterActivities"
        let operation = "gameCenterActivities_achievementsV2_deleteToManyRelationship"
        let invalid: [JSONValue] = [
            ["data": []],
            ["data": [], "meta": ["paging": ["limit": 50]]],
            ["data": [], "meta": ["paging": ["total": 1, "limit": 50]]],
            ["data": [], "meta": ["paging": ["total": 0, "limit": 50, "nextCursor": "next"]]],
            ["data": [], "meta": ["paging": ["total": 0, "limit": 50]], "links": ["next": "next"]],
            ["data": [other, other], "meta": ["paging": ["total": 2, "limit": 50]]],
            ["data": [["type": "apps", "id": "other"]], "meta": ["paging": ["total": 1, "limit": 50]]],
        ]
        for relationship in invalid {
            #expect(try await !observed(operation, path: path, input: [item], relationship: relationship))
        }
        #expect(try await !observed(operation, path: path, input: [item],
            relationship: ["data": [], "meta": ["paging": ["total": 0, "limit": 50]]], parentType: "apps"))
    }
}
