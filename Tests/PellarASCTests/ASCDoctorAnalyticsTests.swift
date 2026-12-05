import PellarASC
import PellarCore
import Foundation
import Testing

@Suite("Doctor analytics_access scope")
struct ASCDoctorAnalyticsTests {
    private var exactApp: Data {
        Data(#"{"data":{"type":"apps","id":"1234567890","attributes":{"bundleId":"com.example.app"}}}"#.utf8)
    }

    private func statuses(_ report: DoctorReport) -> [String: DoctorCheck.Status] {
        Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0.status) })
    }

    private func runDoctor(
        keyID: String,
        responses: [ASCResponse],
        scope: ASCDoctorScope
    ) async throws -> (DoctorReport, ScriptedTransport) {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: keyID)
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = ScriptedTransport(responses)
        let report = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
            await ASCOverrides.$transport.withValue(transport) {
                await ASCDoctor.run(
                    flags: ASCCredentialFlags(issuerID: "issuer", keyID: keyID), scope: scope
                )
            }
        }
        return (report, transport)
    }

    @Test("release scope never adds an analytics check it did not run")
    func releaseScopeOmitsCheck() async throws {
        let (report, transport) = try await runDoctor(
            keyID: "DOCANL001",
            responses: [
                ASCResponse(statusCode: 200, body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: nil))
            ],
            scope: .releaseReads
        )
        #expect(report.failure == nil)
        #expect(statuses(report) == ["credentials": .pass, "jwt": .pass, "connectivity": .pass])
        #expect(transport.recordedRequests.map(\.path) == ["/v1/apps"])
    }

    @Test("reports scope with --app probes the analytics path connectivity cannot reach")
    func analyticsProbePasses() async throws {
        let (report, transport) = try await runDoctor(
            keyID: "DOCANL002",
            responses: [
                ASCResponse(statusCode: 200, body: exactApp),
                ASCResponse(statusCode: 200, body: Data(#"{"data":[]}"#.utf8)),
            ],
            scope: .analyticsReports(appID: "1234567890")
        )
        #expect(report.failure == nil)
        #expect(
            statuses(report) == [
                "credentials": .pass, "jwt": .pass, "connectivity": .pass,
                "analytics_access": .pass,
            ]
        )
        #expect(
            transport.recordedRequests.map(\.path) == [
                "/v1/apps/1234567890", "/v1/apps/1234567890/analyticsReportRequests",
            ]
        )
        #expect(transport.recordedRequests.allSatisfy { $0.method == "GET" })
        #expect(report.observedApp?.id == "1234567890")
    }

    @Test("a 403 on analyticsReportRequests fails the check even though connectivity is green")
    func analyticsProbe403() async throws {
        let (report, _) = try await runDoctor(
            keyID: "DOCANL003",
            responses: [
                ASCResponse(statusCode: 200, body: exactApp),
                ASCResponse(statusCode: 403),
            ],
            scope: .analyticsReports(appID: "1234567890")
        )
        #expect(
            statuses(report) == [
                "credentials": .pass, "jwt": .pass, "connectivity": .pass,
                "analytics_access": .fail,
            ]
        )
        #expect(report.failure?.code == .authorizationError)
        // The remedy is a human ASC grant, not a retry: say so.
        let message = try #require(report.failure?.message)
        #expect(message.hasSuffix(KeyCapability.analyticsReports.remedy))
    }

    @Test("reports scope without --app reports skipped, never a bare pass")
    func analyticsProbeSkipped() async throws {
        let (report, transport) = try await runDoctor(
            keyID: "DOCANL004",
            responses: [
                ASCResponse(statusCode: 200, body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: nil))
            ],
            scope: .analyticsReports(appID: nil)
        )
        #expect(report.failure == nil)
        #expect(statuses(report)["analytics_access"] == .skipped)
        #expect(transport.recordedRequests.map(\.path) == ["/v1/apps"])
        let detail = try #require(
            report.checks.first { $0.id == "analytics_access" }?.detail
        )
        #expect(detail.contains("UNVERIFIED"))
        #expect(detail.contains("--app"))
    }

    @Test("earlier failures leave analytics_access skipped rather than absent")
    func analyticsSkippedAfterEarlierFailure() async {
        let report = await ASCOverrides.$environment.withValue([:]) {
            await ASCDoctor.run(
                flags: ASCCredentialFlags(), scope: .analyticsReports(appID: "1234567890")
            )
        }
        #expect(report.failure?.code == .configurationError)
        #expect(
            statuses(report) == [
                "credentials": .fail, "jwt": .skipped, "connectivity": .skipped,
                "analytics_access": .skipped,
            ]
        )
    }
}
