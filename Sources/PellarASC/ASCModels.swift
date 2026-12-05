import Foundation
import PellarCore

/// Official App Store Connect API response shapes, modeled with every field
/// optional and every server-side enum kept as its raw `String`. Unknown
/// enum values and missing attributes therefore decode losslessly instead of
/// crashing; semantic interpretation of known values happens at the command
/// layer and degrades to "unknown" for values Apple adds later.

public struct ASCPagedLinks: Decodable, Sendable {
    public let next: String?
}

public struct ASCPagingMeta: Decodable, Sendable {
    public struct Paging: Decodable, Sendable {
        public let total: Int?
        public let limit: Int?
    }

    public let paging: Paging?
}

public struct ASCPagedDocument<Resource: Decodable & Sendable>: Decodable, Sendable {
    public let data: [Resource]
    public let links: ASCPagedLinks?
    public let meta: ASCPagingMeta?
}

public struct ASCSingleDocument<Resource: Decodable & Sendable>: Decodable, Sendable {
    public let data: Resource
}

public struct ASCAppResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let name: String?
        public let bundleId: String?
        public let sku: String?
        public let primaryLocale: String?
    }

    public let id: String
    public let attributes: Attributes?
}

// MARK: - Sandbox Testers (read-only)

public struct ASCSandboxTesterResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let firstName: String?
        public let lastName: String?
        public let acAccountName: String?
        public let territory: String?
        public let applePayCompatible: Bool?
        public let interruptPurchases: Bool?
        public let subscriptionRenewalRate: String?
    }

    public let id: String
    public let attributes: Attributes?
}

// MARK: - Subscriptions (read-only)

public struct ASCSubscriptionGroupResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let referenceName: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCSubscriptionResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let name: String?
        public let productId: String?
        public let familySharable: Bool?
        public let state: String?
        public let subscriptionPeriod: String?
        public let groupLevel: Int?
        /// Raw values remain forward-compatible with future ASC markets.
        public let marketSettings: [String]?
        public let multiSeatStatus: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCSubscriptionIntroductoryOfferResource: Decodable, Sendable {
    /// Untyped because Apple adds billing-plan fields to this resource; the
    /// command layer interprets only known keys.
    public let id: String
    public let attributes: [String: JSONValue]?
    public let relationships: [String: JSONValue]?
}

public struct ASCSubscriptionPlanAvailabilityResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let availableInNewTerritories: Bool?
        /// Raw official values currently include MONTHLY and UPFRONT.
        public let planType: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCTerritoryResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let currency: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCSubscriptionPriceResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        /// Apple returns date-only values (`YYYY-MM-DD`); nil is the baseline
        /// price in the schedule rather than an unknown date.
        public let startDate: String?
        public let preserved: Bool?
        /// Raw official values currently include MONTHLY and UPFRONT.
        public let planType: String?
    }

    public struct Relationships: Decodable, Sendable {
        public let territory: ASCToOneRelationship?
        public let subscriptionPricePoint: ASCToOneRelationship?
    }

    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCSubscriptionPricePointResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        /// Decimal strings are passed through exactly as ASC returns them.
        public let customerPrice: String?
        public let proceeds: String?
        public let proceedsYear2: String?
    }

    public let id: String
    public let attributes: Attributes?
}

// MARK: - Analytics Reports (read-only)

