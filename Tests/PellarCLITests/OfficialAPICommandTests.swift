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
        for (stage, count) in [("native_workflow", 44), ("request_construction", 1342), ("transport_execution", 18)] {
            let result = try await command(["api", "list", "--verification-stage", stage, "--verification", "synthetic"])
            guard case .object(let data)? = result.data else { Issue.record("Missing stage result"); continue }
            #expect(result.ok && data["total"] == .int(count) && data["verificationStage"] == .string(stage))
        }
        let gaps = try await command(["api", "list", "--access", "native_workflow_required", "--integration", "not_integrated", "--limit", "100"])
        guard case .object(let data)? = gaps.data, case .array(let items)? = data["items"] else { Issue.record("Missing protected gaps"); return }
        #expect(gaps.ok && items.count == 17)
        var activeGaps = Set<String>()
        var deprecatedGaps = 0
        for item in items {
            guard case .object(let value) = item else { Issue.record("Missing operation row"); continue }
            #expect(value["universalAccess"] == "native_workflow_required" && value["integration"] == "not_integrated")
            if value["deprecated"] == false, case .string(let id)? = value["operationID"] { activeGaps.insert(id) }
            if value["deprecated"] == true { deprecatedGaps += 1 }
        }
        #expect(activeGaps == ["inAppPurchaseSubmissions_createInstance", "subscriptionSubmissions_createInstance",
            "subscriptionGroupSubmissions_createInstance"])
        #expect(deprecatedGaps == 14)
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

    @Test("app detail reads tolerate known null fields only when the rest of the response validates",
          .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"), arguments: [
              ("apps_getInstance", false, "passed_with_compatibility"),
              ("apps_getInstance", true, "failed"),
              ("apps_getCollection", false, "failed"),
          ])
    func appDetailNulls(operation: String, invalidName: Bool, expected: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let appID: JSONValue = "6400000001"
        let isDetail = operation == "apps_getInstance"
        let fields = ["accessibilityUrl", "subscriptionStatusUrl", "subscriptionStatusUrlForSandbox",
                      "subscriptionStatusUrlVersion", "subscriptionStatusUrlVersionForSandbox"]
        var attributes = Dictionary(uniqueKeysWithValues: fields.map { ($0, JSONValue.null) })
        attributes["name"] = invalidName ? .int(7) : "synthetic-private-app-name"
        let app: JSONValue = ["id": appID, "type": "apps", "attributes": .object(attributes)]
        let response: JSONValue = ["data": isDetail ? app : .array([app]), "links": ["self": "https://example.invalid"]]
        let bytes = try CanonicalJSON.data(for: response)
        let fixture = CatalogReadFixture(body: bytes)
        let input = directory.appendingPathComponent("request.json"), output = directory.appendingPathComponent("response.json")
        let request = APIOperationInput(operationID: operation, path: isDetail ? ["id": appID] : [:])
        try SecureLocalFile.publishPrivate(CanonicalJSON.data(for: request), at: input.path, replacingExisting: false)

        let lines = OutputLines()
        let code = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent"]) {
            await ASCOverrides.$transport.withValue(fixture) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: ["api", "read", "--input", input.path, "--output", output.path, "--json", "--non-interactive"],
                    channels: .init(out: lines.append, err: { _ in }))
            }
        }
        let result = try lines.envelope()
        guard case .object(let data)? = result.data else { Issue.record("Missing read result"); return }
        #expect(code == 0 && result.ok)
        #expect(data["schemaValidation"] == .string(expected))
        if expected == "passed_with_compatibility" {
            #expect(data["schemaCompatibility"] == ["omittedNullFields": .array(fields.map { .string("/data/attributes/" + $0) })])
        } else {
            #expect(data["schemaCompatibility"] == nil)
        }
        #expect(!EnvelopeEncoding.encode(result).contains("synthetic-private-app-name"))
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

    @Test("version and localization read compatibility preserves raw bytes and refuses unrelated mismatches",
          .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"),
          arguments: ["versions", "locales", "invalid", "unexpected-null"])
    func versionReadCompatibility(example: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let versions = example == "versions"
        let operation = versions ? "apps_appStoreVersions_getToManyRelated" : "appStoreVersions_appStoreVersionLocalizations_getToManyRelated"
        let version: JSONValue = ["type": "appStoreVersions", "id": "v1", "attributes": ["earliestReleaseDate": .null, "usesIdfa": .null]]
        let app: JSONValue = ["type": "apps", "id": "88", "attributes": ["accessibilityUrl": .null]]
        let loc: JSONValue = ["type": "appStoreVersionLocalizations", "id": "loc1",
                              "attributes": ["locale": example == "invalid" ? 1 : "en-US", "promotionalText": .null,
                                             "keywords": example == "unexpected-null" ? .null : "example"]]
        let response: JSONValue = ["data": [versions ? version : loc], "included": [versions ? app : version],
                                   "links": ["self": "https://example.invalid"]]
        let raw = try CanonicalJSON.data(for: response)
        let wire = CatalogReadFixture(body: raw)
        let input = directory.appendingPathComponent("read.json"), output = directory.appendingPathComponent("raw.json")
        let request = APIOperationInput(operationID: operation, path: ["id": "88"])
        try SecureLocalFile.writePrivate(CanonicalJSON.data(for: request), to: input.path)
        let lines = OutputLines()
        let exit = await ASCOverrides.$environment.withValue(["HOME": "/nonexistent"]) {
            await ASCOverrides.$transport.withValue(wire) {
                await CLIRunner.run(root: PellarCommand.self, toolName: "pellar",
                    arguments: ["api", "read", "--input", input.path, "--output", output.path, "--json", "--non-interactive"],
                    channels: .init(out: lines.append, err: { _ in }))
            }
        }
        let data = try #require(lines.envelope().data)
        #expect(exit == 0 && data[ads: "remoteWrites"] == false)
        #expect(try Data(contentsOf: output) == raw)
        #expect(await wire.calls == 1)
        if versions || example == "locales" {
            let paths: JSONValue = versions
                ? ["/data/0/attributes/earliestReleaseDate", "/data/0/attributes/usesIdfa", "/included/0/attributes/accessibilityUrl"]
                : ["/data/0/attributes/promotionalText", "/included/0/attributes/earliestReleaseDate", "/included/0/attributes/usesIdfa"]
            #expect(data[ads: "schemaValidation"] == "passed_with_compatibility")
            #expect(data[ads: "schemaCompatibility"][ads: "omittedNullFields"] == paths)
        } else {
            #expect(data[ads: "schemaValidation"] == "failed")
            #expect(data[ads: "schemaCompatibility"] == .null)
        }
    }
}
