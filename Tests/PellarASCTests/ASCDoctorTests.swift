import PellarASC
import PellarCore
import Foundation
import Testing

@Suite("Doctor pipeline")
struct ASCDoctorTests {
    private func statuses(_ report: DoctorReport) -> [String: DoctorCheck.Status] {
        Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0.status) })
    }

    @Test("healthy path: all three checks pass and there is no failure")
    func healthy() async throws {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: "DOCKEY111")
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = ScriptedTransport(
            ASCResponse(statusCode: 200, body: ASCTestSupport.pagedAppsBody(ids: ["1"], next: nil))
        )
        let report = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
            await ASCOverrides.$transport.withValue(transport) {
                await ASCDoctor.run(
                    flags: ASCCredentialFlags(issuerID: "issuer", keyID: "DOCKEY111")
                )
            }
        }
        #expect(report.failure == nil)
        #expect(statuses(report) == ["credentials": .pass, "jwt": .pass, "connectivity": .pass])
    }

    @Test("missing credentials: configuration_error, later checks are skipped not guessed")
    func missingCredentials() async {
        let report = await ASCOverrides.$environment.withValue([:]) {
            await ASCDoctor.run(flags: ASCCredentialFlags())
        }
        #expect(report.failure?.code == .configurationError)
        #expect(
            statuses(report) == [
                "credentials": .fail, "jwt": .skipped, "connectivity": .skipped,
            ]
        )
    }

    @Test("invalid key material: jwt check fails as configuration_error")
    func invalidKey() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("asc-doctor-\(UUID().uuidString)")
        let keyDirectory = home.appendingPathComponent(".appstoreconnect/private_keys")
        try FileManager.default.createDirectory(at: keyDirectory, withIntermediateDirectories: true)
        let keyURL = keyDirectory.appendingPathComponent("AuthKey_BADKEY001.p8")
        try "not a key".write(
            to: keyURL,
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: keyURL.path
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let report = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
            await ASCDoctor.run(flags: ASCCredentialFlags(issuerID: "issuer", keyID: "BADKEY001"))
        }
        #expect(report.failure?.code == .configurationError)
        #expect(
            statuses(report) == [
                "credentials": .pass, "jwt": .fail, "connectivity": .skipped,
            ]
        )
    }

    @Test("Apple 401: credentials and jwt pass, connectivity fails as authentication_error")
    func apple401() async throws {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: "DOCKEY401")
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = ScriptedTransport(ASCResponse(statusCode: 401))
        let report = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
            await ASCOverrides.$transport.withValue(transport) {
                await ASCDoctor.run(
                    flags: ASCCredentialFlags(issuerID: "issuer", keyID: "DOCKEY401")
                )
            }
        }
        #expect(report.failure?.code == .authenticationError)
        #expect(
            statuses(report) == [
                "credentials": .pass, "jwt": .pass, "connectivity": .fail,
            ]
        )
    }

    @Test("Apple 403: connectivity fails as authorization_error, distinct from 401")
    func apple403() async throws {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: "DOCKEY403")
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = ScriptedTransport(ASCResponse(statusCode: 403))
        let report = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
            await ASCOverrides.$transport.withValue(transport) {
                await ASCDoctor.run(
                    flags: ASCCredentialFlags(issuerID: "issuer", keyID: "DOCKEY403")
                )
            }
        }
        #expect(report.failure?.code == .authorizationError)
    }

    @Test("targeted connectivity reads and verifies only the exact app")
    func exactApp() async throws {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: "DOCEXACT1")
        defer { try? FileManager.default.removeItem(at: home) }
        let wire = ScriptedTransport(ASCResponse(statusCode: 200,
            body: Data(#"{"data":{"type":"apps","id":"101","attributes":{"bundleId":"com.example.app"}}}"#.utf8)))
        let report = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
            await ASCOverrides.$transport.withValue(wire) {
                await ASCDoctor.run(flags: .init(issuerID: "issuer", keyID: "DOCEXACT1"),
                                    connectivityAppID: "101", expectedBundleIdentifier: "com.example.app")
            }
        }
        #expect(report.failure == nil && report.observedApp?.id == "101")
        #expect(wire.recordedRequests.map(\.path) == ["/v1/apps/101"])
        #expect(wire.recordedRequests.map(\.method) == ["GET"])
        #expect(statuses(report)["analytics_access"] == nil)
    }

    @Test("wrong app or bundle cannot become target evidence or reach analytics", arguments: [
        #"{"data":{"type":"apps","id":"102","attributes":{"bundleId":"com.example.app"}}}"#,
        #"{"data":{"type":"apps","id":"101","attributes":{"bundleId":"com.example.other"}}}"#,
    ])
    func mismatchedApp(body: String) async throws {
        let (home, _) = try ASCTestSupport.makeDiscoverableKey(keyID: "DOCEXACT2")
        defer { try? FileManager.default.removeItem(at: home) }
        let wire = ScriptedTransport(ASCResponse(statusCode: 200, body: Data(body.utf8)))
        let report = await ASCOverrides.$environment.withValue(["HOME": home.path]) {
            await ASCOverrides.$transport.withValue(wire) {
                await ASCDoctor.run(flags: .init(issuerID: "issuer", keyID: "DOCEXACT2"),
                                    scope: .analyticsReports(appID: "101"), expectedBundleIdentifier: "com.example.app")
            }
        }
        #expect(report.failure?.code == .remoteStateError && report.observedApp == nil)
        #expect(statuses(report)["analytics_access"] == .skipped)
        #expect(wire.recordedRequests.map(\.path) == ["/v1/apps/101"])
    }

    @Test("invalid target IDs are rejected before credentials or requests", arguments: ["", "101/../102", "١٠١"])
    func invalidTarget(app: String) async {
        let wire = ScriptedTransport([])
        let report = await ASCOverrides.$environment.withValue([:]) {
            await ASCOverrides.$transport.withValue(wire) {
                await ASCDoctor.run(flags: .init(), scope: .analyticsReports(appID: app))
            }
        }
        #expect(report.failure?.code == .configurationError)
        #expect(statuses(report)["credentials"] == .skipped)
        #expect(wire.recordedRequests.isEmpty)
    }

    @Test("conflicting connectivity and analytics targets dispatch no requests")
    func conflictingTargets() async {
        let wire = ScriptedTransport([])
        let report = await ASCOverrides.$environment.withValue([:]) {
            await ASCOverrides.$transport.withValue(wire) {
                await ASCDoctor.run(flags: .init(), scope: .analyticsReports(appID: "101"), connectivityAppID: "102")
            }
        }
        #expect(report.failure?.code == .configurationError && wire.recordedRequests.isEmpty)
    }
}
