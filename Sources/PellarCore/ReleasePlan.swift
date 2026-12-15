import CryptoKit
import CoreFoundation
import Foundation
public struct ReleasePlan: Codable, Equatable, Sendable {
    /// Pellar-only sealed format; historical artifacts are not migrated or replayed.
    public static let currentSchemaVersion = PellarSchemaVersion.v1
    /// App Store version states a release may still be prepared and submitted
    /// from.
    ///
    /// A rejection you have since fixed is where a resubmission *starts*: App
    /// Store Connect leaves the version in it and expects a new review
    /// submission. `INVALID_BINARY` is deliberately absent — that verdict is
    /// about the binary, and resubmitting the same build cannot change it.
    ///
    /// Shared by the readiness observation and the journal rule that seals it;
    /// widening only one would produce observations the journal refuses.
    public static let preparableAppStoreVersionStates: Set<String> = [
        "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW",
        "REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED",
    ]

    /// States from which this plan can never do anything again.
    ///
    /// Distinct from "cannot be edited". `PENDING_DEVELOPER_RELEASE` and
    /// `PENDING_APPLE_RELEASE` are not editable either, but they are states
    /// *this very plan* drives the version into and then acts on — the release
    /// step exists for exactly that. Refusing there made the last step of the
    /// plan unreachable the moment Apple approved the build.
    ///
    /// These three are the ones where the version has genuinely moved past the
    /// plan: it is on sale, superseded, or withdrawn.
    public static let exhaustedAppStoreVersionStates: Set<String> = [
        "READY_FOR_SALE", "REPLACED_WITH_NEW_VERSION", "REMOVED_FROM_SALE",
    ]

    /// States (current `appVersionState` and legacy `appStoreState`) that
    /// prove a version was released to customers at some point. One of these
    /// on an earlier version means a submission is not the app's first.
    public static let everReleasedAppStoreVersionStates: Set<String> = [
        "READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "REPLACED_WITH_NEW_VERSION",
        "REMOVED_FROM_SALE", "DEVELOPER_REMOVED_FROM_SALE",
    ]

    /// Item/version state pairs from which the next step may ask Apple to
    /// review this version.
    ///
    /// `READY_FOR_REVIEW` is the fresh-submission shape. `REJECTED` is the
    /// resubmission shape: Apple ruled, the item stays in place, and
    /// `PATCH submitted` asks for another look. Both are "the item is where it
    /// needs to be"; only the history differs.
    /// Shared with the adapter for the same reason as `preparableAppStoreVersionStates`.
    public static let submittableReviewItemStates: Set<String> = [
        "READY_FOR_REVIEW", "REJECTED",
    ]

    package static let pendingReviewStates: Set<String> = ["WAITING_FOR_REVIEW", "IN_REVIEW"]

    package func isCurrentReviewDate(_ raw: String, authorizedAt: String) -> Bool {
        guard let submitted = GrantWindow.timestamp(raw), let authorized = GrantWindow.timestamp(authorizedAt),
              let created = GrantWindow.timestamp(createdAt) else { return false }
        return submitted.timeIntervalSince1970 >= floor(max(created, authorized).timeIntervalSince1970)
    }

    /// A resubmission can retain the rejected review's date and item.
    /// Observation and journal validation must require the same verdict.
    package func matchesRecoveredReview(_ evidence: [String: JSONValue]) -> Bool {
        guard case .string(let raw)? = evidence["submitted_date"],
              case .string(let grant)? = evidence["authorization_at"], isCurrentReviewDate(raw, authorizedAt: grant),
              evidence["release_type"] == .string(appStore.releasePolicy.ascReleaseType),
              case .string(let state)? = evidence["review_submission_state"],
              case .string(let version)? = evidence["app_version_state"] else { return false }
        if Self.pendingReviewStates.contains(state) {
            return Self.pendingReviewStates.contains(version)
                && evidence["review_submission_item_state"] == "READY_FOR_REVIEW"
        }
        return appStore.releasePolicy == .manual
            && state == "COMPLETE"
            && (evidence["review_submission_item_state"] == "APPROVED"
                || evidence["review_submission_item_state"] == "ACCEPTED")
            && version == "PENDING_DEVELOPER_RELEASE"
    }

    public static let supportedSealedPredecessorSchemaVersions: Set<String> = [currentSchemaVersion]
    public static let executableSealedSchemaVersions: Set<String> = [currentSchemaVersion]

    public let schemaVersion: String
    public let planHash: String
    public let createdAt: String
    public let app: AppIdentity
    public let release: ReleaseIdentity
    public let build: BuildConfiguration
    public let archive: ArchiveConfiguration
    public let export: ExportConfiguration
    public let source: SourceFingerprint
    public let artifact: ArtifactExpectation
    public let testFlight: TestFlightIntent
    public let appStore: AppStoreIntent
    /// Present only on a post-upload promotion plan; omitted when absent, so other
    /// plans keep their `planHash`.
    public let predecessor: PromotionPredecessor?
    /// Present when the app's crash reports are symbolicated by an external
    /// provider. `validate-artifact` then also proves every debug UUID in the
    /// archive's dSYMs is already held by that provider, so a build that would
    /// report unsymbolicated crashes never reaches upload. Omitted when absent.
    public let crashSymbols: CrashSymbolsRequirement?
    public let remoteBuild: RemoteBuildReference?
    public let steps: [ReleaseStep]

