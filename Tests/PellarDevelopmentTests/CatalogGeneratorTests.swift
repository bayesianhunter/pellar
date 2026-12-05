import Foundation
import Testing
import zlib
@testable import PellarDevelopment

private struct CatalogFixture {
    let root: URL
    let raw: Data
    var generator: CatalogGenerator { .init(root: root) }
    var spec: URL { root.appendingPathComponent("test-input.json") }
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pellar-catalog-\(UUID().uuidString)")
        raw = try DevelopmentIO.json(["openapi": "3.0.1", "info": ["version": "4.5.1"], "paths": ["/v1/widgets": ["get": ["operationId": "widgets_list"]]], "components": ["schemas": [:]]])
        let lock: [String: Any] = ["schemaVersion": "pellar/1.0.0", "specVersion": "4.5.1", "specSHA256": DevelopmentIO.hash(raw), "sourceURL": DevelopmentIO.specificationURL]
        try write("Vendor/apple-openapi-lock.json", DevelopmentIO.json(lock))
        try write("Vendor/apple-settings-help.json", DevelopmentIO.json(["schemaVersion": "pellar/1.0.0", "settings": [["id": "help.widgets.name"]]]))
        try write("test-input.json", raw)
        try write("Sources/PellarASC/Widgets.swift", Data(#"func listWidgets() { request(method: "GET", path: "/v1/widgets") }"#.utf8))
        let policy: [String: Any] = ["scenarios": [["id": "widgets", "title": "Widgets", "description": "Synthetic", "resources": ["widgets"]]], "workflows": [], "historicalEvidence": [], "productionVerifications": []]
        try write("Vendor/pellar-api-coverage-policy.json", DevelopmentIO.json(policy))
        try write("Vendor/pellar-api-universal-verification-policy.json", DevelopmentIO.json(["schemaVersion": "1.0.0", "records": []]))
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for name in ["CatalogGenerator.swift", "EmbeddedResourceGenerator.swift", "DevelopmentIO.swift"] {
            try write("Tools/PellarDevelopment/" + name, DevelopmentIO.read(repository.appendingPathComponent("Tools/PellarDevelopment/" + name)))
        }
    }
    func write(_ name: String, _ bytes: Data) throws { try DevelopmentIO.write(bytes, root.appendingPathComponent(name)) }
    func snapshot() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in ["Sources/PellarCore/Resources", "Sources/PellarCore/Generated"] {
            let directory = root.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: directory.path) {
                for file in try DevelopmentIO.files(directory) { result[try DevelopmentIO.relativePath(file, inside: root)] = try DevelopmentIO.read(file) }
            }
        }
        let index = root.appendingPathComponent("Vendor/asc-openapi-paths.txt")
        if FileManager.default.fileExists(atPath: index.path) { result["Vendor/asc-openapi-paths.txt"] = try DevelopmentIO.read(index) }
        return result
    }
}

private func zip(_ entries: [(String, Data)]) -> Data {
    var result = Data(), directory = Data()
    func number(_ value: Int, _ width: Int) -> Data { Data((0..<width).map { UInt8((value >> ($0 * 8)) & 255) }) }
    for (name, raw) in entries {
        let offset = result.count, file = Data(name.utf8)
        let checksum = raw.withUnsafeBytes { Int(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress!, uInt(raw.count))) }
        for chunk in [number(0x04034b50, 4), number(20, 2), Data(repeating: 0, count: 8), number(checksum, 4), number(raw.count, 4), number(raw.count, 4), number(file.count, 2), number(0, 2), file, raw] { result.append(chunk) }
        for chunk in [number(0x02014b50, 4), number(20, 2), number(20, 2), Data(repeating: 0, count: 8), number(checksum, 4), number(raw.count, 4), number(raw.count, 4), number(file.count, 2), Data(repeating: 0, count: 12), number(offset, 4), file] { directory.append(chunk) }
    }
    let offset = result.count
    result += directory
    for chunk in [number(0x06054b50, 4), Data(repeating: 0, count: 4), number(entries.count, 2), number(entries.count, 2), number(directory.count, 4), number(offset, 4), number(0, 2)] { result.append(chunk) }
    return result
}

