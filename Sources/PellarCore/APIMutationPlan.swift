import Foundation

/// A runtime string, selected by locator rather than persisted in an artifact.
public struct APIRuntimeValueBinding: Codable, Equatable, Sendable {
    public let bodyPointer: String
    public let service: String
    public let account: String
    public let valuePointer: String?
    public init(bodyPointer: String, service: String, account: String = "pellar", valuePointer: String? = nil) {
        self.bodyPointer = bodyPointer; self.service = service; self.account = account; self.valuePointer = valuePointer
    }
}

public struct APIMutationPlan: Codable, Equatable, Sendable {
    public static let runtimePlaceholder = "$pellar.runtime"
    public static let maximumArtifactBytes = 8 * 1024 * 1024
    public struct Draft: Codable, Equatable, Sendable {
        public let schemaVersion: String
        public let createdAt: String
        public let account: APICredentialIdentity
        public let routingProject: String?
        public let input: APIOperationInput
        public let runtimeBindings: [APIRuntimeValueBinding]
        public let templateRequestSHA256: String
        public let specificationSHA256: String
        public let compatibilityProfile: String
        public let policyContext: APIMutationPolicyContext?
        public let readback: APIMutationReadback?
    }
    public let draft: Draft
    public let planHash: String
    public static func create(input: APIOperationInput, account: APICredentialIdentity, routingProject: String? = nil,
                              runtimeBindings: [APIRuntimeValueBinding] = [], policyContext: APIMutationPolicyContext? = nil, at: Date,
                              builder: OpenAPIRequestBuilder, readback: APIMutationReadback? = nil) throws -> Self {
        let request = try builder.prepare(input)
        let draft = Draft(schemaVersion: readback == nil ? (policyContext == nil ? PellarSchemaVersion.v1 : PellarSchemaVersion.v1_1) : "pellar/api-plan/1.2.0", createdAt: ISO8601DateFormatter().string(from: at), account: account, routingProject: routingProject,
            input: input, runtimeBindings: runtimeBindings, templateRequestSHA256: try request.requestSHA256,
            specificationSHA256: request.specificationSHA256, compatibilityProfile: request.compatibilityProfile, policyContext: policyContext, readback: readback?.binding)
        let result = Self(draft: draft, planHash: try CanonicalJSON.sha256(of: draft))
        try result.validate(builder: builder); return result
    }
    /// `localRecordOnly` lets local journal reads (status, pre-intent cancel, listing) proceed when the loaded
    /// specification cannot verify this operation: the seal, identity and pinned specification hash are still checked,
    /// but the request is not re-prepared. Anything that dispatches or reads back must use the full validation.
    public func validate(builder: OpenAPIRequestBuilder, localRecordOnly: Bool = false) throws {
        let expected = draft.policyContext == nil ? PellarSchemaVersion.v1 : PellarSchemaVersion.v1_1
        if let readback = draft.readback {
            guard draft.schemaVersion == "pellar/api-plan/1.2.0", draft.policyContext == nil,
                  readback.binding == (try APIMutationReadback.resolve(draft.input, catalog: .bundled(), parentID: readback.parentID, leaderboardID: readback.leaderboardID)) else { throw Self.invalid() }
        } else if draft.schemaVersion != expected { throw Self.invalid() }
        if localRecordOnly && builder.isUnavailable(draft.input.operationID) {
            guard draft.specificationSHA256 == builder.specificationSHA256,
                  draft.compatibilityProfile == OpenAPIRequestBuilder.compatibilityProfile else { throw Self.invalid() }
        } else {
            let request = try builder.prepare(draft.input)
            guard request.isMutation, draft.templateRequestSHA256 == (try request.requestSHA256),
                  draft.specificationSHA256 == request.specificationSHA256,
                  draft.compatibilityProfile == request.compatibilityProfile else { throw Self.invalid() }
        }
        guard ISO8601DateFormatter().date(from: draft.createdAt) != nil,
              (try? draft.account.validated()) != nil,
              planHash == (try CanonicalJSON.sha256(of: draft)),
              Set(draft.runtimeBindings.map(\.bodyPointer)).count == draft.runtimeBindings.count,
              try CanonicalJSON.data(for: self).count <= Self.maximumArtifactBytes else { throw Self.invalid() }
        if let context = draft.policyContext {
            guard draft.runtimeBindings.isEmpty else { throw Self.invalid() }
            try context.validate(input: draft.input)
        }
        var pointers = Set<String>()
        for binding in draft.runtimeBindings {
            let tokens = try APIJSONPointer.tokens(binding.bodyPointer)
            guard AssetLibraryPlan.validID(binding.service), AssetLibraryPlan.validID(binding.account),
                  let field = tokens.last, Self.sensitiveKey(field),
                  let body = draft.input.body,
                  try APIJSONPointer.value(in: body, at: binding.bodyPointer) == .string(Self.runtimePlaceholder) else { throw Self.invalid() }
            if let pointer = binding.valuePointer { _ = try APIJSONPointer.tokens(pointer) }
            pointers.insert(binding.bodyPointer)
        }
        if let body = draft.input.body { try Self.inspect(body, pointer: "", runtimePointers: pointers) }
        for value in draft.input.path.values { try Self.inspect(value, pointer: "", runtimePointers: []) }
        for value in draft.input.query.values { try Self.inspect(value, pointer: "", runtimePointers: []) }
    }
    /// Resolve only after authorization; the template hash binds exact locators,
    /// while the wire request is revalidated against the unchanged specification.
    public func resolvingRuntimeValues(builder: OpenAPIRequestBuilder,
        value: (APIRuntimeValueBinding) throws -> String) throws -> APIPreparedRequest {
        try validate(builder: builder)
        var body = draft.input.body
        for binding in draft.runtimeBindings {
            guard let current = body else { throw Self.invalid() }
            let string = try value(binding)
            guard !string.isEmpty else { throw OpsError(code: .configurationError, message: "A runtime API value is empty.") }
            body = try APIJSONPointer.replacing(in: current, at: binding.bodyPointer, with: .string(string))
        }
        return try builder.prepare(.init(operationID: draft.input.operationID, path: draft.input.path,
            query: draft.input.query, body: body, accept: draft.input.accept))
    }
    private static func inspect(_ value: JSONValue, pointer: String, runtimePointers: Set<String>) throws {
        switch value {
        case .object(let object):
            for (key, item) in object {
                let child = pointer + "/" + APIJSONPointer.escape(key)
                if sensitiveKey(key),
                   item != .null, !runtimePointers.contains(child) { throw Self.invalid() }
                try inspect(item, pointer: child, runtimePointers: runtimePointers)
            }
        case .array(let items):
            for (index, item) in items.enumerated() { try inspect(item, pointer: pointer + "/" + String(index), runtimePointers: runtimePointers) }
        case .string(let string):
            guard string != runtimePlaceholder || runtimePointers.contains(pointer) else { throw Self.invalid() }
            do { try SecretScanner.rejectSecrets(in: CanonicalJSON.data(for: ["value": string])) }
            catch { throw Self.invalid() }
        default: break
        }
    }
    private static func sensitiveKey(_ key: String) -> Bool {
        let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
        return ["password", "privatekey", "token", "secret"].contains { normalized.contains($0) }
    }
    static func invalid() -> OpsError { .init(code: .configurationError, message: "API mutation plan has an invalid binding, hash, schema or persisted sensitive value; use runtime locators for secrets.") }
}