    /// Non-secret coordinates of the crash-symbol provider. The credential is
    /// resolved at observation time from `keychainService` / `pellar`
    /// and never enters the plan, journal, or evidence.
    public struct CrashSymbolsRequirement: Codable, Equatable, Sendable {
        public enum Provider: String, Codable, Sendable {
            case sentry
        }

        public let provider: Provider
        public let organization: String
        public let project: String
        public let regionURL: String

        public init(provider: Provider, organization: String, project: String, regionURL: String) {
            self.provider = provider
            self.organization = organization
            self.project = project
            self.regionURL = regionURL
        }

        /// Evidence `validate-artifact` adds when the plan carries this gate.
        public static let evidenceKeys: [String] = [
            "crash_symbols_provider", "crash_symbols_project", "crash_symbols_debug_ids",
        ]

        public var keychainService: String { "com.pellar.\(provider.rawValue).\(organization)" }

        public var projectReference: String { "\(organization)/\(project)" }

        public var issues: [String] {
            var issues: [String] = []
            let slug = #/[a-z0-9][a-z0-9_-]{0,63}/#
            if (try? slug.wholeMatch(in: organization)) == nil {
                issues.append("crashSymbols.organization must be a lowercase provider slug")
            }
            if (try? slug.wholeMatch(in: project)) == nil {
                issues.append("crashSymbols.project must be a lowercase provider slug")
            }
            let isRegionOrigin = URL(string: regionURL).map { url in
                let host = url.host ?? ""
                return url.scheme == "https" && (host == "sentry.io" || host.hasSuffix(".sentry.io"))
                    && (url.path.isEmpty || url.path == "/") && url.query == nil && url.user == nil
            } ?? false
            if !isRegionOrigin {
                issues.append("crashSymbols.regionURL must be an https sentry.io region origin")
            }
            return issues
        }
    }

    public struct AppIdentity: Codable, Equatable, Sendable {
        public let id: String
        public let bundleIdentifier: String

        public init(id: String, bundleIdentifier: String) {
            self.id = id
            self.bundleIdentifier = bundleIdentifier
        }
    }

    public struct ReleaseIdentity: Codable, Equatable, Sendable {
        public let marketingVersion: String
        public let build: String

        public init(marketingVersion: String, build: String) {
            self.marketingVersion = marketingVersion
            self.build = build
        }
    }

    public struct BuildConfiguration: Codable, Equatable, Sendable {
        public let scheme: String
        public let configuration: String

        public init(scheme: String, configuration: String) {
            self.scheme = scheme
            self.configuration = configuration
        }
    }

    public struct ArchiveConfiguration: Codable, Equatable, Sendable {
        public let path: String

        public init(path: String) { self.path = path }
    }

    public struct ExportConfiguration: Codable, Equatable, Sendable {
        public let optionsPath: String

        /// Exact bytes written by scaffold or release preparation, when generated by Pellar.
        public let generatedOptionsSHA256: String?

        public init(optionsPath: String, generatedOptionsSHA256: String? = nil) {
            self.optionsPath = optionsPath
            self.generatedOptionsSHA256 = generatedOptionsSHA256
        }
    }

    public struct SourceFingerprint: Codable, Equatable, Sendable {
        public enum DirtyPolicy: String, Codable, Sendable {
            case requireClean = "require_clean"
        }

        public let repository: RepositoryIdentity
        public let commit: String
        public let dirty: Bool
        public let dirtyPolicy: DirtyPolicy

        public init(repository: RepositoryIdentity, commit: String, dirty: Bool, dirtyPolicy: DirtyPolicy = .requireClean) {
            self.repository = repository
            self.commit = commit
            self.dirty = dirty
            self.dirtyPolicy = dirtyPolicy
        }
    }

    /// Expected artifact identity. The actual content fingerprint is not
    /// knowable before archive/export and is bound later in journal evidence.
    public struct ArtifactExpectation: Codable, Equatable, Sendable {
        public let path: String
        public let sourceCommit: String
        public let bundleIdentifier: String
        public let marketingVersion: String
        public let build: String

        public init(
            path: String,
            sourceCommit: String,
            bundleIdentifier: String,
            marketingVersion: String,
            build: String
        ) {
            self.path = path
            self.sourceCommit = sourceCommit
            self.bundleIdentifier = bundleIdentifier
            self.marketingVersion = marketingVersion
            self.build = build
        }
    }

    public struct TestFlightIntent: Codable, Equatable, Sendable {
        public enum BetaReviewIntent: String, Codable, Sendable {
            case none
            case submit
        }

        public struct ReviewContact: Codable, Equatable, Sendable {
            public let firstName: String
            public let lastName: String
            public let email: String
            public let phone: String

