import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing

private actor OperationWire: ASCTransporting {
    let response: ASCResponse?
    private(set) var requests: [URLRequest] = []

    init(_ response: ASCResponse?) { self.response = response }

    func send(_ request: ASCRequest) throws -> ASCResponse {
        let url = try #require(URL(string: "https://example.invalid"))
        requests.append(try URLSessionASCTransport.makeURLRequest(for: request,
            configuration: .init(baseURL: url), token: "synthetic"))
        guard let response else { throw URLError(.networkConnectionLost) }
        return response
    }

    func checkSingleDispatch(_ prepared: APIPreparedRequest) throws {
        let id = prepared.operationID
        try #require(requests.count == 1, "\(id)")
        let request = requests[0]
        let query = prepared.percentEncodedQuery.map { "?" + $0 } ?? ""
        #expect(request.url?.absoluteString == "https://example.invalid" + prepared.percentEncodedPath + query, "\(id)")
        #expect(request.httpMethod == prepared.method, "\(id)")
        let body = try prepared.body.map { try CanonicalJSON.data(for: $0) }
        #expect(request.httpBody == body, "\(id)")
        #expect(request.value(forHTTPHeaderField: "Accept") == prepared.accept, "\(id)")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic", "\(id)")
    }
}

private struct SyntheticRuntime: APIRuntimeValueProviding {
    func value(for binding: APIRuntimeValueBinding) throws -> String {
        try #require(binding.bodyPointer == "/data/attributes/secret")
        return "synthetic-resource"
    }
}

