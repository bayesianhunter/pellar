import CryptoKit
import Foundation

/// Must not depend on credentials, networking, shell or release execution.
public struct OfficialAPICatalog: Sendable {
    public enum VerificationStage: String, CaseIterable, Sendable {
        case nativeWorkflow = "native_workflow", requestConstruction = "request_construction", transportExecution = "transport_execution"
    }
    public struct Evidence: Codable, Hashable, Sendable {
        public let kind: String
        public let reference: String
        public let scope: String
        public let observedAt: String?
        public let toolRevision: String?
        public let operationID: String?
        public let stage: String?
        public let sourceSHA256: String?
        public let specificationSHA256: String?
        fileprivate func scoped(to operationID: String) -> Self {
            .init(kind: kind, reference: reference, scope: scope, observedAt: observedAt, toolRevision: toolRevision,
                operationID: operationID, stage: stage, sourceSHA256: sourceSHA256, specificationSHA256: specificationSHA256)
        }
    }
    public struct SourceReference: Codable, Sendable {
        public let file: String
        public let line: Int
        public let function: String
    }
    public struct Operation: Codable, Sendable {
        public let method: String
        public let path: String
        public let operationID: String
        public let resource: String
        public let scenario: String
        public let deprecated: Bool
        public let integration: String
        public let verification: String
        public let workflowIDs: [String]
        public let commands: [String]
        public let limitations: [String]
        public let clientReferences: [SourceReference]
        public let evidence: [Evidence]
        /// Expanded from the registered manifest, never read from the coverage snapshot.
        public fileprivate(set) var universalEvidence: [Evidence]?
        public var universalAccess: String {
            if method == "GET" { return "read_cli" }
            switch OfficialAPIMutationPolicy.route(for: self).kind {
            case "exact_plan": return "write_plan"
            case "owner_action_required": return "owner_action_required"
            default: return "native_workflow_required"
            }
        }
        public func verification(at stage: VerificationStage) -> String {
            if stage == .nativeWorkflow { return verification }
            return (universalEvidence ?? []).contains { $0.stage == stage.rawValue && $0.kind == "synthetic" } ? "synthetic" : "not_recorded"
        }
    }
    public struct Scenario: Codable, Sendable {
        public let id: String
        public let title: String
        public let description: String
        public let resources: [String]
    }
    public struct Workflow: Codable, Sendable {
        public let id: String
        public let title: String
        public let commands: [String]
        public let evidence: [Evidence]
        public let limitations: [String]
    }
    private struct Snapshot: Decodable, Sendable {
        let metadata: [String: JSONValue]
        let scenarios: [Scenario]
        let workflows: [Workflow]
        let historicalEvidence: [Evidence]
        var operations: [Operation]
        let unlistedClientOperations: [JSONValue]
        let sourceFilesSHA256: [String: String]
    }
    private struct UniversalPolicy: Decodable {
        let schemaVersion: String
        let records: [Record]
        struct Record: Decodable {
            let operationIDs: [String]
            let evidence: Evidence
            private enum CodingKeys: String, CodingKey { case operationIDs }
            init(from decoder: any Decoder) throws {
                operationIDs = try decoder.container(keyedBy: CodingKeys.self).decode([String].self, forKey: .operationIDs)
                evidence = try Evidence(from: decoder)
            }
        }
    }
    public static let integrationStates = ["not_integrated", "client_only", "workflow_available"]
    public static let verificationStates = ["not_recorded", "synthetic", "production_verified"]
    public static let accessStates = ["read_cli", "write_plan", "native_workflow_required", "owner_action_required"]
    private let snapshot: Snapshot
    private var loaded: LoadedSpecification?
    private let lock: OfficialAPISpecificationLock?
    private var fingerprints: (@Sendable () throws -> Data)?
    /// Request identity stays the pinned SHA-256 even for a newer file, because only its verified,
    /// identical content is loaded.
    private struct LoadedSpecification: Sendable {
        let document: [String: JSONValue]
        let sha256: String
        let pinnedSHA256: String
        let pinned: Bool
        let origin: OfficialAPISpecification.Origin
        let unavailableOperations: Set<String>
        let unavailableSchemas: Set<String>
        let complete: Bool