            public init(firstName: String, lastName: String, email: String, phone: String) {
                self.firstName = firstName
                self.lastName = lastName
                self.email = email
                self.phone = phone
            }
        }

        public struct BetaGroup: Codable, Equatable, Sendable {
            public enum Audience: String, Codable, Sendable {
                case `internal`
                case external
            }

            public enum Distribution: String, Codable, Sendable {
                case automatic
                case manual
            }

            public let id: String
            public let audience: Audience
            public let distribution: Distribution

            public init(id: String, audience: Audience, distribution: Distribution) {
                self.id = id
                self.audience = audience
                self.distribution = distribution
            }
        }

        public struct WhatToTest: Codable, Equatable, Sendable {
            public let locale: String
            public let text: String

            public init(locale: String, text: String) {
                self.locale = locale
                self.text = text
            }
        }

        /// The review login *password* never belongs in this immutable plan;
        /// it stays behind an opaque locator resolved by an ephemeral secret
        /// provider only at the authorized write boundary. The demo account
        /// name is an identifier, not a secret: it lives here so read-only
        /// observation can prove ASC read-back equality without touching the
        /// Keychain, and so the account is bound by `planHash` for free.
        public struct ReviewAccess: Codable, Equatable, Sendable {
            public struct RuntimeLoginLocator: Codable, Equatable, Sendable {
                /// Keychain only: every child process of a run inherits environment
                /// variables, so they are no place for the review password.
                public enum Scheme: String, Codable, Sendable {
                    case keychain
                }

                public let scheme: Scheme
                public let identifier: String

                public init(scheme: Scheme, identifier: String) {
                    self.scheme = scheme
                    self.identifier = identifier
                }
            }

            public let demoAccountRequired: Bool
            /// Non-secret account identifier written to ASC and compared on
            /// read-back. Required exactly when `demoAccountRequired`.
            public let demoAccountName: String?
            public let runtimeLogin: RuntimeLoginLocator?

            /// A distinct non-secret Keychain service for each app. Passwords
            /// remain out of plans, logs and source control.
            public static func keychainLocator(for bundleIdentifier: String) -> RuntimeLoginLocator {
                RuntimeLoginLocator(
                    scheme: .keychain,
                    identifier: "com.pellar.review.\(bundleIdentifier)"
                )
            }

            public init(
                demoAccountRequired: Bool,
                demoAccountName: String? = nil,
                runtimeLogin: RuntimeLoginLocator? = nil
            ) {
                self.demoAccountRequired = demoAccountRequired
                self.demoAccountName = demoAccountName
                self.runtimeLogin = runtimeLogin
            }
        }

        public let groups: [BetaGroup]
        public let betaReviewIntent: BetaReviewIntent
        public let reviewNotes: String?
        public let reviewContact: ReviewContact?
        public let whatToTest: [WhatToTest]
        public let reviewAccess: ReviewAccess?

        public var groupIDs: [String] { groups.map(\.id) }

        public init(
            groups: [BetaGroup],
            betaReviewIntent: BetaReviewIntent,
            reviewNotes: String? = nil,
            reviewContact: ReviewContact? = nil,
            whatToTest: [WhatToTest] = [],
            reviewAccess: ReviewAccess? = nil
        ) {
            self.groups = groups
            self.betaReviewIntent = betaReviewIntent
            self.reviewNotes = reviewNotes
            self.reviewContact = reviewContact
            self.whatToTest = whatToTest
            self.reviewAccess = reviewAccess
        }
    }

    /// App Store submission and release intent.
    ///
    /// The tool authors store metadata under one rule: **the tool never
    /// composes store copy, it only transports bytes the user confirmed**.
    /// Anything a user will read (`whatsNew`, `description`, `keywords`, …) is
    /// bound into the plan hash here, shown verbatim before the write, read
    /// back after it, and re-checked before submission. Copy that drifted after
    /// sealing is never submitted.
    ///
    /// Structural fields (`releasePolicy`, which build ships, the export
    /// compliance declaration) are writable too but carry their own separate
    /// grants, because getting them wrong changes what ships rather than what
    /// someone reads.
    ///
    /// Human-only prerequisites remain explicit acknowledgements instead of
    /// being guessed from unrelated ASC state.
    public struct AppStoreIntent: Codable, Equatable, Sendable {
        public enum Submission: String, Codable, Sendable { case none, submit }
        public enum Platform: String, Codable, Sendable {
            case iOS = "IOS"
            case macOS = "MAC_OS"
            case tvOS = "TV_OS"
            case visionOS = "VISION_OS"
        }
        public enum ReleasePolicy: String, Codable, Sendable {
            case manual
            case automaticAfterApproval = "automatic_after_approval"

