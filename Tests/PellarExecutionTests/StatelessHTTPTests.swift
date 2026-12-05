import CryptoKit
import Foundation
import PellarASC
import PellarCore
import PellarExecution
import Testing

@Suite("Credentialed HTTP stores nothing and follows no redirect")
struct StatelessHTTPTests {
    @Test("the shared session has no cache, cookie or credential store")
    func sessionStoresNothing() {
        let configuration = StatelessHTTP.session.configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("every credentialed transport defaults to the stateless session")
    func transportsDefaultToStatelessSession() throws {
        let asc = URLSessionASCTransport(tokenProvider: try Self.tokenProvider())
        let upload = URLSessionBuildUploadBinaryTransport()
        for transport in [asc as Any, upload] {
            let session = Mirror(reflecting: transport).children.first { $0.label == "session" }?.value
            #expect((session as? URLSession) === StatelessHTTP.session)
        }
        let segments = Mirror(reflecting: URLSessionSignedSegmentDownloader()).children
            .first { $0.label == "configuration" }?.value as? URLSessionConfiguration
        #expect(segments?.urlCache == nil)
        #expect(segments?.httpCookieStorage == nil)
    }

    @Test("a cacheable bearer response is stored by a caching session but not by the stateless one")
    func cacheableResponseIsNotStored() async throws {
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0)
        let caching = Self.stubbed { $0.urlCache = cache; $0.requestCachePolicy = .useProtocolCachePolicy }
        let control = try await Self.ascTransport(session: caching).send(ASCRequest(path: "/v1/apps"))
        #expect(control.statusCode == 200)
        #expect(await Self.eventually(attempts: 400) { cache.currentMemoryUsage > 0 })

        let stateless = Self.stubbed()
        let token = UUID().uuidString.lowercased()
        let response = try await Self.ascTransport(session: stateless).send(ASCRequest(path: "/\(token)"))
        #expect(response.statusCode == 200)
        let url = try #require(URL(string: "https://\(StubProtocol.serviceHost)/\(token)"))
        #expect(!(await Self.eventually { URLCache.shared.cachedResponse(for: URLRequest(url: url)) != nil }))
    }

    @Test("the ASC transport refuses a redirect, so the bearer token never reaches the target")
    func ascTransportRefusesRedirect() async throws {
        let token = UUID().uuidString.lowercased()
        let response = try await Self.ascTransport(session: Self.stubbed())
            .send(ASCRequest(path: "/\(StubProtocol.redirectPrefix)\(token)"))
        #expect(response.statusCode == 307)
        #expect(StubProtocol.log.targetRequests(token: token).isEmpty)
    }

    @Test("the upload transport refuses a redirect, so signed headers never reach the target")
    func uploadTransportRefusesRedirect() async throws {
        let token = UUID().uuidString.lowercased()
        let operation = try JSONDecoder().decode(ASCUploadOperation.self, from: Data(
            #"{"method":"PUT","url":"https://\#(StubProtocol.serviceHost)/\#(StubProtocol.redirectPrefix)\#(token)","partNumber":1,"requestHeaders":[{"name":"X-Apple-Part","value":"signed-secret"}]}"#.utf8))
        let transport = URLSessionBuildUploadBinaryTransport(
            configuration: try .init(requestTimeoutSeconds: 5), session: Self.stubbed())
        await #expect(throws: OpsError.self) { _ = try await transport.upload(operation: operation, bytes: Data("abc".utf8)) }
        #expect(StubProtocol.log.targetRequests(token: token).isEmpty)
    }

    @Test("the Sentry fetch refuses a redirect, so the org token never reaches the target")
    func sentryFetchRefusesRedirect() async throws {
        let token = UUID().uuidString.lowercased()
        let url = try #require(URL(string: "https://\(StubProtocol.serviceHost)/\(StubProtocol.redirectPrefix)\(token)"))
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Bearer sentry-org-token", forHTTPHeaderField: "Authorization")
        let (_, response) = try await SentryCrashSymbolLookup.fetchRefusingRedirects(session: Self.stubbed())(request)
        #expect((response as? HTTPURLResponse)?.statusCode == 307)
        #expect(StubProtocol.log.targetRequests(token: token).isEmpty)
    }

    private static func tokenProvider() throws -> ASCTokenProvider {
        ASCTokenProvider(credentials: ASCCredentials(
            identity: .team(issuerID: "test-issuer-id", keyID: "TESTKEY123"),
            privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation, privateKeyPath: "/tmp/test-key.p8",
            kindSource: .flag, issuerSource: .flag, keySource: .flag, privateKeySource: .flag))
    }

    private static func ascTransport(session: URLSession) throws -> URLSessionASCTransport {
        URLSessionASCTransport(
            tokenProvider: try tokenProvider(),
            configuration: .init(baseURL: URL(string: "https://\(StubProtocol.serviceHost)")!, timeout: 5),
            session: session)
    }

    private static func stubbed(_ adjust: (URLSessionConfiguration) -> Void = { _ in }) -> URLSession {
        let configuration = StatelessHTTP.configuration
        configuration.protocolClasses = [StubProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        adjust(configuration)
        return URLSession(configuration: configuration)
    }

    private static func eventually(attempts: Int = 20, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<attempts {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }
}

/// Answers every request without the network. A path starting with
/// `redirectPrefix` gets a 307 to the same path on `targetHost`.
private final class StubProtocol: URLProtocol {
    static let serviceHost = "service.pellar.invalid"
    static let targetHost = "target.pellar.invalid"
    static let redirectPrefix = "redirect-"
    static let log = RequestLog()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let client else { return }
        Self.log.record(request)
        if url.host == Self.serviceHost, url.path.hasPrefix("/" + Self.redirectPrefix) {
            var target = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            target.host = Self.targetHost
            var redirected = request
            redirected.url = target.url
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.url!.absoluteString])!
            client.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Cache-Control": "public, max-age=3600", "Content-Type": "application/json",
        ])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client.urlProtocol(self, didLoad: Data(#"{"data":[]}"#.utf8))
        client.urlProtocolDidFinishLoading(self)
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    func record(_ request: URLRequest) { lock.withLock { requests.append(request) } }

    func targetRequests(token: String) -> [URLRequest] {
        lock.withLock {
            requests.filter { $0.url?.host == StubProtocol.targetHost && $0.url?.path.hasSuffix(token) == true }
        }
    }
}
