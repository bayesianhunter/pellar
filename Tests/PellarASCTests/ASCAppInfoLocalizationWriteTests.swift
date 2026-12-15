import PellarASC
import PellarCore
import Foundation
import Testing

/// Shapes checked against the pinned AppInfoLocalizationCreateRequest and UpdateRequest schemas.
@Suite("App info localization write request shapes")
struct ASCAppInfoLocalizationWriteTests {
    private func row(_ id: String) -> ASCResponse {
        ASCResponse(statusCode: 201, body: Data(#"{"data":{"type":"appInfoLocalizations","id":"\#(id)","attributes":{"locale":"en-GB"}}}"#.utf8))
    }

    private func data(_ request: ASCRequest) throws -> [String: Any] {
        let bytes = try #require(request.body)
        let object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        return try #require(object["data"] as? [String: Any])
    }

    @Test("create sends the required name and locale with the app info relationship")
    func create() async throws {
        let transport = ScriptedTransport(row("loc-1"))
        let created = try await ASCClient(transport: transport).createAppInfoLocalization(
            appInfoID: "info-1", locale: "en-GB", name: "Sample! Gym Log", subtitle: "Strength log"
        )
        #expect(created.id == "loc-1")
        let request = try #require(transport.recordedRequests.first)
        #expect(request.method == "POST" && request.path == "/v1/appInfoLocalizations")
        let value = try data(request)
        #expect(value["type"] as? String == "appInfoLocalizations")
        #expect(value["id"] == nil)
        #expect((value["attributes"] as? [String: String]) == ["locale": "en-GB", "name": "Sample! Gym Log", "subtitle": "Strength log"])
        let appInfo = ((value["relationships"] as? [String: Any])?["appInfo"] as? [String: Any])?["data"] as? [String: String]
        #expect(appInfo == ["type": "appInfos", "id": "info-1"])
    }

    @Test("update sends only the stated fields and never clears an omitted one")
    func update() async throws {
        let transport = ScriptedTransport([row("loc-1"), row("loc-1")])
        let client = ASCClient(transport: transport)
        _ = try await client.updateAppInfoLocalization(id: "loc-1", name: "Sample!", subtitle: nil)
        _ = try await client.updateAppInfoLocalization(id: "loc-1", name: nil, subtitle: "Strength log")
        let requests = transport.recordedRequests
        #expect(requests.map(\.method) == ["PATCH", "PATCH"])
        #expect(requests.map(\.path) == ["/v1/appInfoLocalizations/loc-1", "/v1/appInfoLocalizations/loc-1"])
        #expect((try data(requests[0])["attributes"] as? [String: String]) == ["name": "Sample!"])
        #expect((try data(requests[1])["attributes"] as? [String: String]) == ["subtitle": "Strength log"])
    }
}