            /// ASC spells the same choice differently. Keep the mapping here so
            /// no adapter re-derives it from a string literal.
            public var ascReleaseType: String {
                switch self {
                case .manual: return "MANUAL"
                case .automaticAfterApproval: return "AFTER_APPROVAL"
                }
            }
        }
        public enum PhasedRelease: String, Codable, Sendable {
            case disabled
            /// An existing phased-release resource must be configured; the
            /// tool never creates or mutates that orthogonal resource.
            case requireConfigured = "require_configured"
        }
        public enum ManualGate: String, Codable, CaseIterable, Sendable {
            case agreementsTaxAndBanking = "agreements_tax_and_banking"
            case contentRights = "content_rights"
            case finalStorefrontPreview = "final_storefront_preview"
            case firstProductionSubmission = "first_production_submission"
            case phasedReleaseConfiguration = "phased_release_configuration"
            case reviewDemoCredentialsConfigured = "review_demo_credentials_configured"
            case remoteBuildProvenanceAccepted = "remote_build_provenance_accepted"
            case exportComplianceResolved = "export_compliance_resolved"
        }
        public struct Readiness: Codable, Equatable, Sendable {
            /// Manual gates required for a production submission; demo login
            /// adds an explicit credential readiness acknowledgement.
            public static func defaultManualGates(reviewDemoAccount: Bool = false) -> [ManualGate] {
                var gates: [ManualGate] = [
                    .agreementsTaxAndBanking, .contentRights,
                    .finalStorefrontPreview, .firstProductionSubmission,
                ]
                if reviewDemoAccount { gates.append(.reviewDemoCredentialsConfigured) }
                return gates.sorted { $0.rawValue < $1.rawValue }
            }
            public let requiredLocales: [String]
            public let screenshotsRequired: Bool
            public let appPreviewsRequired: Bool
            public let reviewDetailRequired: Bool
            public let manualGates: [ManualGate]

            public init(
                requiredLocales: [String] = [],
                screenshotsRequired: Bool = true,
                appPreviewsRequired: Bool = false,
                reviewDetailRequired: Bool = true,
                manualGates: [ManualGate] = Readiness.defaultManualGates()
            ) {
                self.requiredLocales = requiredLocales
                self.screenshotsRequired = screenshotsRequired
                self.appPreviewsRequired = appPreviewsRequired
                self.reviewDetailRequired = reviewDetailRequired
                self.manualGates = manualGates
            }
        }

        /// One locale's user-visible store copy.
        ///
        /// The tool never fills these in. They arrive from files the user
        /// pointed at, exactly like What to Test, so multi-line copy survives
        /// byte for byte and nothing is normalised on the way through.
        /// A locale absent from the plan is out of scope for every grant:
        /// silence here means "do not touch", never "clear it".
        public struct Localization: Codable, Equatable, Sendable {
            public let locale: String
            public let whatsNew: String?
            public let description: String?
            public let keywords: String?
            public let promotionalText: String?
            public let supportURL: String?
            public let marketingURL: String?

            public init(
                locale: String,
                whatsNew: String? = nil,
                description: String? = nil,
                keywords: String? = nil,
                promotionalText: String? = nil,
                supportURL: String? = nil,
                marketingURL: String? = nil
            ) {
                self.locale = locale
                self.whatsNew = whatsNew
                self.description = description
                self.keywords = keywords
                self.promotionalText = promotionalText
                self.supportURL = supportURL
                self.marketingURL = marketingURL
            }
        }

        /// Whether this release authors store metadata itself.
        ///
        /// Default `.disabled`: the plan submits a version somebody else
        /// prepared. Enabling it adds the authoring steps *before* readiness,
        /// each with its own grant.
        ///
        /// This is an explicit intent, not a feature flag: an existing plan's
        /// behaviour is never mutated, and a new capability arrives only for
        /// plans that ask for it.
        public enum MetadataAuthoring: String, Codable, Sendable {
            case disabled
            case enabled
        }

        /// Production App Store review information.
        ///
        /// Deliberately its own type rather than reusing the TestFlight one:
        /// they are separate records in ASC with separate lifecycles, and
        /// conflating them would let a TestFlight edit silently change what a
        /// production reviewer sees. The demo password lives only in the
        /// Keychain locator — never here, never in the journal.
        public struct ReviewDetail: Codable, Equatable, Sendable {
            public let contact: TestFlightIntent.ReviewContact
            public let notes: String
            public let access: TestFlightIntent.ReviewAccess

            public init(
                contact: TestFlightIntent.ReviewContact,
                notes: String,
                access: TestFlightIntent.ReviewAccess
            ) {
                self.contact = contact
                self.notes = notes
                self.access = access
            }
        }

        /// Listing copy: name and subtitle. It belongs to the app rather than to
        /// one release, but it can only be changed through a version's review,
        /// so a release is exactly where it gets stated. A nil name is left as
        /// the live listing has it and is omitted from the sealed bytes.
        public struct ListingLocalization: Codable, Equatable, Sendable {
            public let locale: String
            public let name: String?
            public let subtitle: String?

            public init(locale: String, name: String? = nil, subtitle: String? = nil) {
                self.locale = locale
                self.name = name
                self.subtitle = subtitle
            }
        }