private extension MinimumInputGenerator {
    func success(_ operation: OfficialAPICatalog.Operation, accept: String) throws -> (ASCResponse, String) {
        let pointer = "/paths/" + APIJSONPointer.escape(operation.path) + "/" + operation.method.lowercased() + "/responses"
        let raw = try APIJSONPointer.value(in: .object(document), at: pointer)
        guard case .object(let responses) = raw else { throw OpsError(code: .usageError, message: "Missing responses") }
        let key = try #require(responses.keys.filter { $0.hasPrefix("2") }.max())
        let status = try #require(Int(key))
        if status == 204 { return (.init(statusCode: status), "not_applicable") }
        let schema = try APIJSONPointer.value(in: raw, at: "/\(key)/content/" + APIJSONPointer.escape(accept) + "/schema")
        let bytes: Data
        let validation: String
        switch accept {
        case "application/a-gzip":
            bytes = Data([31, 139, 8, 0, 0, 0, 0, 0, 0, 3, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            validation = "not_applicable"
        case "text/csv":
            bytes = Data("code\nsynthetic\n".utf8)
            validation = "not_applicable"
        default:
            bytes = try CanonicalJSON.data(for: sample([schema], location: pointer))
            validation = "passed"
        }
        return (.init(statusCode: status, headers: ["content-type": accept], body: bytes), validation)
    }
}

@Suite("Official dispatch with injected transport",
       .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct OfficialOperationDispatchTests {
    private let account = APICredentialIdentity.team(issuerID: "synthetic-issuer", keyID: "SYNTHKEY01")
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let denied = ASCResponse(statusCode: 403)

    @Test("Each read reaches its exact HTTP target and respects the server's key decision")
    func reads() async throws {
        let catalog = try OfficialAPICatalog.bundled(), builder = try catalog.requestBuilder()
        let generator = try MinimumInputGenerator.pinned()
        let operations = try catalog.filtered(access: "read_cli")
        #expect(operations.count == 851)
        for operation in operations {
            let id = operation.operationID
            do {
                let input = try generator.input(operationID: id, method: operation.method, path: operation.path)
                let prepared = try builder.prepare(input)
                let (response, validation) = try generator.success(operation, accept: prepared.accept)
                let wire = OperationWire(response)
                let result = try await OfficialAPIReadClient(transport: wire, builder: builder).read(input)
                #expect(result.request == prepared && result.response == response, "\(id)")
                #expect(result.schemaValidation == validation, "\(id)")
                try await wire.checkSingleDispatch(prepared)
                let refusal = OperationWire(denied)
                let error = await #expect(throws: OpsError.self) {
                    _ = try await OfficialAPIReadClient(transport: refusal, builder: builder).read(input)
                }
                #expect(error?.code == .authorizationError, "\(id)")
                try await refusal.checkSingleDispatch(prepared)
            } catch {
                Issue.record("Read dispatch failed for \(id): \(error)")
            }
        }
    }

    @Test("Each active generic write sends once per authorized run on success, refusal and loss",
          arguments: ["POST", "PATCH", "DELETE"])
    func writes(method: String) async throws {
        let catalog = try OfficialAPICatalog.bundled().withLocalSpecification(), builder = try catalog.requestBuilder()
        let generator = try MinimumInputGenerator.pinned()
        let operations = try catalog.filtered(access: "write_plan").filter { !$0.deprecated }
        #expect(operations.count == 386)
        #expect(Set(operations.map(\.method)) == ["POST", "PATCH", "DELETE"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        for operation in operations where operation.method == method {
            let id = operation.operationID
            do {
                let input = try generator.input(operationID: id, method: method, path: operation.path)
                let prepared = try builder.prepare(input)
                let plan = try seal(input, builder: builder, catalog: catalog)
                try OfficialAPIMutationPolicy.requireJournalStart(plan: plan, catalog: catalog)
                let (response, validation) = try generator.success(operation, accept: prepared.accept)
                for reply: ASCResponse? in [response, denied, nil] {
                    let store = APIMutationJournalStore(url: directory.appendingPathComponent(UUID().uuidString), builder: builder)
                    let journal = try store.start(plan: plan, at: now), formatter = ISO8601DateFormatter()
                    let grant = APIMutationAuthorization(planHash: plan.planHash, runID: journal.runID,
                        authorizationID: "synthetic-consent", confirmationText: "Synthetic \(id)",
                        authorizedAt: formatter.string(from: now), expiresAt: formatter.string(from: now.addingTimeInterval(600)))
                    let wire = OperationWire(reply)
                    let engine = OfficialAPIMutationExecution(transport: wire, identity: account, catalog: catalog,
                        runtimeValues: SyntheticRuntime(), now: { now })
                    if reply == response {
                        let result = try await engine.apply(plan: plan, authorization: grant, store: store)
                        #expect(result.response == response && result.schemaValidation == validation, "\(id)")
                    } else {
                        let failure = await #expect(throws: OpsError.self) {
                            _ = try await engine.apply(plan: plan, authorization: grant, store: store)
                        }
                        #expect(failure?.code == (reply == nil ? .transportError : .authorizationError), "\(id)")
                        #expect(failure?.details?["automaticReplayAllowed"] == false, "\(id)")
                    }
                    let recorded = try store.load(plan: plan)
                    let status = reply == nil ? "unknown" : reply == denied ? "http_rejected" : "http_succeeded"
                    #expect(recorded.status == status && recorded.intent?.effectID == id, "\(id)")
                    #expect(!recorded.businessReadbackVerified, "\(id)")
                    if reply?.statusCode == 201, plan.creationReceipt != nil {
                        #expect(recorded.createdResourceID == "synthetic-resource", "\(id)")
                    }
                    let replay = await #expect(throws: OpsError.self) {
                        _ = try await engine.apply(plan: plan, authorization: grant, store: store)
                    }
                    #expect(replay?.code == .interactionRequired && replay?.details?["automaticReplayAllowed"] == false, "\(id)")
                    #expect(try store.load(plan: plan).head == recorded.head, "\(id)")
                    try await wire.checkSingleDispatch(prepared)
                }
            } catch {
                Issue.record("Write dispatch failed for \(id): \(error)")
            }
        }
    }

    private func seal(_ input: APIOperationInput, builder: OpenAPIRequestBuilder, catalog: OfficialAPICatalog) throws -> APIMutationPlan {
        let readback = try APIMutationReadback.resolve(input, catalog: catalog)
        let pointer = "/data/attributes/secret"
        if let body = input.body, (try? APIJSONPointer.value(in: body, at: pointer)) != nil {
            let placeholder = try APIJSONPointer.replacing(in: body, at: pointer, with: .string(APIMutationPlan.runtimePlaceholder))
            let template = APIOperationInput(operationID: input.operationID, path: input.path, query: input.query,
                body: placeholder, accept: input.accept)
            return try .create(input: template, account: account,
                runtimeBindings: [.init(bodyPointer: pointer, service: "com.example.synthetic")], at: now, builder: builder, readback: readback)
        }
        return try .create(input: input, account: account, at: now, builder: builder, readback: readback)
    }
}
