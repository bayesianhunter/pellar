import Foundation

public struct AppleSettingsCatalog: Sendable {
    public struct Setting: Codable, Equatable, Sendable {
        public let id: String
        public let resource: String
        public let kind: String
        public let field: String
        public let schemaSHA256: String
        public let schemaSources: [String]
        public let candidateReadOperations: [String]
        public let writeOperations: [String]
        public let checkCoverage: String
        public let sourceURL: String
        public let nextAction: String
        public let relatedSettings: [String]
    }
    public let settings: [Setting]
    public let specificationCanonicalSHA256: String
    public let specificationVersion: String
    /// False for a newer Apple file that only matched the pinned settings: not evidence the document is unchanged.
    public internal(set) var specificationPinned = true
    public let help: AppleSettingsHelpSnapshot
    private let schemaHashes: [String: String]
    private let operationHashes: [String: String]

    public static func bundled() throws -> Self {
        try OfficialAPICatalog.bundled().settingsCatalog()
    }

    public init(document: [String: JSONValue], help: AppleSettingsHelpSnapshot) throws {
        guard document["openapi"]?.apiString?.hasPrefix("3.") == true,
              let schemas = document["components"]?.apiObject?["schemas"]?.apiObject,
              let paths = document["paths"]?.apiObject, let version = document["info"]?.apiObject?["version"]?.apiString, !version.isEmpty else { throw Self.invalid("Settings inventory needs a versioned OpenAPI 3 document.") }
        self.help = help
        specificationVersion = version
        specificationCanonicalSHA256 = try CanonicalJSON.sha256(of: document)
        schemaHashes = try schemas.mapValues { try CanonicalJSON.sha256(of: $0) }
        var operationHashes: [String: String] = [:]
        let resolver = Resolver(document: document)
        var definitions: [String: [String: JSONValue]] = [:]
        var sources: [String: Set<String>] = [:], reads: [String: Set<String>] = [:], writes: [String: Set<String>] = [:]
        var variantFields: Set<String> = []
        var fields: [String: (String, String, String)] = [:]
        func collectShape(_ object: [String: JSONValue], source: String, sourcePointers: [String], operation: String?, composite: Bool) throws {
            let properties = try resolver.properties(object)
            let type = try resolver.resolve(properties["type"]?.apiObject ?? [:])
            guard case .array(let types)? = type["enum"], types.count == 1, let resource = types.first?.apiString else { return }
            for kind in ["attributes", "relationships"] {
                let container = try resolver.resolve(properties[kind]?.apiObject ?? [:])
                let required = container["required"] ?? .array([])
                for (field, definition) in try resolver.properties(container) {
                    let id = resource + "." + kind + "." + field
                    fields[id] = (resource, kind, field)
                    if composite || container["oneOf"] != nil || container["anyOf"] != nil { variantFields.insert(id) }
                    sources[id, default: []].formUnion(sourcePointers)
                    definitions[id, default: [:]][source] = try resolver.binding(.object(["definition": definition, "required": required,
                        "composition": .object(container.filter { ["oneOf", "anyOf", "allOf"].contains($0.key) })]))
                    if let operation { writes[id, default: []].insert(operation) }
                }
            }
        }
        func collect(_ object: [String: JSONValue], source: String, operation: String? = nil, ancestorSources: [String] = [], ancestorComposite: Bool = false) throws {
            for shape in try resolver.resourceShapes(object, source: source) {
                let pointers = Array(Set(ancestorSources + shape.sources)).sorted()
                try collectShape(shape.object, source: pointers.joined(separator: "+"), sourcePointers: pointers, operation: operation, composite: ancestorComposite || shape.composite)
            }
        }
        for (name, schema) in schemas.sorted(by: { $0.key < $1.key }) {
            let object = try resolver.resolve(schema.apiObject ?? [:])
            try collect(object, source: "#/components/schemas/" + name)
        }
        for (path, value) in paths.sorted(by: { $0.key < $1.key }) {
            let item = try resolver.resolve(value.apiObject ?? [:])
            for method in ["get", "post", "patch", "put", "delete", "head", "options", "trace"] {
                guard let operation = item[method]?.apiObject,
                      let id = operation["operationId"]?.apiString else { continue }
                guard operationHashes.updateValue(try CanonicalJSON.sha256(of: operation), forKey: id) == nil else {
                    throw Self.invalid("Duplicate official operation identifiers.")
                }
                let resource = path.split(separator: "/").dropFirst().first.map(String.init) ?? ""
                if method == "get" {
                    for (status, response) in operation["responses"]?.apiObject ?? [:] {
                        guard status == "2XX" || Int(status).map({ (200...299).contains($0) }) == true else { continue }
                        let response = try resolver.resolve(response.apiObject ?? [:])
                        for media in (response["content"]?.apiObject ?? [:]).values {
                            let schema = try resolver.resolve(media.apiObject?["schema"]?.apiObject ?? [:])
                            for target in try resolver.responseResources(schema) { reads[target, default: []].insert(id) }
                        }
                    }
                    continue
                }
                let body = try resolver.resolve(operation["requestBody"]?.apiObject ?? [:])
                for (mediaType, media) in (body["content"]?.apiObject ?? [:]).sorted(by: { $0.key < $1.key }) {
                    let schema = try resolver.resolve(media.apiObject?["schema"]?.apiObject ?? [:])
                    let mediaPointer = mediaType.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                    let source = "operation:" + id + "/requestBody/content/" + mediaPointer + "/schema"
                    for envelope in try resolver.resourceShapes(schema, source: source) {
                        let data = try resolver.properties(envelope.object)["data"]?.apiObject ?? [:]
                        try collect(resolver.resolve(data), source: source + "/properties/data", operation: id,
                            ancestorSources: envelope.sources, ancestorComposite: envelope.composite)
                    }
                }
                let parts = path.split(separator: "/").map(String.init)
                if parts.count >= 2, parts[parts.count - 2] == "relationships", let field = parts.last {
                    let settingID = resource + ".relationships." + field
                    if fields[settingID] != nil {
                        writes[settingID, default: []].insert(id)
                        definitions[settingID, default: [:]]["operation:" + id] = try resolver.binding(.object(operation))
                    }
                }
            }
        }
        self.operationHashes = operationHashes
        var rows: [Setting] = []
        for id in fields.keys.sorted() {
            let (resource, kind, field) = fields[id]!
            let coverage = variantFields.contains(id) ? "schema_variant_business_rules_unreviewed" : Self.readinessFields.contains(id) ? "readiness_bound_owner_review" : "schema_only_business_rules_unreviewed"
            rows.append(.init(id: id, resource: resource, kind: kind, field: field,
                schemaSHA256: try CanonicalJSON.sha256(of: definitions[id] ?? [:]), schemaSources: (sources[id] ?? []).sorted(),
                candidateReadOperations: (reads[resource] ?? []).sorted(), writeOperations: (writes[id] ?? []).sorted(),
                checkCoverage: coverage, sourceURL: "https://developer.apple.com/documentation/appstoreconnectapi",
                nextAction: coverage == "readiness_bound_owner_review" ? "Read live values in the authorized app scope and ask owner to judge content." : "Review the official definition, applicability and business validation; API availability is not verification.", relatedSettings: []))
        }
        for setting in help.settings {
            let related = Self.helpBindings[setting.id] ?? []
            let missingTarget = related.contains { fields[$0] == nil }
            let bound = !related.isEmpty && related.allSatisfy { Self.readinessFields.contains($0) && !variantFields.contains($0) }
            rows.append(.init(id: setting.id, resource: setting.scope, kind: "official_help", field: String(setting.id.split(separator: ".").last ?? ""),
                schemaSHA256: setting.definitionSHA256, schemaSources: [], candidateReadOperations: [], writeOperations: [],
                checkCoverage: missingTarget ? "mapping_target_missing" : bound ? "readiness_bound_owner_review" : "manual_mapping_required", sourceURL: help.sourceURL,
                nextAction: "Map to exact public operations if available; otherwise require an owner-reviewed portal check. Do not infer a value or non-applicability.", relatedSettings: related))
        }
        for (id, page) in Self.accountChecks {
            rows.append(.init(id: id, resource: "account", kind: "manual_official_help", field: String(id.split(separator: ".").last ?? ""),
                schemaSHA256: try CanonicalJSON.sha256(of: page), schemaSources: [], candidateReadOperations: [], writeOperations: [],
                checkCoverage: "manual_mapping_required", sourceURL: page,
                nextAction: "Review the official account requirements and obtain scoped owner/portal evidence; this catalog does not read or change them.", relatedSettings: []))
        }
        settings = rows.sorted { $0.id < $1.id }
    }