        /// One device class worth of screenshots for one locale.
        ///
        /// `displayType` is stated, never derived. Apple keys the set by device
        /// class and the same pixel size is legal in more than one slot, so
        /// inferring it from the file would quietly publish a correct-looking
        /// image against the wrong device.
        ///
        /// Files carry a digest rather than bytes: the plan stays a document,
        /// but the digest still binds exactly which images were confirmed, so
        /// swapping a file after confirmation invalidates the grant.
        public struct ScreenshotSet: Codable, Equatable, Sendable {
            public struct File: Codable, Equatable, Sendable {
                public let fileName: String
                public let path: String
                public let sha256: String

                public init(fileName: String, path: String, sha256: String) {
                    self.fileName = fileName
                    self.path = path
                    self.sha256 = sha256
                }
            }

            public let locale: String
            public let displayType: String
            /// Order is the display order in the store listing, so it is part
            /// of what the user confirmed, not an implementation detail.
            public let files: [File]

            public init(locale: String, displayType: String, files: [File]) {
                self.locale = locale
                self.displayType = displayType
                self.files = files
            }
        }

        /// What `--copy-forward-from` read from an earlier version's
        /// storefront: the source version and, per locale and display type,
        /// the exact asset IDs and file names in storefront order.
        ///
        /// Sealed so the plan, not only a sidecar file, states which
        /// screenshots and previews this release expects to carry over. It is
        /// an observation sealed at prepare time, not an authoring intent: no
        /// step writes these sets, and when absent the plan encodes without it.
        public struct CopyForward: Codable, Equatable, Sendable {
            public struct AssetSet: Codable, Equatable, Sendable {
                public struct Asset: Codable, Equatable, Sendable {
                    public let id: String
                    public let fileName: String?

                    public init(id: String, fileName: String? = nil) {
                        self.id = id
                        self.fileName = fileName
                    }
                }

                public let locale: String
                public let displayType: String
                /// Apple's listing order, which is the storefront order.
                public let assets: [Asset]

                public init(locale: String, displayType: String, assets: [Asset]) {
                    self.locale = locale
                    self.displayType = displayType
                    self.assets = assets
                }
            }

            public let sourceVersion: String
            public let sourceVersionID: String
            public let screenshotSets: [AssetSet]
            public let previewSets: [AssetSet]

            public init(
                sourceVersion: String, sourceVersionID: String,
                screenshotSets: [AssetSet], previewSets: [AssetSet]
            ) {
                self.sourceVersion = sourceVersion
                self.sourceVersionID = sourceVersionID
                self.screenshotSets = screenshotSets
                self.previewSets = previewSets
            }
        }

        public let submission: Submission
        public let platform: Platform
        public let releasePolicy: ReleasePolicy
        public let phasedRelease: PhasedRelease
        public let readiness: Readiness
        /// Empty, the default, means this release authors no store copy.
        public let localizations: [Localization]
        public let listing: [ListingLocalization]
        /// Empty, the default, means this release replaces no screenshots.
        public let screenshots: [ScreenshotSet]
        public let metadataAuthoring: MetadataAuthoring
        /// Absent means this release does not author production review info.
        public let reviewDetail: ReviewDetail?
        /// Export-compliance declaration for the build this release ships.
        ///
        /// Optional because absent must never be read as `false`: this is a
        /// legal statement about the binary, and the tool has no business
        /// inferring it. Required when `metadataAuthoring` is enabled.
        public let usesNonExemptEncryption: Bool?
        /// Absent unless prepare ran with `--copy-forward-from`.
        public let copyForward: CopyForward?

        public init(
            submission: Submission = .none,
            platform: Platform = .iOS,
            releasePolicy: ReleasePolicy = .manual,
            phasedRelease: PhasedRelease = .disabled,
            readiness: Readiness = .init(),
            localizations: [Localization] = [],
            listing: [ListingLocalization] = [],
            screenshots: [ScreenshotSet] = [],
            metadataAuthoring: MetadataAuthoring = .disabled,
            reviewDetail: ReviewDetail? = nil,
            usesNonExemptEncryption: Bool? = nil,
            copyForward: CopyForward? = nil
        ) {
            self.submission = submission
            self.platform = platform
            self.releasePolicy = releasePolicy
            self.phasedRelease = phasedRelease
            self.localizations = localizations
            self.listing = listing
            self.screenshots = screenshots
            self.metadataAuthoring = metadataAuthoring
            self.reviewDetail = reviewDetail
            self.usesNonExemptEncryption = usesNonExemptEncryption
            self.copyForward = copyForward
            self.readiness = readiness
        }

        private enum CodingKeys: String, CodingKey {
            case submission, platform, releasePolicy, phasedRelease, readiness, localizations
            case listing, screenshots, metadataAuthoring, reviewDetail, usesNonExemptEncryption
            case copyForward
        }

