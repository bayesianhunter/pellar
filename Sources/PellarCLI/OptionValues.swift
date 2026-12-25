import ArgumentParser
import Foundation
import PellarCore
import PellarExecution

/// Raw values are the exact accepted spellings, published as `allowedValues`
/// in `commands --path`; case names are internal.
protocol FixedOptionValue: CaseIterable, ExpressibleByArgument, RawRepresentable, Sendable
where RawValue == String {}

extension FixedOptionValue {
    /// Help and the catalog show the spelling, not the case name.
    var defaultValueDescription: String { rawValue }
}

enum ListingPlatformOption: String, FixedOptionValue {
    case iOS = "IOS"
    case macOS = "MAC_OS"
    case tvOS = "TV_OS"
    case visionOS = "VISION_OS"
}

enum ReleaseChannelOption: String, FixedOptionValue {
    case testflight
    case appStore = "app-store"

    var setupGoal: SetupProgress.Goal { self == .appStore ? .appStore : .testflight }
}

/// Mirrors `ReleaseAgentTask.Milestone`.
/// Only these milestones can be made in App Store Connect and taken back.
enum MilestoneOption: String, FixedOptionValue {
    case submittedForReview = "submitted_for_review"
    case released

    var milestone: ReleaseAgentTask.Milestone { .init(rawValue: rawValue)! }
}

enum ReleaseStageOption: String, FixedOptionValue {
    case preflight, inspect, prepare, status
    case authorizationTemplate = "authorization-template"
    case reconcile, resume
}

enum BetaReviewOption: String, FixedOptionValue {
    case noReview = "none"
    case submit
}

/// Mirrors `ReleasePlan.AppStoreIntent.MetadataAuthoring`.
enum MetadataAuthoringOption: String, FixedOptionValue {
    case disabled, enabled
}

/// Mirrors `ReleasePlan.AppStoreIntent.Submission`.
enum AppStoreSubmissionOption: String, FixedOptionValue {
    case noSubmission = "none"
    case submit
}

/// Mirrors `PhasedReleaseAction`.
enum PhasedReleaseActionOption: String, FixedOptionValue {
    case configureInactive = "configure_inactive"
    case pause, resume, complete
    case cancelUnstarted = "cancel_unstarted"
}

/// Mirrors `AssetLibraryParent`.
enum AssetLibraryFeatureOption: String, FixedOptionValue {
    case appStoreVersions = "APP_STORE_VERSIONS"
    case customProductPages = "CUSTOM_PRODUCT_PAGES"
    case productPageOptimizations = "PRODUCT_PAGE_OPTIMIZATIONS"
    case retentionMessaging = "RETENTION_MESSAGING"
}

enum AnalyticsReportCategoryOption: String, FixedOptionValue {
    case appUsage = "APP_USAGE"
    case appStoreEngagement = "APP_STORE_ENGAGEMENT"
    case commerce = "COMMERCE"
    case frameworkUsage = "FRAMEWORK_USAGE"
    case performance = "PERFORMANCE"
}

/// Mirrors `ReportResumePolicy`.
enum ReportResumePolicyOption: String, FixedOptionValue {
    case restart, range
}

/// Mirrors `OfficialAPICatalog.integrationStates`.
enum APIIntegrationOption: String, FixedOptionValue {
    case notIntegrated = "not_integrated"
    case clientOnly = "client_only"
    case workflowAvailable = "workflow_available"
}

/// Mirrors `OfficialAPICatalog.verificationStates`.
enum APIVerificationOption: String, FixedOptionValue {
    case notRecorded = "not_recorded"
    case synthetic
    case productionVerified = "production_verified"
}

/// Mirrors `OfficialAPICatalog.accessStates`.
enum APIAccessOption: String, FixedOptionValue {
    case readCLI = "read_cli"
    case writePlan = "write_plan"
    case nativeWorkflowRequired = "native_workflow_required"
    case ownerActionRequired = "owner_action_required"
}

/// Mirrors `OfficialAPICatalog.VerificationStage`.
enum APIVerificationStageOption: String, FixedOptionValue {
    case nativeWorkflow = "native_workflow"
    case requestConstruction = "request_construction"
    case transportExecution = "transport_execution"
}

/// A name from a fixed list, in any letter case. The list is published as `allowedValues`.
struct ListedName<List: NameList>: ExpressibleByArgument, Sendable {
    let rawValue: String
    init?(argument: String) {
        guard let name = List.names.first(where: { $0.caseInsensitiveCompare(argument) == .orderedSame }) else { return nil }
        rawValue = name
    }
    static var allValueStrings: [String] { List.names }
    var defaultValueDescription: String { rawValue }
}

protocol NameList: Sendable { static var names: [String] { get } }
enum MarketGenres: NameList { static var names: [String] { MarketDiscovery.charts.keys.sorted() } }
enum ReportGenres: NameList { static var names: [String] { MarketGenres.names + ["UNASSIGNED"] } }
enum MarketCharts: NameList { static var names: [String] { MarketDiscovery.chartKinds.keys.sorted() } }
enum LeadKinds: NameList { static var names: [String] { MarketDiscovery.leadKinds } }
enum GapKinds: NameList { static var names: [String] { MarketDiscovery.gapKinds } }

/// Parses any string so the command refuses unknown actions with its own
/// (non-usage) error code; only known names are published as `allowedValues`.
struct KnownActionName<Action: CaseIterable & RawRepresentable>: ExpressibleByArgument, Sendable
where Action.RawValue == String {
    let rawValue: String
    init?(argument: String) { rawValue = argument }
    static var allValueStrings: [String] { Action.allCases.map(\.rawValue) }
    var defaultValueDescription: String { rawValue }
}