/// Existing report requests are administrator-created control-plane state.
/// `pellar reports` only reads these resources; it intentionally has no
/// create/delete request models or client operations.
public struct ASCAnalyticsReportRequestResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let accessType: String?
        public let stoppedDueToInactivity: Bool?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCAnalyticsReportResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let name: String?
        public let category: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCAnalyticsReportInstanceResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        /// Raw official values currently include DAILY, WEEKLY, and MONTHLY.
        public let granularity: String?
        /// Official date-only value (`YYYY-MM-DD`), passed through verbatim.
        public let processingDate: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCAnalyticsReportSegmentResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        /// Apple documents this value as MD5. It is never mislabeled as SHA-256.
        public let checksum: String?
        public let sizeInBytes: Int64?
        /// Five-minute signed download URL. This value may be used only by the
        /// isolated binary data plane and must never enter JSON output/evidence.
        public let url: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCBuildResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let version: String?
        /// Raw server value (documented: PROCESSING/FAILED/INVALID/VALID) —
        /// deliberately not an enum so new states pass through untouched.
        public let processingState: String?
        /// ISO 8601 string passed through verbatim; never parsed to Date so
        /// output is byte-stable and unparseable values cannot fail a decode.
        public let uploadedDate: String?
        public let expired: Bool?
        public let minOsVersion: String?
        /// Raw official value. Known current values are INTERNAL_ONLY and
        /// APP_STORE_ELIGIBLE; unknown/missing must fail closed for external use.
        public let buildAudienceType: String?
        public let usesNonExemptEncryption: Bool?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCBetaGroupResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let name: String?
        public let isInternalGroup: Bool?
        public let hasAccessToAllBuilds: Bool?
        public let publicLinkEnabled: Bool?
        public let publicLinkLimitEnabled: Bool?
        public let publicLinkLimit: Int?
        public let publicLink: String?
    }

    public struct Relationships: Decodable, Sendable {
        public let app: ASCToOneRelationship?
    }

    public let type: String?
    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCBuildBetaDetailResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let externalBuildState: String?
    }
    public struct Relationships: Decodable, Sendable {
        public let build: ASCToOneRelationship?
    }
    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCBetaAppReviewSubmissionResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let betaReviewState: String?
        public let submittedDate: String?
    }

    public struct Relationships: Decodable, Sendable {
        public let build: ASCToOneRelationship?
    }

    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCBetaAppReviewDetailResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let contactEmail: String?
        public let contactFirstName: String?
        public let contactLastName: String?
        public let contactPhone: String?
        public let demoAccountName: String?
        public let demoAccountPassword: String?
        public let demoAccountRequired: Bool?
        public let notes: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCBetaBuildLocalizationResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let locale: String?
        public let whatsNew: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public struct ASCBetaAppLocalizationResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let locale: String?
        public let description: String?
    }

    public let id: String
    public let attributes: Attributes?
}

public enum ASCBetaReviewState: String, Codable, Sendable {
    case waitingForReview = "WAITING_FOR_REVIEW"
    case inReview = "IN_REVIEW"
    case rejected = "REJECTED"
    case approved = "APPROVED"
}

public struct ASCResourceLinkage: Codable, Equatable, Sendable {
    public let type: String
    public let id: String

    public init(type: String, id: String) {
        self.type = type
        self.id = id
    }
}

public struct ASCToOneRelationship: Decodable, Equatable, Sendable {
    public let data: ASCResourceLinkage?
    public let hasExplicitNull: Bool
    private enum CodingKeys: String, CodingKey { case data }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        hasExplicitNull = fields.contains(.data) ? try fields.decodeNil(forKey: .data) : false
        data = try fields.decodeIfPresent(ASCResourceLinkage.self, forKey: .data)
    }
}

public struct ASCToManyRelationship: Decodable, Equatable, Sendable {
    public let data: [ASCResourceLinkage]?
}

public enum ASCAppVersionState: String, Codable, CaseIterable, Sendable {
    case accepted = "ACCEPTED"
    case developerRejected = "DEVELOPER_REJECTED"
    case inReview = "IN_REVIEW"
    case invalidBinary = "INVALID_BINARY"
    case metadataRejected = "METADATA_REJECTED"
    case pendingAppleRelease = "PENDING_APPLE_RELEASE"
    case pendingDeveloperRelease = "PENDING_DEVELOPER_RELEASE"
    case prepareForSubmission = "PREPARE_FOR_SUBMISSION"
    case processingForDistribution = "PROCESSING_FOR_DISTRIBUTION"
    case readyForDistribution = "READY_FOR_DISTRIBUTION"
    case readyForReview = "READY_FOR_REVIEW"
    case rejected = "REJECTED"
    case replacedWithNewVersion = "REPLACED_WITH_NEW_VERSION"
    case waitingForExportCompliance = "WAITING_FOR_EXPORT_COMPLIANCE"
    case waitingForReview = "WAITING_FOR_REVIEW"
}

public enum ASCReviewSubmissionState: String, Codable, CaseIterable, Sendable {
    case readyForReview = "READY_FOR_REVIEW"
    case waitingForReview = "WAITING_FOR_REVIEW"
    case inReview = "IN_REVIEW"
    case unresolvedIssues = "UNRESOLVED_ISSUES"
    case canceling = "CANCELING"
    case completing = "COMPLETING"
    case complete = "COMPLETE"
}

public enum ASCReviewSubmissionItemState: String, Codable, CaseIterable, Sendable {
    case readyForReview = "READY_FOR_REVIEW"
    case accepted = "ACCEPTED"
    case approved = "APPROVED"
    case rejected = "REJECTED"
    case removed = "REMOVED"
}

public enum ASCAppStoreReleaseType: String, Codable, CaseIterable, Sendable {
    case manual = "MANUAL"
    case afterApproval = "AFTER_APPROVAL"
    case scheduled = "SCHEDULED"
}

