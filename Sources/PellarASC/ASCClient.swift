import PellarCore
import Foundation

/// `nextCursor` is the opaque `--cursor` token. Page sizes are chosen so it
/// always resumes at exactly the first item the caller has not seen.
public struct ASCPagination: Sendable, Equatable {
    public let count: Int
    public let hasMore: Bool
    public let nextCursor: String?

    public init(count: Int, hasMore: Bool, nextCursor: String?) {
        self.count = count
        self.hasMore = hasMore
        self.nextCursor = nextCursor
    }
}

/// Which responses prove that a single resource does not exist. A response
/// without a `data` key proves nothing in any mode.
struct ASCAbsence: OptionSet, Sendable {
    let rawValue: Int
    /// HTTP 404 from the resource or relationship endpoint.
    static let notFound = ASCAbsence(rawValue: 1 << 0)
    /// A success whose `data` is an explicit `null`.
    static let nullData = ASCAbsence(rawValue: 1 << 1)
}

/// Typed App Store Connect operations over any `ASCTransporting`. This file
/// holds what every endpoint shares: HTTP status classification and cursor
/// pagination, where `limit` counts items across pages and each page asks for
/// `min(remaining, 200)`. Endpoints live in `ASCClient+<Resource>.swift`.
public struct ASCClient: Sendable {
    /// ASC's hard per-page maximum.
    static let pageSizeCap = 200

    /// Backstop against a misbehaving server feeding unbounded pagination: a
    /// legitimate traversal needs at most `limit` item-bearing pages (every
    /// page must advance the cursor, and pages with items shrink the
    /// remaining limit), plus at most this many empty-but-advancing pages.
    static let emptyPageRequestSlack = 16

    let transport: any ASCTransporting
    let now: @Sendable () -> Date

    /// `now` is injected so Retry-After HTTP-dates are testable against a fixed clock.
    public init(
        transport: any ASCTransporting,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.now = now
    }

    // MARK: - Pagination

    func fetchPages<Resource: Decodable & Sendable>(
        path: String,
        baseQuery: [String: String],
        limit: Int,
        cursor: String?,
        pageError: OpsError? = nil
    ) async throws -> (items: [Resource], pagination: ASCPagination) {
        var items: [Resource] = []
        var total: Int?
        var cursor = cursor
        var nextCursor: String? = nil
        var requestCount = 0
        // A next cursor already walked (including the caller's resume cursor)
        // means the server is cycling, whether A→A or A→B→A.
        var visitedCursors: Set<String> = []
        if let cursor {
            visitedCursors.insert(cursor)
        }
        // The CLI validates `--limit`, but a direct caller may pass Int.max; a
        // trap here would bypass the single-envelope error contract.
        let (budget, overflowed) = limit.addingReportingOverflow(Self.emptyPageRequestSlack)
        let maxRequests = overflowed ? Int.max : budget
        while items.count < limit {
            guard requestCount < maxRequests else {
                throw OpsError(
                    code: .remoteStateError,
                    message: "App Store Connect pagination did not converge for \(path) after \(requestCount) page requests; aborting instead of following an unbounded listing.",
                    details: [
                        "path": .string(path),
                        "pageRequests": .int(requestCount),
                        "itemsFetched": .int(items.count),
                    ]
                )
            }
            var query = baseQuery
            query["limit"] = String(min(limit - items.count, Self.pageSizeCap))
            if let cursor {
                query["cursor"] = cursor
            }
            let response = try await sendExpectingSuccess(
                ASCRequest(path: path, query: query)
            )
            requestCount += 1
            let document: ASCPagedDocument<Resource> = try decode(response, path: path)
            items.append(contentsOf: document.data)
            if let pageError {
                try Self.validateCollectionPage(response, document: document, path: path, cursor: cursor,
                                                fetched: items.count, bound: limit, total: &total, failure: pageError)
            }

            // A missing next link is the only exhaustion signal. A next link
            // without a usable, advancing cursor could never be resumed with
            // `--cursor`, so it fails closed instead of reporting hasMore.
            guard let nextLink = document.links?.next else {
                nextCursor = nil
                break
            }
            guard let parsed = Self.cursorParameter(in: nextLink), !parsed.isEmpty else {
                throw OpsError(
                    code: .remoteStateError,
                    message: "App Store Connect advertised a next page without an extractable cursor for \(path); pagination cannot continue or resume.",
                    details: [
                        "path": .string(path),
                        "nextLink": .string(nextLink),
                    ]
                )
            }
            guard visitedCursors.insert(parsed).inserted else {
                throw OpsError(
                    code: .remoteStateError,
                    message: "App Store Connect pagination revisited a cursor for \(path); aborting instead of looping over pages already walked.",
                    details: [
                        "path": .string(path),
                        "repeatedCursor": .string(parsed),
                        "pageRequests": .int(requestCount),
                    ]
                )
            }
            cursor = parsed
            nextCursor = parsed
            // Sparse pages are legal: an empty page with an advancing cursor
            // keeps following.
        }
        return (
            items,
            ASCPagination(
                count: items.count,
                // Contract invariant: hasMore ⟺ nextCursor != null.
                hasMore: nextCursor != nil,
                nextCursor: nextCursor
            )
        )
    }