        /// `localizations` decodes as absent-means-empty on purpose.
        ///
        /// Plans are content-hashed and sealed, and a promotion re-reads the
        /// predecessor plan that produced the build. A synthesised initialiser
        /// would make the new key required and break every already-sealed
        /// document — turning an additive field into a retroactive invalidation
        /// of existing evidence. Absent and empty mean the same thing here:
        /// this release authors no store copy.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.submission = try container.decode(Submission.self, forKey: .submission)
            self.platform = try container.decode(Platform.self, forKey: .platform)
            self.releasePolicy = try container.decode(ReleasePolicy.self, forKey: .releasePolicy)
            self.phasedRelease = try container.decode(PhasedRelease.self, forKey: .phasedRelease)
            self.readiness = try container.decode(Readiness.self, forKey: .readiness)
            self.localizations =
                try container.decodeIfPresent([Localization].self, forKey: .localizations) ?? []
            self.listing =
                try container.decodeIfPresent([ListingLocalization].self, forKey: .listing) ?? []
            self.screenshots =
                try container.decodeIfPresent([ScreenshotSet].self, forKey: .screenshots) ?? []
            self.metadataAuthoring =
                try container.decodeIfPresent(MetadataAuthoring.self, forKey: .metadataAuthoring)
                ?? .disabled
            self.reviewDetail =
                try container.decodeIfPresent(ReviewDetail.self, forKey: .reviewDetail)
            self.usesNonExemptEncryption =
                try container.decodeIfPresent(Bool.self, forKey: .usesNonExemptEncryption)
            self.copyForward =
                try container.decodeIfPresent(CopyForward.self, forKey: .copyForward)
        }

