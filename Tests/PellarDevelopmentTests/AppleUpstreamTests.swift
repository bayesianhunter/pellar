import Foundation
import Testing
@testable import PellarDevelopment

@Suite struct AppleUpstreamTests {
    func document(_ version: String = "1", operations: [String] = ["read"]) -> [String: Any] {
        ["info": ["version": version], "paths": Dictionary(uniqueKeysWithValues: operations.map { ("/v1/" + $0, ["get": ["operationId": $0]]) }), "components": ["schemas": ["Thing": ["type": "string"]]]]
    }
    @Test func changesIncludeSameVersionFieldsAndRemovals() throws {
        let old = document(operations: ["read", "gone"])
        var changed = document(operations: ["read", "new"])
        changed["components"] = ["schemas": ["Thing": ["type": "string", "enum": ["A", "B"]]]]
        changed["paths"] = ["/v1/read": ["get": ["operationId": "read", "deprecated": true]], "/v1/new": ["get": ["operationId": "new"]]]
        let result = try AppleUpstream.changes(old, changed)
        #expect(result["added"] as? [String] == ["new"])
        #expect(result["removed"] as? [String] == ["gone"])
        #expect(result["changed"] as? [String] == ["read"])
        #expect(result["changedSchemas"] as? [String] == ["Thing"])
    }
    @Test("schema fingerprints match the hash Core recomputes for a newer Apple specification")
    func fingerprintRenderingIsPinned() throws {
        let text = #"{"a/b":"é\"\\\n\u0001/","n":1,"f":1.5,"neg":-3,"big":12345678901,"t":true,"z":null,"arr":[],"obj":{},"nested":[{"k":[1,"x",false]}],"Z":"upper","émoji":"😀"}"#
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8))
        let fingerprints = try AppleUpstream.fingerprints(["info": ["version": "1"], "paths": ["/v1/read": ["get": ["operationId": "read"]]],
            "components": ["schemas": ["Tricky": value]]], hash: "")
        #expect((fingerprints["schemas"] as? [String: String])?["Tricky"] == "441d058532a27a33d1ecdd6242c5fae97846864523b5671c2b51b601e45f9149")
    }
    @Test("the document envelope fingerprint matches the hash Core recomputes")
    func envelopeIsPinned() throws {
        let text = #"{"openapi":"3.0.1","info":{"version":"9"},"security":[{"k":[]}],"components":{"schemas":{"S":{"type":"string"}},"securitySchemes":{"k":{"type":"http"}}},"paths":{"/v1/a":{"servers":[{"url":"https://x.invalid/"}],"get":{"operationId":"a_get"},"summary":"path"}}}"#
        let fingerprints = try AppleUpstream.fingerprints(try DevelopmentIO.object(Data(text.utf8)), hash: "")
        #expect(fingerprints["document"] as? String == "8ace1551bf66e1968d452e81ace4daa63e1a6f1703151334f383374c226097a3")
        #expect(fingerprints["openapi"] as? String == "3.0.1")
    }
    @Test func rejectsMalformedOrAmbiguousSources() throws {
        #expect(throws: DevelopmentError.self) { try AppleUpstream.operations([:]) }
        var duplicate = document()
        duplicate["paths"] = ["/v1/a": ["get": ["operationId": "same"]], "/v1/b": ["get": ["operationId": "same"]]]
        #expect(throws: DevelopmentError.self) { try AppleUpstream.operations(duplicate) }
        #expect(throws: DevelopmentError.self) { try AppleUpstream.helpHash(Data("login page".utf8)) }
        #expect(throws: DevelopmentError.self) { try AppleUpstream.releaseEntry(Data("<rss/>".utf8)) }
    }
    @Test func tracksAPIReleaseAndHelpChanges() throws {
        let rss = "<rss><item><title>iOS</title></item><item><title>App Store Connect API 4.6</title><link>https://developer.apple.com/news/releases/?id=example</link></item></rss>"
        #expect(try AppleUpstream.releaseEntry(Data(rss.utf8)).contains("4.6"))
        let a = Data("<main><table>one</table></main>".utf8)
        let b = Data("<main><table>two</table></main>".utf8)
        #expect(try AppleUpstream.helpHash(a) != AppleUpstream.helpHash(b))
        #expect(try AppleUpstream.changes(document(), document())["changed"] as? [String] == [])
    }
}

