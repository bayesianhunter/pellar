import PellarASC
import PellarCore
import CryptoKit
import Foundation

/// One exact dispatch. Every failure after durable intent remains observe-only.
public struct OfficialAPIMutationExecution: Sendable {
    private let transport: any ASCTransporting
    private let identity: APICredentialIdentity
    private let catalog: OfficialAPICatalog
    private let runtimeValues: any APIRuntimeValueProviding
    private let now: @Sendable () -> Date
    private let projectPolicy: (any ReleaseProjectPolicyProviding)?
    public init(transport: any ASCTransporting, identity: APICredentialIdentity, catalog: OfficialAPICatalog,
        runtimeValues: any APIRuntimeValueProviding = RuntimeAPIValueProvider(), projectPolicy: (any ReleaseProjectPolicyProviding)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport; self.identity = identity; self.catalog = catalog; self.runtimeValues = runtimeValues; self.now = now
        self.projectPolicy = projectPolicy
    }
    public struct Result: Sendable {
        public let journal: APIMutationJournal
        public let response: ASCResponse
        public let validation: OpenAPIRequestBuilder.ResponseValidation
        public var schemaValidation: String { validation.status }
        public let businessObservation: [String: JSONValue]?
    }
    public func apply(plan: APIMutationPlan, authorization: APIMutationAuthorization,
        store: APIMutationJournalStore) async throws -> Result {
        let builder = try catalog.requestBuilder()
        try plan.validate(builder: builder)
        if plan.draft.policyContext == nil { try OfficialAPIMutationPolicy.requireGenericExecution(input: plan.draft.input, catalog: catalog) }
        let prior = try store.load(plan: plan)
        guard prior.status == "awaiting_authorization" else { throw Self.noReplay() }
        try authorization.validate(plan: plan, runID: prior.runID, at: now())
        guard identity == plan.draft.account else {
            throw OpsError(code: .authorizationError, message: "Resolved credential identity does not match the exact API plan.")
        }
        if plan.draft.policyContext != nil {
            guard let projectPolicy else {
                throw OpsError(code: .authorizationError, message: "Protected execution requires a current project policy provider; plan facts are not authority.")
            }
            switch plan.draft.policyContext {
            case .phasedRelease:
                try await PhasedReleaseExecution(client: ASCClient(transport: transport, now: now), projectPolicy: projectPolicy, now: now).validate(plan: plan)
            case .protectedOperation:
                try await ProtectedAPIExecution(transport: transport, catalog: catalog, projectPolicy: projectPolicy, now: now).validate(plan: plan)
            case .ppoPromotion:
                try await PPOPromotionExecution(transport: transport, catalog: catalog, projectPolicy: projectPolicy, now: now).validate(plan: plan)
            case nil: break
            }
        }
        if let target = plan.draft.readback, target.parentID != nil {
            let reader = try ProtectedAPIReader(transport: transport, catalog: catalog, requirePageEvidence: true)
            try await ResourceMutationObservation(target: target, input: plan.draft.input, reader: reader).verifyParent()
        }
        let prepared = try plan.resolvingRuntimeValues(builder: builder) { try runtimeValues.value(for: $0) }
        let request = try ASCRequest(prepared: prepared)
        // Recheck the original time window after runtime value resolution.
        try authorization.validate(plan: plan, runID: prior.runID, at: now())
        let claimed = try store.claim(plan: plan, authorization: authorization, at: now())
        var rejection: ASCWriteRejection?
        do {
            try authorization.validate(plan: plan, runID: claimed.runID, at: now())
            let response = try await transport.send(request)
            guard (200...299).contains(response.statusCode) else {
                let error = ASCClient.classify(response, path: request.path, now: now())
                rejection = ASCWriteRejection(error)
                throw error
            }
            let digest = SHA256.hash(data: response.body).map { String(format: "%02x", $0) }.joined()
            // Labels and terms can coincide across multiple resources. Keep Apple's typed receipt for recovery.
            var createdID: String?
            if response.statusCode == 201, let type = plan.creationReceipt?.type,
               let document = try? JSONDecoder().decode(JSONValue.self, from: response.body), document["errors"] == nil,
               let id = document["data"]?.resourceID(ofType: type), APIMutationJournal.validCreatedID(id) {
                createdID = id
            }
            let complete = try store.succeed(plan: plan, expectedHead: claimed.head, at: now(),
                httpStatus: response.statusCode, responseSHA256: digest, responseBytes: response.body.count, createdResourceID: createdID)
            let validation = builder.responseValidation(body: response.body, operationID: prepared.operationID, statusCode: response.statusCode,
                contentType: response.headers.first { $0.key.lowercased() == "content-type" }?.value)
            var observation: [String: JSONValue]?
            if case .ppoPromotion? = plan.draft.policyContext, let projectPolicy {
                do {
                    observation = try await PPOPromotionExecution(transport: transport, catalog: catalog, projectPolicy: projectPolicy, now: now)
                        .observe(plan: plan, journal: complete)
                } catch {
                    observation = ["state": "unknown", "automaticReplayAllowed": false, "customerVisibility": "not_verified"]
                }
            }
            return .init(journal: complete, response: response, validation: validation, businessObservation: observation)
        } catch {
            let recordedRejection: Bool
            if let rejection {
                recordedRejection = (try? store.reject(plan: plan, expectedHead: claimed.head, at: now(), httpStatus: rejection.status)) != nil
            } else {
                _ = try? store.markUnknown(plan: plan, expectedHead: claimed.head, at: now())
                recordedRejection = false
            }
            if let ops = error as? OpsError {
                var details = ASCErrorDiagnostics.liveOutput(for: ops)
                details["automaticReplayAllowed"] = false
                details["status"] = .string(recordedRejection ? "http_rejected" : "unknown")
                if case .int(let seconds)? = ops.details?["retryAfterSeconds"], seconds >= 0 { details["retryAfterSeconds"] = .int(seconds) }
                if recordedRejection, prepared.operationID == "subscriptionPrices_createInstance",
                   case .conflict(let codes)? = rejection, codes.contains("ENTITY_ERROR.RELATIONSHIP.UNSUPPORTED_TERRITORY") {
                    throw OpsError(code: ops.code, message: """
                        App Store Connect refused this subscription price for the requested territory (HTTP 409). \
                        Check plan availability for that territory. Obtain separate consent before changing availability. \
                        Verify availability and obtain fresh consent for a new price plan before another attempt. Never replay this run.
                        """, details: details)
                }
                throw OpsError(code: ops.code, message: recordedRejection
                    ? "App Store Connect refused the API mutation. Inspect its diagnostics before preparing another run."
                    : "API mutation stopped after durable intent. Read its journal and observe App Store Connect before any further write.",
                    details: details)
            }
            throw OpsError(code: .transportError, message: "API mutation outcome is unknown. Read its journal and observe ASC; never resend this run.",
                details: ["automaticReplayAllowed": false])
        }
    }
    private static func noReplay() -> OpsError {
        .init(code: .interactionRequired, message: "This API journal already has an intent or terminal event. Observe the outcome; automatic replay is forbidden.", details: ["automaticReplayAllowed": false])
    }
}
