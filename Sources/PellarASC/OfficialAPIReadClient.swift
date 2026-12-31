import PellarCore
import Foundation

/// Single-page official reads. Does not follow server-provided links or retry requests.
public struct OfficialAPIReadClient: Sendable {
    private let transport: any ASCTransporting
    private let builder: OpenAPIRequestBuilder
    public init(transport: any ASCTransporting, builder: OpenAPIRequestBuilder) {
        self.transport = transport; self.builder = builder
    }
    public struct Result: Sendable {
        public let request: APIPreparedRequest
        public let response: ASCResponse
        public let validation: OpenAPIRequestBuilder.ResponseValidation
        public var schemaValidation: String { validation.status }
    }
    public func read(_ input: APIOperationInput) async throws -> Result {
        let (request, response) = try await send(input, allowNotFound: false)
        let validation = builder.responseValidation(body: response.body, operationID: request.operationID, statusCode: response.statusCode,
            contentType: response.headers.first { $0.key.lowercased() == "content-type" }?.value)
        return .init(request: request, response: response, validation: validation)
    }

    package func confirmedMissing(_ input: APIOperationInput) async throws -> Bool {
        let (_, response) = try await send(input, allowNotFound: true)
        // Inspect the code before sanitization without exporting a server error body.
        guard response.statusCode == 404,
              let document = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              document["data"] == nil, let errors = document["errors"] as? [[String: Any]], !errors.isEmpty else { return false }
        return errors.allSatisfy { $0["status"] as? String == "404" && $0["code"] as? String == "NOT_FOUND" }
    }

    private func send(_ input: APIOperationInput, allowNotFound: Bool) async throws -> (APIPreparedRequest, ASCResponse) {
        let request = try builder.prepare(input)
        guard !request.isMutation else {
            throw OpsError(code: .authorizationError, message: "api read accepts only official read operations; mutations require a sealed plan and exact authorization.")
        }
        let response = try await transport.send(ASCRequest(prepared: request))
        guard (200...299).contains(response.statusCode) || (allowNotFound && response.statusCode == 404) else {
            // Remote error descriptions may reflect submitted values or account secrets.
            throw ASCClient.classify(.init(statusCode: response.statusCode,
                headers: response.headers), path: "official operation " + request.operationID)
        }
        return (request, response)
    }
}
