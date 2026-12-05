@testable import PellarASC
import Foundation
import Testing

private func emptyPage() -> ASCResponse { ASCResponse(statusCode: 200, body: Data(#"{"data":[]}"#.utf8)) }

@Suite("Analytics Reports read-only ASC request shapes")
struct AnalyticsReportsClientTests {
    @Test("all collection endpoints are GET-only, paginated, and preserve explicit hierarchy IDs")
    func collectionShapesAndEmptyFixtures() async throws {
        let transport = ScriptedTransport([emptyPage(), emptyPage(), emptyPage(), emptyPage()])
        let client = ASCClient(transport: transport)
        let requests = try await client.listAnalyticsReportRequests(appID: "app-1", limit: 50, cursor: nil)
        let reports = try await client.listAnalyticsReports(requestID: "request-1", limit: 50, cursor: nil)
        let instances = try await client.listAnalyticsReportInstances(reportID: "report-1", granularity: "DAILY", processingDate: "2026-08-07", limit: 50, cursor: nil)
        let segments = try await client.listAnalyticsReportSegments(instanceID: "instance-1", limit: 50, cursor: nil)
        #expect(requests.items.isEmpty && reports.items.isEmpty && instances.items.isEmpty && segments.items.isEmpty)
        let calls = transport.recordedRequests
        #expect(calls.map(\.method) == ["GET", "GET", "GET", "GET"])
        #expect(calls.map(\.path) == [
            "/v1/apps/app-1/analyticsReportRequests",
            "/v1/analyticsReportRequests/request-1/reports",
            "/v1/analyticsReports/report-1/instances",
            "/v1/analyticsReportInstances/instance-1/segments",
        ])
        #expect(calls[2].query["filter[granularity]"] == "DAILY")
        #expect(calls[2].query["filter[processingDate]"] == "2026-08-07")
        #expect(calls.allSatisfy { $0.body == nil })
    }

    @Test("all detail endpoints are GET-only and decode official raw attributes")
    func detailShapes() async throws {
        let bodies = [
            #"{"data":{"type":"analyticsReportRequests","id":"request-1","attributes":{"accessType":"ONGOING","stoppedDueToInactivity":false}}}"#,
            #"{"data":{"type":"analyticsReports","id":"report-1","attributes":{"name":"App Usage Detailed","category":"APP_USAGE"}}}"#,
            #"{"data":{"type":"analyticsReportInstances","id":"instance-1","attributes":{"granularity":"DAILY","processingDate":"2026-08-07"}}}"#,
            #"{"data":{"type":"analyticsReportSegments","id":"segment-1","attributes":{"checksum":"d41d8cd98f00b204e9800998ecf8427e","sizeInBytes":0,"url":"https://download.example/file?secret=x"}}}"#,
        ]
        let transport = ScriptedTransport(bodies.map { ASCResponse(statusCode: 200, body: Data($0.utf8)) })
        let client = ASCClient(transport: transport)
        #expect(try await client.getAnalyticsReportRequest(id: "request-1").id == "request-1")
        #expect(try await client.getAnalyticsReport(id: "report-1").attributes?.category == "APP_USAGE")
        #expect(try await client.getAnalyticsReportInstance(id: "instance-1").attributes?.processingDate == "2026-08-07")
        #expect(try await client.getAnalyticsReportSegment(id: "segment-1").attributes?.checksum == "d41d8cd98f00b204e9800998ecf8427e")
        #expect(transport.recordedRequests.map(\.path) == [
            "/v1/analyticsReportRequests/request-1", "/v1/analyticsReports/report-1",
            "/v1/analyticsReportInstances/instance-1", "/v1/analyticsReportSegments/segment-1",
        ])
        #expect(transport.recordedRequests.allSatisfy { $0.method == "GET" && $0.body == nil })
    }
}