public enum ASCPhasedReleaseState: String, Codable, CaseIterable, Sendable {
    case inactive = "INACTIVE"
    case active = "ACTIVE"
    case paused = "PAUSED"
    case complete = "COMPLETE"
}

public struct ASCAppStoreVersionResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let platform: String?
        public let versionString: String?
        /// Legacy field retained only as compatibility evidence.
        public let appStoreState: String?
        /// Current official App Store version state.
        public let appVersionState: String?
        public let releaseType: String?
    }
    public struct Relationships: Decodable, Sendable {
        public let app: ASCToOneRelationship?
        public let build: ASCToOneRelationship?
        public let appClipDefaultExperience: ASCToOneRelationship?
    }
    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCReviewSubmissionResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let platform: String?
        public let state: String?
        public let submittedDate: String?
    }
    public struct Relationships: Decodable, Sendable {
        public let app: ASCToOneRelationship?
    }
    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCReviewSubmissionItemResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable { public let state: String? }
    public struct Relationships: Decodable, Sendable {
        public let appStoreVersion: ASCToOneRelationship?
        public let reviewSubmission: ASCToOneRelationship?
    }
    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCAppInfoResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let appStoreState: String?
        public let state: String?
    }
    public let id: String
    public let attributes: Attributes?
}

/// Name, subtitle and privacy policy live here rather than on the version,
/// because they belong to the app listing rather than to one release.
public struct ASCAppInfoLocalizationResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let locale: String?
        public let name: String?
        public let subtitle: String?
        public let privacyPolicyUrl: String?
    }
    public let id: String
    public let attributes: Attributes?
}

public struct ASCAppStoreVersionLocalizationResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let locale: String?
        public let description: String?
        public let keywords: String?
        public let promotionalText: String?
        public let supportUrl: String?
        public let marketingUrl: String?
        public let whatsNew: String?
    }
    public struct Relationships: Decodable, Sendable {
        public let appScreenshotSets: ASCToManyRelationship?
        public let appPreviewSets: ASCToManyRelationship?
    }
    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCAppStoreReviewDetailResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let contactEmail: String?
        public let contactFirstName: String?
        public let contactLastName: String?
        public let contactPhone: String?
        public let demoAccountRequired: Bool?
        /// An identifier, not a secret: it is bound by `planHash` and must be
        /// compared, or a stale demo account would read as `satisfied`.
        public let demoAccountName: String?
        public let notes: String?
        // The password is intentionally not decoded: it may not enter command
        // output, plans, journals, or evidence.
    }
    public struct Relationships: Decodable, Sendable {
        /// Apple rejects apps that let users create an account without showing
        /// how to delete one; the demonstration usually rides here.
        public let appStoreReviewAttachments: ASCToManyRelationship?
    }
    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCAppStoreReviewAttachmentResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let fileName: String?
        public let fileSize: Int?
        public let assetDeliveryState: DeliveryState?
        /// Present only on the reservation response, and the reason the upload
        /// is three steps rather than one: Apple hands back the exact PUTs.
        public let uploadOperations: [ASCUploadOperation]?
        public let sourceFileChecksum: String?
    }
    public struct DeliveryState: Decodable, Sendable {
        public let state: String?
    }
    public let id: String
    public let attributes: Attributes?
}

public struct ASCAppStoreAssetSetResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        /// Which device class this set holds, e.g. `APP_IPHONE_67`. Apple never
        /// infers it from the uploaded pixels and neither do we: the same
        /// 1320x2868 file is a legal 6.9" asset and a legal stand-in for the
        /// 6.5" slot, so only the caller can say which slot it is for.
        public let screenshotDisplayType: String?
        public let previewType: String?
    }
    public let id: String
    public let attributes: Attributes?
}

public struct ASCAppStoreAssetResource: Decodable, Sendable {
    public struct DeliveryState: Decodable, Sendable {
        public let state: String?
        /// Apple reports per-asset problems here rather than failing the PATCH,
        /// so a "committed" asset can still be unusable. Surfaced so the
        /// adapter can refuse to seal one.
        public let errors: [ASCAssetDeliveryError]?
        public let warnings: [ASCAssetDeliveryError]?
    }
    /// The processed asset as Apple stores it. `width`/`height` prove one
    /// accepted size, not every size allowed for a screenshotDisplayType.
    /// Consult current Apple specifications before preparing a replacement.
    public struct ImageAsset: Decodable, Sendable {
        public let templateUrl: String?
        public let width: Int?
        public let height: Int?
    }
    public struct Attributes: Decodable, Sendable {
        public let assetDeliveryState: DeliveryState?
        public let videoDeliveryState: DeliveryState?
        public let sourceFileChecksum: String?
        public let fileName: String?
        public let fileSize: Int64?
        public let imageAsset: ImageAsset?
        /// Present only on the reservation response, exactly as with build
        /// upload files: Apple hands back the PUTs to perform.
        public let uploadOperations: [ASCUploadOperation]?
    }
    public let id: String
    public let attributes: Attributes?
}