    public func report(search: String? = nil, gapsOnly: Bool = false) throws -> [String: JSONValue] {
        let rows = settings.filter { row in
            (!gapsOnly || row.checkCoverage != "readiness_bound_owner_review")
                && (search == nil || (row.id + " " + row.checkCoverage).localizedCaseInsensitiveContains(search!))
        }
        return ["scope": "pinned OpenAPI resource fields plus tracked official-help settings; not all undocumented portal controls",
            "specificationCanonicalSHA256": .string(specificationCanonicalSHA256), "specificationVersion": .string(specificationVersion),
            "specificationPinned": .bool(specificationPinned), "helpContentSHA256": .string(help.contentSHA256),
            "applicability": "not_evaluated", "currentValues": "not_read", "releaseReadiness": "not_evaluated",
            "total": .int(rows.count), "items": .array(try rows.map { .object(try CanonicalJSON.object(from: $0)) }),
            "gapMeaning": "Coverage gaps require implementation or owner/portal evidence; they are not live app failures."]
    }

    public func diff(against candidate: Self) throws -> [String: JSONValue] {
        let before = Dictionary(uniqueKeysWithValues: settings.map { ($0.id, $0) })
        let after = Dictionary(uniqueKeysWithValues: candidate.settings.map { ($0.id, $0) })
        let added = Set(after.keys).subtracting(before.keys).sorted(), removed = Set(before.keys).subtracting(after.keys).sorted()
        let changed = Set(before.keys).intersection(after.keys).filter { before[$0]?.schemaSHA256 != after[$0]?.schemaSHA256
            || before[$0]?.candidateReadOperations != after[$0]?.candidateReadOperations || before[$0]?.writeOperations != after[$0]?.writeOperations
            || before[$0]?.checkCoverage != after[$0]?.checkCoverage }.sorted()
        let helpChanged = help.contentSHA256 != candidate.help.contentSHA256
        func changes(_ baseline: [String: String], _ next: [String: String]) -> JSONValue {
            .object(["added": .array(Set(next.keys).subtracting(baseline.keys).sorted().map(JSONValue.string)),
                "removed": .array(Set(baseline.keys).subtracting(next.keys).sorted().map(JSONValue.string)),
                "changed": .array(Set(baseline.keys).intersection(next.keys).filter { baseline[$0] != next[$0] }.sorted().map(JSONValue.string))])
        }
        let sourceChanged = !specificationPinned || specificationCanonicalSHA256 != candidate.specificationCanonicalSHA256
        let review = !added.isEmpty || !removed.isEmpty || !changed.isEmpty || helpChanged || sourceChanged
        return ["baselineSpecificationCanonicalSHA256": .string(specificationCanonicalSHA256), "candidateSpecificationCanonicalSHA256": .string(candidate.specificationCanonicalSHA256),
            "baselineSpecificationVersion": .string(specificationVersion), "candidateSpecificationVersion": .string(candidate.specificationVersion),
            "baselineSpecificationPinned": .bool(specificationPinned),
            "baselineHelpSHA256": .string(help.contentSHA256), "candidateHelpSHA256": .string(candidate.help.contentSHA256),
            "added": .array(added.map(JSONValue.string)), "removed": .array(removed.map(JSONValue.string)), "changed": .array(changed.map(JSONValue.string)),
            "helpSourceChanged": .bool(helpChanged), "coverageReviewRequired": .bool(review), "authorized": false,
            "officialDocumentChanged": .bool(sourceChanged),
            "schemaChanges": changes(schemaHashes, candidate.schemaHashes), "operationChanges": changes(operationHashes, candidate.operationHashes),
            "nextAction": .string(review ? "Review every changed setting and official help, update rules/mappings/tests, then deliberately update the pinned sources. No plan or grant was changed." : "No setting-contract changes found in supplied sources; live values and untracked portal pages remain unverified.")]
    }

