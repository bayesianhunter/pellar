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
        public let schemaValidation: String
    }
    public func read(_ input: APIOperationInput) async throws -> Result {
        let request = try builder.prepare(input)
        guard !request.isMutation else {
            throw OpsError(code: .authorizationError, message: "api read accepts only official read operations; mutations require a sealed plan and exact authorization.")
        }
        let response = try await transport.send(ASCRequest(prepared: request))
        guard (200...299).contains(response.statusCode) else {
            // Remote error descriptions may reflect submitted values or account secrets.
            throw ASCClient.classify(.init(statusCode: response.statusCode,
                headers: response.headers), path: "official operation " + request.operationID)
        }
        let validation = builder.responseValidation(body: response.body, operationID: request.operationID, statusCode: response.statusCode,
            contentType: response.headers.first { $0.key.lowercased() == "content-type" }?.value)
        return .init(request: request, response: response, schemaValidation: validation)
    }
}