        private var source: String {
            origin == .explicitPath ? "The OpenAPI JSON at PELLAR_OPENAPI_SPEC_PATH (SHA-256 \(sha256))"
                : "Apple's current OpenAPI specification (SHA-256 \(sha256))"
        }
        /// Existing plans and runs are bound to the pinned SHA-256, so only the pinned bytes can unlock them.
        private var remedy: String {
            (origin == .explicitPath ? "Point PELLAR_OPENAPI_SPEC_PATH at the pinned JSON" : "Set PELLAR_OPENAPI_SPEC_PATH to the pinned JSON")
                + " (SHA-256 \(pinnedSHA256)); existing plans and runs stay bound to it. A Pellar release that pins the newer file can only create new plans."
        }
        func unavailable(_ subject: String) -> OpsError {
            .init(code: .configurationError, message: "\(source) changed or removed \(subject) relative to the specification this Pellar release pinned. \(remedy)")
        }
        func requireComplete(_ purpose: String) throws {
            guard complete else {
                throw OpsError(code: .configurationError, message: "\(purpose) reads the whole specification, but \(source) differs from the pinned one beyond unchanged operations and schemas (\(unavailableOperations.count) pinned operations and \(unavailableSchemas.count) pinned schemas are unavailable). \(remedy)")
            }
        }
        var status: JSONValue {
            .object(["mode": .string(pinned ? "pinned" : "fingerprint_verified"), "origin": .string(origin.rawValue),
                     "sha256": .string(sha256), "pinnedSHA256": .string(pinnedSHA256), "complete": .bool(complete),
                     "unavailableOperations": .int(unavailableOperations.count), "unavailableSchemas": .int(unavailableSchemas.count)])
        }
    }
    public var operations: [Operation] { snapshot.operations }
    public var scenarios: [Scenario] { snapshot.scenarios }
    public var workflows: [Workflow] { snapshot.workflows }
    public var sourceFilesSHA256: [String: String] { snapshot.sourceFilesSHA256 }
    public var metadata: [String: JSONValue] { snapshot.metadata }
    public func operationDescription(_ operationID: String) throws -> JSONValue {
        guard let operation = operations.first(where: { $0.operationID == operationID }) else { throw Self.usage("Unknown official operationID.") }
        var value = try CanonicalJSON.object(from: operation)
        value["universalAccess"] = .string(operation.universalAccess)
        value["executionRoute"] = try Self.json(OfficialAPIMutationPolicy.route(for: operation))
        if let readback = try APIMutationReadback.resolve(.init(operationID: operationID), catalog: self) {
            var details = try CanonicalJSON.object(from: readback)
            details["guidance"] = .string(readback.guidance)
            value["readback"] = .object(details)
        }
        return .object(value)
    }
    public func requestBuilder() throws -> OpenAPIRequestBuilder {
        guard case .string(let hash)? = metadata["specSHA256"] else { throw Self.invalid("Official specification hash is missing.") }
        let loaded = try loadedSpecification()
        return try OpenAPIRequestBuilder(document: loaded.document, sha256: hash, unavailable: loaded.unavailableOperations) {
            loaded.unavailable("operation \($0) or a schema it references")
        }
    }

    /// For reading local API plans and journals only. Without a local specification every operation is
    /// unavailable, so seals still verify and nothing can be prepared.
    public func localRecordBuilder() throws -> OpenAPIRequestBuilder {
        if let builder = try? requestBuilder() { return builder }
        guard case .string(let hash)? = metadata["specSHA256"] else { throw Self.invalid("Official specification hash is missing.") }
        return try OpenAPIRequestBuilder(document: ["paths": .object([:])], sha256: hash,
            unavailable: Set(operations.map(\.operationID))) {
            OpsError(code: .configurationError,
                message: "Apple's OpenAPI specification is not usable locally, so operation \($0) cannot be prepared. Set PELLAR_OPENAPI_SPEC_PATH to the pinned JSON (SHA-256 \(hash)).")
        }
    }

    public func settingsCatalog() throws -> AppleSettingsCatalog {
        var catalog = try AppleSettingsCatalog(document: completeDocument(),
            help: AppleSettingsHelpSnapshot.decode(EmbeddedOfficialAPI.read("settings-help.json")))
        catalog.specificationPinned = try loadedSpecification().pinned
        return catalog
    }

    /// How schema-dependent commands obtained Apple's OpenAPI; `not_loaded` when this invocation needed none.
    public func specificationStatus() -> JSONValue {
        loaded?.status ?? .object(["mode": "not_loaded"])
    }

