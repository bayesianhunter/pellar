@testable import PellarASC
import Foundation
import Testing

@Suite("Subscription Analytics Reports catalog and exact ASC filters")
struct SubscriptionAnalyticsReportsTests {
    @Test("catalog documents families and variants without promising wire report names")
    func catalog() throws {
        let catalog = SubscriptionAnalyticsReportDescriptor.catalog
        #expect(catalog.map(\.kind) == [.state, .event])
        #expect(catalog.allSatisfy { $0.category == "COMMERCE" })
        #expect(catalog[0].variants.map(\.granularities) == [["DAILY"], ["DAILY"]])
        #expect(catalog[1].variants.map(\.granularities) == [["DAILY"], ["DAILY", "WEEKLY", "MONTHLY"]])
        #expect(catalog.allSatisfy { $0.variants.map(\.variant) == [.standard, .detailed] })
        let encoded = try JSONEncoder().encode(catalog)
        #expect(try JSONDecoder().decode([SubscriptionAnalyticsReportDescriptor].self, from: encoded) == catalog)
    }

    @Test("exact observed name and COMMERCE filters survive subsequent pagination hops")
    func exactFilters() async throws {
        let name = "Observed Subscription State Variant Label"
        let transport = ScriptedTransport([
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"id":"r1","attributes":{"name":"Observed Subscription State Variant Label","category":"COMMERCE"}}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/analyticsReportRequests/request-1/reports?cursor=page2"}}"#.utf8)),
            ASCResponse(statusCode: 200, body: Data(#"{"data":[{"id":"r2","attributes":{"name":"Observed Subscription State Variant Label","category":"COMMERCE"}}]}"#.utf8)),
        ])
        let page = try await ASCClient(transport: transport).listAnalyticsReports(
            requestID: "request-1", limit: 3, cursor: nil, name: name, category: "COMMERCE"
        )
        #expect(page.items.map(\.id) == ["r1", "r2"])
        #expect(!page.pagination.hasMore)
        #expect(transport.recordedRequests.count == 2)
        #expect(transport.recordedRequests.allSatisfy {
            $0.method == "GET" && $0.body == nil
                && $0.query["filter[name]"] == name
                && $0.query["filter[category]"] == "COMMERCE"
        })
        #expect(transport.recordedRequests[1].query["cursor"] == "page2")
    }

    @Test("old unfiltered discovery sends no new filter")
    func oldDiscovery() async throws {
        let transport = ScriptedTransport([ASCResponse(statusCode: 200, body: Data(#"{"data":[]}"#.utf8))])
        _ = try await ASCClient(transport: transport).listAnalyticsReports(requestID: "r", limit: 5, cursor: nil)
        #expect(transport.recordedRequests[0].query["filter[name]"] == nil)
        #expect(transport.recordedRequests[0].query["filter[category]"] == nil)
    }
}
