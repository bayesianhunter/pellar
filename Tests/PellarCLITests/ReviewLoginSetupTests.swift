import Foundation
import PellarCore
@testable import PellarCLI
import Testing

@Suite("Prepare tells the owner which review demo login to store")
struct ReviewLoginSetupTests {
    static func plan(demoAccount: Bool) throws -> ReleasePlan {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PellarCoreTests/Fixtures/pellar-release-plan-draft.json")
        var text = try String(contentsOf: url, encoding: .utf8)
        if demoAccount {
            text = text.replacingOccurrences(of: #""demoAccountRequired": false"#, with: """
                "demoAccountRequired": true, "demoAccountName": "demo\\"reviewer/qa",
                "runtimeLogin": {"scheme": "keychain", "identifier": "com.pellar.review.com.example.PellarSample"}
                """)
        }
        return try ReleasePlanFactory.create(from: try ReleasePlanFile.decodeDraft(Data(text.utf8)))
    }

    @Test("no demo account means no review login output")
    func notRequired() throws {
        #expect(ReviewLoginSetup.json(for: try Self.plan(demoAccount: false)) == .array([]))
    }

    @Test("a missing review login returns the exact item and value shape, never a value")
    func missing() async throws {
        let plan = try Self.plan(demoAccount: true)
        let value = KeychainPresence.$override.withValue({ _, _ in false }) { ReviewLoginSetup.json(for: plan) }
        guard case .array(let items) = value, items.count == 1, case .object(let fields) = items[0],
              case .object(let action)? = fields["action"] else {
            Issue.record("missing action"); return
        }
        #expect(fields["service"] == .string("com.pellar.review.com.example.PellarSample"))
        #expect(fields["account"] == .string("pellar") && fields["present"] == .bool(false))
        #expect(action["kind"] == .string("create_keychain_item"))
        #expect(action["valueShape"] == .string(#"{"name":"demo\"reviewer/qa","password":"<demo password>"}"#))
        #expect(ReviewLoginSetup.humanLines(value).first?.contains("missing") == true)
    }

    @Test("an existing review login needs no action")
    func present() throws {
        let plan = try Self.plan(demoAccount: true)
        let value = KeychainPresence.$override.withValue({ _, _ in true }) { ReviewLoginSetup.json(for: plan) }
        guard case .array(let items) = value, case .object(let fields)? = items.first else { Issue.record("missing object"); return }
        #expect(fields["present"] == .bool(true) && fields["action"] == .null)
        #expect(ReviewLoginSetup.humanLines(value) == ["review login: com.pellar.review.com.example.PellarSample / pellar exists"])
    }

    @Test("human guidance includes the exact JSON value shape and private entry instructions")
    func humanGuidanceIsActionable() throws {
        let value = try KeychainPresence.$override.withValue({ _, _ in false }) {
            ReviewLoginSetup.json(for: try Self.plan(demoAccount: true), planPath: "/private/tmp/owner's plan.json")
        }
        let text = ReviewLoginSetup.humanLines(value).joined(separator: "\n")
        #expect(text.contains("'plan' 'setup-review-logins' '--plan' '/private/tmp/owner'\\''s plan.json'"))
        #expect(text.contains(#"{"name":"demo\"reviewer/qa","password":"<demo password>"}"#))
        #expect(text.contains("password item in Keychain Access"))
        #expect(text.contains("password never goes in chat, files or command arguments"))
    }
}