public struct APIMutationAuthorization: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let planHash: String
    public let runID: String
    public let authorizationID: String
    public let confirmationText: String
    public let authorizedAt: String
    public let expiresAt: String
    public init(planHash: String, runID: String, authorizationID: String, confirmationText: String, authorizedAt: String, expiresAt: String) {
        schemaVersion = PellarSchemaVersion.v1; self.planHash = planHash; self.runID = runID; self.authorizationID = authorizationID
        self.confirmationText = confirmationText; self.authorizedAt = authorizedAt; self.expiresAt = expiresAt
    }
    public func validate(plan: APIMutationPlan, runID: String, at now: Date) throws {
        guard schemaVersion == PellarSchemaVersion.v1, planHash == plan.planHash, self.runID == runID,
              UUID(uuidString: runID) != nil, AssetLibraryPlan.validID(authorizationID),
              !confirmationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, confirmationText.utf8.count <= 4096,
              GrantWindow(authorizedAt: authorizedAt, expiresAt: expiresAt)?.permits(at: now, maximumDuration: 7 * 24 * 3600) == true else {
            throw OpsError(code: .authorizationError, message: "API grant must bind the exact plan/run and an unexpired original confirmation window.")
        }
    }
}

extension APIMutationPlan {
    public static let observedCreationOperations = ["analyticsReportRequests_createInstance", "customerReviewResponses_createInstance", "appStoreVersions_createInstance"]

    public var supportsAPIObservation: Bool {
        if case .protectedOperation(let context)? = draft.policyContext, context.isInternalEnrollment || context.action == .addBuildGroups { return true }
        if case .phasedRelease? = draft.policyContext { return true }
        if let readback = draft.readback { return readback.kind != .responseOnly && (!readback.needsParent || readback.parentID != nil) }
        return Self.observedCreationOperations.contains(draft.input.operationID) ||
            ProductConfiguration(input: draft.input) != nil || draft.input.keyAuthorizedChange != nil
    }

    public var verifiedReadbackState: String? {
        if case .ppoPromotion? = draft.policyContext { return "effects_observed" }
        return supportsAPIObservation ? "matched" : nil
    }
}
