import PellarCore
import CryptoKit
import Foundation

/// Every option combination is checked here, once, so an unchecked
/// combination cannot reach the draft.
struct PlanScaffoldInputs {
    let app: String
    let scheme: String
    let configuration: String
    let projectDirectory: String
    let outputDirectory: String
    let productName: String
    let teamID: String
    let exportOptionsBytes: Data
    let marketingVersion: String
    let bundleIdentifier: String
    let submitsBetaReview: Bool
    let whatToTest: [ReleasePlan.TestFlightIntent.WhatToTest]
    let group: [String]
    let identitySource: XcodeIdentity.Source
    let localizations: [ReleasePlan.AppStoreIntent.Localization]
    let authoring: (
        authoring: ReleasePlan.AppStoreIntent.MetadataAuthoring,
        submission: ReleasePlan.AppStoreIntent.Submission,
        exportCompliance: Bool?
    )

    /// The three authoring flags are only meaningful as a set: authoring without
    /// a submission or a declaration composes steps nothing will use.
    static func parseAuthoring(
        _ metadataAuthoring: String,
        submission: String,
        exportCompliance: String?
    ) throws -> (
        authoring: ReleasePlan.AppStoreIntent.MetadataAuthoring,
        submission: ReleasePlan.AppStoreIntent.Submission,
        exportCompliance: Bool?
    ) {
        guard let authoring = ReleasePlan.AppStoreIntent.MetadataAuthoring(
            rawValue: metadataAuthoring
        ) else {
            throw OpsError(
                code: .usageError,
                message: "--metadata-authoring must be disabled or enabled."
            )
        }
        guard let submissionIntent = ReleasePlan.AppStoreIntent.Submission(rawValue: submission)
        else {
            throw OpsError(
                code: .usageError,
                message: "--app-store-submission must be none or submit."
            )
        }
        var declaration: Bool?
        if let exportCompliance {
            guard let parsed = Bool(exportCompliance) else {
                throw OpsError(
                    code: .usageError,
                    message: "--export-compliance must be true or false."
                )
            }
            declaration = parsed
        }
        guard authoring == .enabled else {
            if declaration != nil {
                throw OpsError(
                    code: .usageError,
                    message: "--export-compliance is only accepted with --metadata-authoring enabled."
                )
            }
            return (authoring, submissionIntent, nil)
        }
        guard submissionIntent == .submit else {
            throw OpsError(
                code: .usageError,
                message: "--metadata-authoring enabled requires --app-store-submission submit."
            )
        }
        guard declaration != nil else {
            throw OpsError(
                code: .usageError,
                message: "--metadata-authoring enabled requires --export-compliance; the declaration is never inferred."
            )
        }
        return (authoring, submissionIntent, declaration)
    }

    /// `PrivateReleaseOutputPolicy` compares path prefixes, so the path must
    /// already be normalized.
    static func validateOutputDirectory(_ outputDirectory: String) throws {
        guard outputDirectory.hasPrefix("/"),
              URL(fileURLWithPath: outputDirectory).standardized.path == outputDirectory
        else {
            throw OpsError(
                code: .usageError,
                message: "--output-directory must be an absolute, normalized path."
            )
        }
    }

    private static func readLocaleCopy(_ entry: PlanScaffoldSupport.LocaleFile, subject: String) throws -> String {
        let data: Data
        do {
            data = try SecureLocalFile.readBoundedRegularFile(
                at: entry.path, maximumBytes: 64 * 1_024, subject: subject
            )
        } catch let error as SecureLocalFile.Error {
            throw OpsError(code: .configurationError, message: error.message)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw OpsError(code: .configurationError, message: "\(subject) is not UTF-8: \(entry.path)")
        }
        return text.trimmingCharacters(in: .newlines)
    }

    static let draftName = "release-draft.json"
    static let exportOptionsName = "ExportOptions.plist"
    var draftPath: String { "\(outputDirectory)/\(Self.draftName)" }
    var exportOptionsPath: String { "\(outputDirectory)/\(Self.exportOptionsName)" }
    var archivePath: String { "\(outputDirectory)/\(productName).xcarchive" }
    var artifactPath: String { "\(outputDirectory)/export/\(productName).ipa" }

