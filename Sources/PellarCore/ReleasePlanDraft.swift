import CryptoKit
import CoreFoundation
import Foundation
public struct ReleasePlanDraft: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let createdAt: String
    public let app: ReleasePlan.AppIdentity
    public let release: ReleasePlan.ReleaseIdentity
    public let build: ReleasePlan.BuildConfiguration
    public let archive: ReleasePlan.ArchiveConfiguration
    public let export: ReleasePlan.ExportConfiguration
    public let source: ReleasePlan.SourceFingerprint
    public let artifact: ReleasePlan.ArtifactExpectation
    public let testFlight: ReleasePlan.TestFlightIntent
    public let appStore: ReleasePlan.AppStoreIntent
    public let crashSymbols: ReleasePlan.CrashSymbolsRequirement?

    public init(
        schemaVersion: String = ReleasePlan.currentSchemaVersion,
        createdAt: String,
        app: ReleasePlan.AppIdentity,
        release: ReleasePlan.ReleaseIdentity,
        build: ReleasePlan.BuildConfiguration,
        archive: ReleasePlan.ArchiveConfiguration,
        export: ReleasePlan.ExportConfiguration,
        source: ReleasePlan.SourceFingerprint,
        artifact: ReleasePlan.ArtifactExpectation,
        testFlight: ReleasePlan.TestFlightIntent,
        appStore: ReleasePlan.AppStoreIntent = .init(),
        crashSymbols: ReleasePlan.CrashSymbolsRequirement? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.app = app
        self.release = release
        self.build = build
        self.archive = archive
        self.export = export
        self.source = source
        self.artifact = artifact
        self.testFlight = testFlight
        self.appStore = appStore
        self.crashSymbols = crashSymbols
    }

    public init(sealed plan: ReleasePlan) {
        self.init(schemaVersion: plan.schemaVersion, createdAt: plan.createdAt, app: plan.app, release: plan.release,
                  build: plan.build, archive: plan.archive, export: plan.export, source: plan.source,
                  artifact: plan.artifact, testFlight: plan.testFlight, appStore: plan.appStore, crashSymbols: plan.crashSymbols)
    }

    /// The same draft with the project's crash-symbol gate attached.
    public func requiringCrashSymbols(
        _ crashSymbols: ReleasePlan.CrashSymbolsRequirement?
    ) -> ReleasePlanDraft {
        ReleasePlanDraft(
            schemaVersion: schemaVersion, createdAt: createdAt, app: app, release: release,
            build: build, archive: archive, export: export, source: source,
            artifact: artifact, testFlight: testFlight, appStore: appStore,
            crashSymbols: crashSymbols
        )
    }
}

/// Frozen evidence constants for Beta App Review.