    /// The loaded status, or what a schema-dependent command would use from explicit or cached bytes, without downloading.
    public func localSpecificationStatus() -> JSONValue {
        if let loaded { return loaded.status }
        do {
            guard let lock else { throw Self.invalid("Official specification lock is missing.") }
            guard let specification = try OfficialAPISpecificationSource.cached(lock: lock) else { return .object(["mode": "not_cached"]) }
            if specification.pinned {
                return LoadedSpecification(document: [:], sha256: specification.sha256, pinnedSHA256: lock.specSHA256, pinned: true,
                    origin: specification.origin, unavailableOperations: [], unavailableSchemas: [], complete: true).status
            }
            return try load(specification).status
        } catch let error as OpsError {
            return .object(["mode": "unavailable", "message": .string(error.message)])
        } catch { return .object(["mode": "unavailable"]) }
    }

    public func settingsCandidate(specificationData: Data?, helpHTML: Data?) throws -> AppleSettingsCatalog {
        let document = try specificationData.map { data -> [String: JSONValue] in
            guard data.count <= 16 * 1024 * 1024,
                  let value = try? CanonicalJSON.value(from: data), let object = value.apiObject else {
                throw OpsError(code: .usageError, message: "Candidate specification must be a bounded JSON object.")
            }
            return object
        } ?? completeDocument()
        let help = try helpHTML.map(AppleSettingsHelpSnapshot.parseHTML)
            ?? AppleSettingsHelpSnapshot.decode(EmbeddedOfficialAPI.read("settings-help.json"))
        return try AppleSettingsCatalog(document: document, help: help)
    }

    private static let bundledResult: Result<OfficialAPICatalog, Error> = Result {
        var catalog = try Self(specData: nil, coverageData: EmbeddedOfficialAPI.read("coverage.json"),
            universalPolicyData: EmbeddedOfficialAPI.read("universal-verification-policy.json"),
            lockData: EmbeddedOfficialAPI.read("openapi-lock.json"))
        catalog.fingerprints = { try EmbeddedOfficialAPI.read("openapi-fingerprints.json") }
        return catalog
    }

    public static func bundled() throws -> Self {
        if let catalog = OfficialAPIOverrides.catalog { return catalog }
        return try bundledResult.get()
    }

    public func withLocalSpecification() throws -> Self {
        var copy = self
        copy.loaded = try loadedSpecification()
        return copy
    }

    public static func withSpecification(_ specification: OfficialAPISpecification) throws -> Self {
        try bundledResult.get().with(specification)
    }

    func with(_ specification: OfficialAPISpecification) throws -> Self {
        var copy = self
        copy.loaded = try load(specification)
        return copy
    }

    func withFingerprints(_ data: Data) -> Self {
        var copy = self
        copy.fingerprints = { data }
        return copy
    }

    private static let explicitSpecification = Result {
        let catalog = try bundledResult.get()
        guard let lock = catalog.lock else { throw Self.invalid("Official specification lock is missing.") }
        return try catalog.load(OfficialAPISpecificationSource.local(lock: lock))
    }

    private func loadedSpecification() throws -> LoadedSpecification {
        if let loaded { return loaded }
        if OfficialAPIOverrides.environment == nil,
           ProcessInfo.processInfo.environment[OfficialAPISpecificationSource.environmentKey] != nil {
            return try Self.explicitSpecification.get()
        }
        guard let lock else { throw Self.invalid("Official specification lock is missing.") }
        return try load(OfficialAPISpecificationSource.local(lock: lock))
    }

    private func completeDocument() throws -> [String: JSONValue] {
        let loaded = try loadedSpecification()
        try loaded.requireComplete("The settings inventory")
        return loaded.document
    }