    static let readinessFields = Set(["name", "subtitle", "privacyPolicyUrl"].map { "appInfoLocalizations.attributes." + $0 })
        .union(AgeRatingAssessment.attributeFields.map { "ageRatingDeclarations.attributes." + $0 })
        .union(["territoryAgeRatings.attributes.appStoreAgeRating", "territoryAgeRatings.relationships.territory"])
    static let helpBindings: [String: [String]] = [
        "help.app-information.name": ["appInfoLocalizations.attributes.name"],
        "help.app-information.subtitle": ["appInfoLocalizations.attributes.subtitle"],
        "help.app-information.age-rating": AgeRatingAssessment.attributeFields.sorted().map { "ageRatingDeclarations.attributes." + $0 },
        "help.app-privacy.privacy-policy-url": ["appInfoLocalizations.attributes.privacyPolicyUrl"],
    ]
    static let accountChecks = [
        "manual.account.agreements": "https://developer.apple.com/help/app-store-connect/manage-agreements/sign-and-update-agreements",
        "manual.account.banking": "https://developer.apple.com/help/app-store-connect/manage-banking-information/enter-banking-information",
        "manual.account.tax": "https://developer.apple.com/help/app-store-connect/manage-tax-information/provide-tax-information",
    ]

    private static func invalid(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }

