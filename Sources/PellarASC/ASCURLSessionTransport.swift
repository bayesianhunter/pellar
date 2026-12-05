import PellarCore
import Foundation

/// A redirect would change the reviewed destination or replay a request body.
public final class RefuseHTTPRedirects: NSObject, URLSessionTaskDelegate {
    public static let shared = RefuseHTTPRedirects()

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct ASCTransportConfiguration: Sendable {
    public var baseURL: URL
    public var timeout: TimeInterval

    public init(
        baseURL: URL = URL(string: "https://api.appstoreconnect.apple.com")!,
        timeout: TimeInterval = 30
    ) {
        self.baseURL = baseURL
        self.timeout = timeout
    }
}

/// The real App Store Connect transport: signs each request with a bearer
/// JWT from the token provider and performs it over URLSession. Status-code
/// classification lives in `ASCClient`, not here — the transport returns
/// every HTTP response as data and only throws for connection-level failures
/// (`transport_error`) or token/configuration problems surfaced by the
/// provider.
public final class URLSessionASCTransport: ASCTransporting {
    private let tokenProvider: ASCTokenProvider
    private let configuration: ASCTransportConfiguration
    private let session: URLSession

    public init(
        tokenProvider: ASCTokenProvider,
        configuration: ASCTransportConfiguration = ASCTransportConfiguration(),
        session: URLSession = StatelessHTTP.session
    ) {
        self.tokenProvider = tokenProvider
        self.configuration = configuration
        self.session = session
    }

    public func send(_ request: ASCRequest) async throws -> ASCResponse {
        let urlRequest = try Self.makeURLRequest(
            for: request,
            configuration: configuration,
            token: tokenProvider.token()
        )
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest, delegate: RefuseHTTPRedirects.shared)
        } catch {
            let urlError = error as? URLError
            throw OpsError(
                code: .transportError,
                message: "Request to App Store Connect failed: \(error.localizedDescription)",
                details: [
                    "path": .string(request.path),
                    "urlErrorCode": urlError.map { .int($0.errorCode) } ?? .null,
                ]
            )
        }
        guard let http = response as? HTTPURLResponse else {
            throw OpsError(
                code: .transportError,
                message: "Non-HTTP response from App Store Connect.",
                details: ["path": .string(request.path)]
            )
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                // Lowercased so lookups are case-insensitive by construction.
                headers[key.lowercased()] = value
            }
        }
        return ASCResponse(statusCode: http.statusCode, headers: headers, body: data)
    }

    /// Pure request construction, split out so tests can lock URL, query,
    /// header, and timeout behavior without any networking.
    public static func makeURLRequest(
        for request: ASCRequest,
        configuration: ASCTransportConfiguration,
        token: String
    ) throws -> URLRequest {
        let components: URLComponents
        if let prepared = request.preparedTarget {
            guard request.method == prepared.method, request.path == prepared.path,
                  request.query.isEmpty, request.body == prepared.body, request.accept == prepared.accept else {
                throw OpsError(code: .usageError, message: "A prepared operation request cannot be changed after construction.")
            }
            guard var target = URLComponents(url: configuration.baseURL, resolvingAgainstBaseURL: false),
                  ["https", "http"].contains(target.scheme?.lowercased() ?? ""), target.host?.isEmpty == false,
                  target.user == nil, target.password == nil,
                  prepared.path.hasPrefix("/"), !prepared.path.hasPrefix("//"),
                  validEncoded(prepared.path, allowed: "/:@!$&'()*+,;="),
                  prepared.query.map({ validEncoded($0, allowed: ",=&") }) ?? true else {
                throw OpsError(code: .usageError, message: "A prepared operation requires a valid HTTP target and encoded path/query.")
            }
            // Match appendingPathComponent's base-prefix behavior, removing
            // exactly one trailing separator without decoding any segment.
            let prefix = target.percentEncodedPath
            target.percentEncodedPath = (prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix) + prepared.path
            if let query = prepared.query { target.percentEncodedQuery = query }
            components = target
        } else {
            guard var target = URLComponents(
                url: configuration.baseURL.appendingPathComponent(request.path),
                resolvingAgainstBaseURL: false
            ) else {
                throw OpsError(code: .internalError, message: "Could not build a URL for path \(request.path).")
            }
            if !request.query.isEmpty {
                // Preserve the existing sorted dictionary encoding boundary.
                target.queryItems = request.query.sorted { $0.key < $1.key }
                    .map { URLQueryItem(name: $0.key, value: $0.value) }
            }
            components = target
        }
        guard let url = components.url else {
            throw OpsError(
                code: .internalError,
                message: "Could not build a URL for path \(request.path)."
            )
        }
        var urlRequest = URLRequest(url: url, timeoutInterval: configuration.timeout)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue(request.accept, forHTTPHeaderField: "Accept")
        if request.body != nil {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        urlRequest.setValue(
            "Pellar/\(ContractInfo.version)",
            forHTTPHeaderField: "User-Agent"
        )
        return urlRequest
    }

    /// URLComponents' percentEncoded setters require valid escapes. Check
    /// before assigning so malformed specification text cannot trap Foundation.
    private static func validEncoded(_ text: String, allowed extra: String) -> Bool {
        let allowed = Set(("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~" + extra).utf8)
        let bytes = Array(text.utf8)
        var index = 0
        func hex(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte) }
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count, hex(bytes[index + 1]), hex(bytes[index + 2]) else { return false }
                index += 3
            } else {
                guard allowed.contains(bytes[index]) else { return false }
                index += 1
            }
        }
        return true
    }
}