    private func load(_ specification: OfficialAPISpecification) throws -> LoadedSpecification {
        guard case .string(let pinnedHash)? = metadata["specSHA256"] else { throw Self.invalid("Official specification hash is missing.") }
        if specification.pinned {
            return .init(document: try Self.decodeSpecification(specification.bytes, snapshot: snapshot), sha256: specification.sha256,
                pinnedSHA256: pinnedHash, pinned: true, origin: specification.origin, unavailableOperations: [], unavailableSchemas: [], complete: true)
        }
        guard let fingerprints else { throw Self.invalid("Official specification fingerprints are missing.") }
        let fingerprintData = try fingerprints()
        guard snapshot.sourceFilesSHA256["Vendor/apple-openapi-fingerprints.json"] == OfficialAPISpecificationSource.sha256(fingerprintData) else {
            throw Self.invalid("Official specification fingerprints do not match the coverage snapshot.")
        }
        let expected = try OfficialAPIFingerprints.decode(fingerprintData)
        guard expected.specSHA256 == pinnedHash, Set(expected.operations.keys) == Set(operations.map(\.operationID)) else {
            throw Self.invalid("Official specification fingerprints do not match the coverage snapshot.")
        }
        guard let raw = try? JSONSerialization.jsonObject(with: specification.bytes) as? [String: Any],
              let document = try? CanonicalJSON.value(from: specification.bytes).apiObject else {
            throw OfficialAPISpecificationSource.invalid("Apple OpenAPI bytes are not a JSON object.")
        }
        guard raw["openapi"] as? String == expected.openapi else {
            let source = specification.origin == .explicitPath ? "The OpenAPI JSON at PELLAR_OPENAPI_SPEC_PATH" : "Apple's current OpenAPI specification"
            throw OpsError(code: .configurationError, message: "\(source) (SHA-256 \(specification.sha256)) declares OpenAPI \(raw["openapi"] as? String ?? "unknown"), but this Pellar release verifies only OpenAPI \(expected.openapi). Set PELLAR_OPENAPI_SPEC_PATH to the pinned JSON (SHA-256 \(pinnedHash)).")
        }
        let verified = OfficialAPIFingerprints.verify(raw, against: expected)
        let sourcePaths = document["paths"]?.apiObject ?? [:]
        var paths: [String: JSONValue] = [:]
        for operation in operations where verified.operations.contains(operation.operationID) {
            let method = operation.method.lowercased()
            guard let item = sourcePaths[operation.path]?.apiObject, let definition = item[method],
                  definition.apiObject?["operationId"] == .string(operation.operationID) else {
                throw Self.invalid("Fingerprint-verified operation does not match the coverage snapshot.")
            }
            var pruned = paths[operation.path]?.apiObject ?? item.filter { $0.key == "parameters" }
            pruned[method] = definition
            paths[operation.path] = .object(pruned)
        }
        var pruned = document, components = document["components"]?.apiObject ?? [:]
        pruned["paths"] = .object(paths)
        components["schemas"] = .object((components["schemas"]?.apiObject ?? [:]).filter { verified.schemas.contains($0.key) })
        pruned["components"] = .object(components)
        return .init(document: pruned, sha256: specification.sha256, pinnedSHA256: pinnedHash, pinned: false, origin: specification.origin,
            unavailableOperations: Set(expected.operations.keys).subtracting(verified.operations),
            unavailableSchemas: Set(expected.schemas.keys).subtracting(verified.schemas), complete: verified.complete)
    }

    private static func decodeSpecification(_ data: Data, snapshot: Snapshot) throws -> [String: JSONValue] {
        guard let document = try CanonicalJSON.value(from: data).apiObject,
              let paths = document["paths"]?.apiObject,
              snapshot.metadata["specSHA256"] == .string(OfficialAPISpecificationSource.sha256(data)),
              snapshot.metadata["specVersion"] == document["info"]?.apiObject?["version"],
              snapshot.metadata["pathCount"] == .int(paths.count) else {
            throw Self.invalid("Official specification and coverage snapshot do not match.")
        }
        let methods = Set(["get", "post", "patch", "delete", "put", "head", "options", "trace"])
        let operationCount = paths.values.reduce(0) { count, path in
            count + (path.apiObject?.keys.filter { methods.contains($0) }.count ?? 0)
        }
        guard operationCount == snapshot.operations.count, snapshot.operations.allSatisfy({ operation in
            paths[operation.path]?.apiObject?[operation.method.lowercased()]?.apiObject?["operationId"] == .string(operation.operationID)
        }) else { throw Self.invalid("Coverage must contain every official operation exactly once.") }
        return document
    }

    public init(specData: Data, coverageData: Data, universalPolicyData: Data? = nil, lockData: Data? = nil) throws {
        try self.init(specData: Optional(specData), coverageData: coverageData, universalPolicyData: universalPolicyData, lockData: lockData)
    }

