import ArgumentParser
import PellarCore

/// Capabilities this executable reports in `version`; it advertises only those it owns.
public protocol OpsRootCommand: ParsableCommand {
    static var capabilities: [String: CapabilityStatus] { get }
}

func runRoot(versionRequested: Bool) throws {
    if versionRequested {
        SharedEmit.version()
        return
    }
    throw ValidationError("Missing subcommand. Run with --help to list available commands.")
}

public struct PellarCommand: OpsRootCommand {
    public static let capabilities: [String: CapabilityStatus] = [
        "testflight": .implemented,
        "appStore": .implemented,
        "apiCatalog": .implemented,
        "apiMutations": .implemented,
        "apiProtectedPreparation": .implemented,
        "phasedReleases": .implemented,
        "apiRead": .implemented,
        "apiValidation": .implemented,
        "assetLibrary": .implemented,
        "retentionMessaging": .implemented,
        "betaGroupManagement": .implemented,
        "betaDescriptions": .implemented,
        "customProductPages": .implemented,
        "productPageExperiments": .implemented,
        "productReview": .implemented,
        "performance": .implemented,
        "availability": .implemented,
        "subscriptionMarkets": .implemented,
        "reports": .implemented,
        "acquisitionReports": .implemented,
        "storeResearch": .implemented,
        "marketDiscovery": .implemented,
        "appleAds": .implemented,
        "subscriptionReportDiscovery": .implemented,
    ]

    public static let configuration = CommandConfiguration(
        commandName: "pellar",
        abstract: "Pellar: agent-facing App Store Connect release operations for Apple apps.",
        // `guide` comes first: an agent reading only this screen must learn it exists.
        discussion: """
            Run `pellar skill` for the bundled agent skill and `pellar guide` for the
            workflow map. Use `guide --topic <topic>` for the task at hand.
            `commands --path '<command>' --json` describes actual parameters.
            Every subcommand takes --json --non-interactive.
            """,
        subcommands: [
            GuideCommand.self,
            SkillCommand.self,
            CommandsCommand.self,
            OfficialAPICommand.self,
            AppleSettingsCommand.self,
            AnalyticsReportsCommand.self,
            StoreResearchCommand.self,
            MarketCommand.self,
            AdsCommand.self,
            PhasedReleasesCommand.self,
            VersionCommand.self,
            DoctorCommand.self,
            InitCommand.self,
            UninstallCommand.self,
            ProfilesCommand.self,
            ProjectsCommand.self,
            TagsCommand.self,
            CompletionCommand.self,
            VersionsCommand.self,
            ReleaseIntentCommand.self,
            AppsCommand.self,
            TerritoriesCommand.self,
            AssetsCommand.self,
            AssetLibraryCommand.self,
            RetentionMessagesCommand.self,
            CustomProductPagesCommand.self,
            ExperimentsCommand.self,
            ProductPagesCommand.self,
            ProductReviewCommand.self,
            PPOPromotionsCommand.self,
            ArtifactsCommand.self,
            SandboxTestersCommand.self,
            SubscriptionsCommand.self,
            BuildsCommand.self,
            AppStoreVersionsCommand.self,
            BetaGroupsCommand.self,
            BetaDescriptionsCommand.self,
            BetaReviewCommand.self,
            FeedbackCommand.self,
            PlanCommand.self,
            ReleaseRecordsCommand.self,
            RunCommand.self,
        ]
    )

    @OptionGroup public var global: GlobalOptions

    @Flag(name: .customLong("version"), help: "Print version information.")
    public var version = false

    public init() {}

    public func run() throws {
        try runRoot(versionRequested: version)
    }
}