    /// `probeXcodeIdentity` runs only after every check that cannot need it, so
    /// a usage error never costs a package-graph resolve.
    init(
        app: String,
        scheme: String,
        configuration: String,
        projectDirectory: String,
        outputDirectory: String,
        productName: String?,
        teamID: String?,
        marketingVersion: String?,
        bundleIdentifier: String?,
        betaReview: String,
        whatToTest: [String],
        group: [String],
        metadataAuthoring: String = "disabled",
        appStoreSubmission: String = "none",
        exportCompliance: String? = nil,
        whatsNew: [String] = [],
        probeXcodeIdentity: () async throws -> XcodeIdentity
    ) async throws {
        let parsedAuthoring = try Self.parseAuthoring(
            metadataAuthoring,
            submission: appStoreSubmission,
            exportCompliance: exportCompliance
        )
        self.authoring = parsedAuthoring
        guard ["none", "submit"].contains(betaReview) else {
            throw OpsError(code: .usageError, message: "--beta-review must be none or submit.")
        }
        let submits = betaReview == "submit"
        if submits && whatToTest.isEmpty {
            throw OpsError(
                code: .usageError,
                message: "--beta-review submit requires at least one --what-to-test locale=path."
            )
        }
        // Without Beta Review submission no step writes this copy, yet the plan
        // would seal it and the release would "succeed" with testers seeing nothing.
        if !submits && !whatToTest.isEmpty {
            throw OpsError(
                code: .usageError,
                message: """
                    --what-to-test is only written when --beta-review submit; without it the \
                    copy would never reach App Store Connect.
                    """
            )
        }
        try Self.validateOutputDirectory(outputDirectory)
        let resolvedWhatToTest: [ReleasePlan.TestFlightIntent.WhatToTest] =
            try PlanScaffoldSupport.parseWhatToTest(whatToTest).map { entry in
            .init(locale: entry.locale, text: try Self.readLocaleCopy(entry, subject: "What to Test file"))
        }

        guard whatsNew.isEmpty || parsedAuthoring.authoring == .enabled else {
            throw OpsError(
                code: .usageError,
                message: "--whats-new is only written when --metadata-authoring enabled; without it the copy would never reach App Store Connect."
            )
        }
        let resolvedLocalizations: [ReleasePlan.AppStoreIntent.Localization] =
            try PlanScaffoldSupport.parseWhatToTest(whatsNew).map { entry in
            let trimmed = try Self.readLocaleCopy(entry, subject: "release notes file")
            guard trimmed.count <= 4_000 else {
                throw OpsError(
                    code: .configurationError,
                    message: "release notes for \(entry.locale) exceed Apple's 4,000-character limit (\(trimmed.count))."
                )
            }
            return .init(locale: entry.locale, whatsNew: trimmed)
        }
        self.localizations = resolvedLocalizations

        // Last: the only step that can reach the network.
        let identity: XcodeIdentity
        if let productName, let teamID, let marketingVersion, let bundleIdentifier {
            identitySource = .stated
            identity = XcodeIdentity(
                productName: productName,
                teamID: teamID,
                marketingVersion: marketingVersion,
                bundleIdentifier: bundleIdentifier
            )
        } else {
            let probed = try await probeXcodeIdentity()
            identitySource = [productName, teamID, marketingVersion, bundleIdentifier]
                .allSatisfy { $0 == nil } ? .probed : .mixed
            identity = XcodeIdentity(
                productName: productName ?? probed.productName,
                teamID: teamID ?? probed.teamID,
                marketingVersion: marketingVersion ?? probed.marketingVersion,
                bundleIdentifier: bundleIdentifier ?? probed.bundleIdentifier
            )
        }

        // After resolution so probed names are checked too: a `/` would nest
        // the archive path, pass plan validation and fail at export.
        guard !identity.productName.contains("/"), !identity.productName.isEmpty else {
            throw OpsError(
                code: .usageError,
                message: "--product-name must be a single path component."
            )
        }

        self.app = app
        self.scheme = scheme
        self.configuration = configuration
        self.projectDirectory = projectDirectory
        self.outputDirectory = outputDirectory
        self.productName = identity.productName
        self.teamID = identity.teamID
        exportOptionsBytes = try PropertyListSerialization.data(fromPropertyList:
            PlanScaffoldSupport.exportOptions(teamID: identity.teamID), format: .xml, options: 0)
        self.marketingVersion = identity.marketingVersion
        self.bundleIdentifier = identity.bundleIdentifier
        self.submitsBetaReview = submits
        self.group = group
        self.whatToTest = resolvedWhatToTest
    }