    /// The whole collection, or `incomplete` when it holds more than `bound`
    /// items: callers decide from these lists, so a prefix must never pass.
    func fetchAll<Resource: Decodable & Sendable>(
        path: String,
        query: [String: String] = [:],
        bound: Int = pageSizeCap,
        requirePageEvidence: Bool = false,
        incomplete: @autoclosure () -> OpsError
    ) async throws -> [Resource] {
        let page: (items: [Resource], pagination: ASCPagination) = try await fetchPages(
            path: path, baseQuery: query, limit: bound, cursor: nil, pageError: requirePageEvidence ? incomplete() : nil
        )
        guard !page.pagination.hasMore else { throw incomplete() }
        return page.items
    }

    // A joint submission seals the entire unfiltered listing. A total and a self link
    // can each identify a page, but neither overrides conflicting evidence.
    private static func validateCollectionPage<Resource: Decodable & Sendable>(
        _ response: ASCResponse, document: ASCPagedDocument<Resource>, path: String, cursor: String?,
        fetched: Int, bound: Int, total: inout Int?, failure: OpsError
    ) throws {
        guard response.statusCode == 200, fetched <= bound, document.data.count <= pageSizeCap,
              let envelope = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              envelope["errors"] == nil else { throw failure }
        let links = envelope["links"] as? [String: Any]
        let paging = (envelope["meta"] as? [String: Any])?["paging"] as? [String: Any]
        if let count = document.meta?.paging?.total {
            guard count >= 0, count <= bound, total == nil || total == count else { throw failure }
            total = count
        } else if links?["self"] == nil || paging?["total"] != nil { throw failure }
        if let limit = document.meta?.paging?.limit {
            guard limit > 0, document.data.count <= limit else { throw failure }
        }
        if let link = links?["self"] {
            guard let text = link as? String,
                  try collectionCursor(text, path: path, failure: failure) == cursor else { throw failure }
        }
        let next = document.links?.next
        if let total {
            guard next == nil ? fetched == total : fetched < total else { throw failure }
        }
        let declared = paging?["nextCursor"]
        if let next {
            guard let token = try collectionCursor(next, path: path, failure: failure),
                  declared == nil || declared as? String == token else { throw failure }
        } else if let declared, !(declared is NSNull) { throw failure }
    }

    private static func collectionCursor(_ link: String, path: String, failure: OpsError) throws -> String? {
        guard let url = URLComponents(string: link), url.scheme == "https", url.host == "api.appstoreconnect.apple.com",
              url.port == nil, url.user == nil, url.password == nil, url.fragment == nil, url.path == path else { throw failure }
        let query = url.queryItems ?? []
        guard !query.contains(where: { $0.name.hasPrefix("filter[") || $0.name.hasPrefix("exists[") || $0.name == "sort" }) else { throw failure }
        let cursors = query.filter { $0.name == "cursor" }
        if cursors.isEmpty { return nil }
        guard cursors.count == 1, let token = cursors[0].value, !token.isEmpty,
              token.utf8.count <= OpenAPIRequestBuilder.maximumCursorBytes else { throw failure }
        return token
    }

