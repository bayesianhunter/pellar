import Foundation
import PellarASC
import PellarCore
import Testing

@Suite("Joint review storefront pagination")
struct JointListingPageTests {
    private let path = "/v1/appScreenshotSets/set/appScreenshots"
    private var url: String { "https://api.appstoreconnect.apple.com" + path }

    private func page(_ fields: String, id: String = "z", status: Int = 200) -> ASCResponse {
        let data = #"{"data":[{"id":"\#(id)","type":"appScreenshots"}]\#(fields)}"#
        return .init(statusCode: status, body: Data(data.utf8))
    }

    @Test("complete storefront media retain their page order and opaque cursor")
    func completeListing() async throws {
        let wire = ScriptedTransport([
            page(#","links":{"self":"\#(url)","next":"\#(url)?cursor=a%2Bb"},"meta":{"paging":{"total":2,"nextCursor":"a+b"}}"#),
            page(#","links":{"self":"\#(url)?cursor=a%2Bb"},"meta":{"paging":{"total":2}}"#, id: "a"),
        ])
        let rows = try await ASCClient(transport: wire).productReviewCollection(
            path: path, preserveOrder: true, requirePageEvidence: true)
        #expect(rows.map(\.id) == ["z", "a"])
        #expect(wire.recordedRequests.map { $0.query["cursor"] } == [nil, "a+b"])
    }

    @Test("a matching self link or the collection total proves a complete empty set")
    func emptyListing() async throws {
        for body in [#"{"data":[],"links":{"self":"\#(url)"}}"#, #"{"data":[],"meta":{"paging":{"total":0}}}"#] {
            let wire = ScriptedTransport(.init(statusCode: 200, body: Data(body.utf8)))
            let rows = try await ASCClient(transport: wire).productReviewCollection(path: path, requirePageEvidence: true)
            #expect(rows.isEmpty)
        }
    }

    @Test("ordinary product review reads still accept a body without page evidence")
    func ordinaryCollection() async throws {
        let rows = try await ASCClient(transport: ScriptedTransport(page(""))).productReviewCollection(path: path)
        #expect(rows.map(\.id) == ["z"])
    }

    @Test("partial, contradictory or unscoped pages cannot seal a storefront")
    func invalidListing() async throws {
        let total = #","meta":{"paging":{"total":1}}"#
        for response in [
            page(""),
            page(total, status: 206),
            page(total + #","errors":[{"status":"403"}]"#),
            page(total + #","links":{"self":"\#(url)?cursor=elsewhere"}"#),
            page(total + #","links":{"self":"\#(url)/foreign"}"#),
            page(total + #","links":{"self":"\#(url)?filter%5Bstate%5D=OK"}"#),
            page(total + #","links":{"next":"\#(url)?cursor=more"}"#),
            page(#","meta":{"paging":{"total":2}}"#),
            page(#","meta":{"paging":{"total":1,"nextCursor":"more"}}"#),
            page(#","meta":{"paging":{"total":2,"nextCursor":"x"}},"links":{"next":"\#(url)?cursor=y"}"#),
            page(#","meta":{"paging":{"total":2}},"links":{"next":"\#(url)/foreign?cursor=x"}"#),
            page(#","meta":{"paging":{"total":2}},"links":{"next":"\#(url)?cursor=x&cursor=x"}"#),
        ] {
            try await expectIncomplete([response])
        }
    }

    @Test("later pages must agree with the first total and the exact requested cursor")
    func contradictoryTail() async throws {
        let first = page(#","meta":{"paging":{"total":2}},"links":{"next":"\#(url)?cursor=tail"}"#)
        let larger = page(#","meta":{"paging":{"total":3}},"links":{"next":"\#(url)?cursor=tail"}"#)
        try await expectIncomplete([larger, page(#","meta":{"paging":{"total":2}}"#, id: "a")])
        try await expectIncomplete([larger, page(#","links":{"self":"\#(url)?cursor=tail"}"#, id: "a")])
        for fields in [
            #","meta":{"paging":{"total":2}},"links":{"self":"\#(url)?cursor=wrong"}"#,
            #","meta":{"paging":{"total":3}},"links":{"self":"\#(url)?cursor=tail"}"#,
            "",
        ] {
            try await expectIncomplete([first, page(fields, id: "a")])
        }
    }

    private func expectIncomplete(_ pages: [ASCResponse]) async throws {
        let wire = ScriptedTransport(pages)
        do {
            _ = try await ASCClient(transport: wire).productReviewCollection(path: path, requirePageEvidence: true)
            Issue.record("Accepted an incomplete listing")
        } catch let error as OpsError {
            #expect(error.code == .remoteStateError)
            #expect(error.details?["evidenceIncomplete"] == .bool(true))
        }
        #expect(wire.recordedRequests.count == pages.count)
    }
}
