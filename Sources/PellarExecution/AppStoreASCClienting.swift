import PellarASC
import PellarCore
import Foundation

public protocol AppStoreASCClienting: Sendable {
    func getBuildApp(id: String) async throws -> ASCAppResource
    func getBuildPreReleaseVersion(id: String) async throws -> ASCPreReleaseVersionResource

    func getBuildUpload(id: String) async throws -> ASCBuildUploadResource
    func getBuild(id: String) async throws -> ASCBuildResource
    func listAppStoreVersions(appID: String, marketingVersion: String, platform: String) async throws -> [ASCAppStoreVersionResource]
    func getAppStoreVersion(id: String) async throws -> ASCAppStoreVersionResource
    func getAppClipDefaultExperienceID(versionID: String) async throws -> String?
    /// All versions of the app on one platform (any version string).
    func listAppStoreVersions(appID: String, platform: String) async throws -> [ASCAppStoreVersionResource]
    func listAppStoreVersionLocalizations(versionID: String) async throws -> [ASCAppStoreVersionLocalizationResource]
    func listAppInfos(appID: String) async throws -> [ASCAppInfoResource]
    func listAppInfoLocalizations(appInfoID: String) async throws -> [ASCAppInfoLocalizationResource]
    func getAgeRatingDeclaration(appInfoID: String) async throws -> ASCAgeRatingDeclarationResource
    func listTerritoryAgeRatings(appInfoID: String) async throws -> [ASCTerritoryAgeRatingResource]
    func updateAppInfoLocalization(id: String, name: String?, subtitle: String?) async throws -> ASCAppInfoLocalizationResource
    func createAppInfoLocalization(appInfoID: String, locale: String, name: String, subtitle: String?) async throws -> ASCAppInfoLocalizationResource
    func getAppStoreReviewDetail(versionID: String) async throws -> ASCAppStoreReviewDetailResource
    func listAppScreenshotSets(localizationID: String) async throws -> [ASCAppStoreAssetSetResource]
    func listAppScreenshots(setID: String) async throws -> [ASCAppStoreAssetResource]
    func getAppScreenshot(id: String) async throws -> ASCAppStoreAssetResource
    func createAppScreenshotSet(localizationID: String, screenshotDisplayType: String) async throws -> ASCAppStoreAssetSetResource
    func reserveAppScreenshot(setID: String, fileName: String, fileSize: Int64) async throws -> ASCAppStoreAssetResource
    func commitAppScreenshot(id: String, sourceFileChecksum: String) async throws -> ASCAppStoreAssetResource
    func deleteAppScreenshot(id: String) async throws
    func listAppPreviewSets(localizationID: String) async throws -> [ASCAppStoreAssetSetResource]
    func listAppPreviews(setID: String) async throws -> [ASCAppStoreAssetResource]
    func getAppStoreVersionPhasedRelease(versionID: String) async throws -> ASCAppStoreVersionPhasedReleaseResource?
    func listReviewSubmissions(appID: String) async throws -> [ASCReviewSubmissionResource]
    func createReviewSubmission(appID: String, platform: String) async throws -> ASCReviewSubmissionResource
    func listReviewSubmissionItems(submissionID: String) async throws -> [ASCReviewSubmissionItemResource]
    func createReviewSubmissionItem(submissionID: String, appStoreVersionID: String) async throws -> ASCReviewSubmissionItemResource
    func submitReviewSubmission(id: String) async throws -> ASCReviewSubmissionResource
    func cancelReviewSubmission(id: String) async throws -> ASCReviewSubmissionResource
    func resolveReviewSubmissionItem(id: String) async throws -> ASCReviewSubmissionItemResource
    func requestAppStoreVersionRelease(versionID: String) async throws -> ASCAppStoreVersionReleaseRequestResource
    func createAppStoreVersion(appID: String, marketingVersion: String, platform: String) async throws -> ASCAppStoreVersionResource
    func bindAppStoreVersionBuild(versionID: String, buildID: String) async throws
    func updateAppStoreVersionReleaseType(versionID: String, releaseType: String) async throws -> ASCAppStoreVersionResource
    func setBuildExportCompliance(buildID: String, usesNonExemptEncryption: Bool) async throws -> ASCBuildResource
    func updateAppStoreReviewDetail(id: String, contactFirstName: String, contactLastName: String, contactEmail: String, contactPhone: String, notes: String, demoAccountRequired: Bool, demoAccountName: String?, demoAccountPassword: String?) async throws -> ASCAppStoreReviewDetailResource
    func createAppStoreVersionLocalization(versionID: String, locale: String, whatsNew: String?, description: String?, keywords: String?, promotionalText: String?, supportURL: String?, marketingURL: String?) async throws -> ASCAppStoreVersionLocalizationResource
    func updateAppStoreVersionLocalization(id: String, whatsNew: String?, description: String?, keywords: String?, promotionalText: String?, supportURL: String?, marketingURL: String?) async throws -> ASCAppStoreVersionLocalizationResource
}

public extension AppStoreASCClienting {
    func getAgeRatingDeclaration(appInfoID: String) async throws -> ASCAgeRatingDeclarationResource {
        throw OpsError(code: .interactionRequired, message: "Age rating questionnaire proof is unavailable.")
    }
    func listTerritoryAgeRatings(appInfoID: String) async throws -> [ASCTerritoryAgeRatingResource] {
        throw OpsError(code: .interactionRequired, message: "Territory age rating proof is unavailable.")
    }
    func getAppScreenshot(id: String) async throws -> ASCAppStoreAssetResource {
        throw OpsError(code: .interactionRequired, message: "Exact screenshot reservation lookup is unavailable.")
    }
    /// A custom client must supply positive linkage/absence proof; links-only data is not absence.
    func getAppClipDefaultExperienceID(versionID: String) async throws -> String? {
        throw OpsError(code: .interactionRequired, message: "App Clip readiness needs an explicit relationship proof provider.")
    }
}

extension ASCClient: AppStoreASCClienting {
    public func listAppStoreVersions(appID: String, platform: String) async throws -> [ASCAppStoreVersionResource] {
        try await listAppStoreVersions(appID: appID, platform: platform, limit: 200)
    }
}

public extension AppStoreASCClienting {
    func getBuildApp(id: String) async throws -> ASCAppResource { throw OpsError(code: .configurationError, message: "Remote build app verification is unavailable.") }
    func getBuildPreReleaseVersion(id: String) async throws -> ASCPreReleaseVersionResource { throw OpsError(code: .configurationError, message: "Remote build train verification is unavailable.") }
}
