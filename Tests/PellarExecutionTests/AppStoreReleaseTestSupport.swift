import PellarASC
import PellarCore
@testable import PellarExecution
import Foundation
import Testing

final class AppStoreFlowClock: ReleaseExecutionClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) {
        lock.withLock { value.addTimeInterval(seconds) }
    }
    func sleep(seconds: Int) async throws { advance(TimeInterval(seconds)) }
}

enum AppStoreFixtures {
    static func settingsHash() throws -> String {
        try settingsSnapshot().canonicalHash()
    }
    static func settingsSnapshot() throws -> AppStoreSettingsSnapshot {
        let answers = Dictionary(uniqueKeysWithValues:
            AgeRatingAssessment.booleanFields.map { ($0, JSONValue.bool(false)) }
            + AgeRatingAssessment.frequencyFields.map { ($0, JSONValue.string("NONE")) })
        let declaration = try JSONDecoder().decode(ASCAgeRatingDeclarationResource.self, from: CanonicalJSON.data(for:
            JSONValue.object(["id": .string("age-appinfo-1"), "attributes": .object(answers)])))
        return try AppStoreSettingsSnapshot(appInfoID: "appinfo-1", localizations: [resource(
            ASCAppInfoLocalizationResource.self,
            #"{"data":{"id":"appinfo-loc-1","attributes":{"locale":"zh-Hans","name":"Sample!","subtitle":"Train smarter!"}}}"#)],
            declaration: declaration, ratings: [resource(ASCTerritoryAgeRatingResource.self,
            #"{"data":{"id":"rating-1","attributes":{"appStoreAgeRating":"NINE_PLUS"},"relationships":{"territory":{"data":{"id":"CHN"}}}}}"#)])
    }
    struct Binding: Codable {
        struct Localization: Codable { let id: String; let locale: String; let description: String?; let keywords: String?; let supportURL: String?; let whatsNew: String? }
        struct ReviewDetail: Codable { let id: String; let contactFirstName: String?; let contactLastName: String?; let contactEmail: String?; let contactPhone: String?; let notes: String?; let demoAccountRequired: Bool? }
        struct Asset: Codable { let id: String; let deliveryState: String?; let sourceFileChecksum: String? }
        let localizations: [Localization]
        let screenshotAssets: [Asset]
        let previewAssets: [Asset]
        let reviewDetail: ReviewDetail?
    }
    static let now = Date(timeIntervalSince1970: 1_786_147_200)

    static func plan(
        phased: ReleasePlan.AppStoreIntent.PhasedRelease = .disabled,
        externalBeta: Bool = false,
        releasePolicy: ReleasePlan.AppStoreIntent.ReleasePolicy = .manual
    ) throws -> ReleasePlan {
        let commit = "0123456789abcdef0123456789abcdef01234567"
        return try ReleasePlanFactory.create(from: .init(
            createdAt: "2026-08-08T00:00:00Z",
            app: .init(id: "app-1", bundleIdentifier: "com.example.PellarSample"),
            release: .init(marketingVersion: "1.8.0", build: "12"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: "/tmp/PellarSample.xcarchive"),
            export: .init(optionsPath: "/tmp/InputExportOptions.plist"),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "owner/app"), commit: commit, dirty: false),
            artifact: .init(path: "/tmp/PellarSample.ipa", sourceCommit: commit, bundleIdentifier: "com.example.PellarSample", marketingVersion: "1.8.0", build: "12"),
            testFlight: .init(
                groups: externalBeta
                    ? [
                        .init(id: "external-1", audience: .external, distribution: .manual),
                        .init(id: "internal-1", audience: .internal, distribution: .automatic),
                    ]
                    : [.init(id: "internal-1", audience: .internal, distribution: .automatic)],
                betaReviewIntent: externalBeta ? .submit : .none,
                reviewNotes: externalBeta ? "Review this build." : nil,
                reviewContact: externalBeta
                    ? .init(firstName: "PellarSample", lastName: "Team", email: "release@example.com", phone: "+1-555-0100")
                    : nil,
                whatToTest: externalBeta ? [.init(locale: "en-US", text: "Exercise the release flow.")] : [],
                reviewAccess: externalBeta ? .init(demoAccountRequired: false) : nil
            ),
            appStore: .init(
                submission: .submit, platform: .iOS, releasePolicy: releasePolicy,
                phasedRelease: phased,
                readiness: .init(requiredLocales: ["en-US"], manualGates: phased == .disabled ? [
                    .agreementsTaxAndBanking, .contentRights, .finalStorefrontPreview,
                    .firstProductionSubmission,
                ] : [
                    .agreementsTaxAndBanking, .contentRights, .finalStorefrontPreview,
                    .firstProductionSubmission, .phasedReleaseConfiguration,
                ])
            )
        ))
    }

    static func resource<T: Decodable & Sendable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(ASCSingleDocument<T>.self, from: Data(json.utf8)).data
    }

    /// `bound: nil` is a version record with no build attached yet, the only
    /// state in which binding a build is a write.
    static func version(
        state: String = "PREPARE_FOR_SUBMISSION", legacy: String? = nil,
        bound: String? = "build-1", id: String = "version-1",
        releaseType: String = "MANUAL", appClipID: String? = nil
    ) throws -> ASCAppStoreVersionResource {
        let legacyJSON = legacy.map { ",\"appStoreState\":\"\($0)\"" } ?? ""
        let buildJSON = bound.map { #"{"data":{"type":"builds","id":"\#($0)"}}"# } ?? #"{"data":null}"#
        let clipJSON = appClipID.map { #", "appClipDefaultExperience":{"data":{"type":"appClipDefaultExperiences","id":"\#($0)"}}"# } ?? ""
        return try resource(ASCAppStoreVersionResource.self, #"{"data":{"type":"appStoreVersions","id":"\#(id)","attributes":{"platform":"IOS","versionString":"1.8.0","appVersionState":"\#(state)"\#(legacyJSON),"releaseType":"\#(releaseType)"},"relationships":{"build":\#(buildJSON)\#(clipJSON)}}}"#)
    }

    /// A submit plan with metadata authoring enabled, for the steps that only
    /// exist under it.
    static func authoringPlan(
        demoAccount: String? = nil,
        phased: ReleasePlan.AppStoreIntent.PhasedRelease = .disabled,
        localizations: [ReleasePlan.AppStoreIntent.Localization] = []
    ) throws -> ReleasePlan {
        let base = try plan(phased: phased)
        let access = ReleasePlan.TestFlightIntent.ReviewAccess(
            demoAccountRequired: demoAccount != nil,
            demoAccountName: demoAccount,
            runtimeLogin: demoAccount == nil
                ? nil
                : .init(scheme: .keychain, identifier: "com.example.appstore-review")
        )
        return try ReleasePlanFactory.create(from: .init(
            createdAt: "2026-08-08T00:00:00Z",
            app: base.app, release: base.release, build: base.build,
            archive: base.archive, export: base.export, source: base.source,
            artifact: base.artifact, testFlight: base.testFlight,
            appStore: .init(
                submission: base.appStore.submission,
                platform: base.appStore.platform,
                releasePolicy: base.appStore.releasePolicy,
                phasedRelease: base.appStore.phasedRelease,
                readiness: demoAccount == nil
                    ? base.appStore.readiness
                    : .init(
                        requiredLocales: base.appStore.readiness.requiredLocales,
                        manualGates: (base.appStore.readiness.manualGates + [.reviewDemoCredentialsConfigured])
                            .sorted { $0.rawValue < $1.rawValue }
                    ),
                localizations: localizations,
                metadataAuthoring: .enabled,
                reviewDetail: .init(
                    contact: .init(
                        firstName: "PellarSample", lastName: "Team",
                        email: "release@example.com", phone: "+1-555-0100"
                    ),
                    notes: "Sign in with the demo account.",
                    access: access
                ),
                usesNonExemptEncryption: false
            )
        ))
    }

    static func upload() throws -> ASCBuildUploadResource { try resource(ASCBuildUploadResource.self, #"{"data":{"type":"buildUploads","id":"upload-1","attributes":{"cfBundleShortVersionString":"1.8.0","cfBundleVersion":"12","platform":"IOS"},"relationships":{"build":{"data":{"type":"builds","id":"build-1"}}}}}"#) }
    static func build(usesNonExemptEncryption: Bool = false) throws -> ASCBuildResource {
        try resource(ASCBuildResource.self, #"{"data":{"type":"builds","id":"build-1","attributes":{"version":"12","processingState":"VALID","expired":false,"buildAudienceType":"APP_STORE_ELIGIBLE","usesNonExemptEncryption":\#(usesNonExemptEncryption)}}}"#)
    }
    static func localization() throws -> ASCAppStoreVersionLocalizationResource { try resource(ASCAppStoreVersionLocalizationResource.self, #"{"data":{"type":"appStoreVersionLocalizations","id":"loc-1","attributes":{"locale":"en-US","description":"Train smarter.","keywords":"training","promotionalText":"Train with Sample.","supportUrl":"https://example.com/support","marketingUrl":"https://example.com","whatsNew":"Stability improvements."}}}"#) }
    static func changedLocalization() throws -> ASCAppStoreVersionLocalizationResource { try resource(ASCAppStoreVersionLocalizationResource.self, #"{"data":{"type":"appStoreVersionLocalizations","id":"loc-1","attributes":{"locale":"en-US","description":"Changed after authorization.","keywords":"training","supportUrl":"https://example.com/support","whatsNew":"Stability improvements."}}}"#) }
    static func localizationMissingWhatsNew() throws -> ASCAppStoreVersionLocalizationResource { try resource(ASCAppStoreVersionLocalizationResource.self, #"{"data":{"type":"appStoreVersionLocalizations","id":"loc-1","attributes":{"locale":"en-US","description":"Train smarter.","keywords":"training","supportUrl":"https://example.com/support"}}}"#) }
    static func storefrontHash() throws -> String {
        try CanonicalJSON.sha256(of: Binding(
            localizations: [.init(id: "loc-1", locale: "en-US", description: "Train smarter.", keywords: "training", supportURL: "https://example.com/support", whatsNew: "Stability improvements.")],
            screenshotAssets: [.init(id: "shot-1", deliveryState: "COMPLETE", sourceFileChecksum: "sha-shot-1")],
            previewAssets: [],
            reviewDetail: .init(id: "detail-1", contactFirstName: "PellarSample", contactLastName: "Team", contactEmail: "release@example.com", contactPhone: "+1-555-0100", notes: "Review", demoAccountRequired: false)
        ))
    }
    // Identifiers the store-authoring prerequisite fixtures seal. Kept beside
    // `terminalEvidence` so the two never drift apart.
    static let versionID = "version-1"
    static let buildUploadID = "upload-1"
    static let buildID = "build-1"

    static let terminalEvidence: [String: JSONValue] = [
        "build_upload_id": .string("upload-1"),
        "remote_build_id": .string("build-1"),
        "group_ids": .array([.string("internal-1")]),
        "group_visibility": .string("visible"),
        "distribution_modes": .object(["internal-1": .string("automatic")]),
    ]
    static func terminalReference() throws -> TestFlightTerminalEvidence {
        .init(
            sourceStepID: "distribute-internal-testflight",
            buildUploadID: "upload-1", buildID: "build-1",
            sealedEvidenceHash: try CanonicalJSON.sha256(of: terminalEvidence)
        )
    }
    static func reviewDetail(
        demoRequired: Bool = false, demoAccountName: String = "never-decode",
        notes: String = "Review"
    ) throws -> ASCAppStoreReviewDetailResource {
        try resource(ASCAppStoreReviewDetailResource.self, #"{"data":{"type":"appStoreReviewDetails","id":"detail-1","attributes":{"contactFirstName":"PellarSample","contactLastName":"Team","contactEmail":"release@example.com","contactPhone":"+1-555-0100","demoAccountRequired":\#(demoRequired),"demoAccountName":"\#(demoAccountName)","demoAccountPassword":"never-decode","notes":"\#(notes)"}}}"#)
    }
    static func set() throws -> ASCAppStoreAssetSetResource { try resource(ASCAppStoreAssetSetResource.self, #"{"data":{"type":"appScreenshotSets","id":"set-1"}}"#) }
    static func screenshotSet(id: String, displayType: String) throws -> ASCAppStoreAssetSetResource {
        try resource(ASCAppStoreAssetSetResource.self, #"{"data":{"type":"appScreenshotSets","id":"\#(id)","attributes":{"screenshotDisplayType":"\#(displayType)"}}}"#)
    }
    /// A reservation carries the PUT descriptors and no delivery state yet;
    /// a committed asset carries the state and checksum but no operations.
    static func screenshotReservation(
        id: String, fileName: String, fileSize: Int64, parts: Int = 1
    ) throws -> ASCAppStoreAssetResource {
        let per = fileSize / Int64(parts)
        // Apple omits `partNumber` on single-part asset reservations, so the
        // fixture omits it too.
        let ops = (0..<parts).map { index -> String in
            let offset = Int64(index) * per
            let length = index == parts - 1 ? fileSize - offset : per
            let partNumber = parts > 1 ? #""partNumber":\#(index + 1),"# : ""
            return #"{"method":"PUT","url":"https://upload.example.invalid/\#(id)/\#(index)","offset":\#(offset),"length":\#(length),\#(partNumber)"requestHeaders":[{"name":"X-Apple-Part","value":"\#(index)"}]}"#
        }.joined(separator: ",")
        return try resource(ASCAppStoreAssetResource.self, #"{"data":{"type":"appScreenshots","id":"\#(id)","attributes":{"fileName":"\#(fileName)","fileSize":\#(fileSize),"uploadOperations":[\#(ops)]}}}"#)
    }
    static func committedScreenshot(
        id: String, fileName: String, checksum: String, state: String = "COMPLETE"
    ) throws -> ASCAppStoreAssetResource {
        try resource(ASCAppStoreAssetResource.self, #"{"data":{"type":"appScreenshots","id":"\#(id)","attributes":{"fileName":"\#(fileName)","assetDeliveryState":{"state":"\#(state)"},"sourceFileChecksum":"\#(checksum)"}}}"#)
    }
    static func asset(state: String = "COMPLETE") throws -> ASCAppStoreAssetResource { try resource(ASCAppStoreAssetResource.self, #"{"data":{"type":"appScreenshots","id":"shot-1","attributes":{"assetDeliveryState":{"state":"\#(state)"},"sourceFileChecksum":"sha-shot-1"}}}"#) }
    static func submission(id: String = "review-1", state: String = "COMPLETE", submittedDate: String? = "2026-08-08T00:00:00Z") throws -> ASCReviewSubmissionResource {
        let submitted = submittedDate.map { ",\"submittedDate\":\"\($0)\"" } ?? ""
        return try resource(ASCReviewSubmissionResource.self, #"{"data":{"type":"reviewSubmissions","id":"\#(id)","attributes":{"platform":"IOS","state":"\#(state)"\#(submitted)}}}"#)
    }
    /// `linked: false` is what App Store Connect actually returns when the
    /// `appStoreVersion` include is missing: the relationship is present but
    /// carries links only, no linkage `data`.
    static func item(
        state: String = "APPROVED", linked: Bool = true
    ) throws -> ASCReviewSubmissionItemResource {
        let version = linked
            ? #"{"data":{"type":"appStoreVersions","id":"version-1"}}"#
            : #"{"links":{"self":"https://example.invalid/self"}}"#
        return try resource(ASCReviewSubmissionItemResource.self, #"{"data":{"type":"reviewSubmissionItems","id":"item-1","attributes":{"state":"\#(state)"},"relationships":{"appStoreVersion":\#(version),"reviewSubmission":{"data":{"type":"reviewSubmissions","id":"review-1"}}}}}"#)
    }
}

actor FakeAppStoreClient: AppStoreASCClienting {
    var ageAnswers: [String: JSONValue] = Dictionary(uniqueKeysWithValues:
        AgeRatingAssessment.booleanFields.map { ($0, JSONValue.bool(false)) }
        + AgeRatingAssessment.frequencyFields.map { ($0, JSONValue.string("NONE")) })
    var settingsReadError: OpsError?
    var listingName = "Sample!"
    var territoryRating = "NINE_PLUS"
    func setAgeAnswer(_ field: String, _ value: JSONValue?) { ageAnswers[field] = value }
    func setSettingsReadError(_ error: OpsError) { settingsReadError = error }
    func setListingName(_ value: String) { listingName = value }
    func setTerritoryRating(_ value: String) { territoryRating = value }
    func getAgeRatingDeclaration(appInfoID: String) async throws -> ASCAgeRatingDeclarationResource {
        if let settingsReadError { throw settingsReadError }
        let data = try CanonicalJSON.data(for: JSONValue.object([
            "id": .string("age-" + appInfoID), "attributes": .object(ageAnswers),
        ]))
        return try JSONDecoder().decode(ASCAgeRatingDeclarationResource.self, from: data)
    }
    func listTerritoryAgeRatings(appInfoID: String) async throws -> [ASCTerritoryAgeRatingResource] {
        [try AppStoreFixtures.resource(ASCTerritoryAgeRatingResource.self,
            #"{"data":{"id":"rating-1","attributes":{"appStoreAgeRating":"\#(territoryRating)"},"relationships":{"territory":{"data":{"id":"CHN"}}}}}"#)]
    }
    var version: ASCAppStoreVersionResource
    let upload: ASCBuildUploadResource
    var build: ASCBuildResource
    var localization: ASCAppStoreVersionLocalizationResource
    var reviewDetail: ASCAppStoreReviewDetailResource
    let assetSet: ASCAppStoreAssetSetResource
    var asset: ASCAppStoreAssetResource
    var submissions: [ASCReviewSubmissionResource]
    var items: [ASCReviewSubmissionItemResource]
    var itemsBySubmission: [String: [ASCReviewSubmissionItemResource]]?
    func setItemsBySubmission(_ value: [String: [ASCReviewSubmissionItemResource]]) { itemsBySubmission = value }
    var releaseThrows = false
    var createThrows = false
    var itemThrows = false
    var submitThrows = false
    var submitError: OpsError?
    func setSubmitError(_ value: OpsError?) { submitError = value }
    var createError: OpsError?
    var itemError: OpsError?
    /// Injected on the store-authoring write calls, so the classification of a
    /// mid-write remote failure can be tested rather than assumed.
    var authoringWriteError: OpsError?
    func setAuthoringWriteError(_ value: OpsError?) { authoringWriteError = value }
    var listSubmissionsError: OpsError?
    var afterCreate: (@Sendable () -> Void)?
    var writes = 0

    init(version: ASCAppStoreVersionResource, submissions: [ASCReviewSubmissionResource] = [], items: [ASCReviewSubmissionItemResource] = [], reviewDetail: ASCAppStoreReviewDetailResource? = nil) throws {
        self.version = version; self.upload = try AppStoreFixtures.upload(); self.build = try AppStoreFixtures.build()
        self.localization = try AppStoreFixtures.localization(); self.reviewDetail = try reviewDetail ?? AppStoreFixtures.reviewDetail()
        self.assetSet = try AppStoreFixtures.set(); self.asset = try AppStoreFixtures.asset()
        self.submissions = submissions; self.items = items
    }
    func setVersion(_ value: ASCAppStoreVersionResource) { version = value }
    func setLocalization(_ value: ASCAppStoreVersionLocalizationResource) { localization = value }
    func setAsset(_ value: ASCAppStoreAssetResource) { asset = value }
    func setReleaseThrows(_ value: Bool) { releaseThrows = value }
    func setWriteFailures(create: Bool = false, item: Bool = false, submit: Bool = false) { createThrows = create; itemThrows = item; submitThrows = submit }
    func setCreateError(_ value: OpsError?) { createError = value }
    func setItemError(_ value: OpsError?) { itemError = value }
    var resolveError: OpsError?
    func setResolveError(_ value: OpsError?) { resolveError = value }
    func setListSubmissionsError(_ value: OpsError?) { listSubmissionsError = value }
    func setAfterCreate(_ value: (@Sendable () -> Void)?) { afterCreate = value }
    func setSubmissions(_ value: [ASCReviewSubmissionResource]) { submissions = value }
    func setItems(_ value: [ASCReviewSubmissionItemResource]) { items = value }
    func writeCount() -> Int { writes }
    func getBuildUpload(id: String) async throws -> ASCBuildUploadResource { upload }
    func getBuild(id: String) async throws -> ASCBuildResource { build }
    func listAppStoreVersions(appID: String, marketingVersion: String, platform: String) async throws -> [ASCAppStoreVersionResource] { versionMissing ? [] : [version] }
    var getVersionError: OpsError?
    func setGetVersionError(_ value: OpsError?) { getVersionError = value }
    func getAppStoreVersion(id: String) async throws -> ASCAppStoreVersionResource {
        if let getVersionError { throw getVersionError }
        return version
    }
    var clipLookupError: OpsError?
    func setClipLookupError(_ value: OpsError?) { clipLookupError = value }
    func getAppClipDefaultExperienceID(versionID: String) async throws -> String? {
        if let clipLookupError { throw clipLookupError }
        return version.relationships?.appClipDefaultExperience?.data?.id
    }
    /// Earlier versions of the app. Empty by default: an app with no
    /// released history, i.e. a genuinely first production submission.
    var versionHistory: [ASCAppStoreVersionResource] = []
    func setVersionHistory(_ value: [ASCAppStoreVersionResource]) { versionHistory = value }
    func listAppStoreVersions(appID: String, platform: String) async throws -> [ASCAppStoreVersionResource] {
        versionHistory + (versionMissing ? [] : [version])
    }
    func listAppStoreVersionLocalizations(versionID: String) async throws -> [ASCAppStoreVersionLocalizationResource] {
        if let pending = localizationReadError {
            guard pending.afterReads > 0 else {
                localizationReadError = nil
                throw pending.error
            }
            localizationReadError = (pending.afterReads - 1, pending.error)
        }
        return localizationsMissing ? [] : [localization]
    }
    /// Fails one localization read after `afterReads` more succeed, so the read
    /// inside an apply can fail while the observation just before it succeeds.
    var localizationReadError: (afterReads: Int, error: OpsError)?
    func setLocalizationReadError(afterReads: Int, _ error: OpsError) {
        localizationReadError = (afterReads, error)
    }
    func getAppStoreReviewDetail(versionID: String) async throws -> ASCAppStoreReviewDetailResource { reviewDetail }
    func listAppScreenshotSets(localizationID: String) async throws -> [ASCAppStoreAssetSetResource] {
        screenshotsSeeded ? (screenshotSets[localizationID] ?? []) : [assetSet]
    }
    /// How many read-backs still answer "Apple is still processing" before the
    /// committed set is reported as `COMPLETE`. Models the real gap between the
    /// commit Apple accepts and the state it publishes a few seconds later.
    var pendingReadBacks = 0
    private var hasCommitted = false

    func setPendingReadBacks(_ count: Int) { pendingReadBacks = count }

    func listAppScreenshots(setID: String) async throws -> [ASCAppStoreAssetResource] {
        guard screenshotsSeeded else { return [asset] }
        // Apple's processing delay applies only to freshly committed assets,
        // not to the listing read while deleting old images.
        if hasCommitted, pendingReadBacks > 0, !(screenshotsBySet[setID] ?? []).isEmpty {
            pendingReadBacks -= 1
            return try (screenshotsBySet[setID] ?? []).map {
                try AppStoreFixtures.committedScreenshot(
                    id: $0.id,
                    fileName: $0.attributes?.fileName ?? "",
                    checksum: $0.attributes?.sourceFileChecksum ?? "",
                    state: "UPLOAD_COMPLETE"
                )
            }
        }
        let assets = screenshotsBySet[setID] ?? []
        // Appended, not prepended: an extra image trailing a correct set is the
        // only shape that isolates the count check from the per-asset checks.
        return assets.isEmpty ? assets : assets + (strayAsset.map { [$0] } ?? [])
    }
    // Screenshot authoring. The fake records the order of destructive and
    // constructive calls so tests can assert that nothing is deleted before the
    // whole planned set has been read and hashed.
    var screenshotSets: [String: [ASCAppStoreAssetSetResource]] = [:]
    var screenshotsBySet: [String: [ASCAppStoreAssetResource]] = [:]
    var screenshotCalls: [String] = []
    var reserveScreenshotResponses: [ASCAppStoreAssetResource] = []
    var commitScreenshotThrows = false
    func setCommitScreenshotThrows(_ value: Bool) { commitScreenshotThrows = value }
    /// Off by default so other suites keep their fixtures.
    var screenshotsSeeded = false
    private var stagedCommits: [String: ASCAppStoreAssetResource] = [:]
    private var rateLimitScreenshotReserveName: String?
    func rateLimitNextScreenshotReserve(named name: String) { rateLimitScreenshotReserveName = name }
    private var screenshotReserveTimeoutName: String?
    func timeoutNextScreenshotReserve(named name: String) { screenshotReserveTimeoutName = name }
    private var exposeScreenshotReservations = false
    private var reservationsByID: [String: ASCAppStoreAssetResource] = [:]
    private var rateLimitScreenshotCommit = false
    func enableScreenshotReservationReadback() { exposeScreenshotReservations = true }
    func rateLimitNextScreenshotCommit() { rateLimitScreenshotCommit = true }
    func getAppScreenshot(id: String) async throws -> ASCAppStoreAssetResource {
        guard let result = reservationsByID[id] else { throw OpsError(code: .remoteStateError, message: "missing reservation") }
        return result
    }

    /// One locale with one device-class set holding one stale image, which is
    /// what a real listing looks like before a screenshot refresh.
    func seedExistingScreenshots() throws {
        screenshotsSeeded = true
        let set = try AppStoreFixtures.screenshotSet(id: "set-67", displayType: "APP_IPHONE_67")
        screenshotSets["loc-1"] = [set]
        screenshotsBySet["set-67"] = [
            try AppStoreFixtures.committedScreenshot(
                id: "stale-1", fileName: "old.png", checksum: "stale"
            )
        ]
    }

    /// Adds one device-class set of committed images to a locale, the way a
    /// later upload (or an Asset Library placement) shows up in the listing.
    func seedScreenshotSet(
        localizationID: String = "loc-1", setID: String, displayType: String, ids: [String]
    ) throws {
        screenshotsSeeded = true
        screenshotSets[localizationID, default: []].append(
            try AppStoreFixtures.screenshotSet(id: setID, displayType: displayType)
        )
        screenshotsBySet[setID] = try ids.map {
            try AppStoreFixtures.committedScreenshot(id: $0, fileName: "\($0).png", checksum: "sha-\($0)")
        }
    }

    /// The operator drags screenshots into a new order in App Store Connect.
    func reorderScreenshots(setID: String, ids: [String]) {
        let current = screenshotsBySet[setID] ?? []
        screenshotsBySet[setID] = ids.compactMap { id in current.first { $0.id == id } }
    }

    /// Two sets claiming the same device class. ASC should not allow it; if it
    /// ever does, picking one would silently replace the wrong slot.
    func seedDuplicateSets(displayType: String) throws {
        screenshotsSeeded = true
        screenshotSets["loc-1", default: []].append(contentsOf: [
            try AppStoreFixtures.screenshotSet(id: "set-a", displayType: displayType),
            try AppStoreFixtures.screenshotSet(id: "set-b", displayType: displayType),
        ])
    }

    /// Queues the reservation Apple would answer with, and what the asset looks
    /// like once committed and read back.
    /// `readBack*` override what ASC reports afterwards, so a test can make the
    /// remote disagree with what was sent.
    func stageUpload(
        fileName: String, size: Int64, path: String, deliveryState: String = "COMPLETE",
        readBackChecksum: String? = nil, readBackFileName: String? = nil
    ) throws {
        let id = "shot-\(fileName)"
        reserveScreenshotResponses.append(
            try AppStoreFixtures.screenshotReservation(id: id, fileName: fileName, fileSize: size)
        )
        stagedCommits[id] = try AppStoreFixtures.committedScreenshot(
            id: id, fileName: readBackFileName ?? fileName,
            checksum: try readBackChecksum ?? AppStoreScreenshotChecksum.of(path: path),
            state: deliveryState
        )
    }

    /// Leaves an image in the set that the plan never asked for, as ASC would
    /// if a delete silently failed.
    func leaveStrayAsset() throws {
        strayAsset = try AppStoreFixtures.committedScreenshot(
            id: "stray-1", fileName: "stray.png", checksum: "stray"
        )
    }
    private var strayAsset: ASCAppStoreAssetResource?

    func createAppScreenshotSet(
        localizationID: String, screenshotDisplayType: String
    ) async throws -> ASCAppStoreAssetSetResource {
        screenshotCalls.append("createSet:\(screenshotDisplayType)")
        let created = try AppStoreFixtures.screenshotSet(
            id: "set-\(screenshotDisplayType)", displayType: screenshotDisplayType
        )
        screenshotSets[localizationID, default: []].append(created)
        return created
    }

    func reserveAppScreenshot(
        setID: String, fileName: String, fileSize: Int64
    ) async throws -> ASCAppStoreAssetResource {
        screenshotCalls.append("reserve:\(fileName)")
        if screenshotReserveTimeoutName == fileName {
            screenshotReserveTimeoutName = nil
            throw OpsError(code: .transportError, message: "lost reserve response")
        }
        if rateLimitScreenshotReserveName == fileName {
            rateLimitScreenshotReserveName = nil
            throw OpsError(code: .rateLimited, message: "rate limit", details: ["retryAfterSeconds": .int(0)])
        }
        guard !reserveScreenshotResponses.isEmpty else {
            throw ReleasePlanValidationError(issues: ["fake ran out of reservations"])
        }
        let result = reserveScreenshotResponses.removeFirst()
        reservedScreenshotSets[result.id] = setID
        reservationsByID[result.id] = result
        if exposeScreenshotReservations { screenshotsBySet[setID, default: []].append(result) }
        return result
    }

    private var reservedScreenshotSets = [String: String]()
    private var loseScreenshotCommit = false
    func loseNextScreenshotCommitResponse() { loseScreenshotCommit = true }

    func commitAppScreenshot(
        id: String, sourceFileChecksum: String
    ) async throws -> ASCAppStoreAssetResource {
        screenshotCalls.append("commit:\(id):\(sourceFileChecksum)")
        if rateLimitScreenshotCommit {
            rateLimitScreenshotCommit = false
            throw OpsError(code: .rateLimited, message: "rate limit", details: ["retryAfterSeconds": .int(0)])
        }
        hasCommitted = true
        if commitScreenshotThrows {
            throw ReleasePlanValidationError(issues: ["commit failed"])
        }
        guard let committed = stagedCommits[id] else { return asset }
        if let setID = reservedScreenshotSets[id] {
            screenshotsBySet[setID] = (screenshotsBySet[setID] ?? []).filter { $0.id != id }
            screenshotsBySet[setID, default: []].append(committed)
        }
        if loseScreenshotCommit {
            loseScreenshotCommit = false
            throw OpsError(code: .transportError, message: "Lost commit response")
        }
        return committed
    }

    func deleteAppScreenshot(id: String) async throws {
        screenshotCalls.append("delete:\(id)")
        for (setID, assets) in screenshotsBySet {
            screenshotsBySet[setID] = assets.filter { $0.id != id }
        }
    }

    func listAppPreviewSets(localizationID: String) async throws -> [ASCAppStoreAssetSetResource] { [] }
    func listAppPreviews(setID: String) async throws -> [ASCAppStoreAssetResource] { [] }
    var phasedReleaseState: String?
    var phasedReleaseError: OpsError?
    var phasedReleaseIsNull = false
    func setPhasedReleaseIsNull(_ value: Bool) { phasedReleaseIsNull = value }
    var phasedReleaseReads = 0
    func setPhasedRelease(_ value: String?) { phasedReleaseState = value }
    func setPhasedReleaseError(_ value: OpsError?) { phasedReleaseError = value }
    func getAppStoreVersionPhasedRelease(versionID: String) async throws -> ASCAppStoreVersionPhasedReleaseResource? {
        phasedReleaseReads += 1
        if let phasedReleaseError { throw phasedReleaseError }
        if phasedReleaseIsNull { return nil }
        guard let phasedReleaseState else {
            throw OpsError(code: .remoteStateError, message: "absent", details: ["httpStatus": .int(404)])
        }
        return try AppStoreFixtures.resource(
            ASCAppStoreVersionPhasedReleaseResource.self,
            #"{"data":{"type":"appStoreVersionPhasedReleases","id":"phased-1","attributes":{"phasedReleaseState":"\#(phasedReleaseState)"}}}"#
        )
    }
    func listReviewSubmissions(appID: String) async throws -> [ASCReviewSubmissionResource] {
        if let listSubmissionsError { throw listSubmissionsError }
        return submissions
    }
    func createReviewSubmission(appID: String, platform: String) async throws -> ASCReviewSubmissionResource {
        writes += 1
        if let createError { throw createError }
        if createThrows { throw OpsError(code: .transportError, message: "timeout") }
        let value = try AppStoreFixtures.submission(state: "READY_FOR_REVIEW", submittedDate: nil)
        submissions.append(value)
        afterCreate?()
        return value
    }
    private var onItemsRead: (@Sendable () -> Void)?
    func setOnItemsRead(_ hook: @escaping @Sendable () -> Void) { onItemsRead = hook }
    func listReviewSubmissionItems(submissionID: String) async throws -> [ASCReviewSubmissionItemResource] {
        onItemsRead?()
        return itemsBySubmission?[submissionID] ?? items
    }
    func createReviewSubmissionItem(submissionID: String, appStoreVersionID: String) async throws -> ASCReviewSubmissionItemResource {
        writes += 1
        if let itemError { throw itemError }
        if itemThrows { throw OpsError(code: .transportError, message: "timeout") }
        let value = try AppStoreFixtures.item(state: "READY_FOR_REVIEW")
        items.append(value)
        version = try AppStoreFixtures.version(state: "READY_FOR_REVIEW", releaseType: version.attributes?.releaseType ?? "MANUAL")
        return value
    }
    var resolvedItemIDs: [String] = []
    func resolveReviewSubmissionItem(id: String) async throws -> ASCReviewSubmissionItemResource {
        writes += 1
        resolvedItemIDs.append(id)
        if let resolveError { throw resolveError }
        // Must change what the next read sees: the whole point of resolving is
        // that the item returns to READY_FOR_REVIEW.
        items = try items.map {
            $0.id == id ? try AppStoreFixtures.item(state: "READY_FOR_REVIEW") : $0
        }
        return try AppStoreFixtures.item(state: "READY_FOR_REVIEW")
    }

    var canceledSubmissionIDs: [String] = []
    func cancelReviewSubmission(id: String) async throws -> ASCReviewSubmissionResource {
        writes += 1
        canceledSubmissionIDs.append(id)
        // The cancellation has to change what the next read sees, or a
        // regression that never sends it would read back as already-clear.
        submissions = submissions.filter { $0.id != id }
        items = []
        return try AppStoreFixtures.submission(id: id, state: "CANCELING", submittedDate: nil)
    }

    func submitReviewSubmission(id: String) async throws -> ASCReviewSubmissionResource {
        writes += 1
        if submitThrows { throw OpsError(code: .transportError, message: "timeout") }
        if let submitError { throw submitError }
        let value = try AppStoreFixtures.submission(state: "WAITING_FOR_REVIEW")
        submissions = submissions.map { $0.id == id ? value : $0 }
        version = try AppStoreFixtures.version(state: "WAITING_FOR_REVIEW", releaseType: version.attributes?.releaseType ?? "MANUAL")
        return value
    }
    func requestAppStoreVersionRelease(versionID: String) async throws -> ASCAppStoreVersionReleaseRequestResource {
        writes += 1; if releaseThrows { throw OpsError(code: .transportError, message: "timeout") }
        // Exactly Apple's documented shape: type, id, links, no `relationships`.
        return try AppStoreFixtures.resource(ASCAppStoreVersionReleaseRequestResource.self, #"{"data":{"type":"appStoreVersionReleaseRequests","id":"request-1","links":{"self":"https://example.invalid/request-1"}}}"#)
    }

    // MARK: - Version record authoring

    /// When set, `listAppStoreVersions` reports no record so the adapter takes
    /// the create path instead of the adopt path.
    var versionMissing = false
    func setVersionMissing(_ value: Bool) { versionMissing = value }
    var createVersionThrows = false
    var boundBuildID: String?

    func createAppStoreVersion(
        appID: String, marketingVersion: String, platform: String
    ) async throws -> ASCAppStoreVersionResource {
        writes += 1
        if createVersionThrows { throw OpsError(code: .transportError, message: "timeout") }
        versionMissing = false
        return version
    }

    func bindAppStoreVersionBuild(versionID: String, buildID: String) async throws {
        writes += 1
        boundBuildID = buildID
        // The adapter reads the write back, so the fake must land it.
        version = try AppStoreFixtures.version(bound: buildID)
    }

    func updateAppStoreVersionReleaseType(
        versionID: String, releaseType: String
    ) async throws -> ASCAppStoreVersionResource {
        if let authoringWriteError { throw authoringWriteError }
        writes += 1
        // Same rule as every other write in this fake: it must land, or a
        // regression that never sends it reads back as already-correct.
        version = try AppStoreFixtures.version(releaseType: releaseType)
        return version
    }

    var appInfoSubtitle: String?
    var appInfoWrites = 0
    /// ASC exposes a live app info alongside an editable one; only the editable
    /// row accepts a patch.
    var editableAppInfoRejects = false
    func setEditableAppInfoRejects(_ value: Bool) { editableAppInfoRejects = value }
    var appInfoWriteError: OpsError?
    func setAppInfoWriteError(_ error: OpsError?) { appInfoWriteError = error }
    /// ASC returns 2xx while the row ends up holding something else.
    var driftSubtitle = false
    func setDriftSubtitle(_ value: Bool) { driftSubtitle = value }
    var driftName = false
    func setDriftName(_ value: Bool) { driftName = value }
    var appInfoCreates: [(appInfoID: String, locale: String, name: String, subtitle: String?)] = []
    var appInfoUpdateFields: [Set<String>] = []
    var appInfoCreateError: OpsError?
    func setAppInfoCreateError(_ error: OpsError?) { appInfoCreateError = error }
    /// Another editor's row: the listed row is not the one the create returned.
    var createReturnsForeignID = false
    func setCreateReturnsForeignID(_ value: Bool) { createReturnsForeignID = value }

    /// One app info localization row, addressable the way ASC addresses them.
    /// `setListingRows` builds the production shape: a live app info and an
    /// editable one, each carrying every locale.
    struct ListingRow {
        var infoID: String
        var rowID: String
        var locale: String
        var subtitle: String
        var infoState: String = "PREPARE_FOR_SUBMISSION"
        var legacyState: String? = nil
        /// The live app info rejects a change; writing back the same value is a
        /// no-op and succeeds.
        var rejects: Bool = false
        /// Nil reads as the shared `listingName`.
        var name: String? = nil
    }
    var listingRows: [ListingRow] = [
        .init(infoID: "appinfo-1", rowID: "appinfo-loc-1", locale: "zh-Hans", subtitle: "Train smarter!")
    ]
    func setListingRows(_ value: [ListingRow]) { listingRows = value }

    func listAppInfos(appID: String) async throws -> [ASCAppInfoResource] {
        var seen: [String] = []
        for row in listingRows where !seen.contains(row.infoID) { seen.append(row.infoID) }
        return try seen.map { infoID in
            try AppStoreFixtures.resource(
                ASCAppInfoResource.self,
                #"{"data":{"type":"appInfos","id":"\#(infoID)","attributes":{"state":"\#(listingRows.first(where: { $0.infoID == infoID })?.infoState ?? "PREPARE_FOR_SUBMISSION")","appStoreState":\#(listingRows.first(where: { $0.infoID == infoID })?.legacyState.map { "\"" + $0 + "\"" } ?? "null")}}}"#
            )
        }
    }

    func listAppInfoLocalizations(appInfoID: String) async throws -> [ASCAppInfoLocalizationResource] {
        try listingRows.filter { $0.infoID == appInfoID }.map {
            try Self.appInfoLocalization(id: $0.rowID, locale: $0.locale, subtitle: $0.subtitle, name: $0.name ?? listingName)
        }
    }

    func updateAppInfoLocalization(id: String, name: String?, subtitle: String?) async throws -> ASCAppInfoLocalizationResource {
        appInfoWrites += 1
        appInfoUpdateFields.append(Set([name.map { _ in "name" }, subtitle.map { _ in "subtitle" }].compactMap { $0 }))
        if let appInfoWriteError { throw appInfoWriteError }
        guard let index = listingRows.firstIndex(where: { $0.rowID == id }) else {
            throw OpsError(code: .remoteStateError, message: "no such app info localization")
        }
        let unchanged = subtitle.map { listingRows[index].subtitle == $0 } ?? true
            && name.map { (listingRows[index].name ?? listingName) == $0 } ?? true
        if editableAppInfoRejects || (listingRows[index].rejects && !unchanged) {
            throw OpsError(code: .authorizationError, message: "not editable")
        }
        if let subtitle { listingRows[index].subtitle = driftSubtitle ? "something else" : subtitle }
        if let name { listingRows[index].name = driftName ? "something else" : name }
        appInfoSubtitle = listingRows[index].subtitle
        return try Self.appInfoLocalization(
            id: listingRows[index].rowID, locale: listingRows[index].locale,
            subtitle: listingRows[index].subtitle, name: listingRows[index].name ?? listingName
        )
    }

    func createAppInfoLocalization(
        appInfoID: String, locale: String, name: String, subtitle: String?
    ) async throws -> ASCAppInfoLocalizationResource {
        appInfoWrites += 1
        appInfoCreates.append((appInfoID, locale, name, subtitle))
        if let appInfoCreateError { throw appInfoCreateError }
        guard let template = listingRows.first(where: { $0.infoID == appInfoID }),
              !listingRows.contains(where: { $0.infoID == appInfoID && $0.locale == locale }) else {
            throw OpsError(code: .remoteStateError, message: "cannot create app info localization")
        }
        var row = template
        row.rowID = appInfoID + "-" + locale
        row.locale = locale
        row.subtitle = subtitle ?? ""
        row.name = driftName ? "something else" : name
        listingRows.append(row)
        return try Self.appInfoLocalization(id: createReturnsForeignID ? "returned-elsewhere" : row.rowID, locale: locale,
                                            subtitle: row.subtitle, name: row.name ?? listingName)
    }

    private static func appInfoLocalization(
        id: String = "appinfo-loc-1", locale: String = "zh-Hans", subtitle: String, name: String = "Sample!"
    ) throws -> ASCAppInfoLocalizationResource {
        try AppStoreFixtures.resource(
            ASCAppInfoLocalizationResource.self,
            #"{"data":{"type":"appInfoLocalizations","id":"\#(id)","attributes":{"locale":"\#(locale)","name":"\#(name)","subtitle":"\#(subtitle)"}}}"#
        )
    }

    var localizationCreates = 0
    var localizationUpdates = 0
    var localizationUpdateFields: Set<String> = []
    /// Simulates ASC accepting the write while the row ends up holding
    /// something else.
    var driftWhatsNew = false
    func setDriftWhatsNew(_ value: Bool) { driftWhatsNew = value }
    var driftPromotionalText = false
    func setDriftPromotionalText(_ value: Bool) { driftPromotionalText = value }
    var driftSupportURL = false
    func setDriftSupportURL(_ value: Bool) { driftSupportURL = value }
    var driftMarketingURL = false
    func setDriftMarketingURL(_ value: Bool) { driftMarketingURL = value }
    /// Simulates a freshly created version record: no localization rows yet.
    var localizationsMissing = false
    var localizationCreateError: OpsError?
    func setLocalizationsMissing(_ value: Bool) { localizationsMissing = value }
    func setLocalizationCreateError(_ error: OpsError) { localizationCreateError = error }

    func createAppStoreVersionLocalization(
        versionID: String, locale: String, whatsNew: String?, description: String?,
        keywords: String?, promotionalText: String?, supportURL: String?, marketingURL: String?
    ) async throws -> ASCAppStoreVersionLocalizationResource {
        if let localizationCreateError { throw localizationCreateError }
        writes += 1
        localizationCreates += 1
        localizationsMissing = false
        localization = try Self.localizationResource(
            locale: locale, whatsNew: whatsNew, description: description,
            keywords: keywords, promotionalText: promotionalText,
            supportURL: supportURL, marketingURL: marketingURL,
            driftWhatsNew: driftWhatsNew, driftPromotionalText: driftPromotionalText,
            driftSupportURL: driftSupportURL, driftMarketingURL: driftMarketingURL
        )
        return localization
    }

    func updateAppStoreVersionLocalization(
        id: String, whatsNew: String?, description: String?, keywords: String?,
        promotionalText: String?, supportURL: String?, marketingURL: String?
    ) async throws -> ASCAppStoreVersionLocalizationResource {
        if let authoringWriteError { throw authoringWriteError }
        writes += 1
        localizationUpdates += 1
        localizationUpdateFields = Set([
            whatsNew == nil ? nil : "whatsNew", description == nil ? nil : "description",
            keywords == nil ? nil : "keywords", promotionalText == nil ? nil : "promotionalText",
            supportURL == nil ? nil : "supportURL", marketingURL == nil ? nil : "marketingURL",
        ].compactMap { $0 })
        localization = try Self.localizationResource(
            locale: localization.attributes?.locale ?? "zh-Hans",
            whatsNew: whatsNew ?? localization.attributes?.whatsNew,
            description: description ?? localization.attributes?.description,
            keywords: keywords ?? localization.attributes?.keywords,
            promotionalText: promotionalText ?? localization.attributes?.promotionalText,
            supportURL: supportURL ?? localization.attributes?.supportUrl,
            marketingURL: marketingURL ?? localization.attributes?.marketingUrl,
            driftWhatsNew: driftWhatsNew, driftPromotionalText: driftPromotionalText,
            driftSupportURL: driftSupportURL, driftMarketingURL: driftMarketingURL
        )
        return localization
    }

    private static func localizationResource(
        locale: String,
        whatsNew: String?,
        description: String?,
        keywords: String?,
        promotionalText: String?,
        supportURL: String?,
        marketingURL: String?,
        driftWhatsNew: Bool,
        driftPromotionalText: Bool,
        driftSupportURL: Bool,
        driftMarketingURL: Bool
    ) throws -> ASCAppStoreVersionLocalizationResource {
        var attributes: [String: Any] = ["locale": locale]
        if let whatsNew {
            attributes["whatsNew"] = driftWhatsNew ? "something else entirely" : whatsNew
        }
        if let description { attributes["description"] = description }
        if let keywords { attributes["keywords"] = keywords }
        if let promotionalText {
            attributes["promotionalText"] = driftPromotionalText
                ? "something else entirely" : promotionalText
        }
        if let supportURL {
            attributes["supportUrl"] = driftSupportURL
                ? "https://example.com/drifted-support" : supportURL
        }
        if let marketingURL {
            attributes["marketingUrl"] = driftMarketingURL
                ? "https://example.com/drifted-marketing" : marketingURL
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "data": [
                "type": "appStoreVersionLocalizations", "id": "loc-1",
                "attributes": attributes,
            ]
        ])
        return try JSONDecoder().decode(
            ASCSingleDocument<ASCAppStoreVersionLocalizationResource>.self, from: data
        ).data
    }

    var declaredExportCompliance: Bool?
    var reviewDetailWrites = 0
    /// Simulates ASC accepting the call while the record ends up holding
    /// something else.
    var driftReviewDetailNotes = false
    func setDriftReviewDetailNotes(_ value: Bool) { driftReviewDetailNotes = value }

    func setBuildExportCompliance(
        buildID: String, usesNonExemptEncryption: Bool
    ) async throws -> ASCBuildResource {
        if let authoringWriteError { throw authoringWriteError }
        writes += 1
        declaredExportCompliance = usesNonExemptEncryption
        // The write must change what the next read sees, or a regression that
        // stops sending it reads back as already matching.
        build = try AppStoreFixtures.build(usesNonExemptEncryption: usesNonExemptEncryption)
        return build
    }
    func setBuild(_ value: ASCBuildResource) { build = value }

    /// Reflects the write so the adapter's read-back comparison tests something.
    func updateAppStoreReviewDetail(
        id: String, contactFirstName: String, contactLastName: String,
        contactEmail: String, contactPhone: String, notes: String,
        demoAccountRequired: Bool, demoAccountName: String?, demoAccountPassword: String?
    ) async throws -> ASCAppStoreReviewDetailResource {
        writes += 1
        reviewDetailWrites += 1
        // The password is deliberately not stored: ASC never returns it, and a
        // fake that kept it could let a leak-check pass by accident.
        reviewDetail = try AppStoreFixtures.resource(
            ASCAppStoreReviewDetailResource.self,
            #"{"data":{"type":"appStoreReviewDetails","id":"detail-1","attributes":{"contactFirstName":"\#(contactFirstName)","contactLastName":"\#(contactLastName)","contactEmail":"\#(contactEmail)","contactPhone":"\#(contactPhone)","demoAccountRequired":\#(demoAccountRequired),"demoAccountName":"\#(demoAccountName ?? "")","notes":"\#(driftReviewDetailNotes ? "something else entirely" : notes)"}}}"#
        )
        return reviewDetail
    }
}

struct SealedAppStorePrerequisiteAdapter: ReleaseExecutionAdapter {
    let supportedKinds: Set<ReleasePlan.StepKind> = [
        .archive, .export, .validateArtifact, .upload,
        .waitForBuildProcessing, .distributeTestFlight,
    ]

    func replaySafety(for step: ReleasePlan.ReleaseStep) -> ReleaseReplaySafety {
        .safeToRepeat
    }

    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepObservation {
        .init(
            state: .unknown, confidence: .unknown,
            recoverySuggestion: "This fixture requires journal context."
        )
    }

    func observe(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        artifactFingerprint: ReleaseArtifactFingerprint?,
        context: ReleaseObservationContext
    ) async throws -> ReleaseStepObservation {
        .init(
            state: .satisfied, confidence: .definitive,
            evidence: context.sealed.own
        )
    }

    func apply(
        plan: ReleasePlan,
        step: ReleasePlan.ReleaseStep,
        attemptID: String,
        artifactFingerprint: ReleaseArtifactFingerprint?
    ) async throws -> ReleaseStepApplication {
        .init(state: .failed, message: "Prerequisites are pre-sealed in this fixture.")
    }
}