@Suite struct AppleUpstreamPreparationTests {
    @Test func preparationClearsOldEvidenceAndRepeatIsUnchanged() throws {
        try DevelopmentIO.temporary { tmp in
            let root = tmp.appendingPathComponent("repo")
            let source = root.appendingPathComponent("Sources/PellarCore/Resources/OfficialAPI/openapi.json")
            let old = AppleUpstreamTests().document("1"), new = AppleUpstreamTests().document("2", operations: ["read", "new"])
            let raw = try DevelopmentIO.json(old), candidate = try DevelopmentIO.json(new)
            let fingerprints = try AppleUpstream.fingerprints(old, hash: DevelopmentIO.hash(raw))
            try DevelopmentIO.write(DevelopmentIO.json(fingerprints), root.appendingPathComponent(AppleUpstream.fingerprintsPath))
            let lock: [String: Any] = ["schemaVersion": "pellar/1.0.0", "specVersion": "1", "specSHA256": DevelopmentIO.hash(raw), "sourceURL": DevelopmentIO.specificationURL]
            try DevelopmentIO.write(DevelopmentIO.json(lock), root.appendingPathComponent("Vendor/apple-openapi-lock.json"))
            let help = Data("<main><table>settings</table></main>".utf8)
            try DevelopmentIO.write(DevelopmentIO.json(["contentSHA256": AppleUpstream.helpHash(help)]), root.appendingPathComponent("Vendor/apple-settings-help.json"))
            try DevelopmentIO.write(DevelopmentIO.json(["operations": []]), source.deletingLastPathComponent().appendingPathComponent("coverage.json"))
            let feed = Data("<rss><item><title>App Store Connect API 2</title><link>https://developer.apple.com/news/releases/?id=fixture</link></item></rss>".utf8)
            let specFile = tmp.appendingPathComponent("spec.json"), helpFile = tmp.appendingPathComponent("help.html"), feedFile = tmp.appendingPathComponent("feed.xml")
            try DevelopmentIO.write(candidate, specFile); try DevelopmentIO.write(help, helpFile); try DevelopmentIO.write(feed, feedFile)
            let report = tmp.appendingPathComponent("check")
            try AppleUpstream.run(root: root, output: report, spec: specFile, help: helpFile, releases: feedFile, prepare: true)
            let result = try DevelopmentIO.object(DevelopmentIO.read(report.appendingPathComponent("report.json")))
            #expect(result["changed"] as? Bool == true)
            #expect(result["provenance"] as? String == "local_inputs_unverified")
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(try DevelopmentIO.read(report.appendingPathComponent("openapi.json")) == candidate)
            let proof = try DevelopmentIO.object(DevelopmentIO.read(root.appendingPathComponent("Vendor/pellar-api-universal-verification-policy.json")))
            #expect((proof["records"] as? [Any])?.isEmpty == true)
            try DevelopmentIO.write(DevelopmentIO.json(["releaseEntry": AppleUpstream.releaseEntry(feed)]), root.appendingPathComponent("Vendor/apple-upstream-baseline.json"))
            let again = tmp.appendingPathComponent("again")
            try AppleUpstream.run(root: root, output: again, spec: specFile, help: helpFile, releases: feedFile)
            #expect(try DevelopmentIO.object(DevelopmentIO.read(again.appendingPathComponent("report.json")))["changed"] as? Bool == false)
            #expect(throws: DevelopmentError.self) { try AppleUpstream.run(root: root, output: report) }
        }
    }
}
