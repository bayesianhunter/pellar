@testable import PellarASC
import PellarCore
import Foundation
import Testing

@Suite("Shared collection and optional reads")
struct ASCFetchHelpersTests {
    private static let resource = #"{"data":{"type":"widgets","id":"widget-1"}}"#
    private static let unprovenMessage = "absence is unproven"

    private static func read(_ absence: ASCAbsence, status: Int, body: String) async throws -> ASCResourceLinkage? {
        let client = ASCClient(transport: ScriptedTransport(.init(statusCode: status, body: Data(body.utf8))))
        return try await client.fetchIfPresent(path: "/v1/widgets/widget-1", absentOn: absence) { _ in
            OpsError(code: .remoteStateError, message: unprovenMessage)
        }
    }

    @Test("404 only: HTTP 404 is absent, explicit null data is malformed")
    func notFoundOnly() async throws {
        #expect(try await Self.read(.notFound, status: 404, body: #"{"errors":[]}"#) == nil)
        #expect(try await Self.read(.notFound, status: 200, body: Self.resource)?.id == "widget-1")
        for body in [#"{"data":null}"#, "{}"] {
            await #expect(throws: OpsError.self) { _ = try await Self.read(.notFound, status: 200, body: body) }
        }
    }

    @Test("null data only: explicit null is absent, HTTP 404 keeps its status")
    func nullDataOnly() async throws {
        #expect(try await Self.read(.nullData, status: 200, body: #"{"data":null}"#) == nil)
        #expect(try await Self.read(.nullData, status: 200, body: Self.resource)?.id == "widget-1")
        do {
            _ = try await Self.read(.nullData, status: 404, body: #"{"data":null}"#)
            Issue.record("HTTP 404 must not become absence")
        } catch let error as OpsError {
            #expect(error.details?["httpStatus"] == .int(404))
        }
    }

    @Test("404 or null data: either is absent", arguments: [(404, #"{"errors":[]}"#), (200, #"{"data":null}"#)])
    func either(_ status: Int, _ body: String) async throws {
        #expect(try await Self.read([.notFound, .nullData], status: status, body: body) == nil)
    }

    @Test("a body without data never proves absence", arguments: ["{}", #"{"links":{}}"#, "not-json"])
    func missingData(_ body: String) async {
        for absence: ASCAbsence in [.nullData, [.notFound, .nullData]] {
            do {
                _ = try await Self.read(absence, status: 200, body: body)
                Issue.record("Missing data must not become absence")
            } catch let error as OpsError {
                #expect(error.message == Self.unprovenMessage)
            } catch { Issue.record("Expected the caller's unproven error") }
        }
    }

    @Test("other HTTP failures are classified in every mode", arguments: [403, 429, 500])
    func httpFailure(_ status: Int) async {
        for absence: ASCAbsence in [.notFound, .nullData, [.notFound, .nullData]] {
            do {
                _ = try await Self.read(absence, status: status, body: #"{"data":null}"#)
                Issue.record("HTTP failure must not become absence")
            } catch let error as OpsError {
                #expect(error.details?["httpStatus"] == .int(status))
            } catch { Issue.record("Expected classified HTTP failure") }
        }
    }

    @Test("fetchAll returns every item within its bound and throws the caller's error beyond it")
    func fetchAllBound() async throws {
        let page = #"{"data":[{"type":"widgets","id":"a"},{"type":"widgets","id":"b"}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/widgets?cursor=c2"}}"#
        let last = #"{"data":[{"type":"widgets","id":"c"}]}"#
        let complete = ASCClient(transport: ScriptedTransport([.init(statusCode: 200, body: Data(page.utf8)), .init(statusCode: 200, body: Data(last.utf8))]))
        let items: [ASCResourceLinkage] = try await complete.fetchAll(path: "/v1/widgets", bound: 3, incomplete: OpsError(code: .remoteStateError, message: "partial"))
        #expect(items.map(\.id) == ["a", "b", "c"])

        let truncated = ASCClient(transport: ScriptedTransport(.init(statusCode: 200, body: Data(page.utf8))))
        do {
            let _: [ASCResourceLinkage] = try await truncated.fetchAll(path: "/v1/widgets", bound: 2, incomplete: OpsError(code: .remoteStateError, message: "partial"))
            Issue.record("A partial collection must throw")
        } catch let error as OpsError {
            #expect(error.message == "partial")
        }
    }
}
