@testable import PellarASC
import PellarCore
import Foundation
import Testing

@Suite("HTTP status classification")
struct ClassificationTests {
    private func classified(_ response: ASCResponse, now: Date = Date()) async -> OpsError? {
        let client = ASCClient(transport: ScriptedTransport(response), now: { now })
        do {
            _ = try await client.listApps(limit: 1, cursor: nil)
            return nil
        } catch {
            return error as? OpsError
        }
    }

    @Test("401 is authentication_error with httpStatus evidence")
    func unauthorized() async {
        let body = #"{"errors":[{"status":"401","code":"NOT_AUTHORIZED","title":"Auth failed","detail":"Bad key"}]}"#
        let error = await classified(
            ASCResponse(statusCode: 401, body: Data(body.utf8))
        )
        #expect(error?.code == .authenticationError)
        #expect(error?.message.contains("pellar profiles update") == true)
        #expect(error?.details?["httpStatus"] == .int(401))
        #expect(error?.details?["ascErrors"] == nil)
        #expect(error?.details?["ascDiagnostics"] == .array([
            .object(["code": .string("NOT_AUTHORIZED"), "status": .string("401")]),
        ]))
    }

    @Test("live ASC diagnostics preserve field names across resources while journal evidence stays allowlisted")
    func fieldPointersProtectValues() throws {
        let pointers = [
            "/data/attributes/publicLinkLimit", "/data/attributes/publicLinkEnabled",
            "/data/attributes/feedbackEnabled", "/data/attributes/productId",
            "/data/attributes/reviewNote", "/data/attributes/subscriptionPeriod",
            "/data/relationships/subscriptionGroup", "/data/attributes/description",
            "/data/attributes/reflected value", "/data/attributes/password~1fixture",
            "/data/relationships/testers/data/0/id", "/data/attributes/" + String(repeating: "long", count: 40),
        ]
        let body = try JSONSerialization.data(withJSONObject: ["errors": pointers.map {
            ["code": "ENTITY_ERROR.ATTRIBUTE.INVALID", "source": ["pointer": $0], "detail": "PRIVATE_VALUE"]
        }])
        let error = ASCClient.classify(.init(statusCode: 409, body: body), path: "/v1/betaGroups/fixture")

        func fields(_ details: [String: JSONValue]?) -> [String] {
            guard case .array(let rows)? = details?["ascDiagnostics"] else {
                Issue.record("missing ASC diagnostics")
                return []
            }
            return rows.compactMap { row in
                guard case .object(let item) = row, case .string(let pointer)? = item["pointer"] else { return nil }
                return pointer
            }
        }
        #expect(fields(error.details) == Array(pointers.prefix(8)))
        #expect(fields(ASCErrorDiagnostics.evidence(for: error)) == ["/data/attributes/description"])
        #expect(!String(decoding: try CanonicalJSON.data(for: error.details), as: UTF8.self).contains("PRIVATE_VALUE"))
    }

    @Test("403 is authorization_error, distinct from 401")
    func forbidden() async {
        let error = await classified(ASCResponse(statusCode: 403))
        #expect(error?.code == .authorizationError)
    }

    @Test("404 is remote_state_error")
    func notFound() async {
        let error = await classified(ASCResponse(statusCode: 404))
        #expect(error?.code == .remoteStateError)
    }

    @Test("429 is rate_limited and preserves Retry-After as resumable evidence")
    func rateLimited() async {
        let error = await classified(
            ASCResponse(statusCode: 429, headers: ["retry-after": "42"])
        )
        #expect(error?.code == .rateLimited)
        #expect(error?.details?["retryAfterSeconds"] == .int(42))
        #expect(error?.message.contains("42") == true)
        #expect(error?.message.contains("read-only") == false)
    }

    @Test("429 without Retry-After still classifies, without inventing a delay")
    func rateLimitedNoHeader() async {
        let error = await classified(ASCResponse(statusCode: 429))
        #expect(error?.code == .rateLimited)
        #expect(error?.details?["retryAfterSeconds"] == nil)
        #expect(error?.details?["retryAfterRaw"] == nil)
    }

    @Test("Retry-After HTTP-date normalizes to seconds against the injected clock")
    func rateLimitedHTTPDate() async {
        // "Sun, 06 Nov 1994 08:49:37 GMT" == 784111777 epoch; clock 42s earlier.
        let now = Date(timeIntervalSince1970: 784_111_777 - 42)
        let error = await classified(
            ASCResponse(statusCode: 429, headers: ["retry-after": "Sun, 06 Nov 1994 08:49:37 GMT"]),
            now: now
        )
        #expect(error?.code == .rateLimited)
        #expect(error?.details?["retryAfterSeconds"] == .int(42))
        #expect(error?.details?["retryAfterRaw"] == nil)
    }

    @Test("Retry-After HTTP-date in the past clamps to 0, never negative")
    func rateLimitedPastDate() async {
        let now = Date(timeIntervalSince1970: 784_111_777 + 600)
        let error = await classified(
            ASCResponse(statusCode: 429, headers: ["retry-after": "Sun, 06 Nov 1994 08:49:37 GMT"]),
            now: now
        )
        #expect(error?.details?["retryAfterSeconds"] == .int(0))
    }

    @Test("negative Retry-After delay-seconds clamps to 0")
    func rateLimitedNegativeSeconds() async {
        let error = await classified(
            ASCResponse(statusCode: 429, headers: ["retry-after": "-5"])
        )
        #expect(error?.details?["retryAfterSeconds"] == .int(0))
    }

    @Test("unparseable Retry-After stays out of the error envelope")
    func rateLimitedUnparseable() async {
        let error = await classified(
            ASCResponse(statusCode: 429, headers: ["retry-after": "tomorrow-ish"])
        )
        #expect(error?.code == .rateLimited)
        #expect(error?.details?["retryAfterSeconds"] == nil)
        #expect(error?.details?["retryAfterRaw"] == nil)
        #expect(error?.message.contains("tomorrow-ish") == false)
    }

    @Test("500 is transport_error")
    func serverError() async {
        let error = await classified(ASCResponse(statusCode: 500))
        #expect(error?.code == .transportError)
    }

    @Test("undecodable success body is transport_error with a reason")
    func undecodableBody() async {
        let error = await classified(
            ASCResponse(statusCode: 200, body: Data("not json".utf8))
        )
        #expect(error?.code == .transportError)
        #expect(error?.details?["reason"] != nil)
    }
}

