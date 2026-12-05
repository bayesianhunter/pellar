import PellarASC
import PellarCore
import Foundation
import Testing

@testable import PellarCLI

@Suite("beta-review show never emits the demo password")
struct BetaReviewShowTests {
    private static let password = "sup3r-secret-demo-pw"

    private func resource<T: Decodable>(_ attributes: [String: Any], id: String) throws -> T {
        try JSONDecoder().decode(
            T.self,
            from: JSONSerialization.data(
                withJSONObject: ["id": id, "type": "x", "attributes": attributes]
            )
        )
    }

    @Test("the password appears in neither the JSON payload nor the human lines")
    func passwordNeverEmitted() throws {
        let detail: ASCBetaAppReviewDetailResource = try resource(
            [
                "contactFirstName": "Sam", "contactLastName": "Example",
                "contactEmail": "release@example.com", "contactPhone": "+86-10000000000",
                "notes": "使用提供的演示账号登录。",
                "demoAccountRequired": true,
                "demoAccountName": "13600000000",
                "demoAccountPassword": Self.password,
            ],
            id: "1234567890"
        )
        let localization: ASCBetaAppLocalizationResource = try resource(
            ["locale": "zh-Hans", "description": "健身训练记录。"], id: "loc-1"
        )
        let whatToTest: ASCBetaBuildLocalizationResource = try resource(
            ["locale": "zh-Hans", "whatsNew": "修复日历跳转。"], id: "wtt-1"
        )

        let payload = BetaReviewShowSupport.payload(
            detail: detail,
            localizations: [localization],
            whatToTest: [whatToTest],
            build: "build-1"
        )

        let encoded = String(
            data: try CanonicalJSON.data(for: JSONValue.object(payload.data)), encoding: .utf8
        )!
        #expect(!encoded.contains(Self.password))
        for line in payload.human { #expect(!line.contains(Self.password)) }

        // Presence is still reported, and the non-secret identity is still shown
        // — the point of the command is to see what a sync would overwrite.
        #expect(encoded.contains("\"demoAccountPasswordPresent\":true"))
        #expect(encoded.contains("13600000000"))
        #expect(payload.human.contains { $0.contains("password=present") })
    }

    @Test("an absent password reports absent rather than empty-string leakage")
    func absentPassword() throws {
        let detail: ASCBetaAppReviewDetailResource = try resource(
            ["demoAccountRequired": false], id: "app-1"
        )
        let payload = BetaReviewShowSupport.payload(
            detail: detail, localizations: [], whatToTest: [], build: nil
        )
        let encoded = String(
            data: try CanonicalJSON.data(for: JSONValue.object(payload.data)), encoding: .utf8
        )!
        #expect(encoded.contains("\"demoAccountPasswordPresent\":false"))
        #expect(payload.human.contains { $0.contains("password=absent") })
        // Without --build there is no What to Test section to misread as empty.
        #expect(payload.data["whatToTest"] == nil)
    }

    @Test("a missing beta app localization description is reported, not hidden")
    func missingDescriptionIsVisible() throws {
        let detail: ASCBetaAppReviewDetailResource = try resource([:], id: "app-1")
        let blank: ASCBetaAppLocalizationResource = try resource(
            ["locale": "en-US", "description": "   "], id: "loc-2"
        )
        let payload = BetaReviewShowSupport.payload(
            detail: detail, localizations: [blank], whatToTest: [], build: nil
        )
        // Submission is refused without a non-empty description, so this must
        // be visible before an operator plans a submit.
        #expect(payload.human.contains { $0.contains("description=MISSING") })
    }
}
