import PellarASC
@testable import PellarCLI
import PellarCore
import Foundation
import Testing

private actor CatalogNetworkTrap: ASCTransporting {
    var calls = 0
    func send(_ request: ASCRequest) throws -> ASCResponse { calls += 1; throw URLError(.notConnectedToInternet) }
}
private actor CatalogReadFixture: ASCTransporting {
    let body: Data
    var calls = 0

    init(body: Data = Data(#"{"data":[],"links":{"self":"https://example.invalid"},"demoAccountPassword":"synthetic-private-response"}"#.utf8)) {
        self.body = body
    }

    func send(_ request: ASCRequest) -> ASCResponse {
        calls += 1
        return .init(statusCode: 200, headers: ["content-type": "application/json"], body: body)
    }
}
@Suite("Offline API catalog operator queries")
struct OfficialAPICommandTests {
    private func command(_ arguments: [String]) async throws -> Envelope {
        let lines = OutputLines(), trap = CatalogNetworkTrap()
        _ = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_CONFIG_PATH": "/not-readable", "ASC_PRIVATE_KEY_PATH": "/not-a-key"]) {
            await ASCOverrides.$transport.withValue(trap) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar", arguments: arguments + ["--json", "--non-interactive"], channels: .init(out: lines.append, err: { _ in }))
            }
        }
        #expect(await trap.calls == 0)
        return try lines.envelope()
    }
    @Test("summary, scenarios, exact schema and endpoint queries work with invalid credentials", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"), arguments: [
        ["api", "summary"], ["api", "scenarios"], ["api", "schema", "--name", "BetaGroupCreateRequest"],
        ["api", "show", "--method", "POST", "--path", "/v1/betaGroups"]])
    func offlineQueries(arguments: [String]) async throws {
        let result = try await command(arguments)
        #expect(result.ok)
        guard case .object(let data)? = result.data else { Issue.record("Missing catalog data"); return }
        #expect(data["networkRequests"] == false && data["credentialAccess"] == false)
    }
    @Test("pagination returns every result once and overflow offsets are safe")
    func paging() async throws {
        let base = ["api", "list", "--resource", "betaAppLocalizations", "--method", "GET", "--limit", "1"]
        let first = try await command(base), second = try await command(base + ["--offset", "1"])
        guard case .object(let a)? = first.data, case .object(let b)? = second.data else { Issue.record("Missing pages"); return }
        #expect(first.ok && second.ok && a["nextOffset"] == 1)
        #expect(a["items"] != b["items"])
        let beyond = try await command(base + ["--offset", String(Int.max)])
        guard case .object(let last)? = beyond.data else { Issue.record("Missing empty page"); return }
        #expect(beyond.ok && last["items"] == .array([]) && last["nextOffset"] == .null)
    }
    @Test("all published workflow command paths resolve in the real command tree")
    func workflowCommands() throws {
        for workflow in try OfficialAPICatalog.bundled().workflows {
            for path in workflow.commands {
                let components = path.split(separator: " ").map(String.init)
                #expect(components[0] == "pellar")
                let tree = try CommandCatalog.load(root: PellarCommand.self)
                _ = try CommandCatalog.resolve(Array(components.dropFirst()), in: tree)
            }
        }
    }
    @Test("wrong filters and unknown schema/operation are usage errors", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"), arguments: [
        ["api", "list", "--verification", "unknown"], ["api", "list", "--limit", "0"],
        ["api", "list", "--access", "unknown"], ["api", "list", "--verification-stage", "unknown"],
        ["api", "schema", "--name", "MadeUpSchema"], ["api", "show", "--method", "DELETE", "--path", "/v1/reviewSubmissions/{id}"]])
    func refusals(arguments: [String]) async throws {
        let result = try await command(arguments)
        #expect(!result.ok && result.error?.code == "usage_error")
    }
    @Test("universal access and verification stages do not inherit native workflow evidence")
    func universalCoverage() async throws {
        for (stage, count) in [("native_workflow", 111), ("request_construction", 1342), ("transport_execution", 1274)] {
            let result = try await command(["api", "list", "--verification-stage", stage, "--verification", "synthetic"])
            guard case .object(let data)? = result.data else { Issue.record("Missing stage result"); continue }
            #expect(result.ok && data["total"] == .int(count) && data["verificationStage"] == .string(stage))
        }
        let gaps = try await command(["api", "list", "--access", "native_workflow_required", "--integration", "not_integrated", "--limit", "100"])
        guard case .object(let data)? = gaps.data, case .array(let items)? = data["items"] else { Issue.record("Missing protected gaps"); return }
        #expect(gaps.ok && items.count == 14)
        for item in items {
            guard case .object(let value) = item else { Issue.record("Missing operation row"); continue }
            #expect(value["universalAccess"] == "native_workflow_required" && value["integration"] == "not_integrated")
            #expect(value["deprecated"] == true)
        }
        let promotion = try await command(["api", "list", "--resource", "appStoreVersionPromotions", "--access", "native_workflow_required", "--integration", "workflow_available"])
        guard case .object(let promotionData)? = promotion.data, case .array(let promotionItems)? = promotionData["items"],
              promotionItems.count == 1, case .object(let promotionRow) = promotionItems[0] else {
            Issue.record("Missing native promotion workflow"); return
        }
        #expect(promotion.ok && promotionRow["operationID"] == "appStoreVersionPromotions_createInstance")
        #expect(promotionRow["integration"] == "workflow_available" && promotionRow["universalAccess"] == "native_workflow_required")
    }
    @Test("offline operation validation neither authorizes nor echoes supplied values", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func validateInput() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let catalog = try OfficialAPICatalog.bundled()
        let operation = try #require(catalog.operations.first { $0.method == "GET" && $0.path == "/v1/apps/{id}" })
        let marker = "private-synthetic-resource-value"
        let input = APIOperationInput(operationID: operation.operationID, path: ["id": .string(marker)])
        try CanonicalJSON.data(for: input).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let result = try await command(["api", "validate", "--input", file.path])
        #expect(result.ok)
        guard case .object(let data)? = result.data else { Issue.record("Missing validation result"); return }
        #expect(data["authorized"] == false && data["validation"] == "passed")
        #expect(data["networkRequests"] == false && data["credentialAccess"] == false)
        #expect(!EnvelopeEncoding.encode(result).contains(marker))
        try Data(#"{"operationID":"unknown","body":{"demoAccountPassword":"do-not-echo-this"}}"#.utf8).write(to: file)
        let rejected = try await command(["api", "validate", "--input", file.path])
        #expect(!rejected.ok && !EnvelopeEncoding.encode(rejected).contains("do-not-echo-this"))
    }
    @Test("explicit reads save private raw responses without stdout disclosure or replacement", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func readArtifact() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("request.json"), output = directory.appendingPathComponent("response.json")
        let operation = try #require(try OfficialAPICatalog.bundled().operations.first { $0.method == "GET" && $0.path == "/v1/apps" })
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: APIOperationInput(operationID: operation.operationID)), at: input.path, replacingExisting: false)
        let fixture = CatalogReadFixture()
        for attempt in 0...1 {
            let lines = OutputLines()
            _ = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent"]) {
                await ASCOverrides.$transport.withValue(fixture) {
                    await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                        arguments: ["api", "read", "--input", input.path, "--output", output.path, "--json", "--non-interactive"],
                        channels: .init(out: lines.append, err: { _ in }))
                }
            }
            let result = try lines.envelope()
            #expect(result.ok == (attempt == 0))
            #expect(!EnvelopeEncoding.encode(result).contains("synthetic-private-response"))
        }
        #expect(await fixture.calls == 1)
        #expect(try String(contentsOf: output, encoding: .utf8).contains("synthetic-private-response"))
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
    }

    private static let link: JSONValue = ["self": "https://example.invalid"]
    private static let nullCases: [(name: String, operation: String, body: JSONValue, nulls: [String]?)] = [
        ("collection attributes", "apps_getCollection",
         ["data": [["type": "apps", "id": "1", "attributes": ["name": "synthetic-private", "accessibilityUrl": .null]]], "links": link],
         ["/data/0/attributes/accessibilityUrl"]),
        ("relationship linkage", "subscriptions_introductoryOffers_getToManyRelated",
         ["data": [["type": "subscriptionIntroductoryOffers", "id": "1", "attributes": ["offerMode": "FREE_TRIAL", "endDate": .null],
                    "relationships": ["subscriptionPricePoint": ["data": .null]]]], "links": link],
         ["/data/0/attributes/endDate", "/data/0/relationships/subscriptionPricePoint/data"]),
        ("included resource", "apps_appStoreVersions_getToManyRelated",
         ["data": [["type": "appStoreVersions", "id": "1", "attributes": ["usesIdfa": .null]]],
          "included": [["type": "apps", "id": "1", "attributes": ["subscriptionStatusUrl": .null]]], "links": link],
         ["/data/0/attributes/usesIdfa", "/included/0/attributes/subscriptionStatusUrl"]),
        ("no related resource", "appStoreVersions_routingAppCoverage_getToOneRelated", ["data": .null, "links": link], ["/data"]),
        ("no linkage", "appStoreVersions_routingAppCoverage_getToOneRelationship", ["data": .null, "links": link], ["/data"]),
        ("missing instance", "apps_getInstance", ["data": .null, "links": link], nil),
        ("null row", "apps_getCollection", ["data": [.null], "links": link], nil),
        ("null identifier", "apps_getCollection", ["data": [["type": "apps", "id": .null]], "links": link], nil),
        ("wrong type", "apps_getCollection",
         ["data": [["type": "apps", "id": "1", "attributes": ["name": 7, "accessibilityUrl": .null]]], "links": link], nil),
        ("unknown value", "subscriptions_prices_getToManyRelated",
         ["data": [["type": "subscriptionPrices", "id": "1", "attributes": ["startDate": .null, "planType": "INVALID"]]], "links": link], nil),
    ]
    @Test("optional nulls and an absent related resource are reported, every other mismatch fails",
          .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"),
          arguments: nullCases.map(\.name))
    func nullFields(name: String) async throws {
        let example = try #require(Self.nullCases.first { $0.name == name })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("request.json"), output = directory.appendingPathComponent("response.json")
        let request = APIOperationInput(operationID: example.operation, path: example.operation == "apps_getCollection" ? [:] : ["id": "1"])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: request), to: input.path)
        let bytes = try CanonicalJSON.data(for: example.body), fixture = CatalogReadFixture(body: bytes), lines = OutputLines()
        let code = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent"]) {
            await ASCOverrides.$transport.withValue(fixture) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: ["api", "read", "--input", input.path, "--output", output.path, "--json", "--non-interactive"],
                    channels: .init(out: lines.append, err: { _ in }))
            }
        }
        let result = try lines.envelope(), data = try #require(result.data)
        #expect(code == 0 && result.ok && data[ads: "remoteWrites"] == false)
        #expect(data[ads: "schemaValidation"] == (example.nulls == nil ? "failed" : "passed_with_compatibility"))
        #expect(data[ads: "schemaCompatibility"] == (example.nulls.map { ["omittedNullFields": .array($0.map(JSONValue.string))] } ?? .null))
        #expect(!EnvelopeEncoding.encode(result).contains("synthetic-private"))
        #expect(try Data(contentsOf: output) == bytes)
        #expect(await fixture.calls == 1)
    }
    @Test("only legacy operation hints accept untagged team identities and honor newer evidence")
    func oldOperationHints() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json").path
        let app = "6400000001"
        let dir = try root.appendingPathComponent(".pellar-access").appendingPathComponent(CanonicalJSON.sha256(of: [config, app]))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let identity: JSONValue = ["issuerID": "issuer", "keyID": "TEAMKEY001"]
        #expect(throws: OpsError.self) { try JSONDecoder().decode(APICredentialIdentity.self, from: CanonicalJSON.data(for: identity)) }
        let signer = APICredentialIdentity.team(issuerID: "issuer", keyID: "TEAMKEY001")
        let op = "apps_searchKeywords_getToManyRelated"
        func legacy(_ name: String, _ id: JSONValue, _ status: Int) throws {
            let row: JSONValue = ["app": .string(app), "operation": .string(op), "identity": id,
                                  "status": .int(status), "observedAt": .double(20.25)]
            try SecureLocalFile.writePrivate(CanonicalJSON.data(for: row), to: dir.appendingPathComponent(name + ".json").path)
        }
        try ASCOverrides.$environment.withValue(["HOME": root.path, "PELLAR_CONFIG": config]) {
            try legacy("legacy", identity, 403)
            try legacy("other", ["issuerID": "other", "keyID": "TEAMKEY001"], 200)
            #expect(try OperationAccess.denials(app: app).map(\.identity) == [signer])
            let flags = try ASCCredentialOptions.parse(["--issuer-id", "issuer", "--key-id", "TEAMKEY001"])
            #expect(try OperationAccess.deniedOperations(app: app, project: nil, credentials: flags) == [op])
            for (time, hidden) in [(10.0, true), (20.25, true), (21.0, false)] {
                try OperationAccess(app: app, operation: op, identity: signer,
                                    observedAt: Date(timeIntervalSinceReferenceDate: time), status: 200).record()
                #expect(try OperationAccess.denials(app: app).isEmpty == !hidden)
            }
            try legacy("bad", ["keyID": "TEAMKEY001"], 403)
            #expect(throws: OpsError.self) { try OperationAccess.denials(app: app) }
        }
    }
}