        /// Empty sets are not written out, so a plan that authors no copy keeps its
        /// canonical bytes and plan hash.
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(submission, forKey: .submission)
            try container.encode(platform, forKey: .platform)
            try container.encode(releasePolicy, forKey: .releasePolicy)
            try container.encode(phasedRelease, forKey: .phasedRelease)
            try container.encode(readiness, forKey: .readiness)
            if !localizations.isEmpty {
                try container.encode(localizations, forKey: .localizations)
            }
            if !listing.isEmpty {
                try container.encode(listing, forKey: .listing)
            }
            if !screenshots.isEmpty {
                try container.encode(screenshots, forKey: .screenshots)
            }
            if metadataAuthoring != .disabled {
                try container.encode(metadataAuthoring, forKey: .metadataAuthoring)
            }
            try container.encodeIfPresent(reviewDetail, forKey: .reviewDetail)
            try container.encodeIfPresent(
                usesNonExemptEncryption, forKey: .usesNonExemptEncryption
            )
            try container.encodeIfPresent(copyForward, forKey: .copyForward)
        }
    }

    /// Immutable reference to one sealed terminal fact in an *earlier* run.
    ///
    /// A promotion plan does not restate ownership of the archive/export/
    /// upload work: it names the exact predecessor run and the exact sealed
    /// `step_succeeded` evidence that already proved the remote build, and
    /// binds itself to that evidence's canonical digest. Every identity here
    /// is copied out of sealed journal evidence by
    /// `PromotionPredecessorFactory`; it is never typed by hand, never
    /// resolved by marketing version/build, and never inferred from
    /// timestamps or a "latest build" query.
    ///
    /// `artifactSHA256` is the predecessor's journal-bound local IPA digest.
    /// It documents which bytes produced the remote build; ASC exposes no
    /// remote binary digest, so it can never be compared against Apple. The
    /// adoption step records that limitation explicitly in its evidence
    /// instead of implying a verification that does not exist.
    public struct PromotionPredecessor: Codable, Equatable, Sendable {
        public let planHash: String
        public let runID: String
        /// Sealed step whose success evidence proved the remote build.
        public let stepID: String
        /// Canonical SHA-256 of that step's sealed `step_succeeded` evidence.
        public let evidenceSHA256: String
        public let buildUploadID: String
        public let buildID: String
        public let artifactSHA256: String
        /// The predecessor's TestFlight terminal step, when it had one.
        ///
        /// `stepID`/`evidenceSHA256` above prove *an exact remote build
        /// exists*; they say nothing about whether anyone ever tested it. App
        /// Store readiness needs the second fact, and a promotion has no
        /// TestFlight step of its own to produce it — re-distributing a build
        /// that already went out would be redoing sealed work. So it is sealed
        /// here at plan creation, from the predecessor's own journal.
        ///
        /// Optional because a promotion that only redistributes via TestFlight
        /// is legitimate and may have no terminal to point at yet. Absence is
        /// carried explicitly rather than silently: `evidence` emits
        /// `testFlightTerminalAbsent`, and App Store readiness blocks.
        public let testFlightTerminal: TestFlightTerminal?

        /// One sealed TestFlight terminal fact from the predecessor run.
        public struct TestFlightTerminal: Codable, Equatable, Sendable {
            public let stepID: String
            public let buildUploadID: String
            public let buildID: String
            /// Canonical SHA-256 of that step's sealed `step_succeeded` evidence.
            public let evidenceSHA256: String

            public init(
                stepID: String, buildUploadID: String, buildID: String,
                evidenceSHA256: String
            ) {
                self.stepID = stepID
                self.buildUploadID = buildUploadID
                self.buildID = buildID
                self.evidenceSHA256 = evidenceSHA256
            }
        }

        public init(
            planHash: String,
            runID: String,
            stepID: String,
            evidenceSHA256: String,
            buildUploadID: String,
            buildID: String,
            artifactSHA256: String,
            testFlightTerminal: TestFlightTerminal? = nil
        ) {
            self.planHash = planHash
            self.runID = runID
            self.stepID = stepID
            self.evidenceSHA256 = evidenceSHA256
            self.buildUploadID = buildUploadID
            self.buildID = buildID
            self.artifactSHA256 = artifactSHA256
            self.testFlightTerminal = testFlightTerminal
        }

        // Optional on decode and omitted when nil, so plans without a terminal read and hash unchanged.
        private enum CodingKeys: String, CodingKey {
            case planHash, runID, stepID, evidenceSHA256
            case buildUploadID, buildID, artifactSHA256, testFlightTerminal
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.planHash = try container.decode(String.self, forKey: .planHash)
            self.runID = try container.decode(String.self, forKey: .runID)
            self.stepID = try container.decode(String.self, forKey: .stepID)
            self.evidenceSHA256 = try container.decode(String.self, forKey: .evidenceSHA256)
            self.buildUploadID = try container.decode(String.self, forKey: .buildUploadID)
            self.buildID = try container.decode(String.self, forKey: .buildID)
            self.artifactSHA256 = try container.decode(String.self, forKey: .artifactSHA256)
            self.testFlightTerminal = try container.decodeIfPresent(
                TestFlightTerminal.self, forKey: .testFlightTerminal
            )
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(planHash, forKey: .planHash)
            try container.encode(runID, forKey: .runID)
            try container.encode(stepID, forKey: .stepID)
            try container.encode(evidenceSHA256, forKey: .evidenceSHA256)
            try container.encode(buildUploadID, forKey: .buildUploadID)
            try container.encode(buildID, forKey: .buildID)
            try container.encode(artifactSHA256, forKey: .artifactSHA256)
            if let testFlightTerminal {
                try container.encode(testFlightTerminal, forKey: .testFlightTerminal)
            }
        }

        /// Frozen evidence contract for `adopt-predecessor-build`. Every value
        /// is a terminally stable ID, digest, or constant, so re-observing the
        /// sealed step stays byte-identical across reconcile passes.
        public static let evidenceKeys: [String] = [
            "predecessor_plan_hash", "predecessor_run_id", "predecessor_step_id",
            "predecessor_evidence_sha256", ReleaseEvidenceKey.buildUploadID, ReleaseEvidenceKey.remoteBuildID,
            "artifact_sha256", "correlation_strength", "remote_binary_equality",
            "testflight_terminal_step_id", "testflight_terminal_evidence_sha256",
        ]

        /// The only honest correlation an ASC-backed promotion can claim: the
        /// exact Build Upload ID came from sealed predecessor evidence.
        public static let correlationStrength = "sealed_predecessor_build_upload_id"

        /// Apple exposes no remote binary digest, so byte equality between the
        /// journal-bound IPA and the remote build is not provable. Recording
        /// it keeps agents from reading `artifact_sha256` as remote proof.
        public static let remoteBinaryEquality = "not_provable_by_asc"

        /// Sealed in place of a TestFlight terminal the predecessor never had.
        /// App Store readiness treats it as a blocker; TestFlight-only
        /// promotions never consult it.
        public static let testFlightTerminalAbsent = "none_sealed_by_predecessor"

        public var evidence: [String: JSONValue] {
            [
                "predecessor_plan_hash": .string(planHash),
                "predecessor_run_id": .string(runID),
                "predecessor_step_id": .string(stepID),
                "predecessor_evidence_sha256": .string(evidenceSHA256),
                ReleaseEvidenceKey.buildUploadID: .string(buildUploadID),
                ReleaseEvidenceKey.remoteBuildID: .string(buildID),
                "artifact_sha256": .string(artifactSHA256),
                "correlation_strength": .string(Self.correlationStrength),
                "remote_binary_equality": .string(Self.remoteBinaryEquality),
                // Always emitted, absent or not: a key that appears only
                // sometimes turns "nobody tested this" into a hole in the
                // evidence rather than a statement in it.
                "testflight_terminal_step_id":
                    .string(testFlightTerminal?.stepID ?? Self.testFlightTerminalAbsent),
                "testflight_terminal_evidence_sha256":
                    .string(testFlightTerminal?.evidenceSHA256 ?? Self.testFlightTerminalAbsent),
            ]
        }
    }

    public enum StepKind: String, Codable, CaseIterable, Hashable, Sendable {
        case adoptPredecessorBuild = "adopt_predecessor_build"
        case adoptRemoteBuild = "adopt_remote_build"
        case archive
        case export
        case validateArtifact = "validate_artifact"
        case upload
        case waitForBuildProcessing = "wait_for_build_processing"
        case distributeTestFlight = "distribute_testflight"
        case syncBetaReviewMetadata = "sync_beta_review_metadata"
        case submitBetaReview = "submit_beta_review"
        // Store metadata authoring. These run before readiness, because
        // readiness observes exactly what they write; ordering them after it
        // would let a plan check a version record it is about to change.
        case createAppStoreVersion = "create_app_store_version"
        case bindAppStoreBuild = "bind_app_store_build"
        case setAppStoreReleaseSchedule = "set_app_store_release_schedule"
        case syncAppStoreLocalizations = "sync_app_store_localizations"
        case syncAppStoreListing = "sync_app_store_listing"
        case syncAppStoreScreenshots = "sync_app_store_screenshots"
        case syncAppStoreReviewDetail = "sync_app_store_review_detail"
        case setExportCompliance = "set_export_compliance"
        case configurePhasedRelease = "configure_phased_release"
        case checkAppStoreReadiness = "check_app_store_readiness"
        case cancelBlockingReviewSubmission = "cancel_blocking_review_submission"
        case createAppStoreReviewSubmission = "create_app_store_review_submission"
        case addAppStoreReviewSubmissionItem = "add_app_store_review_submission_item"
        case submitAppStoreReview = "submit_app_store_review"
        case monitorAppStoreReview = "monitor_app_store_review"
        case requestAppStoreRelease = "request_app_store_release"
        case monitorAppStoreRelease = "monitor_app_store_release"
    }

    public struct ReleaseStep: Codable, Equatable, Sendable {
        public let id: String
        public let kind: StepKind
        /// Consumed: gates the pre-write artifact re-hash in the engine.
        public let irreversible: Bool
        /// Enforced: the journal refuses to seal a success missing any of these.
        public let requiredEvidence: [String]
        /// **Advisory only — nothing evaluates these.** They are the readable
        /// record of what each step assumes and achieves, named so that no one
        /// mistakes them for a gate. The real gates are `requiredEvidence`, the
        /// authorization artifact, and each adapter's own preflight. Do not add
        /// a safety rule here and assume it runs.
        public let advisoryPreconditions: [String]
        public let advisoryPostcondition: String

        public init(
            id: String,
            kind: StepKind,
            irreversible: Bool,
            advisoryPreconditions: [String],
            advisoryPostcondition: String,
            requiredEvidence: [String]
        ) {
            self.id = id
            self.kind = kind
            self.irreversible = irreversible
            self.advisoryPreconditions = advisoryPreconditions
            self.advisoryPostcondition = advisoryPostcondition
            self.requiredEvidence = requiredEvidence
        }
    }

    init(
        schemaVersion: String,
        planHash: String,
        createdAt: String,
        app: AppIdentity,
        release: ReleaseIdentity,
        build: BuildConfiguration,
        archive: ArchiveConfiguration,
        export: ExportConfiguration,
        source: SourceFingerprint,
        artifact: ArtifactExpectation,
        testFlight: TestFlightIntent,
        appStore: AppStoreIntent,
        predecessor: PromotionPredecessor?,
        crashSymbols: CrashSymbolsRequirement? = nil,
        remoteBuild: RemoteBuildReference? = nil,
        steps: [ReleaseStep],
    ) {
        self.schemaVersion = schemaVersion
        self.planHash = planHash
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
        self.predecessor = predecessor
        self.crashSymbols = crashSymbols
        self.remoteBuild = remoteBuild
        self.steps = steps
    }

    /// Index of the first step that may only appear after `validate-artifact`
    /// has bound the immutable artifact fingerprint, or `nil` when the plan
    /// contains no local build path at all (a promotion plan). It replaces the
    /// former hard-coded position so the rule follows the taxonomy instead of
    /// assuming every plan starts with archive/export/validate.
    public var artifactFingerprintBoundStepIndex: Int? {
        steps.firstIndex { $0.kind == .validateArtifact }.map { $0 + 1 }
    }

    /// True when this plan only promotes an already-uploaded remote build.
    public var isPromotion: Bool { predecessor != nil || remoteBuild != nil }
}