@Suite("Pagination")
struct PaginationTests {
    @Test("follows cursors across pages and sizes the last page to the remaining limit")
    func followsCursors() async throws {
        let transport = ScriptedTransport([
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(
                    ids: ["1", "2"],
                    next: "https://api.appstoreconnect.apple.com/v1/apps?cursor=CURSOR_A&limit=2"
                )
            ),
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(
                    ids: ["3"],
                    next: "https://api.appstoreconnect.apple.com/v1/apps?cursor=CURSOR_B&limit=1"
                )
            ),
        ])
        let client = ASCClient(transport: transport)
        let (items, pagination) = try await client.listApps(limit: 3, cursor: nil)

        #expect(items.map(\.id) == ["1", "2", "3"])
        #expect(pagination.count == 3)
        #expect(pagination.hasMore)
        #expect(pagination.nextCursor == "CURSOR_B")

        let requests = transport.recordedRequests
        #expect(requests.count == 2)
        #expect(requests[0].query["limit"] == "3")
        #expect(requests[0].query["cursor"] == nil)
        // Second page asks only for what's still missing, so the reported
        // nextCursor resumes exactly after the returned items.
        #expect(requests[1].query["limit"] == "1")
        #expect(requests[1].query["cursor"] == "CURSOR_A")
    }

    @Test("a listing with no next link ends with hasMore=false and no cursor")
    func exhaustedListing() async throws {
        let client = ASCClient(
            transport: ScriptedTransport(
                ASCResponse(statusCode: 200, body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: nil))
            )
        )
        let (items, pagination) = try await client.listApps(limit: 50, cursor: nil)
        #expect(items.count == 1)
        #expect(!pagination.hasMore)
        #expect(pagination.nextCursor == nil)
    }

    @Test("an explicit cursor is passed through on the first request")
    func resumesFromCursor() async throws {
        let transport = ScriptedTransport(
            ASCResponse(statusCode: 200, body: ASCTestSupport.pagedAppsBody(ids: ["9"], next: nil))
        )
        _ = try await ASCClient(transport: transport).listApps(limit: 1, cursor: "RESUME_ME")
        #expect(transport.recordedRequests[0].query["cursor"] == "RESUME_ME")
    }

    @Test("an empty intermediate page with an advancing cursor is followed, not truncated")
    func emptyIntermediatePage() async throws {
        let transport = ScriptedTransport([
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: "https://x.example/v1/apps?cursor=A")
            ),
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(ids: [], next: "https://x.example/v1/apps?cursor=B")
            ),
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(ids: ["2"], next: nil)
            ),
        ])
        let client = ASCClient(transport: transport)
        let (items, pagination) = try await client.listApps(limit: 2, cursor: nil)
        #expect(items.map(\.id) == ["1", "2"])
        #expect(transport.recordedRequests.count == 3)
        #expect(transport.recordedRequests[2].query["cursor"] == "B")
        #expect(!pagination.hasMore)
        #expect(pagination.nextCursor == nil)
    }

    @Test("a next link without an extractable cursor fails closed as remote_state_error")
    func missingCursorFailsClosed() async {
        let client = ASCClient(
            transport: ScriptedTransport(
                ASCResponse(
                    statusCode: 200,
                    body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: "https://x.example/v1/apps?limit=5")
                )
            )
        )
        do {
            _ = try await client.listApps(limit: 10, cursor: nil) as ([ASCAppResource], ASCPagination)
            Issue.record("expected remote_state_error")
        } catch let error as OpsError {
            #expect(error.code == .remoteStateError)
            #expect(error.details?["nextLink"] == .string("https://x.example/v1/apps?limit=5"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("a cursor that does not advance fails closed instead of looping")
    func repeatedCursorFailsClosed() async {
        let client = ASCClient(
            transport: ScriptedTransport([
                ASCResponse(
                    statusCode: 200,
                    body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: "https://x.example/v1/apps?cursor=A")
                ),
                ASCResponse(
                    statusCode: 200,
                    body: ASCTestSupport.pagedAppsBody(ids: [], next: "https://x.example/v1/apps?cursor=A")
                ),
            ])
        )
        do {
            _ = try await client.listApps(limit: 10, cursor: nil) as ([ASCAppResource], ASCPagination)
            Issue.record("expected remote_state_error")
        } catch let error as OpsError {
            #expect(error.code == .remoteStateError)
            #expect(error.details?["repeatedCursor"] == .string("A"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("a longer cursor cycle (A→B→A) fails closed, not just the A→A stall")
    func cursorCycleFailsClosed() async {
        let transport = ScriptedTransport([
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: "https://x.example/v1/apps?cursor=A")
            ),
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(ids: ["2"], next: "https://x.example/v1/apps?cursor=B")
            ),
            // Cycles back to A two hops later.
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(ids: ["3"], next: "https://x.example/v1/apps?cursor=A")
            ),
        ])
        let client = ASCClient(transport: transport)
        do {
            _ = try await client.listApps(limit: 100, cursor: nil) as ([ASCAppResource], ASCPagination)
            Issue.record("expected remote_state_error")
        } catch let error as OpsError {
            #expect(error.code == .remoteStateError)
            #expect(error.details?["repeatedCursor"] == .string("A"))
            #expect(error.details?["pageRequests"] == .int(3))
            // Fails on detection, without re-requesting the revisited page.
            #expect(transport.recordedRequests.count == 3)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("the caller's own --cursor counts as visited, so an immediate loop back to it fails closed")
    func initialCursorIsVisited() async {
        let client = ASCClient(
            transport: ScriptedTransport([
                ASCResponse(
                    statusCode: 200,
                    body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: "https://x.example/v1/apps?cursor=RESUME")
                )
            ])
        )
        do {
            _ = try await client.listApps(limit: 10, cursor: "RESUME") as ([ASCAppResource], ASCPagination)
            Issue.record("expected remote_state_error")
        } catch let error as OpsError {
            #expect(error.code == .remoteStateError)
            #expect(error.details?["repeatedCursor"] == .string("RESUME"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("an extreme limit does not trap the page budget: it errors or completes, never crashes")
    func extremeLimitDoesNotTrap() async throws {
        // Defense layer below the CLI's --limit validation: Int.max would
        // overflow `limit + slack` if computed naively.
        let client = ASCClient(
            transport: ScriptedTransport(
                ASCResponse(statusCode: 200, body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: nil))
            )
        )
        let (items, pagination) = try await client.listApps(limit: Int.max, cursor: nil)
        #expect(items.count == 1)
        #expect(!pagination.hasMore)
    }

    @Test("traversal aborts after the page-request bound instead of following an unbounded listing")
    func requestBoundFailsClosed() async {
        // limit 1 → bound is 1 + emptyPageRequestSlack requests; script that
        // many empty pages, every one advancing to a fresh cursor.
        let bound = 1 + ASCClient.emptyPageRequestSlack
        let responses = (0..<bound).map { index in
            ASCResponse(
                statusCode: 200,
                body: ASCTestSupport.pagedAppsBody(ids: [], next: "https://x.example/v1/apps?cursor=C\(index)")
            )
        }
        let client = ASCClient(transport: ScriptedTransport(responses))
        do {
            _ = try await client.listApps(limit: 1, cursor: nil) as ([ASCAppResource], ASCPagination)
            Issue.record("expected remote_state_error")
        } catch let error as OpsError {
            #expect(error.code == .remoteStateError)
            #expect(error.details?["pageRequests"] == .int(bound))
            #expect(error.details?["itemsFetched"] == .int(0))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("builds list filters by app and sorts newest first")
    func buildsQuery() async throws {
        let transport = ScriptedTransport(
            ASCResponse(statusCode: 200, body: Data(#"{"data":[]}"#.utf8))
        )
        _ = try await ASCClient(transport: transport).listBuilds(appID: "1234567890", limit: 5, cursor: nil)
        let request = transport.recordedRequests[0]
        #expect(request.path == "/v1/builds")
        #expect(request.query["filter[app]"] == "1234567890")
        #expect(request.query["sort"] == "-uploadedDate")
    }

    @Test("cursor extraction reads only the cursor parameter")
    func cursorExtraction() {
        #expect(
            ASCClient.cursorParameter(
                in: "https://api.appstoreconnect.apple.com/v1/apps?limit=5&cursor=AbC123"
            ) == "AbC123"
        )
        #expect(ASCClient.cursorParameter(in: "https://x.example/v1/apps?limit=5") == nil)
    }
}

@Suite("DTO decoding")
struct ModelDecodingTests {
    @Test("unknown processingState values decode as their raw string")
    func unknownEnumSurvives() throws {
        let body = #"{"data":{"type":"builds","id":"b1","attributes":{"version":"42","processingState":"SOME_FUTURE_STATE","uploadedDate":"2026-08-01T00:00:00-07:00","expired":false,"minOsVersion":"16.0"}}}"#
        let document = try JSONDecoder().decode(
            ASCSingleDocument<ASCBuildResource>.self,
            from: Data(body.utf8)
        )
        #expect(document.data.attributes?.processingState == "SOME_FUTURE_STATE")
        #expect(ASCBuildProcessingState.isTerminal("SOME_FUTURE_STATE") == nil)
        #expect(ASCBuildProcessingState.isValid("SOME_FUTURE_STATE") == nil)
    }

    @Test("known processingState semantics")
    func knownStates() {
        #expect(ASCBuildProcessingState.isTerminal("PROCESSING") == false)
        #expect(ASCBuildProcessingState.isValid("PROCESSING") == nil)
        #expect(ASCBuildProcessingState.isTerminal("VALID") == true)
        #expect(ASCBuildProcessingState.isValid("VALID") == true)
        #expect(ASCBuildProcessingState.isTerminal("FAILED") == true)
        #expect(ASCBuildProcessingState.isValid("FAILED") == false)
        #expect(ASCBuildProcessingState.isValid("INVALID") == false)
    }

    @Test("missing attributes decode to nils, never a crash")
    func missingAttributes() throws {
        let document = try JSONDecoder().decode(
            ASCPagedDocument<ASCAppResource>.self,
            from: Data(#"{"data":[{"type":"apps","id":"a1"}]}"#.utf8)
        )
        #expect(document.data[0].id == "a1")
        #expect(document.data[0].attributes == nil)
    }

    @Test("current appVersionState and legacy appStoreState decode independently")
    func appStoreVersionStates() throws {
        let body = #"{"data":{"type":"appStoreVersions","id":"v1","attributes":{"platform":"IOS","versionString":"1.8.0","appStoreState":"READY_FOR_REVIEW","appVersionState":"PREPARE_FOR_SUBMISSION","releaseType":"MANUAL"}}}"#
        let document = try JSONDecoder().decode(
            ASCSingleDocument<ASCAppStoreVersionResource>.self, from: Data(body.utf8)
        )
        #expect(document.data.attributes?.appStoreState == "READY_FOR_REVIEW")
        #expect(document.data.attributes?.appVersionState == "PREPARE_FOR_SUBMISSION")
        #expect(Set(ASCAppVersionState.allCases.map(\.rawValue)).contains("READY_FOR_DISTRIBUTION"))
        #expect(Set(ASCReviewSubmissionState.allCases.map(\.rawValue)).contains("UNRESOLVED_ISSUES"))
        #expect(Set(ASCReviewSubmissionItemState.allCases.map(\.rawValue)).contains("APPROVED"))
    }
}

@Suite("URL request construction")
struct RequestBuildingTests {
    @Test("request carries bearer token, accept header, sorted query, and timeout")
    func buildsRequest() throws {
        let request = try URLSessionASCTransport.makeURLRequest(
            for: ASCRequest(path: "/v1/builds", query: ["sort": "-uploadedDate", "limit": "5"]),
            configuration: ASCTransportConfiguration(),
            token: "HEADER.PAYLOAD.SIG"
        )
        #expect(
            request.url?.absoluteString
                == "https://api.appstoreconnect.apple.com/v1/builds?limit=5&sort=-uploadedDate"
        )
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer HEADER.PAYLOAD.SIG")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.timeoutInterval == 30)
        #expect(request.httpMethod == "GET")
    }

    @Test("JSON writes add content type without changing the bearer boundary")
    func writeRequest() throws {
        let request = try URLSessionASCTransport.makeURLRequest(
            for: ASCRequest(
                method: "POST",
                path: "/v1/buildUploads",
                body: Data("{}".utf8)
            ),
            configuration: ASCTransportConfiguration(),
            token: "HEADER.PAYLOAD.SIG"
        )
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer HEADER.PAYLOAD.SIG")
    }

    @Test("performance Accept stays independent of JSON writes and authentication")
    func performanceAccept() throws {
        let request = try URLSessionASCTransport.makeURLRequest(
            for: ASCRequest(
                path: "/v1/apps/123/performanceOverviews",
                accept: "application/vnd.apple.xcode-overview+json"
            ),
            configuration: ASCTransportConfiguration(),
            token: "HEADER.PAYLOAD.SIG"
        )
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.apple.xcode-overview+json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer HEADER.PAYLOAD.SIG")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == nil)
    }
}

@Suite("Build Upload API 4.1 requests")
struct BuildUploadAPIRequestTests {
    @Test("create, reserve, commit, and list use Apple's documented resource shapes")
    func vertical() async throws {
        let uploadBody = Data(#"{"data":{"type":"buildUploads","id":"u1","attributes":{"cfBundleShortVersionString":"1.8.0","cfBundleVersion":"12","platform":"IOS","state":{"state":"AWAITING_UPLOAD"},"createdDate":"2026-08-08T01:00:00Z"}}}"#.utf8)
        let fileBody = Data(#"{"data":{"type":"buildUploadFiles","id":"f1","attributes":{"assetType":"ASSET","fileName":"PellarSample.ipa","fileSize":6,"uti":"com.apple.ipa","uploadOperations":[{"method":"PUT","url":"https://upload.example.invalid/part?token=secret","offset":0,"length":6,"partNumber":1,"requestHeaders":[{"name":"Content-Type","value":"application/octet-stream"}]}]}}}"#.utf8)
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 201, body: uploadBody),
            ASCResponse(statusCode: 201, body: fileBody),
            ASCResponse(statusCode: 200, body: fileBody),
            ASCResponse(statusCode: 200, body: Data(#"{"data":[]}"#.utf8)),
        ])
        let client = ASCClient(transport: transport)
        _ = try await client.createBuildUpload(
            appID: "1234567890",
            marketingVersion: "1.8.0",
            buildNumber: "12",
            platform: "IOS"
        )
        _ = try await client.reserveBuildUploadFile(
            buildUploadID: "u1", fileName: "PellarSample.ipa", fileSize: 6
        )
        _ = try await client.commitBuildUploadFile(id: "f1")
        _ = try await client.listBuildUploads(
            appID: "1234567890",
            marketingVersion: "1.8.0",
            buildNumber: "12"
        )

        let requests = transport.recordedRequests
        #expect(requests.map(\.method) == ["POST", "POST", "PATCH", "GET"])
        #expect(requests.map(\.path) == [
            "/v1/buildUploads", "/v1/buildUploadFiles", "/v1/buildUploadFiles/f1",
            "/v1/apps/1234567890/buildUploads",
        ])
        let createBody = try #require(requests[0].body)
        let create = try #require(
            JSONSerialization.jsonObject(with: createBody) as? [String: Any]
        )
        let createData = try #require(create["data"] as? [String: Any])
        let createAttributes = try #require(createData["attributes"] as? [String: Any])
        #expect(createAttributes["cfBundleShortVersionString"] as? String == "1.8.0")
        #expect(createAttributes["cfBundleVersion"] as? String == "12")
        #expect(createAttributes["platform"] as? String == "IOS")

        let reserveBody = try #require(requests[1].body)
        let reserve = try #require(
            JSONSerialization.jsonObject(with: reserveBody) as? [String: Any]
        )
        let reserveData = try #require(reserve["data"] as? [String: Any])
        let reserveAttributes = try #require(reserveData["attributes"] as? [String: Any])
        #expect((reserveAttributes["fileSize"] as? NSNumber)?.int64Value == 6)
        #expect(reserveAttributes["uti"] as? String == "com.apple.ipa")
        #expect(reserveAttributes["assetType"] as? String == "ASSET")

        let commitBody = try #require(requests[2].body)
        let commit = try #require(
            JSONSerialization.jsonObject(with: commitBody) as? [String: Any]
        )
        let commitData = try #require(commit["data"] as? [String: Any])
        let commitAttributes = try #require(commitData["attributes"] as? [String: Any])
        #expect(commitAttributes["uploaded"] as? Bool == true)
        #expect(commitAttributes["sourceFileChecksums"] == nil)

        #expect(requests[3].query["filter[cfBundleShortVersionString]"] == "1.8.0")
        #expect(requests[3].query["filter[cfBundleVersion]"] == "12")
        #expect(requests[3].query["include"] == "build")
    }
}