@Suite struct CatalogGeneratorTests {
    @Test("CI can extract a renamed pinned JSON member and rejects unavailable or changed input",
          arguments: ["renamed", "missing", "drift", "ambiguous"])
    func pinnedSchemaForTests(_ scenario: String) throws {
        let fixture = try CatalogFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try DevelopmentIO.temporary { temporary in
            let archive = temporary.appendingPathComponent("schema.zip")
            let output = temporary.appendingPathComponent("schema.json")
            if scenario != "missing" {
                let raw = scenario == "drift" ? fixture.raw + Data([32]) : fixture.raw
                let entries = [("schema-renamed.json", raw),
                               (scenario == "ambiguous" ? "second.json" : "__MACOSX/._schema-renamed.json", Data([1]))]
                try DevelopmentIO.write(zip(entries), archive)
            }
            if scenario == "renamed" {
                try fixture.generator.writePinnedSpecification(from: archive, to: output)
                #expect(try DevelopmentIO.read(output) == fixture.raw)
            } else {
                #expect(throws: (any Error).self) {
                    try fixture.generator.writePinnedSpecification(from: archive, to: output)
                }
                #expect(!FileManager.default.fileExists(atPath: output.path))
            }
        }
    }

    @Test("dynamic resource routes require explicit operation mapping and cannot hide literal unknown routes", arguments: ["concatenated", "interpolated", "unmapped", "unmapped-prefix", "literal"])
    func dynamicOperationMapping(_ mode: String) throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source: String
        if mode == "literal" { source = #"func dynamicWidgets() { request(method: "GET", path: "/v1/not_widgets") }"# }
        else if mode == "unmapped-prefix" { source = #"func dynamicWidgets() { request(method: "GET", path: "/v1/widgets" + suffix) }"# }
        else if mode == "interpolated" { source = #"func dynamicWidgets() { request(method: "GET", path: "/v1/\(resource)") }"# }
        else { source = #"func dynamicWidgets() { request(method: "GET", path: "/v1/" + resource) }"# }
        try fixture.write("Sources/PellarASC/Dynamic.swift", Data(source.utf8))
        if !mode.hasPrefix("unmapped") {
            var policy = try DevelopmentIO.object(fixture.generator.bytes("Vendor/pellar-api-coverage-policy.json"))
            policy["operationSources"] = [["operationIDs": ["widgets_list"],
                "references": [["file": "Sources/PellarASC/Dynamic.swift", "function": "dynamicWidgets"]]]]
            try fixture.write("Vendor/pellar-api-coverage-policy.json", DevelopmentIO.json(policy))
        }
        try fixture.generator.run(specPath: fixture.spec)
        let coverage = try DevelopmentIO.object(DevelopmentIO.read(fixture.generator.resources.appendingPathComponent("coverage.json")))
        let unlisted = CatalogGenerator.rows(coverage["unlistedClientOperations"])
        #expect(unlisted.count == ((mode.hasPrefix("unmapped") || mode == "literal") ? 1 : 0))
        let operation = try #require(CatalogGenerator.rows(coverage["operations"]).first)
        if !mode.hasPrefix("unmapped") {
            #expect(CatalogGenerator.rows(operation["clientReferences"]).contains { $0["file"] as? String == "Sources/PellarASC/Dynamic.swift" })
        } else {
            #expect(!CatalogGenerator.rows(operation["clientReferences"]).contains { $0["file"] as? String == "Sources/PellarASC/Dynamic.swift" })
        }
    }
    @Test("guided exact-operation mapping rejects invalid declarations or missing source without changing outputs", arguments: ["missing", "duplicate", "malformed", "unmapped-source"])
    func guidedOperationMapping(_ fault: String) throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        var policy = try DevelopmentIO.object(DevelopmentIO.read(fixture.root.appendingPathComponent("Vendor/pellar-api-coverage-policy.json")))
        var workflow: [String: Any] = ["id": "guided", "commands": ["pellar api read"], "limitations": [], "selectors": [], "evidence": [], "operationIDs": ["widgets_list"]]
        policy["workflows"] = [workflow]
        try fixture.write("Vendor/pellar-api-coverage-policy.json", DevelopmentIO.json(policy))
        try fixture.generator.run(specPath: fixture.spec)
        let coverage = try DevelopmentIO.object(DevelopmentIO.read(fixture.generator.resources.appendingPathComponent("coverage.json")))
        let operation = try #require(CatalogGenerator.rows(coverage["operations"]).first)
        #expect(operation["integration"] as? String == "workflow_available")
        #expect(operation["workflowIDs"] as? [String] == ["guided"])
        let before = try fixture.snapshot()
        switch fault {
        case "missing": workflow["operationIDs"] = ["not_official"]
        case "duplicate": workflow["operationIDs"] = ["widgets_list", "widgets_list"]
        case "unmapped-source": try fixture.write("Sources/PellarASC/Widgets.swift", Data("func listWidgets() {}".utf8))
        default: workflow["operationIDs"] = "widgets_list"
        }
        policy["workflows"] = [workflow]
        try fixture.write("Vendor/pellar-api-coverage-policy.json", DevelopmentIO.json(policy))
        #expect(throws: DevelopmentError.self) { try fixture.generator.run(specPath: fixture.spec) }
        #expect(try fixture.snapshot() == before)
    }
    @Test func interpolationsNormalizeWithoutLosingNestedCalls() throws {
        #expect(try CatalogGenerator.normalize(#"/v1/apps/\(try escaped(id))/builds/{build}"#) == "/v1/apps/{}/builds/{}")
        #expect(throws: DevelopmentError.self) { _ = try CatalogGenerator.normalize(#"/v1/\(missing"#) }
    }
    @Test("the real generator binds source routes and produces a reproducible embedded resource")
    func generationAndCheck() throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.generator.run(specPath: fixture.spec)
        let before = try fixture.snapshot()
        try fixture.generator.run(check: true, downloader: { _ in Issue.record("Offline check attempted download"); return Data() })
        #expect(try fixture.snapshot() == before)
        let coverage = try DevelopmentIO.object(DevelopmentIO.read(fixture.generator.resources.appendingPathComponent("coverage.json")))
        let operations = CatalogGenerator.rows(coverage["operations"])
        #expect(operations.count == 1)
        #expect(operations[0]["integration"] as? String == "client_only")
        #expect(CatalogGenerator.rows(operations[0]["clientReferences"])[0]["function"] as? String == "listWidgets")
        #expect(before["Sources/PellarCore/Generated/EmbeddedOfficialAPI.swift"] != nil)
    }
    @Test("JSON and ZIP inputs preserve exact locked bytes", arguments: [false, true])
    func localInputs(_ zipped: Bool) throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let local = fixture.root.appendingPathComponent("user-input")
        let input = zipped ? zip([("openapi.json", fixture.raw), ("__MACOSX/._openapi.json", Data([1]))]) : fixture.raw
        try input.write(to: local)
        try fixture.generator.run(specPath: local)
        #expect(!FileManager.default.fileExists(atPath: fixture.generator.resources.appendingPathComponent("openapi.json").path))
        #expect(try DevelopmentIO.read(local) == input)
    }
    @Test("invalid local or downloaded content leaves generated outputs untouched", arguments: ["hash", "version", "zip-ambiguous", "zip-corrupt", "zip-truncated", "download-drift", "oversized", "symlink"])
    func invalidInputDoesNotWrite(_ scenario: String) throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.generator.run(specPath: fixture.spec)
        let local = fixture.root.appendingPathComponent("user-input")
        var input = fixture.raw + Data([32])
        switch scenario {
        case "version":
            var document = try DevelopmentIO.object(fixture.raw); document["info"] = ["version": "99.0.0"]
            input = try DevelopmentIO.json(document)
            var lock = try fixture.generator.lock().value; lock["specSHA256"] = DevelopmentIO.hash(input)
            try fixture.write("Vendor/apple-openapi-lock.json", DevelopmentIO.json(lock))
        case "zip-ambiguous": input = zip([("a.json", fixture.raw), ("b.json", fixture.raw)])
        case "zip-corrupt": input = zip([("a.json", fixture.raw)]); input[37] ^= 1
        case "zip-truncated": input = Data(zip([("a.json", fixture.raw)]).dropLast())
        case "oversized": input = Data(repeating: 32, count: SpecificationInput.maximumInputBytes + 1)
        default: break
        }
        if scenario == "symlink" { try FileManager.default.createSymbolicLink(at: local, withDestinationURL: fixture.generator.resources.appendingPathComponent("openapi.json")) }
        else { try input.write(to: local) }
        let before = try fixture.snapshot()
        #expect(throws: DevelopmentError.self) {
            try fixture.generator.run(specPath: scenario == "download-drift" ? nil : local, download: scenario == "download-drift", downloader: { url in
                #expect(url.absoluteString == DevelopmentIO.specificationURL)
                return zip([("openapi.json", fixture.raw + Data([32]))])
            })
        }
        #expect(try fixture.snapshot() == before)
    }
    @Test("check and mutually exclusive source options never download or write")
    func checkDoesNotDownload() throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = try fixture.snapshot()
        #expect(throws: DevelopmentError.self) { try fixture.generator.run(check: true, download: true, downloader: { _ in Issue.record("Download attempted"); return Data() }) }
        #expect(throws: DevelopmentError.self) { try fixture.generator.run(specPath: fixture.root.appendingPathComponent("user.json"), download: true, downloader: { _ in Issue.record("Download attempted"); return Data() }) }
        #expect(try fixture.snapshot() == before)
    }
    @Test("check detects changed embedded output without replacing it")
    func staleEmbeddedResource() throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.generator.run(specPath: fixture.spec)
        try fixture.write("Sources/PellarCore/Generated/EmbeddedOfficialAPI.swift", Data("stale".utf8))
        let before = try fixture.snapshot()
        #expect(throws: DevelopmentError.self) { try fixture.generator.run(check: true) }
        #expect(try fixture.snapshot() == before)
    }
    @Test("universal evidence cannot silently adopt changed test source")
    func evidenceRemainsSourceBound() throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let reference = "Tests/Evidence.swift", source = Data("func evidence() {}".utf8)
        try fixture.write(reference, source)
        let record: [String: Any] = ["kind": "synthetic", "stage": "request_construction", "reference": reference, "scope": "synthetic fixture", "observedAt": "2026-01-01", "toolRevision": "synthetic", "operationIDs": ["widgets_list"], "specificationSHA256": DevelopmentIO.hash(fixture.raw), "sourceSHA256": DevelopmentIO.hash(source)]
        try fixture.write("Vendor/pellar-api-universal-verification-policy.json", DevelopmentIO.json(["schemaVersion": "1.0.0", "records": [record]]))
        try fixture.generator.run(specPath: fixture.spec)
        let before = try fixture.snapshot()
        try fixture.write(reference, source + Data([10]))
        #expect(throws: DevelopmentError.self) { try fixture.generator.run(specPath: fixture.spec) }
        #expect(try fixture.snapshot() == before)
    }
    @Test("malformed policy collections never erase declarations or replace outputs", arguments: ["limitation-value", "limitation-map", "universal-record", "universal-list", "workflow", "workflow-evidence", "workflow-selector", "operation-source", "source-reference", "missing-workflows"])
    func malformedPolicyDoesNotWrite(_ scenario: String) throws {
        let fixture = try CatalogFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let policyName = "Vendor/pellar-api-coverage-policy.json"
        var policy = try DevelopmentIO.object(fixture.generator.bytes(policyName))
        policy["operationLimitations"] = ["widgets_list": ["preserve this warning"]]
        try fixture.write(policyName, DevelopmentIO.json(policy))
        try fixture.generator.run(specPath: fixture.spec)
        let coverage = try DevelopmentIO.object(DevelopmentIO.read(fixture.generator.resources.appendingPathComponent("coverage.json")))
        #expect(CatalogGenerator.rows(coverage["operations"])[0]["limitations"] as? [String] == ["preserve this warning"])
        switch scenario {
        case "limitation-value": policy["operationLimitations"] = ["widgets_list": ["preserve this warning"], "other": 7] as [String: Any]
        case "limitation-map": policy["operationLimitations"] = NSNull()
        case "universal-record", "universal-list":
            let value: Any = scenario == "universal-record" ? [NSNull()] : NSNull()
            try fixture.write("Vendor/pellar-api-universal-verification-policy.json", DevelopmentIO.json(["schemaVersion": "1.0.0", "records": value]))
        case "workflow": policy["workflows"] = [NSNull()]
        case "workflow-evidence", "workflow-selector":
            var workflow: [String: Any] = ["id": "synthetic", "title": "Synthetic", "commands": [], "limitations": [], "selectors": [], "evidence": []]
            workflow[scenario == "workflow-evidence" ? "evidence" : "selectors"] = [NSNull()]
            policy["workflows"] = [workflow]
        case "operation-source": policy["operationSources"] = [NSNull()]
        case "source-reference": policy["operationSources"] = [["operationIDs": ["widgets_list"], "references": [NSNull()]]]
        default: policy.removeValue(forKey: "workflows")
        }
        try fixture.write(policyName, DevelopmentIO.json(policy))
        let before = try fixture.snapshot()
        for check in [false, true] {
            #expect(throws: DevelopmentError.self) { try fixture.generator.run(check: check, specPath: check ? nil : fixture.spec) }
            #expect(try fixture.snapshot() == before)
        }
    }
    @Test("bounded ZIP decoding rejects forged members")
    func zipBounds() throws {
        let payload = Data(repeating: 65, count: 4096)
        let compressed = try DevelopmentIO.compress(payload)
        #expect(try DevelopmentIO.inflate(compressed, windowBits: 15, maximum: payload.count) == payload)
        #expect(throws: DevelopmentError.self) { _ = try DevelopmentIO.inflate(compressed, windowBits: 15, maximum: payload.count - 1) }
        #expect(throws: DevelopmentError.self) { _ = try DevelopmentIO.inflate(compressed + Data([0]), windowBits: 15) }
    }
}