public struct ASCAssetDeliveryError: Decodable, Equatable, Sendable {
    public let code: String?
    public let description: String?
}

public struct ASCAppStoreVersionPhasedReleaseResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let phasedReleaseState: String?
        public let startDate: String?
        public let currentDayNumber: Int?
        public let totalPauseDuration: Int?
    }
    public let id: String
    public let attributes: Attributes?
}

/// The receipt for a manual release request.
///
/// `type`, `id`, `links` — that is the entire resource in Apple's
/// specification. It has no `relationships`, so there is nothing here to read
/// the version back from; the `id` is the correlation, and the version's own
/// state is the confirmation.
public struct ASCAppStoreVersionReleaseRequestResource: Decodable, Sendable {
    public let id: String
}

/// Official App Store Connect Build Upload resource. Server-side enums
/// remain raw strings so new values fail closed in the execution adapter.
public struct ASCBuildUploadResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public struct State: Decodable, Sendable {
            public let state: String?
        }

        public let cfBundleShortVersionString: String?
        public let cfBundleVersion: String?
        public let createdDate: String?
        public let platform: String?
        public let state: State?
        public let uploadedDate: String?
    }

    public struct Relationships: Decodable, Sendable {
        public let app: ASCToOneRelationship?
        public let build: ASCToOneRelationship?
    }

    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

public struct ASCHTTPHeader: Decodable, Equatable, Sendable {
    public let name: String?
    public let value: String?
}

public struct ASCUploadOperation: Decodable, Equatable, Sendable {
    public let entityTag: String?
    public let expiration: String?
    public let length: Int64?
    public let method: String?
    public let offset: Int64?
    public let partNumber: Int64?
    public let requestHeaders: [ASCHTTPHeader]?
    public let url: String?
}

public struct ASCBuildUploadFileResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let assetDeliveryState: ASCAppStoreAssetResource.DeliveryState?
        public let assetType: String?
        public let fileName: String?
        public let fileSize: Int64?
        public let uploadOperations: [ASCUploadOperation]?
        public let uti: String?
    }

    public let id: String
    public let attributes: Attributes?
}

/// Semantic reading of a build's `processingState`, exposed by
/// `builds status`. Unknown raw values map to nil / "treat as unknown".
public enum ASCBuildProcessingState {
    public static let known: Set<String> = ["PROCESSING", "FAILED", "INVALID", "VALID"]

    /// nil when the state is unknown to this tool version.
    public static func isTerminal(_ raw: String?) -> Bool? {
        guard let raw, known.contains(raw) else { return nil }
        return raw != "PROCESSING"
    }

    /// nil while processing or when the state is unknown.
    public static func isValid(_ raw: String?) -> Bool? {
        guard let raw, known.contains(raw) else { return nil }
        switch raw {
        case "VALID": return true
        case "FAILED", "INVALID": return false
        default: return nil
        }
    }
}

/// The age-rating questionnaire answers attached to an app info.
///
/// `attributes` is deliberately untyped. Apple adds questions over time, and a
/// diagnostic that only showed the fields this binary was compiled against
/// would hide exactly the new one you opened it to look for.
public struct ASCAgeRatingDeclarationResource: Decodable, Sendable {
    public let id: String
    public let attributes: [String: JSONValue]?
}

public struct ASCTerritoryAgeRatingResource: Decodable, Sendable {
    public struct Attributes: Decodable, Sendable {
        public let appStoreAgeRating: String?
    }
    public struct Relationships: Decodable, Sendable {
        public struct Territory: Decodable, Sendable {
            public struct Identifier: Decodable, Sendable { public let id: String }
            public let data: Identifier?
        }
        public let territory: Territory?
    }
    public let id: String
    public let attributes: Attributes?
    public let relationships: Relationships?
}

// MARK: - User feedback (read-only)

/// TestFlight tester feedback and App Store customer reviews.
///
/// `attributes` is untyped because Apple extends this telemetry without
/// notice; the command layer interprets known fields and passes the rest
/// through. The official DELETE and reply endpoints are deliberately absent.
public struct ASCFeedbackSubmissionResource: Decodable, Sendable {
    public let id: String
    public let attributes: [String: JSONValue]?
    public let relationships: [String: JSONValue]?
}

public struct ASCCustomerReviewResource: Decodable, Sendable {
    public let id: String
    public let attributes: [String: JSONValue]?
}