    init(specData: Data?, coverageData: Data, universalPolicyData: Data?, lockData: Data?) throws {
        do {
            var snapshot = try JSONDecoder().decode(Snapshot.self, from: coverageData)
            lock = try lockData.map(OfficialAPISpecificationLock.decode)
            if let lock, let lockData {
                guard snapshot.sourceFilesSHA256["Vendor/apple-openapi-lock.json"] == OfficialAPISpecificationSource.sha256(lockData),
                      snapshot.metadata["specSHA256"] == .string(lock.specSHA256),
                      snapshot.metadata["specVersion"] == .string(lock.specVersion),
                      snapshot.metadata["sourceURL"] == .string(lock.sourceURL) else {
                    throw Self.invalid("Official specification lock and coverage snapshot do not match.")
                }
            }
            guard snapshot.metadata["schemaVersion"] == "1.0.0",
                  snapshot.metadata["pathCount"] == .int(Set(snapshot.operations.map(\.path)).count),
                  snapshot.metadata["operationCount"] == .int(snapshot.operations.count),
                  Set(snapshot.operations.map(\.operationID)).count == snapshot.operations.count,
                  Set(snapshot.operations.map { $0.method + " " + $0.path }).count == snapshot.operations.count,
                  Set(snapshot.scenarios.map(\.id)).count == snapshot.scenarios.count else {
                throw Self.invalid("Coverage must contain every official operation exactly once.")
            }
            loaded = try specData.map { data in
                .init(document: try Self.decodeSpecification(data, snapshot: snapshot), sha256: OfficialAPISpecificationSource.sha256(data),
                    pinnedSHA256: OfficialAPISpecificationSource.sha256(data), pinned: true, origin: .explicitPath,
                    unavailableOperations: [], unavailableSchemas: [], complete: true)
            }
            var registered: [String: [Evidence]]?
            if let universalPolicyData {
                let hash = SHA256.hash(data: universalPolicyData).map { String(format: "%02x", $0) }.joined()
                guard hash == snapshot.sourceFilesSHA256["Vendor/pellar-api-universal-verification-policy.json"] else { throw Self.invalid("Universal policy bytes do not match the registered manifest.") }
                let policy = try JSONDecoder().decode(UniversalPolicy.self, from: universalPolicyData)
                guard policy.schemaVersion == "1.0.0" else { throw Self.invalid("Unsupported universal verification policy.") }
                let ids = Set(snapshot.operations.map(\.operationID))
                var expanded: [String: [Evidence]] = [:]
                for record in policy.records {
                    let evidence = record.evidence
                    guard !record.operationIDs.isEmpty, Set(record.operationIDs).count == record.operationIDs.count,
                          Set(record.operationIDs).isSubset(of: ids) else { throw Self.invalid("Universal policy must list exact unique operationIDs.") }
                    guard evidence.kind == "synthetic",
                          evidence.stage == VerificationStage.requestConstruction.rawValue || evidence.stage == VerificationStage.transportExecution.rawValue,
                          let sourceHash = evidence.sourceSHA256, sourceHash.count == 64,
                          sourceHash == snapshot.sourceFilesSHA256[evidence.reference],
                          evidence.specificationSHA256.map(JSONValue.string) == snapshot.metadata["specSHA256"],
                          !evidence.scope.isEmpty, evidence.observedAt?.isEmpty == false, evidence.toolRevision?.isEmpty == false else {
                        throw Self.invalid("Universal evidence must bind the exact operation, stage, test source and specification.")
                    }
                    for id in record.operationIDs { expanded[id, default: []].append(evidence.scoped(to: id)) }
                }
                registered = expanded
            }
            for operation in snapshot.operations {
                guard Self.integrationStates.contains(operation.integration), Self.verificationStates.contains(operation.verification),
                      snapshot.scenarios.contains(where: { $0.id == operation.scenario && $0.resources.contains(operation.resource) }),
                      operation.path.split(separator: "/").dropFirst().first.map(String.init) == operation.resource,
                      operation.workflowIDs.allSatisfy({ id in snapshot.workflows.contains { $0.id == id } }),
                      operation.integration == "not_integrated" ? operation.clientReferences.isEmpty : !operation.clientReferences.isEmpty,
                      operation.integration != "workflow_available" || (!operation.commands.isEmpty && !operation.workflowIDs.isEmpty),
                      operation.verification != "synthetic" || operation.evidence.contains(where: { $0.kind == "synthetic" && $0.operationID == operation.operationID }),
                      operation.verification != "production_verified" || operation.evidence.contains(where: {
                          $0.kind == "production" && $0.operationID == operation.operationID && !($0.scope.isEmpty) && $0.observedAt != nil && $0.toolRevision != nil
                      }) else { throw Self.invalid("Coverage has an unsupported status or unscoped verification claim.") }
            }
            for index in snapshot.operations.indices {
                snapshot.operations[index].universalEvidence = registered.map { $0[snapshot.operations[index].operationID] ?? [] }
            }
            self.snapshot = snapshot
        } catch let error as OpsError { throw error }
        catch { throw Self.invalid("Official API catalog could not be decoded.") }
    }
    public func filtered(search: String? = nil, scenario: String? = nil, resource: String? = nil,
                         method: String? = nil, integration: String? = nil, verification: String? = nil,
                         access: String? = nil, verificationStage: String? = nil) throws -> [Operation] {
        if let scenario, !scenarios.contains(where: { $0.id == scenario }) { throw Self.usage("Unknown scenario: \(scenario)") }
        if let resource, !operations.contains(where: { $0.resource == resource }) { throw Self.usage("Unknown official resource: \(resource)") }
        if let method, !["GET", "POST", "PATCH", "DELETE", "PUT", "HEAD", "OPTIONS", "TRACE"].contains(method.uppercased()) { throw Self.usage("Unknown HTTP method.") }
        if let integration, !Self.integrationStates.contains(integration) { throw Self.usage("Unknown integration state.") }
        if let verification, !Self.verificationStates.contains(verification) { throw Self.usage("Unknown verification state.") }
        if let access, !Self.accessStates.contains(access) { throw Self.usage("Unknown universal access state.") }
        guard let stage = VerificationStage(rawValue: verificationStage ?? VerificationStage.nativeWorkflow.rawValue) else { throw Self.usage("Unknown verification stage.") }
        let needle = search?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return operations.filter { op in
            guard scenario == nil || op.scenario == scenario, resource == nil || op.resource == resource,
                  method == nil || op.method == method?.uppercased(), integration == nil || op.integration == integration,
                  verification == nil || op.verification(at: stage) == verification,
                  access == nil || op.universalAccess == access else { return false }
            let scene = scenarios.first { $0.id == op.scenario }
            return needle.isEmpty || ([op.method, op.path, op.operationID, op.resource, op.scenario, scene?.title ?? "", scene?.description ?? ""] + op.commands).joined(separator: " ").lowercased().contains(needle)
        }
    }
    public func detail(method: String, path: String) throws -> [String: JSONValue] {
        let loaded = try loadedSpecification(), specification = loaded.document
        if let op = operations.first(where: { $0.method == method.uppercased() && $0.path == path }),
           loaded.unavailableOperations.contains(op.operationID) {
            throw loaded.unavailable("operation \(op.operationID) or a schema it references")
        }
        guard let op = operations.first(where: { $0.method == method.uppercased() && $0.path == path }),
              let pathItem = specification["paths"]?.apiObject?[op.path]?.apiObject,
              let raw = pathItem[op.method.lowercased()] else { throw Self.usage("Unknown official method/path; use api list to find the exact template.") }
        return ["coverage": try operationDescription(op.operationID), "officialOperation": raw,
                "pathParameters": pathItem["parameters"] ?? .array([]),
                "referencedSchemas": .array(Self.references(in: raw).sorted().map(JSONValue.string)),
                "schemaLookup": "pellar api schema --name <schema-name>"]
    }
    public func schema(name: String) throws -> [String: JSONValue] {
        let loaded = try loadedSpecification(), specification = loaded.document
        if loaded.unavailableSchemas.contains(name) { throw loaded.unavailable("schema \(name) or a schema it references") }
        guard let schema = specification["components"]?.apiObject?["schemas"]?.apiObject?[name] else { throw Self.usage("Unknown official schema: \(name)") }
        return ["name": .string(name), "schema": schema, "referencedSchemas": .array(Self.references(in: schema).sorted().map(JSONValue.string))]
    }
    public func schemaNames(search: String?) throws -> [String] {
        let names = try loadedSpecification().document["components"]?.apiObject?["schemas"]?.apiObject?.keys.sorted() ?? []
        return names.filter { search == nil || $0.localizedCaseInsensitiveContains(search!) }
    }
    public func summary() throws -> [String: JSONValue] {
        ["official": .object(metadata), "integration": .object(counts(operations.map(\.integration), keys: Self.integrationStates)),
         "verification": .object(counts(operations.map(\.verification), keys: Self.verificationStates)),
         "methods": .object(counts(operations.map(\.method))), "workflowCount": .int(workflows.count), "scenarioCount": .int(scenarios.count),
         "universalAPI": .object(["operationDefinitions": .int(operations.count),
            "readCLI": .int(operations.filter { $0.universalAccess == "read_cli" }.count),
            "mutationCLI": .int(operations.filter { $0.universalAccess == "write_plan" }.count),
            "nativeWorkflowRequired": .int(operations.filter { $0.universalAccess == "native_workflow_required" }.count),
            "ownerActionRequired": .int(operations.filter { $0.universalAccess == "owner_action_required" }.count),
            "fixedProtectedPreparationCount": .int(ProtectedAPIAction.allCases.count),
            "unimplementedNonDeprecatedProtected": .int(operations.filter { !$0.deprecated && $0.universalAccess == "native_workflow_required" && $0.integration != "workflow_available" }.count),
            "excludedDeprecatedProtected": .int(operations.filter { $0.deprecated && $0.universalAccess == "native_workflow_required" && $0.integration != "workflow_available" }.count),
            "compatibilityProfile": .string(OpenAPIRequestBuilder.compatibilityProfile),
            "meaning": "Universal request validation/read access is separate from native workflow integration and scoped verification."]),
         "universalVerification": .object(Dictionary(uniqueKeysWithValues: [VerificationStage.requestConstruction, .transportExecution].map { stage in
            (stage.rawValue, JSONValue.object(counts(operations.map { $0.verification(at: stage) }, keys: Self.verificationStates)))
         })),
         "historicalEvidence": try Self.json(snapshot.historicalEvidence),
         "unlistedClientOperations": .array(snapshot.unlistedClientOperations),
         "verificationMeaning": "Recorded scoped evidence only. Synthetic fixtures are not live ASC verification. No tests or account calls are executed by this query. Missing production records do not prove a workflow has never run.",
         "coverageMeaning": "workflow_available means a scoped native path exists; inspect its commands and limitations. It does not claim every field/state of the endpoint is supported."]
    }
    public func scenarioSummary() throws -> [JSONValue] {
        try scenarios.map { scenario in
            let ops = operations.filter { $0.scenario == scenario.id }
            let ids = Set(ops.flatMap(\.workflowIDs))
            return .object(["id": .string(scenario.id), "title": .string(scenario.title), "description": .string(scenario.description),
                "resources": .array(scenario.resources.map(JSONValue.string)), "officialOperations": .int(ops.count),
                "integration": .object(counts(ops.map(\.integration), keys: Self.integrationStates)),
                "verification": .object(counts(ops.map(\.verification), keys: Self.verificationStates)),
                "pellarWorkflows": try Self.json(workflows.filter { ids.contains($0.id) })])
        }
    }
    private func counts(_ values: [String], keys: [String] = []) -> [String: JSONValue] {
        var result = Dictionary(uniqueKeysWithValues: keys.map { ($0, JSONValue.int(0)) })
        for (key, rows) in Dictionary(grouping: values, by: { $0 }) { result[key] = .int(rows.count) }; return result
    }
    private static func references(in value: JSONValue) -> Set<String> {
        switch value {
        case .object(let object):
            var found = Set<String>()
            if case .string(let ref)? = object["$ref"], ref.hasPrefix("#/components/schemas/") { found.insert(String(ref.dropFirst("#/components/schemas/".count))) }
            for item in object.values { found.formUnion(references(in: item)) }; return found
        case .array(let values): return values.reduce(into: Set<String>()) { $0.formUnion(references(in: $1)) }
        default: return []
        }
    }
    private static func json<T: Encodable>(_ value: T) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: CanonicalJSON.data(for: value)) }
    private static func invalid(_ message: String) -> OpsError { .init(code: .integrityError, message: message) }
    private static func usage(_ message: String) -> OpsError { .init(code: .usageError, message: message) }
}
extension JSONValue {
    var apiObject: [String: JSONValue]? { if case .object(let value) = self { return value }; return nil }
    var apiString: String? { if case .string(let value) = self { return value }; return nil }
}
