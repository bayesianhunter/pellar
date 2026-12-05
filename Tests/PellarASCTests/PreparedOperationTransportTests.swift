import PellarASC
import PellarCore
import Foundation
import Testing

@Suite("Prepared official operations preserve the HTTP target", .enabled(if: ProcessInfo.processInfo.environment["PELLAR_OPENAPI_SPEC_PATH"] != nil, "Requires the pinned external Apple schema"))
struct PreparedOperationTransportTests {
    private func prepare(_ method: String, _ path: String, values: [String: JSONValue] = [:], query: [String: JSONValue] = [:], body: JSONValue? = nil, accept: String? = nil) throws -> APIPreparedRequest {
        let catalog = try OfficialAPICatalog.bundled()
        let id = try #require(catalog.operations.first { $0.method == method && $0.path == path }?.operationID)
        return try catalog.requestBuilder().prepare(.init(operationID: id, path: values, query: query, body: body, accept: accept))
    }
    private func wire(_ prepared: APIPreparedRequest, base: String = "https://example.invalid", timeout: TimeInterval = 30) throws -> URLRequest {
        try URLSessionASCTransport.makeURLRequest(for: ASCRequest(prepared: prepared),
            configuration: .init(baseURL: #require(URL(string: base)), timeout: timeout), token: "SYNTHETIC.TOKEN.ONLY")
    }

    @Test("encoded path parameters cannot alter host, query, fragment or segment boundaries")
    func reservedPath() throws {
        for value in ["a/b ?#%", "//other.invalid/a/../b?next=x#fragment", "https://other.invalid/@user\\path", "already%2Fencoded"] {
            let prepared = try prepare("GET", "/v1/apps/{id}", values: ["id": .string(value)])
            let request = try wire(prepared)
            let url = try #require(request.url)
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(components.host == "example.invalid" && components.user == nil)
            #expect(components.percentEncodedPath == prepared.percentEncodedPath)
            #expect(components.query == nil && components.fragment == nil)
            #expect(url.absoluteString == "https://example.invalid" + prepared.percentEncodedPath)
        }
    }

    @Test("encoded array items retain literal commas and percent signs independently of delimiters")
    func arrayQuery() throws {
        let prepared = try prepare("GET", "/v1/betaGroups", query: ["filter[name]": ["Alpha,Beta", "A&B", "%2F", "A B"], "limit": 2])
        let request = try wire(prepared)
        let url = try #require(request.url)
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query == "filter%5Bname%5D=Alpha%2CBeta,A%26B,%252F,A%20B&limit=2")
        #expect(query == prepared.percentEncodedQuery)
        #expect(!query.contains("%252C") && !query.contains("%255B"))
    }

    @Test("prepared JSON body uses canonical bytes with the existing authentication and timeout headers")
    func canonicalBody() throws {
        let body: JSONValue = ["data": ["type": "betaGroups", "attributes": ["name": "Synthetic/A", "isInternalGroup": false], "relationships": ["app": ["data": ["type": "apps", "id": "fixture-app"]]]]]
        let prepared = try prepare("POST", "/v1/betaGroups", body: body)
        let asc = try ASCRequest(prepared: prepared)
        let request = try wire(prepared, timeout: 17)
        #expect(asc.body == (try CanonicalJSON.data(for: body)))
        #expect(request.httpBody == asc.body && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC.TOKEN.ONLY")
        #expect(request.timeoutInterval == 17)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Pellar/\(ContractInfo.version)")
    }

    @Test("gzip, CSV and vendor response media survive the transport boundary")
    func responseMedia() throws {
        let gzip = try prepare("GET", "/v1/financeReports", query: ["filter[vendorNumber]": ["fixture"], "filter[reportType]": ["FINANCIAL"], "filter[regionCode]": ["US"], "filter[reportDate]": ["2026-01"]])
        let csv = try prepare("GET", "/v1/apps/{id}/appPricePoints", values: ["id": "fixture"], accept: "text/csv")
        let vendor = try prepare("GET", "/v1/apps/{id}/performanceOverviews", values: ["id": "fixture"])
        for (prepared, accept) in [(gzip, "application/a-gzip"), (csv, "text/csv"), (vendor, "application/vnd.apple.xcode-overview+json")] {
            let request = try wire(prepared)
            #expect(request.value(forHTTPHeaderField: "Accept") == accept)
            #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "Content-Type") == nil)
        }
    }

    @Test("base URL prefixes, trailing separators, encoded components and configured query behavior match legacy")
    func basePrefixes() throws {
        let prepared = try prepare("GET", "/v1/apps/{id}", values: ["id": "fixture"])
        for base in ["https://example.invalid/prefix", "https://example.invalid/prefix/", "https://example.invalid/prefix//", "http://localhost:8080/prefix%2Fpart?existing=1#configured"] {
            let request = try wire(prepared, base: base)
            let legacy = try URLSessionASCTransport.makeURLRequest(for: ASCRequest(path: prepared.percentEncodedPath),
                configuration: .init(baseURL: #require(URL(string: base))), token: "SYNTHETIC.TOKEN.ONLY")
            #expect(request.url == legacy.url)
        }
        let encoded = try prepare("GET", "/v1/apps/{id}", values: ["id": "a/b"])
        #expect(try wire(encoded, base: "https://example.invalid/prefix%2Fpart/").url?.absoluteString == "https://example.invalid/prefix%2Fpart/v1/apps/a%2Fb")
    }

    @Test("legacy requests retain mutable fields and their existing one-time query encoding")
    func legacy() throws {
        var asc = ASCRequest(path: "/unused")
        asc.path = "/v1/apps/a%2Fb"
        asc.query = ["name": "A,B", "limit": "2"]
        let request = try URLSessionASCTransport.makeURLRequest(for: asc, configuration: .init(), token: "SYNTHETIC.TOKEN.ONLY")
        #expect(request.url?.absoluteString == "https://api.appstoreconnect.apple.com/v1/apps/a%252Fb?limit=2&name=A,B")
    }

    @Test("mutating any prepared legacy view fails rather than changing an encoded operation")
    func preparedCannotBeChanged() throws {
        let prepared = try prepare("GET", "/v1/apps/{id}", values: ["id": "fixture"])
        for field in ["method", "path", "query", "body", "accept"] {
            var asc = try ASCRequest(prepared: prepared)
            switch field {
            case "method": asc.method = "DELETE"
            case "path": asc.path = "/v1/users"
            case "query": asc.query = ["added": "value"]
            case "body": asc.body = Data("{}".utf8)
            default: asc.accept = "text/csv"
            }
            #expect(throws: OpsError.self) { _ = try URLSessionASCTransport.makeURLRequest(for: asc, configuration: .init(), token: "SYNTHETIC.TOKEN.ONLY") }
        }
    }

    @Test("malformed encoded specification text fails safely before Foundation percent setters")
    func malformedTarget() throws {
        for path in ["/v1/fixtures/%", "/v1/fixtures/%GG", "/v1/fixtures/未编码"] {
            let document: JSONValue = ["paths": .object([path: ["get": ["operationId": "fixture", "responses": ["200": [:]]]]])]
            let prepared = try OpenAPIRequestBuilder(specification: CanonicalJSON.data(for: document)).prepare(.init(operationID: "fixture"))
            #expect(throws: OpsError.self) { _ = try wire(prepared) }
        }
        let prepared = try prepare("GET", "/v1/apps/{id}", values: ["id": "fixture"])
        for base in ["file:///tmp/fixture", "https://user:password@example.invalid"] {
            #expect(throws: OpsError.self) { _ = try wire(prepared, base: base) }
        }
    }
}