    /// Built from the schema's own types, so a shape the model forbids fails
    /// to compile rather than at `plan create`.
    func draft(
        repository: RepositoryIdentity,
        sourceCommit: String,
        build: String,
        groups: [PlanScaffoldSupport.ResolvedGroup],
        review: AppStoreScaffoldFacts.ReviewAccess?,
        copyForward: [ReleasePlan.AppStoreIntent.Localization] = [],
        copiedSets: ReleasePlan.AppStoreIntent.CopyForward? = nil
    ) throws -> ReleasePlanDraft {
        // Copied locales keep every source field; a stated --whats-new wins.
        let stated = Dictionary(self.localizations.map { ($0.locale, $0) }, uniquingKeysWith: { first, _ in first })
        let localizations = copyForward.map { copied in
            ReleasePlan.AppStoreIntent.Localization(locale: copied.locale,
                whatsNew: stated[copied.locale]?.whatsNew ?? copied.whatsNew, description: copied.description,
                keywords: copied.keywords, promotionalText: copied.promotionalText,
                supportURL: copied.supportURL, marketingURL: copied.marketingURL)
        } + self.localizations.filter { entry in !copyForward.contains { $0.locale == entry.locale } }
        let testFlight = ReleasePlan.TestFlightIntent(
            groups: try groups.map { entry in
                guard let audience = ReleasePlan.TestFlightIntent.BetaGroup.Audience(
                    rawValue: entry.audience
                ),
                    let distribution = ReleasePlan.TestFlightIntent.BetaGroup.Distribution(
                        rawValue: entry.distribution
                    )
                else {
                    throw OpsError(
                        code: .internalError,
                        message: "Resolved group \(entry.id) has an unrepresentable shape."
                    )
                }
                return .init(id: entry.id, audience: audience, distribution: distribution)
            },
            betaReviewIntent: submitsBetaReview ? .submit : .none,
            reviewNotes: review?.notes,
            reviewContact: review.map {
                .init(
                    firstName: $0.contactFirstName,
                    lastName: $0.contactLastName,
                    email: $0.contactEmail,
                    phone: $0.contactPhone
                )
            },
            whatToTest: whatToTest,
            reviewAccess: review.map {
                .init(
                    demoAccountRequired: $0.demoAccountRequired,
                    demoAccountName: $0.demoAccountName,
                    runtimeLogin: $0.demoAccountRequired
                        ? ReleasePlan.TestFlightIntent.ReviewAccess.keychainLocator(for: bundleIdentifier)
                        : nil
                )
            }
        )
        return ReleasePlanDraft(
            createdAt: ISO8601DateFormatter().string(from: Date()),
            app: .init(id: app, bundleIdentifier: bundleIdentifier),
            release: .init(marketingVersion: marketingVersion, build: build),
            build: .init(scheme: scheme, configuration: configuration),
            archive: .init(path: archivePath),
            export: .init(optionsPath: exportOptionsPath, generatedOptionsSHA256:
                SHA256.hash(data: exportOptionsBytes).map { String(format: "%02x", $0) }.joined()),
            source: .init(repository: repository, commit: sourceCommit, dirty: false),
            artifact: .init(
                path: artifactPath,
                sourceCommit: sourceCommit,
                bundleIdentifier: bundleIdentifier,
                marketingVersion: marketingVersion,
                build: build
            ),
            testFlight: testFlight,
            appStore: .init(
                submission: authoring.submission,
                platform: .iOS,
                releasePolicy: .manual,
                phasedRelease: .disabled,
                readiness: .init(
                    requiredLocales: localizations.map(\.locale).sorted(),
                    manualGates: ReleasePlan.AppStoreIntent.Readiness.defaultManualGates(
                        reviewDemoAccount: authoring.authoring == .enabled
                            && review?.demoAccountRequired == true
                    )
                ),
                localizations: localizations,
                metadataAuthoring: authoring.authoring,
                // Seeded from the Beta App Review contact, a separate ASC record:
                // a starting point the operator reviews, not a claim they match.
                reviewDetail: authoring.authoring == .enabled
                    ? review.map {
                        .init(
                            contact: .init(
                                firstName: $0.contactFirstName,
                                lastName: $0.contactLastName,
                                email: $0.contactEmail,
                                phone: $0.contactPhone
                            ),
                            notes: $0.notes,
                            access: .init(
                                demoAccountRequired: $0.demoAccountRequired,
                                demoAccountName: $0.demoAccountName,
                                runtimeLogin: $0.demoAccountRequired
                                    ? ReleasePlan.TestFlightIntent.ReviewAccess
                                        .keychainLocator(for: bundleIdentifier)
                                    : nil
                            )
                        )
                    }
                    : nil,
                usesNonExemptEncryption: authoring.exportCompliance,
                copyForward: copiedSets
            )
        )
    }
}