    private struct Resolver {
        let document: [String: JSONValue]
        func responseResources(_ schema: [String: JSONValue]) throws -> Set<String> {
            var result: Set<String> = []
            for envelope in try resourceShapes(schema, source: "response") {
                let data = try properties(envelope.object)["data"]?.apiObject ?? [:]
                for shape in try resourceShapes(data, source: "response/data") {
                    let item = shape.object["type"] == "array" ? shape.object["items"]?.apiObject ?? [:] : shape.object
                    for resource in try resourceShapes(item, source: "response/data/item") {
                        let fields = try properties(resource.object)
                        guard fields["attributes"] != nil || fields["relationships"] != nil else { continue }
                        let type = try resolve(fields["type"]?.apiObject ?? [:])
                        if case .array(let types)? = type["enum"] { result.formUnion(types.compactMap(\.apiString)) }
                    }
                }
            }
            return result
        }
        struct Shape {
            let object: [String: JSONValue]
            let sources: [String]
            let composite: Bool
        }
        func resourceShapes(_ object: [String: JSONValue], source: String, depth: Int = 0) throws -> [Shape] {
            guard depth < 64 else { throw AppleSettingsCatalog.invalid("Resource composition exceeds the settings safety limit.") }
            let root = try resolve(object)
            var shapes = [Shape(object: root.filter { !["oneOf", "anyOf", "allOf"].contains($0.key) }, sources: [source], composite: false)]
            func combine(_ children: [Shape]) throws {
                guard !children.isEmpty, shapes.count <= 128 / children.count else {
                    throw AppleSettingsCatalog.invalid("Resource composition has too many or no branches; review is required.")
                }
                shapes = try shapes.flatMap { parent in
                    try children.map { child in
                        Shape(object: try merge(parent.object, child.object), sources: Array(Set(parent.sources + child.sources)).sorted(), composite: true)
                    }
                }
            }
            for kind in ["allOf", "oneOf", "anyOf"] {
                guard case .array(let parts)? = root[kind] else { continue }
                guard !parts.isEmpty else { throw AppleSettingsCatalog.invalid("Empty resource composition requires review.") }
                if kind == "allOf" {
                    for (index, part) in parts.enumerated() {
                        try combine(resourceShapes(part.apiObject ?? [:], source: source + "/allOf/\(index)", depth: depth + 1))
                    }
                } else {
                    var alternatives: [Shape] = []
                    for (index, part) in parts.enumerated() {
                        alternatives += try resourceShapes(part.apiObject ?? [:], source: source + "/\(kind)/\(index)", depth: depth + 1)
                        guard alternatives.count <= 128 else { throw AppleSettingsCatalog.invalid("Resource composition exceeds the branch safety limit.") }
                    }
                    try combine(alternatives)
                }
            }
            return shapes
        }
        private func merge(_ left: [String: JSONValue], _ right: [String: JSONValue]) throws -> [String: JSONValue] {
            var result = left.merging(right) { _, next in next }
            var properties = left["properties"]?.apiObject ?? [:]
            for (key, value) in right["properties"]?.apiObject ?? [:] {
                if let existing = properties[key], existing != value {
                    if key == "type" {
                        let before = try resolve(existing.apiObject ?? [:]), after = try resolve(value.apiObject ?? [:])
                        guard before["enum"] != nil, before["enum"] == after["enum"] else {
                            throw AppleSettingsCatalog.invalid("Conflicting resource type constraints require explicit review.")
                        }
                        properties[key] = value
                    } else { properties[key] = .object(["allOf": .array([existing, value])]) }
                } else { properties[key] = value }
            }
            if !properties.isEmpty { result["properties"] = .object(properties) }
            if case .array(let a)? = left["required"], case .array(let b)? = right["required"] {
                result["required"] = .array(a + b.filter { !a.contains($0) })
            }
            return result
        }
        func reference(_ ref: String) throws -> JSONValue {
            guard ref.hasPrefix("#/") else { throw AppleSettingsCatalog.invalid("External OpenAPI references need explicit review.") }
            var value = JSONValue.object(document)
            for component in ref.dropFirst(2).split(separator: "/") {
                let key = component.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                guard let next = value.apiObject?[key] else { throw AppleSettingsCatalog.invalid("Unresolved OpenAPI reference.") }
                value = next
            }
            return value
        }
        func resolve(_ object: [String: JSONValue], visited: Set<String> = []) throws -> [String: JSONValue] {
            guard let ref = object["$ref"]?.apiString else { return object }
            guard !visited.contains(ref), visited.count < 64 else { throw AppleSettingsCatalog.invalid("Cyclic OpenAPI shape requires review.") }
            let target = try resolve(reference(ref).apiObject ?? [:], visited: visited.union([ref]))
            return target.merging(object.filter { $0.key != "$ref" }) { _, value in value }
        }
        func properties(_ object: [String: JSONValue], depth: Int = 0) throws -> [String: JSONValue] {
            guard depth < 64 else { throw AppleSettingsCatalog.invalid("OpenAPI composition exceeds the settings safety limit.") }
            let root = try resolve(object)
            var result = root["properties"]?.apiObject ?? [:]
            for composition in ["allOf", "oneOf", "anyOf"] {
                if case .array(let parts)? = root[composition] {
                    for part in parts { result.merge(try properties(part.apiObject ?? [:], depth: depth + 1)) { _, value in value } }
                }
            }
            return result
        }
        func binding(_ value: JSONValue) throws -> JSONValue {
            var references: [String: JSONValue] = [:]
            func visit(_ node: JSONValue, depth: Int) throws {
                guard depth < 128, references.count < 2_000 else { throw AppleSettingsCatalog.invalid("OpenAPI reference graph exceeds the settings safety limit.") }
                if let object = node.apiObject {
                    if let ref = object["$ref"]?.apiString, references[ref] == nil {
                        let target = try reference(ref); references[ref] = target; try visit(target, depth: depth + 1)
                    }
                    for child in object.values { try visit(child, depth: depth + 1) }
                } else if case .array(let items) = node { for child in items { try visit(child, depth: depth + 1) } }
            }
            try visit(value, depth: 0)
            return .object(["definition": value, "referencedDefinitions": .object(references)])
        }
    }
}
