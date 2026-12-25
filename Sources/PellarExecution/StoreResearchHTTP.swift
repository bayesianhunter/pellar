import CryptoKit
import Foundation
import PellarASC
import PellarCore

package struct StoreResearchHTTP: Sendable {
    package typealias Fetch = @Sendable (URLRequest) async throws -> ASCResponse
    package let fetch: Fetch
    package let pace: @Sendable () async throws -> Void
    /// Sleeps for the seconds Apple asked for.
    package let wait: @Sendable (Int) async throws -> Void
    package let now: @Sendable () -> Date

    package init(fetch: @escaping Fetch, pace: @escaping @Sendable () async throws -> Void = {},
                 wait: @escaping @Sendable (Int) async throws -> Void = { _ in },
                 now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetch = fetch
        self.pace = pace
        self.wait = wait
        self.now = now
    }

    package static let live = Self(fetch: { request in
        let (bytes, response) = try await StatelessHTTP.session.bytes(for: request, delegate: RefuseHTTPRedirects.shared)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let limit = http.statusCode == 200 ? 8 * 1024 * 1024 : 64 * 1024
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else {
                if http.statusCode == 200 { throw URLError(.dataLengthExceedsMaximum) }
                break
            }
            data.append(byte)
        }
        let headers = ["Retry-After", "RateLimit-Reset", "Location"].reduce(into: [String: String]()) { headers, name in
            headers[name] = http.value(forHTTPHeaderField: name)
        }
        return ASCResponse(statusCode: http.statusCode, headers: headers, body: data)
    }, pace: { try await Task.sleep(for: .milliseconds(3100)) }, wait: { try await Task.sleep(for: .seconds($0)) })

    func decode<T: Decodable>(_ type: T.Type, _ request: URLRequest, service: String) async throws -> T {
        let response: ASCResponse
        do { response = try await fetch(request) }
        catch { throw OpsError(code: .transportError, message: "\(service) request failed. Check connectivity and try again.") }
        let code: OpsErrorCode
        switch response.statusCode {
        case 200:
            guard let result = try? JSONDecoder().decode(T.self, from: response.body) else {
                throw OpsError(code: .remoteStateError, message: "Unrecognized \(service) response. No observation saved.")
            }
            return result
        case 401: code = .authenticationError
        case 403: code = .authorizationError
        case 429: code = .rateLimited
        case 500...599: code = .transportError
        default: code = .remoteStateError
        }
        var details: [String: JSONValue] = ["httpStatus": .int(response.statusCode)]
        var message = "\(service) returned HTTP \(response.statusCode)."
        if let value = try? JSONDecoder().decode(JSONValue.self, from: response.body) {
            let error = value[ads: "error"]
            let candidates = [error[ads: "code"], error[ads: "errors"].adsArray?.first?[ads: "messageCode"] ?? .null, value[ads: "code"]]
            if let code = candidates.compactMap(Self.symbol).first {
                details["appleErrorCode"] = .string(code)
                message += " Apple error \(code)."
            }
            if service == "Apple Ads", let issues = (error == .null ? value : error)[ads: "details"].adsArray {
                let safe = issues.prefix(8).compactMap(Self.validationDetail)
                if !safe.isEmpty { details["appleErrorDetails"] = .array(safe) }
            }
        }
        if response.statusCode == 429 {
            // Apple Ads sends Retry-After on 429 and RateLimit-Reset (delta seconds) on every response.
            let seconds = response.headers["Retry-After"].flatMap { ASCClient.retryAfterSeconds(header: $0, now: now()) }
                ?? response.headers["RateLimit-Reset"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { max(0, $0) }
            if let seconds {
                details["retryAfterSeconds"] = .int(seconds)
                message += " Retry after \(seconds)s."
            }
        }
        throw OpsError(code: code, message: message + " No observation saved.", details: details)
    }

    private static func symbol(_ value: JSONValue) -> String? {
        guard let code = value.adsString, code.wholeMatch(of: /[A-Z][A-Z0-9_.]{0,63}/) != nil else { return nil }
        return code
    }

    // Never persist Apple's free-form messages or arbitrary info fields in a write journal.
    private static func validationDetail(_ issue: JSONValue) -> JSONValue? {
        guard let code = symbol(issue[ads: "code"]) else { return nil }
        var result: AdsFields = ["code": .string(code)]
        let fields = ["name", "status", "adGroupId", "campaignId", "creativeId", "creativeType", "destination",
                      "bid", "bidStrategy", "dailyBudget", "matchType", "text", "startTime", "endTime", "filters", "timeRange"]
        if let field = issue[ads: "info"][ads: "field"].adsString, fields.contains(field) {
            result["field"] = .string(field)
        }
        return .object(result)
    }
}