@Suite("TestFlight official request shapes")
struct TestFlightAPIRequestTests {
    @Test("beta group discovery is app-scoped, paginated, and read-only")
    func betaGroupDiscovery() async throws {
        let listBody = Data(#"{"data":[{"type":"betaGroups","id":"group-1","attributes":{"name":"Sample Internal","isInternalGroup":true,"hasAccessToAllBuilds":true}}]}"#.utf8)
        let showBody = Data(#"{"data":{"type":"betaGroups","id":"group-1","attributes":{"name":"Sample Internal","isInternalGroup":true,"hasAccessToAllBuilds":true},"relationships":{"app":{"data":{"type":"apps","id":"app-1"}}}}}"#.utf8)
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: listBody),
            ASCResponse(statusCode: 200, body: showBody),
        ])
        let client = ASCClient(transport: transport)

        let (groups, pagination) = try await client.listBetaGroups(
            appID: "app-1", limit: 50, cursor: "resume-token"
        )
        let group = try await client.getBetaGroup(id: "group-1")

        #expect(groups.map(\.id) == ["group-1"])
        #expect(groups.first?.attributes?.isInternalGroup == true)
        #expect(groups.first?.attributes?.hasAccessToAllBuilds == true)
        #expect(pagination == ASCPagination(count: 1, hasMore: false, nextCursor: nil))
        #expect(group.relationships?.app?.data?.id == "app-1")

