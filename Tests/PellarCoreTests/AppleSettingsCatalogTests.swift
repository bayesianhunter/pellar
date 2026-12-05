import Foundation
import Testing
@testable import PellarCore

@Suite("Generic Apple settings inventory and official changes")
struct AppleSettingsCatalogTests {
    static let html = #"<main><h1>Properties</h1><table aria-label="Properties - Example"><tr><th>Property</th></tr><tr><td>Label</td><td><img alt="Required"></td><td></td><td></td></tr></table><p>Only in selected regions.</p></main>"#
    static func document() throws -> [String: JSONValue] {
        var document = try #require(CanonicalJSON.value(from: Data(##"{"openapi":"3.0.1","info":{"version":"1"},"paths":{"/v1/gadgets":{"get":{"operationId":"gadgets_list"},"patch":{"operationId":"gadgets_update","requestBody":{"content":{"application/json":{"schema":{"type":"object","properties":{"data":{"type":"object","properties":{"type":{"enum":["gadgets"]},"attributes":{"properties":{"label":{"type":"string","maxLength":12}}}}}}}}}}}}},"components":{"schemas":{"Mode":{"type":"string","enum":["A","B"]},"Gadget":{"properties":{"type":{"enum":["gadgets"]},"attributes":{"properties":{"label":{"type":"string"},"mode":{"$ref":"#/components/schemas/Mode"}}},"relationships":{"properties":{"owner":{"properties":{"data":{"type":"object"}}}}}}}}}}"##.utf8)).apiObject)
        var paths = try #require(document["paths"]?.apiObject), item = try #require(paths["/v1/gadgets"]?.apiObject)
        item["get"] = .object(["operationId": "gadgets_list", "responses": .object(["200": .object([
            "content": .object(["application/json": .object(["schema": .object(["properties": .object([
                "data": .object(["type": "array", "items": .object(["$ref": "#/components/schemas/Gadget"])]),
            ])])])]),
        ])])])
        paths["/v1/gadgets"] = .object(item); document["paths"] = .object(paths)
        return document
    }
    static func catalog(_ document: [String: JSONValue]) throws -> AppleSettingsCatalog {
        try .init(document: document, help: AppleSettingsHelpSnapshot.parseHTML(Data(html.utf8)))
    }
    @Test("arbitrary resources, attributes, relationships and write constraints enter the same inventory")
    func genericFields() throws {
        let catalog = try Self.catalog(Self.document())
        #expect(catalog.settings.contains { $0.id == "gadgets.relationships.owner" })
        let label = try #require(catalog.settings.first { $0.id == "gadgets.attributes.label" })
        #expect(label.writeOperations == ["gadgets_update"])
        #expect(label.candidateReadOperations == ["gadgets_list"])
        #expect(label.checkCoverage == "schema_only_business_rules_unreviewed")
        #expect(try catalog.report()["releaseReadiness"] == "not_evaluated")
        #expect(try catalog.diff(against: catalog)["coverageReviewRequired"] == false)
    }
    @Test("referenced enum and nested operation restrictions invalidate coverage")
    func indirectAndWriteChanges() throws {
        let base = try Self.document(), before = try Self.catalog(base)
        var candidate = base
        var components = try #require(candidate["components"]?.apiObject)
        var schemas = try #require(components["schemas"]?.apiObject)
        schemas["Mode"] = .object(["type": "string", "enum": ["A", "B", "C"]])
        components["schemas"] = .object(schemas); candidate["components"] = .object(components)
        let diff = try before.diff(against: Self.catalog(candidate))
        #expect(diff["changed"] == ["gadgets.attributes.mode"])
        #expect(diff["coverageReviewRequired"] == true && diff["authorized"] == false)
        let raw = String(decoding: try CanonicalJSON.data(for: base), as: UTF8.self)
        let changed = try #require(CanonicalJSON.value(from: Data(raw.replacingOccurrences(of: "\"maxLength\":12", with: "\"maxLength\":13").utf8)).apiObject)
        #expect(try before.diff(against: Self.catalog(changed))["changed"] == ["gadgets.attributes.label"])
    }
    @Test("added and removed fields become explicit gaps")
    func addedAndRemoved() throws {
        let base = try Self.document()
        let raw = String(decoding: try CanonicalJSON.data(for: base), as: UTF8.self)
        let candidate = try #require(CanonicalJSON.value(from: Data(raw.replacingOccurrences(of: "\"mode\":", with: "\"newMode\":").utf8)).apiObject)
        let after = try Self.catalog(candidate)
        let diff = try Self.catalog(base).diff(against: after)
        #expect(diff["added"] == ["gadgets.attributes.newMode"])
        #expect(diff["removed"] == ["gadgets.attributes.mode"])
        #expect(after.settings.first { $0.id == "gadgets.attributes.newMode" }?.checkCoverage == "schema_only_business_rules_unreviewed")
    }
    @Test("each request media type keeps independent constraints")
    func mediaConstraints() throws {
        var doc = try Self.document(), paths = try #require(doc["paths"]?.apiObject)
        var item = try #require(paths["/v1/gadgets"]?.apiObject), operation = try #require(item["patch"]?.apiObject)
        var body = try #require(operation["requestBody"]?.apiObject), content = try #require(body["content"]?.apiObject)
        let raw = String(decoding: try CanonicalJSON.data(for: try #require(content["application/json"])), as: UTF8.self)
        content["application/vnd.example+json"] = try CanonicalJSON.value(from: Data(raw.replacingOccurrences(of: "\"maxLength\":12", with: "\"maxLength\":24").utf8))
        body["content"] = .object(content); operation["requestBody"] = .object(body); item["patch"] = .object(operation)
        paths["/v1/gadgets"] = .object(item); doc["paths"] = .object(paths)
        let before = try Self.catalog(doc), serialized = String(decoding: try CanonicalJSON.data(for: doc), as: UTF8.self)
        let after = try Self.catalog(#require(CanonicalJSON.value(from: Data(serialized.replacingOccurrences(of: "\"maxLength\":24", with: "\"maxLength\":25").utf8)).apiObject))
        #expect(try before.diff(against: after)["changed"] == ["gadgets.attributes.label"])
        let row = try #require(before.settings.first { $0.id == "gadgets.attributes.label" })
        #expect(row.schemaSources.contains { $0.contains("application~1json") })
        #expect(row.schemaSources.contains { $0.contains("application~1vnd.example+json") })
    }
    @Test("new operations without recognized setting shapes still require coverage review")
    func unknownOperation() throws {
        var document = try Self.document(), paths = try #require(document["paths"]?.apiObject)
        paths["/v1/newFeature"] = .object(["get": .object(["operationId": "new_feature_list"])])
        document["paths"] = .object(paths)
        let diff = try Self.catalog(Self.document()).diff(against: Self.catalog(document))
        #expect(diff["coverageReviewRequired"] == true)
        #expect(diff["operationChanges"]?.apiObject?["added"] == ["new_feature_list"])
    }
    @Test("related reads follow success-response resource types; linkage and error responses are not field reads")
    func relatedReadResources() throws {
        var doc = try Self.document(), paths = try #require(doc["paths"]?.apiObject)
        var operation = try #require(paths["/v1/gadgets"]?.apiObject?["get"]?.apiObject)
        operation["operationId"] = "parent_gadgets_read"
        paths["/v1/parents/{id}/gadgets"] = .object(["get": .object(operation)])
        operation["operationId"] = "error_only_read"
        operation["responses"] = .object(["400": try #require(operation["responses"]?.apiObject?["200"])])
        paths["/v1/parents/{id}/errors"] = .object(["get": .object(operation)])
        paths["/v1/parents/{id}/relationships/gadgets"] = .object(["get": .object([
            "operationId": "parent_gadgets_linkage", "responses": .object(["200": .object(["content": .object([
                "application/json": .object(["schema": .object(["properties": .object(["data": .object([
                    "type": "array", "items": .object(["properties": .object(["type": .object(["enum": ["gadgets"]]), "id": .object(["type": "string"])])]),
                ])])])]),
            ])])]),
        ])])
        doc["paths"] = .object(paths)
        let row = try #require(Self.catalog(doc).settings.first { $0.id == "gadgets.attributes.label" })
        #expect(row.candidateReadOperations == ["gadgets_list", "parent_gadgets_read"])
    }
    @Test("alternative schema containers enumerate every branch without claiming business validation")
    func variantFields() throws {
        var doc = try Self.document(), components = try #require(doc["components"]?.apiObject)
        var schemas = try #require(components["schemas"]?.apiObject)
        schemas["Alternative"] = .object(["properties": .object([
            "type": .object(["enum": ["alternatives"]]),
            "attributes": .object(["oneOf": .array([
                .object(["properties": .object(["first": .object(["type": "boolean"])])]),
                .object(["properties": .object(["second": .object(["type": "string"])])]),
            ])]),
        ])])
        components["schemas"] = .object(schemas); doc["components"] = .object(components)
        let rows = try Self.catalog(doc).settings.filter { $0.resource == "alternatives" }
        #expect(rows.map(\.id) == ["alternatives.attributes.first", "alternatives.attributes.second"])
        #expect(rows.allSatisfy { $0.checkCoverage == "schema_variant_business_rules_unreviewed" })
    }
    @Test("root resource composition preserves every branch and propagates unreviewed ancestry", arguments: ["oneOf", "anyOf", "allOf"])
    func rootComposition(kind: String) throws {
        var doc = try Self.document(), components = try #require(doc["components"]?.apiObject)
        var schemas = try #require(components["schemas"]?.apiObject)
        func branch(_ field: String) -> JSONValue {
            .object(["properties": .object([
                "type": .object(["enum": ["appInfoLocalizations"]]),
                "attributes": .object(["properties": .object([field: .object(["type": "string"])])]),
            ])])
        }
        schemas["RootVariants"] = .object([
            "properties": .object(["attributes": .object(["properties": .object(["shared": .object(["type": "boolean"])])])]),
            kind: .array([branch("name"), branch("subtitle")]),
        ])
        components["schemas"] = .object(schemas); doc["components"] = .object(components)
        let rows = try Self.catalog(doc).settings.filter { $0.resource == "appInfoLocalizations" }
        #expect(rows.map(\.field) == ["name", "shared", "subtitle"])
        #expect(rows.allSatisfy { $0.checkCoverage == "schema_variant_business_rules_unreviewed" })
        #expect(rows.allSatisfy { $0.schemaSources.contains { $0.contains("/" + kind + "/") } })
    }
    @Test("request envelope composition preserves data from every branch and its write operation", arguments: ["oneOf", "anyOf", "allOf"])
    func requestEnvelopeComposition(kind: String) throws {
        var doc = try Self.document(), paths = try #require(doc["paths"]?.apiObject)
        var item = try #require(paths["/v1/gadgets"]?.apiObject)
        func branch(_ field: String) -> JSONValue {
            .object(["properties": .object(["data": .object(["properties": .object([
                "type": .object(["enum": ["gadgets"]]),
                "attributes": .object(["properties": .object([field: .object(["type": "boolean"])])]),
            ])])])])
        }
        item["patch"] = .object(["operationId": "gadgets_update", "requestBody": .object([
            "content": .object(["application/json": .object(["schema": .object([
                kind: .array([branch("first"), branch("second")]),
            ])])]),
        ])])
        paths["/v1/gadgets"] = .object(item); doc["paths"] = .object(paths)
        let rows = try Self.catalog(doc).settings.filter { ["first", "second"].contains($0.field) }
        #expect(rows.map(\.id) == ["gadgets.attributes.first", "gadgets.attributes.second"])
        #expect(rows.allSatisfy { $0.writeOperations == ["gadgets_update"] })
        #expect(rows.allSatisfy { $0.checkCoverage == "schema_variant_business_rules_unreviewed" })
        #expect(rows.allSatisfy { $0.schemaSources.contains { $0.contains("/" + kind + "/") } })
    }
    @Test("help rows and conditional footnotes are tracked independently")
    func helpChanges() throws {
        let document = try Self.document()
        let base = try Self.catalog(document)
        let footnote = Self.html.replacingOccurrences(of: "selected regions", with: "all regions")
        let candidate = try AppleSettingsCatalog(document: document, help: AppleSettingsHelpSnapshot.parseHTML(Data(footnote.utf8)))
        let diff = try base.diff(against: candidate)
        #expect(diff["changed"] == [])
        #expect(diff["helpSourceChanged"] == true && diff["coverageReviewRequired"] == true)
        let added = Self.html.replacingOccurrences(of: "</table>", with: "<tr><td>New declaration</td><td></td><td></td><td></td></tr></table>")
        let changed = try AppleSettingsCatalog(document: document, help: AppleSettingsHelpSnapshot.parseHTML(Data(added.utf8)))
        #expect(try base.diff(against: changed)["added"] == ["help.example.new-declaration"])
    }
    @Test("unreadable or duplicate official-help rows fail closed", arguments: [
        "<main><table><tr><td>Unlabeled</td></tr></table></main>", "<main>No properties</main>",
        Self.html.replacingOccurrences(of: "</table>", with: "<tr><td>Label</td><td></td><td></td><td></td></tr></table>"),
    ])
    func invalidHelp(html: String) {
        #expect(throws: OpsError.self) { try AppleSettingsHelpSnapshot.parseHTML(Data(html.utf8)) }
    }
    @Test("figure required markers and non-text main changes cannot disappear from source review")
    func helpMarkers() throws {
        let html = Self.html.replacingOccurrences(of: "<img alt=\"Required\">", with: "<figure class=\"check\" alt=\"Required\"></figure>")
        let document = try Self.document()
        let before = try AppleSettingsCatalog(document: document, help: AppleSettingsHelpSnapshot.parseHTML(Data(html.utf8)))
        let markerChanged = html.replacingOccurrences(of: "alt=\"Required\"", with: "alt=\"Optional\"")
        let after = try AppleSettingsCatalog(document: document, help: AppleSettingsHelpSnapshot.parseHTML(Data(markerChanged.utf8)))
        #expect(try before.diff(against: after)["changed"] == ["help.example.label"])
        let markupChanged = html.replacingOccurrences(of: "class=\"check\"", with: "class=\"other\"")
        let markup = try AppleSettingsCatalog(document: document, help: AppleSettingsHelpSnapshot.parseHTML(Data(markupChanged.utf8)))
        #expect(try before.diff(against: markup)["helpSourceChanged"] == true)
        #expect(try before.diff(against: markup)["coverageReviewRequired"] == true)
    }
    @Test("bundled inventory retains portal gaps and never implies live verification", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func bundledCoverage() throws {
        let catalog = try AppleSettingsCatalog.bundled()
        #expect(catalog.help.settings.count == 138)
        #expect(catalog.settings.contains { $0.id == "manual.account.banking" })
        #expect(catalog.settings.first { $0.id == "help.app-information.regulated-medical-devices" }?.checkCoverage == "manual_mapping_required")
        let name = try #require(catalog.settings.first { $0.id == "help.app-information.name" })
        #expect(name.relatedSettings == ["appInfoLocalizations.attributes.name"])
        #expect(name.checkCoverage == "readiness_bound_owner_review")
        for id in ["territoryAgeRatings.attributes.appStoreAgeRating", "territoryAgeRatings.relationships.territory"] {
            let row = try #require(catalog.settings.first { $0.id == id })
            #expect(row.checkCoverage == "readiness_bound_owner_review")
            #expect(row.candidateReadOperations.contains("appInfos_territoryAgeRatings_getToManyRelated"))
        }
        #expect(catalog.settings.filter { $0.resource == "appInfos" }.allSatisfy {
            !$0.candidateReadOperations.contains("appInfos_territoryAgeRatings_getToManyRelated")
        })
        let gaps = try catalog.report(gapsOnly: true)
        #expect(gaps["currentValues"] == "not_read" && gaps["applicability"] == "not_evaluated")
        guard case .array(let rows)? = gaps["items"] else { Issue.record("missing gaps"); return }
        #expect(!rows.isEmpty)
        #expect(rows.allSatisfy { $0.apiObject?["checkCoverage"] != "readiness_bound_owner_review" })
    }
}

@Suite struct ICPPublicBoundaryTests {
    @Test("ICP exposes territory blocker enums while the number remains a manual declaration", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
    func icpBoundary() throws {
        let raw = try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"])))
        let document = try JSONDecoder().decode(JSONValue.self, from: raw)
        let catalog = try OfficialAPICatalog.bundled().settingsCatalog()
        let manual = try #require(catalog.settings.first { $0.id == "help.app-information.availability-in-china-mainland" })
        #expect(manual.checkCoverage == "manual_mapping_required")
        let text = String(decoding: try CanonicalJSON.data(for: document), as: UTF8.self)
        #expect(text.contains("ICP_NUMBER_MISSING") && text.contains("ICP_NUMBER_INVALID"))
        #expect(!text.contains("\"icpNumber\"") && !text.contains("\"icpFilingNumber\""))
    }
}