    /// Normalizes an RFC 9110 §10.2.3 `Retry-After` value to non-negative
    /// seconds. Both legal forms are handled: delay-seconds and HTTP-date
    /// (IMF-fixdate plus the obsolete rfc850/asctime formats). Negative
    /// delays and past dates clamp to 0; anything else returns nil so the
    /// caller can preserve the raw value as evidence.
    public static func retryAfterSeconds(header: String, now: Date) -> Int? {
        let value = header.trimmingCharacters(in: .whitespaces)
        if let seconds = Int(value) {
            return max(0, seconds)
        }
        if !value.isEmpty && value.utf8.allSatisfy({ (48...57).contains($0) }) {
            return Int.max
        }
        if let date = Self.parseHTTPDate(value) {
            return max(0, Int(date.timeIntervalSince(now).rounded(.up)))
        }
        return nil
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",  // IMF-fixdate (preferred)
            "EEEE, dd-MMM-yy HH:mm:ss zzz",  // obsolete RFC 850
            "EEE MMM d HH:mm:ss yyyy",  // obsolete asctime (implied GMT)
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return date
            }
        }
        return nil
    }

    /// Only the cursor is taken from `links.next`; the follow-up request
    /// rebuilds its own query so the limit stays under caller control.
    static func cursorParameter(in nextLink: String) -> String? {
        URLComponents(string: nextLink)?
            .queryItems?
            .first { $0.name == "cursor" }?
            .value
    }

    func fetchSingle<Resource: Decodable & Sendable>(
        path: String,
        query: [String: String] = [:]
    ) async throws -> Resource {
        let response = try await sendExpectingSuccess(ASCRequest(path: path, query: query))
        let document: ASCSingleDocument<Resource> = try decode(response, path: path)
        return document.data
    }

    /// The resource, or nil when the response is a proof of absence that
    /// `absentOn` accepts. When `nullData` is accepted, a success without a
    /// `data` key throws `unproven`, or a decode error if none is given.
    func fetchIfPresent<Resource: Decodable & Sendable>(
        path: String,
        query: [String: String] = [:],
        absentOn absence: ASCAbsence,
        unproven: ((ASCResponse) -> OpsError)? = nil
    ) async throws -> Resource? {
        let response = try await transport.send(ASCRequest(path: path, query: query))
        if response.statusCode == 404, absence.contains(.notFound) { return nil }
        guard (200...299).contains(response.statusCode) else {
            throw Self.classify(response, path: path, now: now())
        }
        if absence.contains(.nullData) {
            let data = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["data"]
            if data is NSNull { return nil }
            if data == nil, let unproven { throw unproven(response) }
        }
        let document: ASCSingleDocument<Resource> = try decode(response, path: path)
        return document.data
    }

    func sendAndDecodeSingle<Resource: Decodable & Sendable>(
        _ request: ASCRequest
    ) async throws -> Resource {
        let response = try await sendExpectingSuccess(request)
        let document: ASCSingleDocument<Resource> = try decode(response, path: request.path)
        return document.data
    }

    static func jsonBody(_ object: [String: Any]) throws -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        } catch {
            throw OpsError(
                code: .internalError,
                message: "Could not encode an App Store Connect request body."
            )
        }
    }

    // MARK: - Classification

    func sendExpectingSuccess(_ request: ASCRequest) async throws -> ASCResponse {
        let response = try await transport.send(request)
        if (200...299).contains(response.statusCode) {
            return response
        }
        throw Self.classify(response, path: request.path, now: now())
    }

    /// Maps an ASC HTTP failure onto the contract's error taxonomy, carrying
    /// the evidence (`httpStatus`, `ascDiagnostics`, `retryAfterSeconds`) in
    /// `error.details` so an agent can branch or resume without re-probing.
    public static func classify(_ response: ASCResponse, path: String, now: Date = Date()) -> OpsError {
        var details: [String: JSONValue] = [
            "httpStatus": .int(response.statusCode),
            "path": .string(path),
        ]
        let diagnostics = ASCErrorDiagnostics.decode(response.body)
        if !diagnostics.isEmpty { details["ascDiagnostics"] = .array(diagnostics) }
        switch response.statusCode {
        case 401:
            return OpsError(
                code: .authenticationError,
                message: "App Store Connect rejected the credentials (HTTP 401). Run `pellar init` to recheck the key and issuer, or `pellar profiles update <name> --issuer-id <uuid>` to correct a saved issuer.",
                details: details
            )
        case 403:
            return OpsError(
                code: .authorizationError,
                message: "App Store Connect denied access (HTTP 403): the key is valid but lacks permission for \(path).",
                details: details
            )
        case 404:
            return OpsError(
                code: .remoteStateError,
                message: "App Store Connect resource not found (HTTP 404): \(path).",
                details: details
            )
        case 429:
            var message = "App Store Connect rate limit hit (HTTP 429)."
            if let header = response.headers["retry-after"],
               let seconds = Self.retryAfterSeconds(header: header, now: now) {
                details["retryAfterSeconds"] = .int(seconds)
                message += " Retry after \(seconds)s."
            } else {
                message += " Retry later."
            }
            return OpsError(code: .rateLimited, message: message, details: details)
        case 400...499:
            return OpsError(
                code: .remoteStateError,
                message: "App Store Connect rejected the request (HTTP \(response.statusCode)) for \(path).",
                details: details
            )
        default:
            return OpsError(
                code: .transportError,
                message: "App Store Connect server error (HTTP \(response.statusCode)) for \(path); safe to retry.",
                details: details
            )
        }
    }

    func decode<Document: Decodable>(
        _ response: ASCResponse,
        path: String
    ) throws -> Document {
        do {
            return try JSONDecoder().decode(Document.self, from: response.body)
        } catch {
            throw OpsError(
                code: .transportError,
                message: "App Store Connect returned a response this tool could not decode for \(path).",
                details: [
                    "httpStatus": .int(response.statusCode),
                    "path": .string(path),
                    "reason": .string("\(error)"),
                ]
            )
        }
    }
}