        let requests = transport.recordedRequests
        #expect(requests.map(\.method) == ["GET", "GET"])
        #expect(requests.map(\.path) == [
            "/v1/apps/app-1/betaGroups", "/v1/betaGroups/group-1",
        ])
        #expect(requests[0].query["include"] == nil)
        #expect(requests[0].query["limit"] == "50")
        #expect(requests[0].query["cursor"] == "resume-token")
        #expect(requests[1].query["include"] == "app")
    }

    @Test("group linkage, review detail, What to Test, and submission stay separate")
    func writesUseDistinctOfficialResources() async throws {
        let detailBody = Data(#"{"data":{"type":"betaAppReviewDetails","id":"detail-1","attributes":{"contactFirstName":"PellarSample","contactLastName":"Team","contactEmail":"release@example.com","contactPhone":"+1-555-0100","notes":"Review this build.","demoAccountRequired":false}}}"#.utf8)
        let whatBody = Data(#"{"data":{"type":"betaBuildLocalizations","id":"what-1","attributes":{"locale":"en-US","whatsNew":"Test this build."}}}"#.utf8)
        let submissionBody = Data(#"{"data":{"type":"betaAppReviewSubmissions","id":"review-1","attributes":{"betaReviewState":"WAITING_FOR_REVIEW","submittedDate":"2026-08-08T01:00:00Z"},"relationships":{"build":{"data":{"type":"builds","id":"build-1"}}}}}"#.utf8)
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 204),
            ASCResponse(statusCode: 200, body: detailBody),
            ASCResponse(statusCode: 201, body: whatBody),
            ASCResponse(statusCode: 201, body: submissionBody),
        ])
        let client = ASCClient(transport: transport)
        try await client.addBuild(id: "build-1", toBetaGroupID: "group-1")
        _ = try await client.updateBetaAppReviewDetail(
            id: "detail-1",
            contactFirstName: "PellarSample",
            contactLastName: "Team",
            contactEmail: "release@example.com",
            contactPhone: "+1-555-0100",
            notes: "Review this build.",
            demoAccountRequired: false,
            demoAccountName: nil,
            demoAccountPassword: nil
        )
        _ = try await client.createBetaBuildLocalization(
            buildID: "build-1", locale: "en-US", whatsNew: "Test this build."
        )
        _ = try await client.createBetaReviewSubmission(buildID: "build-1")

        let requests = transport.recordedRequests
        #expect(requests.map(\.method) == ["POST", "PATCH", "POST", "POST"])
        #expect(requests.map(\.path) == [
            "/v1/betaGroups/group-1/relationships/builds",
            "/v1/betaAppReviewDetails/detail-1",
            "/v1/betaBuildLocalizations",
            "/v1/betaAppReviewSubmissions",
        ])

        let groupBody = try #require(requests[0].body)
        let groupRoot = try #require(
            JSONSerialization.jsonObject(with: groupBody) as? [String: Any]
        )
        let groupData = try #require(groupRoot["data"] as? [[String: Any]])
        #expect(groupData.count == 1)
        #expect(groupData[0]["type"] as? String == "builds")
        #expect(groupData[0]["id"] as? String == "build-1")

        let detailBodyRequest = try #require(requests[1].body)
        let detailRoot = try #require(
            JSONSerialization.jsonObject(with: detailBodyRequest) as? [String: Any]
        )
        let detailData = try #require(detailRoot["data"] as? [String: Any])
        let detailAttributes = try #require(detailData["attributes"] as? [String: Any])
        #expect(detailAttributes["notes"] as? String == "Review this build.")
        #expect(detailAttributes["demoAccountName"] is NSNull)
        #expect(detailAttributes["demoAccountPassword"] is NSNull)

        let whatBodyRequest = try #require(requests[2].body)
        let whatRoot = try #require(
            JSONSerialization.jsonObject(with: whatBodyRequest) as? [String: Any]
        )
        let whatData = try #require(whatRoot["data"] as? [String: Any])
        let whatAttributes = try #require(whatData["attributes"] as? [String: Any])
        #expect(whatAttributes["locale"] as? String == "en-US")
        #expect(whatAttributes["whatsNew"] as? String == "Test this build.")
        #expect(whatData["relationships"] != nil)

        let submissionBodyRequest = try #require(requests[3].body)
        let submissionRoot = try #require(
            JSONSerialization.jsonObject(with: submissionBodyRequest) as? [String: Any]
        )
        let submissionData = try #require(submissionRoot["data"] as? [String: Any])
        #expect(Set(submissionData.keys) == ["type", "relationships"])
        #expect(submissionData["attributes"] == nil)
        let relationships = try #require(submissionData["relationships"] as? [String: Any])
        let build = try #require(relationships["build"] as? [String: Any])
        let linkage = try #require(build["data"] as? [String: Any])
        #expect(linkage["type"] as? String == "builds")
        #expect(linkage["id"] as? String == "build-1")
    }
}

