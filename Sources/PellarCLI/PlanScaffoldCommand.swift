import ArgumentParser
import PellarASC
import PellarCore
import PellarExecution
import Foundation

public struct PlanScaffoldCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "scaffold",
        abstract: """
            Generate a release draft and ExportOptions.plist from App Store \
            Connect, the stated Xcode identity, and git.
            """
    )

    @OptionGroup public var global: GlobalOptions
    @OptionGroup public var credentials: ASCCredentialOptions

    @Option(name: .customLong("app"), help: "App Store Connect app ID.")
    public var app: String

    @Option(name: .customLong("scheme"), help: "Xcode scheme to archive.")
    public var scheme: String

    @Option(name: .customLong("configuration"), help: "Xcode build configuration.")
    public var configuration: String = "Release"

    @Option(
        name: .customLong("project-directory"),
        help: "Absolute directory the release's build commands run in."
    )
    public var projectDirectory: String

    @Option(
        name: .customLong("output-directory"),
        help: """
            Absolute directory, outside the repository, for the generated \
            draft, ExportOptions.plist, and later build products.
            """
    )
    public var outputDirectory: String

    @Option(
        name: .customLong("product-name"),
        help: """
            Xcode PRODUCT_NAME. Read from the project when omitted. The \
            exported IPA follows the archived .app wrapper name, which is \
            normally this; pass the wrapper name when they differ.
            """
    )
    public var productName: String?

    @Option(
        name: .customLong("team-id"),
        help: "DEVELOPMENT_TEAM for signing and export. Read from the project when omitted."
    )
    public var teamID: String?

    @Option(
        name: .customLong("marketing-version"),
        help: "MARKETING_VERSION to release. Read from the project when omitted."
    )
    public var marketingVersion: String?

    @Option(
        name: .customLong("bundle-identifier"),
        help: """
            PRODUCT_BUNDLE_IDENTIFIER, checked against the App Store Connect \
            record. Read from the project when omitted.
            """
    )
    public var bundleIdentifier: String?

    /// Must match the `--workspace` given to `run reconcile/resume`, or the plan
    /// binds identifiers from a workspace this release never builds.
    @Option(
        name: .customLong("workspace"),
        help: """
            Absolute .xcworkspace path; exclusive with --project-path. \
            Discovery supports a unique top-level .xcodeproj or .xcworkspace. \
            Pass the same container to `run`.
            """
    )
    public var workspace: String?

    @Option(name: .customLong("project-path"), help: "Absolute .xcodeproj path; exclusive with --workspace.")
    public var projectPath: String?

    @Option(
        name: .customLong("beta-review"),
        help: "Beta App Review intent for the generated draft: none or submit."
    )
    var betaReview: BetaReviewOption = .noReview

    @Option(
        name: .customLong("what-to-test"),
        help: """
            Repeatable <locale>=<absolute file path>. The file's exact UTF-8 \
            contents become that locale's What to Test. Required with, and \
            only accepted with, --beta-review submit.
            """
    )
    public var whatToTest: [String] = []

    @Option(
        name: .customLong("group"),
        help: """
            Repeatable exact beta group ID, resolved with beta-groups list. \
            External targets require explicit IDs; omitting --group never \
            selects all external groups. Without --group, every eligible \
            automatic internal group is selected.
            """
    )
    public var group: [String] = []

    @Option(
        name: .customLong("metadata-authoring"),
        help: "Whether the release authors its own App Store metadata: disabled or enabled. Enabling composes the version-record, build-binding, export-compliance, release-schedule and review-detail steps before readiness. Requires --app-store-submission submit and --export-compliance."
    )
    var metadataAuthoring: MetadataAuthoringOption = .disabled

    @Option(
        name: .customLong("app-store-submission"),
        help: "App Store submission intent for the generated draft: none or submit."
    )
    var appStoreSubmission: AppStoreSubmissionOption = .noSubmission

    @Option(
        name: .customLong("export-compliance"),
        help: "Export-compliance declaration for this build: true or false. A legal statement about the binary, never inferred, so it has no default and is required when --metadata-authoring enabled."
    )
    public var exportCompliance: String?

    @Option(
        name: .customLong("whats-new"),
        parsing: .unconditionalSingleValue,
        help: "Repeatable <locale>=<absolute path> release notes for the App Store version. Read from a file, not argv, so exact multi-line copy survives byte for byte. Only accepted with --metadata-authoring enabled."
    )
    public var whatsNew: [String] = []

    public init() {}

    var preparation: ReleasePreparation {
        ReleasePreparation(
            app: app, scheme: scheme, configuration: configuration,
            projectDirectory: projectDirectory, outputDirectory: outputDirectory,
            productName: productName, teamID: teamID,
            marketingVersion: marketingVersion, bundleIdentifier: bundleIdentifier,
            workspace: workspace, projectPath: projectPath,
            betaReview: betaReview.rawValue, whatToTest: whatToTest, group: group,
            metadataAuthoring: metadataAuthoring.rawValue, appStoreSubmission: appStoreSubmission.rawValue,
            exportCompliance: exportCompliance, whatsNew: whatsNew, requireSourceMarketingVersion: true)
    }

    public func run() async throws {
        let result = try await preparation.prepare {
            try ASCCommandSupport.makeClient(credentials: credentials)
        }
        try result.writeFiles()
        ASCCommandSupport.emit(subcommand: "plan scaffold", data: result.data, human: result.human)
    }
}

extension PreparedRelease {
    var data: [String: JSONValue] {
        [
            "draftPath": .string(inputs.draftPath),
            "exportOptionsPath": .string(inputs.exportOptionsPath),
            "resolved": .object([
                "bundleIdentifier": .string(draft.app.bundleIdentifier),
                "marketingVersion": .string(draft.release.marketingVersion),
                "build": .string(draft.release.build),
                "productName": .string(inputs.productName),
                "teamID": .string(inputs.teamID),
                "sourceCommit": .string(draft.source.commit),
                "artifactPath": .string(draft.artifact.path),
                "groupIDs": .array(draft.testFlight.groups.map { .string($0.id) }),
                "xcodeIdentitySource": .string(inputs.identitySource.rawValue),
            ]),
        ]
    }
    var human: [String] {
        ["draft: \(inputs.draftPath)", "export options: \(inputs.exportOptionsPath)",
         "resolved \(draft.app.bundleIdentifier) \(draft.release.marketingVersion) (\(draft.release.build)) from \(draft.source.commit)",
         "artifact will be \(draft.artifact.path)"]
    }
}