/// User-authored input to `plan create`. It intentionally has no `planHash`,
/// steps, or replay knobs: those are generated from the locked contract so a
/// caller cannot weaken postconditions or retry semantics.

/// The review demo login a run reads at its write boundary. Only the password
/// is secret; the name is plan-bound and the value shape is fixed.
public struct ReviewLoginRequirement: Equatable, Sendable {
    public let service: String
    public let account: String
    public let demoAccountName: String?

    public init(service: String, account: String, demoAccountName: String?) {
        self.service = service; self.account = account; self.demoAccountName = demoAccountName
    }
}

extension ReleasePlan {
    /// Every distinct review demo login a step of this plan will read.
    public var reviewLoginRequirements: [ReviewLoginRequirement] {
        let kinds = Set(steps.map(\.kind))
        let accesses = [
            kinds.contains(.syncBetaReviewMetadata) ? testFlight.reviewAccess : nil,
            kinds.contains(.syncAppStoreReviewDetail) ? appStore.reviewDetail?.access : nil,
        ].compactMap { $0 }.filter(\.demoAccountRequired)
        var result: [ReviewLoginRequirement] = []
        for access in accesses {
            let requirement = ReviewLoginRequirement(
                service: access.runtimeLogin?.identifier ?? "", account: "pellar", demoAccountName: access.demoAccountName)
            if !result.contains(requirement) { result.append(requirement) }
        }
        return result
    }
}
