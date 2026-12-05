import Foundation

public struct CatalogGenerator {
    public let root: URL
    public init(root: URL) { self.root = root }
    static let methods = Set(["get", "post", "patch", "delete", "put", "head", "options", "trace"])
    var resources: URL { root.appendingPathComponent("Sources/PellarCore/Resources/OfficialAPI") }
    func bytes(_ relative: String) throws -> Data { try DevelopmentIO.read(root.appendingPathComponent(relative)) }
    static func strings(_ value: Any?) -> [String] { value as? [String] ?? [] }
    static func rows(_ value: Any?) -> [[String: Any]] { value as? [[String: Any]] ?? [] }
    private static func policyRows(_ object: [String: Any], _ field: String, optional: Bool = false) throws -> [[String: Any]] {
        if object[field] == nil && optional { return [] }
        guard let values = object[field] as? [[String: Any]] else {
            throw DevelopmentError("Policy \(field) must be an array of objects")
        }
        return values
    }
    private static func policyStrings(_ object: [String: Any], _ field: String, optional: Bool = false) throws {
        if object[field] == nil && optional { return }
        try DevelopmentIO.require(object[field] is [String], "Policy \(field) must be an array of strings")
    }
    private static func validatePolicyCollections(_ policy: [String: Any]) throws {
        for field in ["historicalEvidence", "productionVerifications"] { _ = try policyRows(policy, field) }
        for scenario in try policyRows(policy, "scenarios") { try policyStrings(scenario, "resources") }
        for workflow in try policyRows(policy, "workflows") {
            try policyStrings(workflow, "operationIDs", optional: true)
            for field in ["commands", "limitations"] { try policyStrings(workflow, field) }
            _ = try policyRows(workflow, "evidence")
            for selector in try policyRows(workflow, "selectors") { try policyStrings(selector, "functions", optional: true) }
        }
        for declaration in try policyRows(policy, "operationSources", optional: true) {
            try policyStrings(declaration, "operationIDs")
            _ = try policyRows(declaration, "references")
        }
    }
    static func normalize(_ path: String) throws -> String {
        var result = path
        while let start = result.range(of: "\\(") {
            var cursor = start.upperBound, depth = 1
            while cursor < result.endIndex && depth > 0 {
                if result[cursor] == "(" { depth += 1 }; if result[cursor] == ")" { depth -= 1 }
                cursor = result.index(after: cursor)
            }
            try DevelopmentIO.require(depth == 0, "Unclosed source interpolation")
            result.replaceSubrange(start.lowerBound..<cursor, with: "{}")
        }
        return result.replacingOccurrences(of: #"\{[^}]*\}"#, with: "{}", options: .regularExpression)
    }
    func lock() throws -> (value: [String: Any], bytes: Data) {
        let raw = try bytes("Vendor/apple-openapi-lock.json"), lock = try DevelopmentIO.object(raw)
        let hash = lock["specSHA256"] as? String ?? ""
        try DevelopmentIO.require(Set(lock.keys) == ["schemaVersion", "specVersion", "specSHA256", "sourceURL"] && lock["schemaVersion"] as? String == "pellar/1.0.0" && !(lock["specVersion"] as? String ?? "").isEmpty && hash.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil && lock["sourceURL"] as? String == DevelopmentIO.specificationURL, "Invalid Apple OpenAPI lock")
        return (lock, raw)
    }
    func validate(_ raw: Data, lock: [String: Any]) throws -> [String: Any] {
        try DevelopmentIO.require(raw.count <= DevelopmentIO.maximumResourceBytes && DevelopmentIO.hash(raw) == lock["specSHA256"] as? String, "Specification SHA-256 does not match locked Apple content")
        let spec = try DevelopmentIO.object(raw)
        try DevelopmentIO.require((spec["info"] as? [String: Any])?["version"] as? String == lock["specVersion"] as? String, "Specification version does not match lock")
        return spec
    }
    func sourceCalls() throws -> (references: [String: [[String: Any]]], hashes: [String: String], dynamicReferences: Set<String>) {
        var references: [String: [[String: Any]]] = [:], hashes: [String: String] = [:], dynamicReferences = Set<String>()
        let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Sources/PellarASC"), includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
        for file in files {
            let raw = try DevelopmentIO.read(file), relative = "Sources/PellarASC/" + file.lastPathComponent
            hashes[relative] = DevelopmentIO.hash(raw)
            let lines = String(decoding: raw, as: UTF8.self).components(separatedBy: "\n")
            var function = ""
            for (index, line) in lines.enumerated() {
                if let name = try DevelopmentIO.matches(#"func\s+(\w+)\s*\("#, line).first { function = name }
                guard let path = try DevelopmentIO.matches(#"(?:path:\s*|let path =\s*)"(/v\d+/[^"\n]*)""#, line).first else { continue }
                let components = path.split(separator: "/")
                let dynamicResource = components.count > 1 && components[1].hasPrefix("\\(")
                let concatenatedPrefix = line.range(of: #"(?:path:\s*|let path =\s*)"/v\d+/[^"\n]*"\s*\+"#, options: .regularExpression) != nil
                if dynamicResource || concatenatedPrefix { dynamicReferences.insert(relative + ":" + String(index + 1)) }
                let route = try Self.normalize(path) + (concatenatedPrefix ? "[dynamic]" : ""), window = (index > 0 ? lines[index - 1] : "") + line
                let method = try DevelopmentIO.matches(#"method:\s*"(GET|POST|PATCH|DELETE|PUT|HEAD|OPTIONS)""#, window).first ?? "GET"
                var routes = [route]
                if file.lastPathComponent == "ASCAssetLibrary.swift" {
                    if route.hasPrefix("/v1/{}/") || route == "/v1/{}" { routes = ["appAssetLibraryImages", "appAssetLibraryVideos"].map { route.replacingOccurrences(of: "/v1/{}", with: "/v1/" + $0) } }
                    else if route == "/v1/appAssetLibraries/{}/{}" { routes = ["images", "videos"].map { String(route.dropLast(2)) + $0 } }
                }
                for route in routes { references[method + " " + route, default: []].append(["file": relative, "line": index + 1, "function": function]) }
            }
        }
        return (references, hashes, dynamicReferences)
    }
    func generate(_ raw: Data, lock: [String: Any], lockBytes: Data, fingerprints: Data) throws -> [String: Any] {
        let spec = try validate(raw, lock: lock), policyBytes = try bytes("Vendor/pellar-api-coverage-policy.json")
        let policy = try DevelopmentIO.object(policyBytes)
        try Self.validatePolicyCollections(policy)
        let calls = try sourceCalls()
        var references = calls.references, hashes = calls.hashes
        for name in ["Vendor/pellar-api-coverage-policy.json", "Tools/PellarDevelopment/CatalogGenerator.swift", "Tools/PellarDevelopment/EmbeddedResourceGenerator.swift", "Tools/PellarDevelopment/DevelopmentIO.swift", "Vendor/apple-openapi-lock.json"] { hashes[name] = try DevelopmentIO.hash(bytes(name)) }
        hashes[AppleUpstream.fingerprintsPath] = DevelopmentIO.hash(fingerprints)
        guard let paths = spec["paths"] as? [String: [String: Any]] else { throw DevelopmentError("Specification has no paths") }
        var routes: [String: String] = [:]
        for (path, item) in paths {
            for (method, value) in item where Self.methods.contains(method) {
                guard let operation = value as? [String: Any], let id = operation["operationId"] as? String else { throw DevelopmentError("Operation ID missing") }
                try DevelopmentIO.require(routes[id] == nil, "Duplicate official operation ID")
                routes[id] = try method.uppercased() + " " + Self.normalize(path)
            }
        }
        let ids = Set(routes.keys)
        var declaredSourceFunctions = Set<String>()
        for declaration in Self.rows(policy["operationSources"]) {
            let declared = Self.strings(declaration["operationIDs"])
            try DevelopmentIO.require(!declared.isEmpty && Set(declared).count == declared.count && Set(declared).isSubset(of: ids), "Invalid declared operation sources")
            for reference in Self.rows(declaration["references"]) {
                guard let name = reference["file"] as? String, let function = reference["function"] as? String else { throw DevelopmentError("Source reference missing") }
                try validateReference(name, prefix: "Sources/")
                let source = try bytes(name), lines = String(decoding: source, as: UTF8.self).components(separatedBy: "\n")
                let pattern = #"\bfunc\s+"# + NSRegularExpression.escapedPattern(for: function) + #"\s*\("#
                let matching = lines.indices.filter { lines[$0].range(of: pattern, options: .regularExpression) != nil }
                try DevelopmentIO.require(matching.count == 1, "Declared source function missing or ambiguous: \(name)")
                declaredSourceFunctions.insert(name + ":" + function)
                hashes[name] = DevelopmentIO.hash(source)
                let entry: [String: Any] = ["file": name, "function": function, "line": matching[0] + 1]
                for id in declared {
                    let route = routes[id]!
                    if !(references[route] ?? []).contains(where: { NSDictionary(dictionary: $0).isEqual(to: entry) }) { references[route, default: []].append(entry) }
                }
            }
        }
        let officialRoutes = Set(routes.values)
        for route in references.keys.sorted() where !officialRoutes.contains(route) {
            let remaining = (references[route] ?? []).filter { reference in
                guard let file = reference["file"] as? String, let line = reference["line"] as? Int,
                      let function = reference["function"] as? String else { return true }
                return !calls.dynamicReferences.contains(file + ":" + String(line))
                    || !declaredSourceFunctions.contains(file + ":" + function)
            }
            if remaining.isEmpty { references.removeValue(forKey: route) }
            else { references[route] = remaining }
        }
        let universalName = "Vendor/pellar-api-universal-verification-policy.json", universalBytes = try bytes(universalName)
        let universal = try DevelopmentIO.object(universalBytes)
        hashes[universalName] = DevelopmentIO.hash(universalBytes)
        try DevelopmentIO.require(universal["schemaVersion"] as? String == "1.0.0", "Unsupported universal verification policy")
        var universalEvidence: [String: [[String: Any]]] = [:]
        for record in try Self.policyRows(universal, "records") {
            guard let name = record["reference"] as? String else { throw DevelopmentError("Universal evidence source missing") }
            try validateReference(name, prefix: "Tests/")
            let hash = try DevelopmentIO.hash(bytes(name)), declared = Self.strings(record["operationIDs"])
            try DevelopmentIO.require(record["kind"] as? String == "synthetic" && ["request_construction", "transport_execution"].contains(record["stage"] as? String ?? "") && !declared.isEmpty && Set(declared).count == declared.count && Set(declared).isSubset(of: ids) && record["specificationSHA256"] as? String == DevelopmentIO.hash(raw) && record["sourceSHA256"] as? String == hash && ["scope", "observedAt", "toolRevision"].allSatisfy { !(record[$0] as? String ?? "").isEmpty }, "Universal evidence must bind exact operations, specification and test source: \(name)")
            hashes[name] = hash
            for id in declared { var evidence = record; evidence.removeValue(forKey: "operationIDs"); evidence["operationID"] = id; universalEvidence[id, default: []].append(evidence) }
        }
        let workflows = Self.rows(policy["workflows"]), scenarios = Self.rows(policy["scenarios"])
        for workflow in workflows {
            if workflow["operationIDs"] != nil {
                let declared = Self.strings(workflow["operationIDs"])
                try DevelopmentIO.require(!declared.isEmpty && Set(declared).count == declared.count && Set(declared).isSubset(of: ids), "Invalid workflow operation mapping")
            }
            for evidence in Self.rows(workflow["evidence"]) {
                guard let name = evidence["reference"] as? String else { throw DevelopmentError("Workflow evidence missing") }
                try DevelopmentIO.require(!name.hasPrefix("/") && !name.split(separator: "/").contains(".."), "Evidence escapes source root")
                hashes[name] = try DevelopmentIO.hash(bytes(name))
                if evidence["operationIDs"] != nil {
                    let declared = Self.strings(evidence["operationIDs"])
                    try DevelopmentIO.require(!declared.isEmpty && Set(declared).count == declared.count && Set(declared).isSubset(of: ids), "Invalid workflow evidence operations")
                }
            }
        }
        let limits: [String: [String]]
        if let value = policy["operationLimitations"] {
            guard let parsed = value as? [String: [String]] else {
                throw DevelopmentError("Policy operationLimitations must map operation IDs to arrays of strings")
            }
            limits = parsed
        } else { limits = [:] }
        try DevelopmentIO.require(Set(limits.keys).isSubset(of: ids) && limits.values.allSatisfy { $0.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }, "Invalid operation limitations")
        var resourceScenarios: [String: String] = [:]
        for scenario in scenarios {
            guard let id = scenario["id"] as? String else { throw DevelopmentError("Scenario ID missing") }
            for resource in Self.strings(scenario["resources"]) {
                try DevelopmentIO.require(resourceScenarios[resource] == nil, "Resource belongs to multiple scenarios")
                resourceScenarios[resource] = id
            }
        }
        var operations: [[String: Any]] = [], recognized = Set<String>()
        for path in paths.keys.sorted() {
            let components = path.split(separator: "/").map(String.init)
            try DevelopmentIO.require(components.count >= 2, "Invalid official route")
            let resource = components[1]
            try DevelopmentIO.require(resourceScenarios[resource] != nil, "Classify new official resource: \(resource)")
            for method in paths[path]!.keys.sorted() where Self.methods.contains(method) {
                guard let definition = paths[path]![method] as? [String: Any], let id = definition["operationId"] as? String else { throw DevelopmentError("Invalid operation") }
                let key = try method.uppercased() + " " + Self.normalize(path), refs = references[key] ?? []
                recognized.insert(key)
                let selected = workflows.filter { workflow in
                    Self.strings(workflow["operationIDs"]).contains(id) || refs.contains { reference in Self.rows(workflow["selectors"]).contains { selector in
                        (reference["file"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } == selector["file"] as? String && (selector["functions"] == nil || Self.strings(selector["functions"]).contains(reference["function"] as? String ?? ""))
                    } }
                }
                try DevelopmentIO.require(selected.isEmpty || !refs.isEmpty,
                    "Workflow operation has no source reference: \(id)")
                var evidenceByKey: [String: [String: Any]] = [:]
                for evidence in selected.flatMap({ Self.rows($0["evidence"]) }) where Self.strings(evidence["operationIDs"]).contains(id) {
                    var scoped = evidence; scoped.removeValue(forKey: "operationIDs"); scoped["operationID"] = id
                    evidenceByKey[String(decoding: try DevelopmentIO.json(evidence, pretty: false), as: UTF8.self)] = scoped
                }
                let evidence = evidenceByKey.keys.sorted().map { evidenceByKey[$0]! }
                var operation: [String: Any] = ["method": method.uppercased(), "path": path, "operationID": id, "resource": resource,
                    "scenario": try scenario(path, resources: resourceScenarios), "deprecated": definition["deprecated"] as? Bool ?? false,
                    "integration": !selected.isEmpty ? "workflow_available" : !refs.isEmpty ? "client_only" : "not_integrated",
                    "verification": evidence.contains { $0["kind"] as? String == "synthetic" } ? "synthetic" : "not_recorded",
                    "workflowIDs": selected.compactMap { $0["id"] as? String }.sorted(),
                    "commands": Array(Set(selected.flatMap { Self.strings($0["commands"]) })).sorted(),
                    "limitations": Array(Set(selected.flatMap { Self.strings($0["limitations"]) } + (limits[id] ?? []))).sorted(),
                    "clientReferences": refs, "evidence": evidence, "universalEvidence": universalEvidence[id] ?? []]
                for record in Self.rows(policy["productionVerifications"]) where record["operationID"] as? String == id {
                    try DevelopmentIO.require(["reference", "scope", "observedAt", "toolRevision"].allSatisfy { !(record[$0] as? String ?? "").isEmpty } && !selected.isEmpty, "Invalid production evidence")
                    operation["verification"] = "production_verified"
                    var record = record; record["kind"] = "production"; operation["evidence"] = Self.rows(operation["evidence"]) + [record]
                }
                operations.append(operation)
            }
        }
        let unlisted: [[String: Any]] = references.keys.sorted().filter { !recognized.contains($0) }.map { key in
            let split = key.split(separator: " ", maxSplits: 1).map(String.init)
            return ["method": split[0], "path": split[1], "clientReferences": references[key]!]
        }
        let metadata: [String: Any] = ["schemaVersion": "1.0.0", "sourceURL": DevelopmentIO.specificationURL,
            "specVersion": lock["specVersion"]!, "specSHA256": DevelopmentIO.hash(raw), "specBytes": raw.count,
            "pathCount": paths.count, "operationCount": operations.count,
            "schemaCount": ((spec["components"] as? [String: Any])?["schemas"] as? [String: Any] ?? [:]).count,
            "resourceCount": resourceScenarios.count, "coverageSourceSHA256": try DevelopmentIO.hash(DevelopmentIO.json(hashes, pretty: false))]
        let publicWorkflows = workflows.map { row in row.filter { $0.key != "selectors" } }
        let publicScenarios = scenarios.map { row -> [String: Any] in
            var row = row
            row["resources"] = Array(Set(operations.filter { $0["scenario"] as? String == row["id"] as? String }.compactMap { $0["resource"] as? String })).sorted()
            return row
        }
        return ["metadata": metadata, "scenarios": publicScenarios, "workflows": publicWorkflows,
                "historicalEvidence": policy["historicalEvidence"] ?? [], "operations": operations,
                "unlistedClientOperations": unlisted, "sourceFilesSHA256": hashes]
    }
    func validateReference(_ name: String, prefix: String) throws {
        try DevelopmentIO.require(name.hasPrefix(prefix) && !name.split(separator: "/").contains("..") && name.hasSuffix(".swift"), "Invalid source reference")
    }
    func scenario(_ path: String, resources: [String: String]) throws -> String {
        let aliases = ["performanceOverviews": "performance", "perfPowerMetrics": "performance", "assetLibrary": "media", "placements": "media",
            "betaAppReviewDetail": "testflight", "buildBetaDetail": "testflight", "betaLicenseAgreement": "testflight", "betaAppReviewSubmission": "testflight",
            "appAvailabilityV2": "pricing", "appPriceSchedule": "pricing", "subscriptionGracePeriod": "subscriptions", "gameCenterDetail": "game_center",
            "ciProduct": "xcode_cloud", "alternativeDistributionKey": "distribution", "marketplaceSearchDetail": "distribution", "appStoreVersionExperimentsV2": "product_pages",
            "inAppPurchasesV2": "iap", "gameCenterAchievementsV2": "game_center", "gameCenterLeaderboardsV2": "game_center", "gameCenterLeaderboardSetsV2": "game_center"]
        let components = path.split(separator: "/").dropFirst().map(String.init)
        if components.count >= 2 && components[components.count - 2] == "metrics" && ["betaTesterUsages", "betaBuildUsages", "publicLinkUsages"].contains(components.last!) { return "testflight" }
        for component in components.reversed() { if let id = aliases[component] ?? resources[component] { return id } }
        throw DevelopmentError("Cannot classify operation: \(path)")
    }
    public func writePinnedSpecification(from input: URL, to output: URL) throws {
        try DistributionBuilder.requireExternalNew(output, root: root)
        let data = try DevelopmentIO.read(input, maximum: SpecificationInput.maximumInputBytes)
        let raw = try SpecificationInput.extract(data)
        _ = try validate(raw, lock: lock().value)
        try raw.write(to: output, options: .withoutOverwriting)
    }

    public func run(check: Bool = false, specPath: URL? = nil, download: Bool = false,
                    downloader: ((URL) throws -> Data)? = nil) throws {
        try DevelopmentIO.require(!(check && download) && !(download && specPath != nil), "--download cannot be combined with --check or --spec-path")
        try DevelopmentIO.require(!FileManager.default.fileExists(atPath: resources.appendingPathComponent("openapi.json").path),
            "The complete Apple OpenAPI specification must remain outside tracked resources.")
        let (lock, lockBytes) = try lock()
        if check && specPath == nil {
            let coverage = try bytes("Sources/PellarCore/Resources/OfficialAPI/coverage.json")
            let catalog = try DevelopmentIO.object(coverage)
            let metadata = catalog["metadata"] as? [String: Any] ?? [:]
            guard let hashes = catalog["sourceFilesSHA256"] as? [String: String], !hashes.isEmpty,
                  metadata["specSHA256"] as? String == lock["specSHA256"] as? String,
                  metadata["specVersion"] as? String == lock["specVersion"] as? String,
                  try DevelopmentIO.hash(DevelopmentIO.json(hashes, pretty: false)) == metadata["coverageSourceSHA256"] as? String else {
                throw DevelopmentError("Coverage metadata does not match the pinned source.")
            }
            for (name, hash) in hashes.sorted(by: { $0.key < $1.key }) {
                try DevelopmentIO.require(!name.hasPrefix("/") && !name.split(separator: "/").contains("..") &&
                    DevelopmentIO.hash(bytes(name)) == hash, "Generated catalog is stale: \(name). Regenerate with the pinned specification.")
            }
            try verifyOutputs(coverage: coverage, lock: lockBytes, fingerprints: bytes(AppleUpstream.fingerprintsPath))
            let baseline = try DevelopmentIO.object(bytes(AppleUpstream.fingerprintsPath))
            try DevelopmentIO.require(baseline["specSHA256"] as? String == lock["specSHA256"] as? String, "Specification baseline does not match the lock.")
            return
        }
        let input: Data
        if download {
            let url = URL(string: lock["sourceURL"] as! String)!
            if let downloader { input = try downloader(url) }
            else { input = try DevelopmentIO.temporary { temporary in
                let output = temporary.appendingPathComponent("official.zip")
                _ = try DevelopmentIO.command("/usr/bin/curl", ["--fail", "--location", "--proto", "=https", "--proto-redir", "=https", "--max-time", "60", "--max-filesize", "33554432", "--output", output.path, url.absoluteString], environment: ["PATH": "/usr/bin:/bin"])
                return try DevelopmentIO.read(output)
            } }
        } else {
            guard let specPath else { throw DevelopmentError("Regeneration requires --spec-path or --download.") }
            input = try DevelopmentIO.read(specPath)
        }
        let raw = try SpecificationInput.extract(input)
        let fingerprints = try DevelopmentIO.json(AppleUpstream.fingerprints(DevelopmentIO.object(raw), hash: DevelopmentIO.hash(raw)))
        let generated = try DevelopmentIO.json(generate(raw, lock: lock, lockBytes: lockBytes, fingerprints: fingerprints))
        let baseline = (root.appendingPathComponent(AppleUpstream.fingerprintsPath), fingerprints)
        try writeOrVerify(try outputs(coverage: generated, lock: lockBytes, fingerprints: fingerprints) + [baseline], check: check)
    }

    private func verifyOutputs(coverage: Data, lock: Data, fingerprints: Data) throws {
        try writeOrVerify(outputs(coverage: coverage, lock: lock, fingerprints: fingerprints), check: true)
    }

    private func outputs(coverage: Data, lock: Data, fingerprints: Data) throws -> [(URL, Data)] {
        let policy = try bytes("Vendor/pellar-api-universal-verification-policy.json")
        let help = try bytes("Vendor/apple-settings-help.json")
        let helpObject = try DevelopmentIO.object(help)
        try DevelopmentIO.require(helpObject["schemaVersion"] as? String == "pellar/1.0.0" && !(Self.rows(helpObject["settings"])).isEmpty, "Invalid settings help inventory")
        let payloads = ["coverage.json": coverage, "universal-verification-policy.json": policy, "openapi-lock.json": lock, "settings-help.json": help]
        let embedded = try EmbeddedResourceGenerator.generate(payloads.merging(["openapi-fingerprints.json": fingerprints]) { $1 })
        let catalog = try DevelopmentIO.object(coverage)
        let index = Self.rows(catalog["operations"]).map { "\($0["method"] as! String) \($0["path"] as! String)" }.joined(separator: "\n") + "\n"

        var outputs = payloads.map { (resources.appendingPathComponent($0.key), $0.value) }
        outputs.append((root.appendingPathComponent("Sources/PellarCore/Generated/EmbeddedOfficialAPI.swift"), embedded))
        outputs.append((root.appendingPathComponent("Vendor/asc-openapi-paths.txt"), Data(index.utf8)))
        return outputs
    }

    private func writeOrVerify(_ outputs: [(URL, Data)], check: Bool) throws {
        if check {
            for (url, expected) in outputs { try DevelopmentIO.require(try DevelopmentIO.read(url, maximum: 32 * 1024 * 1024) == expected, "Generated catalog is stale: \(url.lastPathComponent). Run swift run pellar-dev catalog") }
        } else { for (url, data) in outputs { try DevelopmentIO.write(data, url) } }
    }
}
