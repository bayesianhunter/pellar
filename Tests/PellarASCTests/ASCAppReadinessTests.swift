@testable import PellarASC
import PellarCore
import Foundation
import Testing

private let overviewFixture = #"""
{
  "version":"1.0",
  "appMetadata":{"appId":"101","bundleId":"com.example.app","latestVersion":"2.0","platform":"IOS"},
  "insights":{
    "regressions":[{"metricCategory":"FUTURE_CATEGORY","latestVersion":"2.0","metric":"launchTime","summaryString":"Launch regressed","referenceVersions":"1.9","maxLatestVersionValue":2.25,"subSystemLabel":"Foreground","highImpact":true,
      "populations":[{"deltaPercentage":12.5,"percentile":"P90","summaryString":"12.5% slower","referenceAverageValue":2.0,"latestVersionValue":2.25,"device":"iPhoneDuo"}]}],
    "trendingUp":[]
  },
  "categories":[{"identifier":"launch","displayName":"Launch","sections":[{"identifier":"launchTime","displayName":"Launch Time","relevanceScore":0.5,"sortOrder":1,"unit":{"identifier":"seconds","displayName":"Seconds"},
    "datasets":[{"filterCriteria":{"percentile":"P90","device":"iPhoneDuo","deviceMarketingName":"iPhone Duo"},"points":[{"version":"2.0","value":2.25,"errorMargin":0.1,"percentageBreakdown":{"value":35.0,"subSystemLabel":"Foreground"}}],"recommendedMetricGoal":{"value":1.0,"detail":"Target"}}]}]}],
  "signatures":{"topHangPoint":[{"signatureId":"sig-1","signature":"work()","count":4,"weight":0.25,"sourceFile":"App.swift","lineNumber":42,"trendInfo":"FUTURE_TREND","metricsSummary":{"referenceVersions":[{"version":"1.9","value":0.2}]}}],"topLaunchPoint":[],"topDiskWritePoint":[]},
  "telemetryIdentifier":"telemetry-1","newFutureField":{"ignored":true}
}
"""#

private func readinessResponse(_ body: String, headers: [String: String] = [:]) -> ASCResponse {
    ASCResponse(statusCode: 200, headers: headers, body: Data(body.utf8))
}

@Suite("Read-only ASC performance and availability APIs")
struct ASCAppReadinessTests {
    @Test("modern territory ratings use complete read-only pagination")
    func territoryAgeRatingsPagination() async throws {
        let transport = ScriptedTransport([
            readinessResponse(#"{"data":[{"id":"rating-us","attributes":{"appStoreAgeRating":"NINE_PLUS"},"relationships":{"territory":{"data":{"id":"USA"}}}}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/appInfos/info-1/territoryAgeRatings?cursor=next"}}"#),
            readinessResponse(#"{"data":[{"id":"rating-cn","attributes":{"appStoreAgeRating":"THIRTEEN_PLUS"},"relationships":{"territory":{"data":{"id":"CHN"}}}}]}"#),
        ])
        let ratings = try await ASCClient(transport: transport).listTerritoryAgeRatings(appInfoID: "info-1")
        #expect(ratings.map { $0.relationships?.territory?.data?.id } == ["USA", "CHN"])
        #expect(ratings.map { $0.attributes?.appStoreAgeRating } == ["NINE_PLUS", "THIRTEEN_PLUS"])
        #expect(transport.recordedRequests.count == 2)
        #expect(transport.recordedRequests[1].query["cursor"] == "next")
        #expect(transport.recordedRequests.allSatisfy { $0.path == "/v1/appInfos/info-1/territoryAgeRatings" && $0.method == "GET" && $0.body == nil && $0.query["include"] == "territory" })
    }
    @Test("Performance overview preserves typed metrics and unknown category/trend values")
    func performanceTypedSchema() async throws {
        let transport = ScriptedTransport(readinessResponse(overviewFixture, headers: [
            "Content-Type": "application/vnd.apple.xcode-overview+json; charset=utf-8",
        ]))
        let overview = try await ASCClient(transport: transport).getPerformanceOverview(
            appID: "101", deviceTypes: ["iPhoneDuo", "iPhone"]
        )
        #expect(overview.version == "1.0")
        #expect(overview.appMetadata?.appId == "101")
        #expect(overview.insights?.regressions?.first?.metricCategory == "FUTURE_CATEGORY")
        #expect(overview.insights?.regressions?.first?.populations?.first?.deltaPercentage == 12.5)
        let dataset = overview.categories?.first?.sections?.first?.datasets?.first
        #expect(dataset?.points?.first?.errorMargin == 0.1)
        #expect(dataset?.points?.first?.percentageBreakdown?.subSystemLabel == "Foreground")
        #expect(dataset?.recommendedMetricGoal?.value == 1.0)
        #expect(overview.signatures?.topHangPoint?.first?.trendInfo == "FUTURE_TREND")
        #expect(overview.signatures?.topHangPoint?.first?.metricsSummary?.referenceVersions?.first?.value == 0.2)
        let roundTrip = try JSONDecoder().decode(ASCPerformanceOverview.self, from: JSONEncoder().encode(overview))
        #expect(roundTrip.categories?.first?.sections?.first?.unit?.identifier == "seconds")
        let request = try #require(transport.recordedRequests.first)
        #expect(request.path == "/v1/apps/101/performanceOverviews")
        #expect(request.method == "GET" && request.body == nil)
        #expect(request.accept == "application/vnd.apple.xcode-overview+json")
        #expect(request.query == ["filter[deviceType]": "iPhoneDuo,iPhone"])
    }

    @Test("Performance request sets the media type on the actual URLRequest")
    func performanceMediaTypeHeader() throws {
        let request = try URLSessionASCTransport.makeURLRequest(
            for: ASCRequest(path: "/v1/apps/101/performanceOverviews", accept: "application/vnd.apple.xcode-overview+json"),
            configuration: ASCTransportConfiguration(), token: "fixture-token"
        )
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.apple.xcode-overview+json")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
    }

    @Test("Performance JSON:API, empty, malformed and invalid numeric responses fail closed",
          arguments: [#"{"data":{"type":"performanceOverviews","id":"x"}}"#, "{}", "{", #"{"categories":"invalid"}"#, #"{"insights":{"regressions":[{"maxLatestVersionValue":"bad"}]}}"#])
    func performanceInvalidShape(body: String) async throws {
        let client = ASCClient(transport: ScriptedTransport(readinessResponse(body)))
        do {
            _ = try await client.getPerformanceOverview(appID: "101")
            Issue.record("Invalid overview was accepted")
        } catch let error as OpsError {
            #expect(error.code == .transportError)
            #expect(error.details?["path"] == "/v1/apps/101/performanceOverviews")
        }
    }

    @Test("Performance metadata cannot silently identify another app")
    func performanceAppScope() async throws {
        let client = ASCClient(transport: ScriptedTransport(readinessResponse(#"{"appMetadata":{"appId":"202"},"categories":[]}"#)))
        do {
            _ = try await client.getPerformanceOverview(appID: "101")
            Issue.record("Mismatched app was accepted")
        } catch let error as OpsError {
            #expect(error.code == .remoteStateError)
            #expect(error.details?["observedAppId"] == "202")
        }
    }

    @Test("Performance rejects a successful response with a JSON:API media type")
    func performanceWrongContentType() async throws {
        let client = ASCClient(transport: ScriptedTransport(readinessResponse(overviewFixture, headers: ["content-type": "application/json"])))
        do {
            _ = try await client.getPerformanceOverview(appID: "101")
            Issue.record("Wrong content type was accepted")
        } catch let error as OpsError {
            #expect(error.code == .transportError)
            #expect(error.details?["contentType"] == "application/json")
        }
    }

    @Test("Empty metrics are valid and do not imply an observed zero regression")
    func performanceMissingMetrics() async throws {
        let overview = try await ASCClient(transport: ScriptedTransport(readinessResponse(#"{"version":"1.0","categories":[]}"#)))
            .getPerformanceOverview(appID: "101")
        #expect(overview.insights == nil)
        #expect(overview.categories?.isEmpty == true)
    }

    @Test("Performance and availability preserve shared HTTP classification")
    func errors() async throws {
        let client = ASCClient(transport: ScriptedTransport([
            ASCResponse(statusCode: 403, body: Data(#"{"errors":[{"status":"403","code":"FORBIDDEN","title":"Denied"}]}"#.utf8)),
            ASCResponse(statusCode: 429, headers: ["retry-after": "7"]),
        ]))
        do {
            _ = try await client.getPerformanceOverview(appID: "101")
            Issue.record("Expected 403")
        } catch let error as OpsError {
            #expect(error.code == .authorizationError)
            #expect(error.details?["httpStatus"] == 403)
            guard case .array(let errors)? = error.details?["ascDiagnostics"] else { Issue.record("Missing ASC error evidence"); return }
            #expect(errors.count == 1)
        }
        do {
            _ = try await client.getAppAvailability(appID: "101")
            Issue.record("Expected 429")
        } catch let error as OpsError {
            #expect(error.code == .rateLimited)
            #expect(error.details?["retryAfterSeconds"] == 7)
        }
    }

    @Test("Availability V2 resolves the app then follows territory cursors with relationship inclusion")
    func availabilityShapesAndPagination() async throws {
        let transport = ScriptedTransport([
            readinessResponse(#"{"data":{"type":"appAvailabilities","id":"availability-1","attributes":{"availableInNewTerritories":false}}}"#),
            readinessResponse(#"{"data":[{"type":"territoryAvailabilities","id":"row-1","attributes":{"available":true,"contentStatuses":["AVAILABLE"]},"relationships":{"territory":{"data":{"type":"territories","id":"USA"}}}}],"links":{"next":"https://api.appstoreconnect.apple.com/v2/appAvailabilities/availability-1/territoryAvailabilities?cursor=next"}}"#),
            readinessResponse(#"{"data":[{"type":"territoryAvailabilities","id":"row-2","attributes":{"available":true,"contentStatuses":["ICP_NUMBER_MISSING"],"releaseDate":"2026-10-23","preOrderEnabled":false},"relationships":{"territory":{"data":{"type":"territories","id":"CHN"}}}}]}"#),
        ])
        let client = ASCClient(transport: transport)
        let availability = try await client.getAppAvailability(appID: "101")
        #expect(availability.attributes?.availableInNewTerritories == false)
        let result = try await client.listTerritoryAvailabilities(appAvailabilityID: availability.id, limit: 3, cursor: "resume")
        #expect(result.items.count == 2)
        #expect(result.pagination == ASCPagination(count: 2, hasMore: false, nextCursor: nil))
        #expect(try result.items[0].validatedTerritoryID() == "USA")
        #expect(result.items[1].attributes?.releaseDate == "2026-10-23")
        #expect(result.items[1].observedStatus == "blocked")
        let requests = transport.recordedRequests
        #expect(requests.map(\.path) == ["/v1/apps/101/appAvailabilityV2", "/v2/appAvailabilities/availability-1/territoryAvailabilities", "/v2/appAvailabilities/availability-1/territoryAvailabilities"])
        #expect(requests[1].query == ["include": "territory", "limit": "3", "cursor": "resume"])
        #expect(requests[2].query == ["include": "territory", "limit": "2", "cursor": "next"])
        #expect(requests.allSatisfy { $0.method == "GET" && $0.body == nil })
    }

    @Test("Territories list keeps the original IDs/currencies and resumes exactly")
    func territoriesPagination() async throws {
        let transport = ScriptedTransport(readinessResponse(#"{"data":[{"type":"territories","id":"HKG","attributes":{"currency":"HKD"}}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/territories?cursor=n"}}"#))
        let result = try await ASCClient(transport: transport).listTerritories(limit: 1, cursor: "initial")
        #expect(result.items.first?.id == "HKG")
        #expect(result.items.first?.attributes?.currency == "HKD")
        #expect(result.pagination.hasMore && result.pagination.nextCursor == "n")
        #expect(transport.recordedRequests.first == ASCRequest(path: "/v1/territories", query: ["limit": "1", "cursor": "initial"]))
    }

    @Test("Availability interpretation distinguishes available, blocked, pending, preorder and unknown",
          arguments: [
            (#"{"available":true,"contentStatuses":["AVAILABLE"]}"#, "available"),
            (#"{"available":false,"contentStatuses":["AVAILABLE"]}"#, "unavailable"),
            (#"{"available":true,"contentStatuses":["AVAILABLE","MISSING_RATING"]}"#, "blocked"),
            (#"{"available":true,"contentStatuses":["PROCESSING_TO_AVAILABLE"]}"#, "pending"),
            (#"{"available":true,"contentStatuses":["AVAILABLE_FOR_PREORDER_ON_DATE"]}"#, "preorder"),
            (#"{"available":true,"contentStatuses":["AVAILABLE_FOR_SALE_UNRELEASED_APP"]}"#, "unreleased"),
            (#"{"available":true,"contentStatuses":["FUTURE_STATUS"]}"#, "unknown"),
            (#"{"available":true,"contentStatuses":[]}"#, "unknown"),
            (#"{"available":true}"#, "unknown"),
            (#"{"contentStatuses":["AVAILABLE"]}"#, "unknown"),
        ])
    func availabilityStatus(fixture: (String, String)) throws {
        let row = try JSONDecoder().decode(ASCTerritoryAvailabilityResource.self,
            from: Data("{\"id\":\"row\",\"attributes\":\(fixture.0)}".utf8))
        #expect(row.observedStatus == fixture.1)
    }

    @Test("Missing and incorrect territory linkage cannot become a target observation",
          arguments: [#"{"id":"row"}"#, #"{"id":"row","relationships":{"territory":{"data":{"type":"apps","id":"101"}}}}"#])
    func invalidTerritoryRelationship(body: String) throws {
        let row = try JSONDecoder().decode(ASCTerritoryAvailabilityResource.self, from: Data(body.utf8))
        #expect(throws: OpsError.self) { try row.validatedTerritoryID() }
    }

    @Test("Subscriptions preserve new market/multi-seat values and tolerate older responses")
    func subscriptionNewFields() throws {
        let decoder = JSONDecoder()
        let modern = try decoder.decode(ASCSubscriptionResource.self, from: Data(#"{"id":"sub","attributes":{"marketSettings":["APP_STORE","APPLE_SCHOOL","FUTURE_MARKET"],"multiSeatStatus":"FUTURE_STATUS"}}"#.utf8))
        #expect(modern.attributes?.marketSettings == ["APP_STORE", "APPLE_SCHOOL", "FUTURE_MARKET"])
        #expect(modern.attributes?.multiSeatStatus == "FUTURE_STATUS")
        let legacy = try decoder.decode(ASCSubscriptionResource.self, from: Data(#"{"id":"sub","attributes":{"name":"Legacy"}}"#.utf8))
        #expect(legacy.attributes?.marketSettings == nil)
        #expect(legacy.attributes?.multiSeatStatus == nil)
    }
}
