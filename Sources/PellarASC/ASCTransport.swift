import PellarCore
import Foundation

/// Seam for App Store Connect API access.
///
/// The real JWT-signing URLSession transport sits behind this protocol;
/// everything above it (commands, planners) must depend on `ASCTransporting`,
/// never on a concrete transport, so tests and replays can substitute fakes.
public struct ASCRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var body: Data?
    public var accept: String
    // Encoded routing is created only from Core's non-decodable prepared type.
    // The public fields stay mutable; changing them on a prepared request is rejected.
    struct PreparedTarget: Equatable, Sendable {
        let method: String
        let path: String
        let query: String?
        let body: Data?
        let accept: String
    }
    let preparedTarget: PreparedTarget?

    public init(method: String = "GET", path: String, query: [String: String] = [:], body: Data? = nil, accept: String = "application/json") {
        self.method = method
        self.path = path
        self.query = query
        self.body = body
        self.accept = accept
        self.preparedTarget = nil
    }

    /// Preserve the builder's already encoded target, repeated query keys included;
    /// `query` stays empty for prepared requests.
    public init(prepared: APIPreparedRequest) throws {
        self.method = prepared.method
        self.path = prepared.percentEncodedPath
        self.query = [:]
        self.body = try prepared.body.map { try CanonicalJSON.data(for: $0) }
        self.accept = prepared.accept
        self.preparedTarget = .init(method: method, path: path, query: prepared.percentEncodedQuery,
                                    body: body, accept: accept)
    }
}

public struct ASCResponse: Equatable, Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public protocol ASCTransporting: Sendable {
    func send(_ request: ASCRequest) async throws -> ASCResponse
    /// Rejects a request this transport would refuse locally, without sending it.
    /// Callers use it before recording intent, so a refusal cannot look like a lost write.
    func validate(_ request: ASCRequest) throws
}

extension ASCTransporting {
    public func validate(_ request: ASCRequest) throws {}
}

/// Placeholder transport for tests; every request fails with the
/// contract's `not_implemented` error and nothing is sent.
public struct UnimplementedASCTransport: ASCTransporting {
    public init() {}

    public func send(_ request: ASCRequest) async throws -> ASCResponse {
        throw OpsError(
            code: .notImplemented,
            message: "No App Store Connect transport is configured; this placeholder never sends a request."
        )
    }
}
