import Foundation
import PellarCore
import Testing

/// Otherwise a run would stop at readiness only after every metadata write.
@Suite("App Store review demo-account manual gate")
struct ReviewDemoGateTests {
    typealias Gate = ReleasePlan.AppStoreIntent.ManualGate

    @Test("default gates add the demo gate only when the review needs a demo account")
    func defaults() {
        let plain = ReleasePlan.AppStoreIntent.Readiness.defaultManualGates()
        #expect(plain == [.agreementsTaxAndBanking, .contentRights, .finalStorefrontPreview, .firstProductionSubmission])
        let demo = ReleasePlan.AppStoreIntent.Readiness.defaultManualGates(reviewDemoAccount: true)
        #expect(demo.contains(.reviewDemoCredentialsConfigured))
        #expect(demo.map(\.rawValue) == demo.map(\.rawValue).sorted())
        #expect(Set(demo).count == demo.count)
        #expect(ReleasePlan.AppStoreIntent.Readiness().manualGates == plain)
    }

    @Test("plan create refuses a demo-account review without the demo gate")
    func refusedWithoutGate() {
        #expect(throws: (any Error).self) {
            try ReleasePlanFactory.create(from: Self.draft(gates: ReleasePlan.AppStoreIntent.Readiness.defaultManualGates()))
        }
    }

    @Test("plan create accepts a demo-account review with the default demo gates")
    func acceptedWithGate() throws {
        let plan = try ReleasePlanFactory.create(
            from: Self.draft(gates: ReleasePlan.AppStoreIntent.Readiness.defaultManualGates(reviewDemoAccount: true))
        )
        #expect(plan.appStore.readiness.manualGates.contains(.reviewDemoCredentialsConfigured))
        #expect(plan.reviewLoginRequirements == [.init(
            service: "com.pellar.review.com.example.SampleApp", account: "pellar", demoAccountName: "demo-reviewer")])
    }

    @Test("a plan whose review access needs no demo account has no review login requirement")
    func noDemoAccountNoRequirement() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pellar-release-plan-draft.json")
        let plan = try ReleasePlanFactory.create(from: try ReleasePlanFile.readDraft(at: url))
        #expect(plan.reviewLoginRequirements.isEmpty)
    }

    typealias Access = ReleasePlan.TestFlightIntent.ReviewAccess
    static let locator = Access.keychainLocator(for: "com.example.SampleApp")
    static let gates = ReleasePlan.AppStoreIntent.Readiness.defaultManualGates(reviewDemoAccount: true)

    @Test("an App Store demo account without a Keychain locator is refused at creation")
    func appStoreLoginNeedsLocator() {
        #expect(throws: ReleasePlanValidationError.self) {
            try ReleasePlanFactory.create(from: Self.draft(gates: Self.gates,
                appStoreAccess: .init(demoAccountRequired: true, demoAccountName: "demo-reviewer")))
        }
    }

    @Test("one Keychain item cannot serve two different demo account names")
    func sharedLocatorNeedsOneName() {
        #expect(throws: ReleasePlanValidationError.self) {
            try ReleasePlanFactory.create(from: Self.draft(gates: Self.gates, betaReview: .submit,
                testFlightAccess: .init(demoAccountRequired: true, demoAccountName: "beta-reviewer", runtimeLogin: Self.locator)))
        }
    }

    @Test("TestFlight and App Store logins in distinct items are both reported")
    func everyLoginIsReported() throws {
        let other = try JSONDecoder().decode(Access.RuntimeLoginLocator.self,
            from: Data(#"{"scheme":"keychain","identifier":"com.pellar.review.com.example.SampleApp.beta"}"#.utf8))
        let plan = try ReleasePlanFactory.create(from: Self.draft(gates: Self.gates, betaReview: .submit,
            testFlightAccess: .init(demoAccountRequired: true, demoAccountName: "beta-reviewer", runtimeLogin: other)))
        #expect(plan.reviewLoginRequirements.map(\.service)
            == ["com.pellar.review.com.example.SampleApp.beta", "com.pellar.review.com.example.SampleApp"])
    }

    static func draft(
        gates: [Gate], betaReview: ReleasePlan.TestFlightIntent.BetaReviewIntent = .none,
        testFlightAccess: ReleasePlan.TestFlightIntent.ReviewAccess = .init(demoAccountRequired: false),
        appStoreAccess: ReleasePlan.TestFlightIntent.ReviewAccess = .init(
            demoAccountRequired: true, demoAccountName: "demo-reviewer",
            runtimeLogin: ReleasePlan.TestFlightIntent.ReviewAccess.keychainLocator(for: "com.example.SampleApp"))
    ) -> ReleasePlanDraft {
        ReleasePlanDraft(
            createdAt: "2026-10-11T00:00:00Z",
            app: .init(id: "1234567890", bundleIdentifier: "com.example.SampleApp"),
            release: .init(marketingVersion: "1.9.0", build: "13"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: "/tmp/PellarSample.xcarchive"),
            export: .init(optionsPath: "/tmp/InputExportOptions.plist"),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"), commit: "0123456789abcdef0123456789abcdef01234567", dirty: false),
            artifact: .init(
                path: "/tmp/PellarSample.ipa",
                sourceCommit: "0123456789abcdef0123456789abcdef01234567",
                bundleIdentifier: "com.example.SampleApp",
                marketingVersion: "1.9.0",
                build: "13"
            ),
            testFlight: .init(
                groups: [.init(id: "internal", audience: .internal, distribution: .automatic)],
                betaReviewIntent: betaReview,
                reviewNotes: "Review this build.",
                reviewContact: .init(
                    firstName: "PellarSample", lastName: "Team",
                    email: "release@example.com", phone: "+1-555-0100"
                ),
                whatToTest: [.init(locale: "en-US", text: "Test this build.")],
                reviewAccess: testFlightAccess
            ),
            appStore: .init(
                submission: .submit,
                releasePolicy: .manual,
                phasedRelease: .disabled,
                readiness: .init(requiredLocales: ["zh-Hans"], manualGates: gates),
                localizations: [.init(locale: "zh-Hans", whatsNew: "日常健康")],
                metadataAuthoring: .enabled,
                reviewDetail: .init(
                    contact: .init(
                        firstName: "PellarSample", lastName: "Team",
                        email: "release@example.com", phone: "+1-555-0100"
                    ),
                    notes: "Sign in with the demo account.",
                    access: appStoreAccess
                ),
                usesNonExemptEncryption: false
            )
        )
    }
}