package struct AdsInsights {
    let http: StoreResearchHTTP
    private let bearer: String
    let identitySHA256: String

    package static func connect(directory: String, http: StoreResearchHTTP) async throws -> Self {
        try await connect(profile: AdsProfile.legacy(directory: directory), http: http)
    }

    package static func connect(profile: AdsProfile, http: StoreResearchHTTP) async throws -> Self {
        guard let ids = profile.identifiers else {
            throw OpsError(code: .configurationError, message: "Finish Apple Ads registration with pellar init --goal apple-ads.")
        }
        let (client, team, kid) = (ids.client, ids.team, ids.key)
        let key = try profile.privateKey()
        let iat = Int(http.now().timeIntervalSince1970)
        let header = try CanonicalJSON.data(for: ["alg": "ES256", "kid": kid, "typ": "JWT"])
        let claims: JSONValue = ["aud": "https://appleid.apple.com", "sub": .string(client), "iss": .string(team),
                                 "iat": .int(iat), "exp": .int(iat + 300)]
        let input = Base64URL.encode(header) + "." + Base64URL.encode(try CanonicalJSON.data(for: claims))
        guard let signature = try? key.signature(for: Data(input.utf8)) else {
            throw OpsError(code: .configurationError, message: "Could not sign with the selected Apple Ads key.")
        }
        let secret = input + "." + Base64URL.encode(signature.rawRepresentation)
        OpsContext.current.secretVault.register(secret)
        var request = URLRequest(url: URL(string: "https://appleid.apple.com/auth/oauth2/token")!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("grant_type=client_credentials&scope=searchadsorg&client_id=\(client)&client_secret=\(secret)".utf8)
        struct Token: Decodable {
            let access_token: String
            let token_type: String
        }
        let token = try await http.decode(Token.self, request, service: "Apple Ads OAuth")
        guard token.token_type.lowercased() == "bearer",
              token.access_token.wholeMatch(of: /[A-Za-z0-9._~+\/-]+=*/) != nil else {
            throw OpsError(code: .authenticationError, message: "Invalid Apple Ads access token response.")
        }
        OpsContext.current.secretVault.registerSensitive(token.access_token)
        return try Self(http: http, bearer: token.access_token,
                        identitySHA256: CanonicalJSON.sha256(of: [client, team, kid, profile.publicKeySHA256]))
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        return request
    }

    func platform(_ path: String, account: Int, method: String, body: AdsFields? = nil) async throws -> JSONValue {
        var req = request(URL(string: "https://api.ads.apple.com/v1/" + path)!)
        req.httpMethod = method
        req.setValue("adAccountId=\(account)", forHTTPHeaderField: "X-AP-Context")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try CanonicalJSON.data(for: body)
        }
        let value = try await http.decode(JSONValue.self, req, service: "Apple Ads")
        guard value[ads: "error"] == .null, value[ads: "result"] != .null,
              try !CanonicalJSON.string(for: value).contains(bearer) else {
            throw OpsError(code: .remoteStateError, message: "Unexpected Apple Ads envelope or sensitive content.")
        }
        return value
    }

    package struct ACL: Codable {
        package struct Account: Codable {
            package let id: Int
            package let name: String?
        }
        package let adAccount: Account
        package let roles: [String]
    }

    package func accounts() async throws -> [ACL] {
        struct Response: Decodable {
            struct Result: Decodable { let acls: [ACL] }
            let result: Result
            let error: JSONValue?
        }
        let req = request(URL(string: "https://api.ads.apple.com/v1/acls")!)
        let response = try await http.decode(Response.self, req, service: "Apple Ads account discovery")
        guard response.error == nil else { throw OpsError(code: .authorizationError, message: "Apple Ads account discovery returned an error.") }
        let rows = response.result.acls
        func safe(_ value: String) -> Bool {
            value.rangeOfCharacter(from: .controlCharacters) == nil && !value.contains(bearer)
        }
        guard Set(rows.map(\.adAccount.id)).count == rows.count, rows.allSatisfy({
            $0.adAccount.id > 0 && safe($0.adAccount.name ?? "") && $0.roles.allSatisfy(safe)
        }) else {
            throw OpsError(code: .remoteStateError, message: "Invalid Apple Ads account details or ambiguous IDs.")
        }
        return rows
    }
    package func popularity(market: StoreMarket, accountID: Int, query: PopularityQuery) async throws -> StoreObservation {
        let sample = try await popularityPage(country: market.country, accountID: accountID, query: query, offset: 0)
        return try StoreObservation(market: market, at: http.now(), evidence: .popularity(sample))
    }

    /// Pass `accountChecked` after a first page succeeded, so a long run reads the account list once.
    func popularityPage(country: String, accountID: Int, query: PopularityQuery, offset: Int, accountChecked: Bool = false) async throws -> PopularitySample {
        struct Response: Decodable {
            struct Result: Decodable { let rows: [PopularitySample.Row] }
            struct Page: Decodable { let offset: Int; let pageSize: Int }
            let result: Result
            let pagination: Page?
        }
        if !accountChecked {
            guard try await accounts().contains(where: { $0.adAccount.id == accountID }) else {
                throw OpsError(code: .authorizationError, message: "Requested Apple Ads account is absent from this identity's ACL. Check aso accounts.")
            }
        }
        var req = request(URL(string: "https://api.ads.apple.com/v1/insights/apps/search-term-popularity/query")!)
        req.httpMethod = "POST"
        req.setValue("adAccountId=\(accountID)", forHTTPHeaderField: "X-AP-Context")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try CanonicalJSON.data(for: query.body(country: country, offset: offset))
        let response = try await http.decode(Response.self, req, service: "Apple Ads search term popularity")
        // A short page can report the returned row count instead of the requested limit.
        if let page = response.pagination,
           page.offset != offset || (page.pageSize != query.limit && page.pageSize != response.result.rows.count) {
            throw OpsError(code: .remoteStateError, message: "Unexpected popularity result page.",
                           details: ["offset": .int(page.offset), "pageSize": .int(page.pageSize),
                                     "returned": .int(response.result.rows.count), "limit": .int(query.limit)])
        }
        guard !response.result.rows.contains(where: { $0.searchTerm.contains(bearer) }) else {
            throw OpsError(code: .remoteStateError, message: "Unexpected sensitive content in Apple Ads results.")
        }
        let sample = PopularitySample(query: query, rows: response.result.rows, accountID: accountID)
        guard (offset == 0 || response.pagination != nil), sample.valid(country: country) else {
            throw OpsError(code: .remoteStateError, message: "Popularity page does not match the requested scope.")
        }
        return sample
    }
}