@Suite("App Store release request shapes")
struct AppStoreReleaseRequestTests {
    @Test("version creation does not write the separately authorized release schedule")
    func versionCreationOmitsReleaseType() async throws {
        let response = Data(#"{"data":{"type":"appStoreVersions","id":"v1","attributes":{"platform":"IOS","versionString":"1.8.0","appVersionState":"PREPARE_FOR_SUBMISSION"}}}"#.utf8)
        let transport = ScriptedTransport(ASCResponse(statusCode: 201, body: response))
        let client = ASCClient(transport: transport)

        _ = try await client.createAppStoreVersion(
            appID: "a1", marketingVersion: "1.8.0", platform: "IOS"
        )

        let request = try #require(transport.recordedRequests.first)
        let body = try #require(request.body)
        let root = try #require(
            JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        let data = try #require(root["data"] as? [String: Any])
        let attributes = try #require(data["attributes"] as? [String: Any])
        #expect(Set(attributes.keys) == ["platform", "versionString"])
        #expect(attributes["releaseType"] == nil)
    }

    @Test("version lookup, modern review submission writes, and manual release use exact official resources")
    func modernWorkflow() async throws {
        let submission = Data(#"{"data":{"type":"reviewSubmissions","id":"rs1","attributes":{"platform":"IOS","state":"READY_FOR_REVIEW"},"relationships":{"app":{"data":{"type":"apps","id":"a1"}}}}}"#.utf8)
        let item = Data(#"{"data":{"type":"reviewSubmissionItems","id":"ri1","attributes":{"state":"READY_FOR_REVIEW"},"relationships":{"reviewSubmission":{"data":{"type":"reviewSubmissions","id":"rs1"}},"appStoreVersion":{"data":{"type":"appStoreVersions","id":"v1"}}}}}"#.utf8)
        let release = Data(#"{"data":{"type":"appStoreVersionReleaseRequests","id":"rr1","relationships":{"appStoreVersion":{"data":{"type":"appStoreVersions","id":"v1"}}}}}"#.utf8)
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: Data(#"{"data":[]}"#.utf8)),
            ASCResponse(statusCode: 201, body: submission),
            ASCResponse(statusCode: 201, body: item),
            ASCResponse(statusCode: 200, body: submission),
            ASCResponse(statusCode: 201, body: release),
        ])
        let client = ASCClient(transport: transport)
        _ = try await client.listAppStoreVersions(appID: "a1", marketingVersion: "1.8.0", platform: "IOS")
        _ = try await client.createReviewSubmission(appID: "a1", platform: "IOS")
        _ = try await client.createReviewSubmissionItem(submissionID: "rs1", appStoreVersionID: "v1")
        _ = try await client.submitReviewSubmission(id: "rs1")
        _ = try await client.requestAppStoreVersionRelease(versionID: "v1")

        let requests = transport.recordedRequests
        #expect(requests.map(\.method) == ["GET", "POST", "POST", "PATCH", "POST"])
        #expect(requests.map(\.path) == [
            "/v1/apps/a1/appStoreVersions", "/v1/reviewSubmissions",
            "/v1/reviewSubmissionItems", "/v1/reviewSubmissions/rs1",
            "/v1/appStoreVersionReleaseRequests",
        ])
        #expect(requests[0].query["filter[versionString]"] == "1.8.0")
        #expect(requests[0].query["filter[platform]"] == "IOS")
        let bodies = try requests.dropFirst().map { try #require($0.body) }.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        let createData = try #require(bodies[0]["data"] as? [String: Any])
        #expect(createData["type"] as? String == "reviewSubmissions")
        let itemData = try #require(bodies[1]["data"] as? [String: Any])
        #expect(itemData["type"] as? String == "reviewSubmissionItems")
        let submitData = try #require(bodies[2]["data"] as? [String: Any])
        let submitAttributes = try #require(submitData["attributes"] as? [String: Any])
        #expect(submitAttributes["submitted"] as? Bool == true)
        let releaseData = try #require(bodies[3]["data"] as? [String: Any])
        #expect(releaseData["type"] as? String == "appStoreVersionReleaseRequests")
    }
}

@Suite("TestFlight complete reads")
struct TestFlightCompleteReadTests {
    @Test("group and review reads reject truncated 200-item results")
    func truncatedResultsFailClosed() async throws {
        for kind in ["builds", "betaAppReviewSubmissions", "betaBuildLocalizations", "betaAppLocalizations"] {
            let resources = (0..<200).map { ["type": kind, "id": "id-\($0)"] }
            let body = try JSONSerialization.data(withJSONObject: [
                "data": resources,
                "links": ["next": "https://api.appstoreconnect.apple.com/v1/example?cursor=next"],
            ])
            let client = ASCClient(transport: ScriptedTransport([.init(statusCode: 200, body: body),
                .init(statusCode: 200, body: Data(#"{"data":[{"type":"builds","id":"final"}]}"#.utf8))]))
            if kind == "builds" {
                let ids = try await client.listBuildIDs(betaGroupID: "group-1")
                #expect(ids.count == 201 && ids.last?.id == "final")
            } else if kind == "betaAppReviewSubmissions" {
                await #expect(throws: OpsError.self) { try await client.listBetaReviewSubmissions(buildID: "build-1") }
            } else if kind == "betaBuildLocalizations" {
                await #expect(throws: OpsError.self) { try await client.listBetaBuildLocalizations(buildID: "build-1") }
            } else {
                await #expect(throws: OpsError.self) { try await client.listBetaAppLocalizations(appID: "app-1") }
            }
        }
    }

    @Test("explicit null review linkage is distinct from a missing data field")
    func reviewLinkageRequiresExplicitNull() async throws {
        for (body, expected) in [(#"{"data":null}"#, true), (#"{}"#, false)] {
            let client = ASCClient(transport: ScriptedTransport(.init(statusCode: 200, body: Data(body.utf8))))
            #expect(try await client.getBetaReviewSubmissionLinkage(buildID: "build-1").hasExplicitNull == expected)
        }
    }
}

@Test("authenticated and upload requests decline HTTP redirects")
func fixedDestinationRedirectPolicy() async throws {
    let original = try #require(URL(string: "https://example.invalid/original"))
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: original)
    let response = try #require(HTTPURLResponse(url: original, statusCode: 307, httpVersion: nil, headerFields: nil))
    let proposed = URLRequest(url: original.appendingPathComponent("other"))
    let result: URLRequest? = await withCheckedContinuation { continuation in
        RefuseHTTPRedirects.shared.urlSession(session, task: task, willPerformHTTPRedirection: response,
            newRequest: proposed) { continuation.resume(returning: $0) }
    }
    #expect(result == nil)
}
