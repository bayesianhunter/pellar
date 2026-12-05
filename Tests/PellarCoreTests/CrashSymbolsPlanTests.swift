@testable import PellarCore
import Foundation
import Testing

@Suite("Plan crash-symbol requirement")
struct CrashSymbolsPlanTests {
    static let sentry = ReleasePlan.CrashSymbolsRequirement(
        provider: .sentry,
        organization: "example-org",
        project: "sample-ios",
        regionURL: "https://us.sentry.io"
    )

    private func draft() throws -> ReleasePlanDraft {
        let url = try #require(
            Bundle.module.url(
                forResource: "pellar-release-plan-draft", withExtension: "json", subdirectory: "Fixtures"))
        return try ReleasePlanFile.decodeDraft(Data(contentsOf: url))
    }

    @Test("a gated plan survives the sealed-file round trip with its hash intact")
    func roundTrip() throws {
        let plan = try ReleasePlanFactory.create(from: draft().requiringCrashSymbols(Self.sentry))
        let decoded = try ReleasePlanFile.decodePlan(CanonicalJSON.data(for: plan))
        #expect(decoded == plan)
        #expect(decoded.crashSymbols == Self.sentry)
        #expect(Self.sentry.keychainService == "com.pellar.sentry.example-org")
    }

    @Test("an ungated plan does not change when the gate is detached")
    func ungatedIsUnchanged() throws {
        let base = try draft()
        let plain = try ReleasePlanFactory.create(from: base)
        let detached = try ReleasePlanFactory.create(from: base.requiringCrashSymbols(nil))
        #expect(plain.planHash == detached.planHash)
        #expect(plain.crashSymbols == nil)
        let encoded = String(decoding: try CanonicalJSON.data(for: plain), as: UTF8.self)
        #expect(!encoded.contains("crashSymbols"))
    }

    @Test("unknown keys inside crashSymbols are rejected by the sealed shape")
    func unknownNestedKeyRejected() throws {
        let plan = try ReleasePlanFactory.create(from: draft().requiringCrashSymbols(Self.sentry))
        var object = try #require(
            JSONSerialization.jsonObject(with: CanonicalJSON.data(for: plan)) as? [String: Any])
        var gate = try #require(object["crashSymbols"] as? [String: Any])
        gate["token"] = "not-allowed"
        object["crashSymbols"] = gate
        #expect(throws: (any Error).self) {
            _ = try ReleasePlanFile.decodePlan(JSONSerialization.data(withJSONObject: object))
        }
    }

    @Test("provider coordinates are validated at plan creation", arguments: [
        ReleasePlan.CrashSymbolsRequirement(
            provider: .sentry, organization: "Example Org", project: "sample-ios",
            regionURL: "https://us.sentry.io"),
        ReleasePlan.CrashSymbolsRequirement(
            provider: .sentry, organization: "example-org", project: "sample/ios",
            regionURL: "https://us.sentry.io"),
        ReleasePlan.CrashSymbolsRequirement(
            provider: .sentry, organization: "example-org", project: "sample-ios",
            regionURL: "http://us.sentry.io"),
        ReleasePlan.CrashSymbolsRequirement(
            provider: .sentry, organization: "example-org", project: "sample-ios",
            regionURL: "https://us.sentry.io.example.com"),
    ])
    func invalidCoordinatesRejected(requirement: ReleasePlan.CrashSymbolsRequirement) throws {
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFactory.create(from: draft().requiringCrashSymbols(requirement))
        }
    }
}
