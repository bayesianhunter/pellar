import PellarCore
@testable import PellarExecution
import Foundation
import Testing

@Suite("store metadata authoring")
struct StoreMetadataAuthoringTests {
    private static let now = ISO8601DateFormatter().date(from: "2026-08-08T00:30:00Z")!

    private static func plan(
        authoring: ReleasePlan.AppStoreIntent.MetadataAuthoring = .enabled,
        localizations: [ReleasePlan.AppStoreIntent.Localization] = [
            .init(locale: "zh-Hans", whatsNew: "优化头像上传与读取")
        ],
        listing: [ReleasePlan.AppStoreIntent.ListingLocalization] = [],
        screenshots: [ReleasePlan.AppStoreIntent.ScreenshotSet] = [],
        releasePolicy: ReleasePlan.AppStoreIntent.ReleasePolicy = .manual,
        phased: ReleasePlan.AppStoreIntent.PhasedRelease = .disabled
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
            artifact: .init(
                path: "/tmp/PellarSample.ipa", sourceCommit: commit,
                bundleIdentifier: "com.example.PellarSample", marketingVersion: "1.8.0", build: "12"
            ),
            testFlight: .init(
                groups: [.init(id: "internal-1", audience: .internal, distribution: .automatic)],
                betaReviewIntent: .none,
                reviewNotes: "Review this exact release candidate.",
                reviewContact: .init(
                    firstName: "PellarSample", lastName: "Team",
                    email: "release@example.com", phone: "+1-555-0100"
                ),
                whatToTest: [.init(locale: "en-US", text: "Exercise the release flow.")],
                reviewAccess: .init(demoAccountRequired: false)
            ),
            appStore: .init(
                submission: .submit,
                platform: .iOS,
                releasePolicy: releasePolicy,
                phasedRelease: phased,
                readiness: .init(
                    requiredLocales: ["zh-Hans"],
                    // A configured phased release must carry its own manual gate.
                    manualGates: phased == .requireConfigured
                        ? [
                            .agreementsTaxAndBanking, .contentRights,
                            .finalStorefrontPreview, .firstProductionSubmission,
                            .phasedReleaseConfiguration,
                        ]
                        : [
                            .agreementsTaxAndBanking, .contentRights,
                            .finalStorefrontPreview, .firstProductionSubmission,
                        ]
                ),
                localizations: localizations,
                listing: listing,
                screenshots: screenshots,
                metadataAuthoring: authoring,
                reviewDetail: .init(
                    contact: .init(
                        firstName: "PellarSample", lastName: "Team",
                        email: "release@example.com", phone: "+1-555-0100"
                    ),
                    notes: "Sign in with the demo account.",
                    access: .init(demoAccountRequired: false)
                ),
                usesNonExemptEncryption: false
            )
        ))
    }

    private static func entry(
        _ action: ReleaseAuthorizationAction,
        stepIDs: [String],
        binding: ReleaseAuthorizationArtifact.Binding
    ) -> ReleaseAuthorizationArtifact.Entry {
        .init(
            authorizationID: "auth-\(action.rawValue)",
            action: action,
            stepIDs: stepIDs,
            confirmationText: "Authorize \(action.rawValue)?",
            authorizedAt: "2026-08-08T00:00:00Z",
            expiresAt: "2026-08-08T01:00:00Z",
            binding: binding
        )
    }

    private static let grantRunID = "11111111-2222-4333-8444-555555555555"
    private static func startEvents(_ plan: ReleasePlan) throws -> [ReleaseJournalEvent] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try ReleaseJournalStore(url: root.appendingPathComponent("run.jsonl"))
            .start(plan: plan, runID: grantRunID, at: now).events
    }

    private static func validate(_ plan: ReleasePlan, _ entries: [ReleaseAuthorizationArtifact.Entry]) throws {
        let events = try startEvents(plan)
        _ = try ReleaseAuthorizationBundle.validated(
            artifact: .init(planHash: plan.planHash, runID: grantRunID, authorizations: entries),
            plan: plan, journalEvents: events, now: { now })
    }

    private static func stepID(_ plan: ReleasePlan, _ kind: ReleasePlan.StepKind) throws -> String {
        try #require(plan.steps.first(where: { $0.kind == kind })?.id)
    }

    private static func succeededEvent(
        plan: ReleasePlan,
        stepID: String,
        sequence: Int,
        evidence: [String: JSONValue]
    ) throws -> ReleaseJournalEvent {
        let encodedEvidence = try #require(
            String(data: CanonicalJSON.data(for: evidence), encoding: .utf8)
        )
        let json = """
            {"schemaVersion":"pellar/1.0.0","sequence":\(sequence),
            "eventID":"\(UUID().uuidString.lowercased())",
            "runID":"\(grantRunID)","planHash":"\(plan.planHash)",
            "occurredAt":"2026-08-08T00:10:00Z","kind":"step_succeeded",
            "stepID":"\(stepID)","attemptID":null,"evidence":\(encodedEvidence),
            "message":null,"retryAfterSeconds":null,"recoverySuggestion":null,
            "previousEventHash":null,"eventHash":"\(String(repeating: "a", count: 64))"}
            """
        return try JSONDecoder().decode(ReleaseJournalEvent.self, from: Data(json.utf8))
    }

    // MARK: - Composition is opt-in

    /// Otherwise existing App Store plans gain steps with no adapters.
    @Test("authoring is opt-in; a disabled plan composes no authoring steps")
    func disabledPlanIsUnchanged() throws {
        let plan = try Self.plan(authoring: .disabled, localizations: [])
        let authoringKinds: Set<ReleasePlan.StepKind> = [
            .createAppStoreVersion, .bindAppStoreBuild, .setAppStoreReleaseSchedule,
            .syncAppStoreLocalizations, .syncAppStoreListing, .syncAppStoreReviewDetail,
            .setExportCompliance, .configurePhasedRelease,
        ]
        #expect(plan.steps.allSatisfy { !authoringKinds.contains($0.kind) })
        #expect(plan.steps.contains { $0.kind == .checkAppStoreReadiness })
    }

    @Test("authored content without authoring is refused instead of sealed with no step")
    func authoredContentRequiresAuthoring() throws {
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try Self.plan(authoring: .disabled)
        }
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try Self.plan(authoring: .disabled, localizations: [], listing: [
                .init(locale: "zh-Hans", subtitle: "Faster sync"),
            ])
        }
    }

    @Test("an enabled plan composes authoring before readiness")
    func enabledPlanOrdersAuthoringFirst() throws {
        let plan = try Self.plan()
        let kinds = plan.steps.map(\.kind)
        let create = try #require(kinds.firstIndex(of: .createAppStoreVersion))
        let bind = try #require(kinds.firstIndex(of: .bindAppStoreBuild))
        let localize = try #require(kinds.firstIndex(of: .syncAppStoreLocalizations))
        let readiness = try #require(kinds.firstIndex(of: .checkAppStoreReadiness))
        #expect(create < bind)
        #expect(bind < readiness)
        #expect(localize < readiness)
    }

    @Test("copy-free and phased-free plans compose no step for what they do not ask")
    func conditionalStepsFollowIntent() throws {
        let noCopy = try Self.plan(localizations: [])
        #expect(!noCopy.steps.contains { $0.kind == .syncAppStoreLocalizations })
        #expect(!noCopy.steps.contains { $0.kind == .configurePhasedRelease })

        let phased = try Self.plan(phased: .requireConfigured)
        #expect(phased.steps.contains { $0.kind == .configurePhasedRelease })
    }

    // MARK: - Additive schema

    /// A promotion re-reads the predecessor plan that produced the build.
    @Test("an appStore object without authoring keys decodes, and empty values do not re-encode")
    func additiveDecodeAndEncode() throws {
        let legacy = Data("""
            {"submission":"none","platform":"IOS","releasePolicy":"manual",
             "phasedRelease":"disabled",
             "readiness":{"requiredLocales":[],"screenshotsRequired":true,
             "appPreviewsRequired":false,"reviewDetailRequired":true,"manualGates":[]}}
            """.utf8)
        let decoded = try JSONDecoder().decode(ReleasePlan.AppStoreIntent.self, from: legacy)
        #expect(decoded.localizations.isEmpty)
        #expect(decoded.metadataAuthoring == .disabled)

        // New keys in the encoding would move every sealed plan hash.
        let reencoded = try #require(
            String(data: CanonicalJSON.data(for: decoded), encoding: .utf8)
        )
        #expect(!reencoded.contains("localizations"))
        #expect(!reencoded.contains("metadataAuthoring"))
    }

    @Test("historical listing plans are rejected as predecessors")
    func historicalListingRejected() throws {
        let current = try Self.plan(listing: [
            .init(locale: "zh-Hans", subtitle: "健身记录")
        ])
        var object = try CanonicalJSON.object(from: current)
        object["schemaVersion"] = .string("6.2.0")
        guard case .array(var steps)? = object["steps"] else {
            Issue.record("plan steps are missing")
            return
        }
        for index in steps.indices {
            guard case .object(var step) = steps[index],
                  step["id"] == .string("sync-app-store-listing")
            else { continue }
            step["requiredEvidence"] = .array([
                .string("app_info_localization_ids"),
                .string("planned_listing_hash"),
                .string("listing_observation"),
            ])
            steps[index] = .object(step)
        }
        object["steps"] = .array(steps)
        var unsigned = object
        unsigned.removeValue(forKey: "planHash")
        object["planHash"] = .string(try CanonicalJSON.sha256(of: JSONValue.object(unsigned)))

        #expect(throws: UnsupportedReleasePlanSchemaError.self) {
            try ReleasePlanFile.decodeSealedPredecessorPlan(CanonicalJSON.data(for: JSONValue.object(object)))
        }
    }

    @Test("an unknown future schema is never interpreted as a predecessor")
    func futurePredecessorSchemaIsRejected() throws {
        let current = try Self.plan()
        var object = try CanonicalJSON.object(from: current)
        object["schemaVersion"] = .string("99.0.0")
        var unsigned = object
        unsigned.removeValue(forKey: "planHash")
        object["planHash"] = .string(try CanonicalJSON.sha256(of: JSONValue.object(unsigned)))

        #expect(throws: UnsupportedReleasePlanSchemaError.self) {
            try ReleasePlanFile.decodeSealedPredecessorPlan(
                CanonicalJSON.data(for: JSONValue.object(object))
            )
        }
    }

    // MARK: - Grants cannot exceed what was confirmed

    @Test("a localization grant may not reach a locale the sealed plan never carried")
    func localizationGrantCannotWidenLocales() throws {
        let plan = try Self.plan()
        let step = try Self.stepID(plan, .syncAppStoreLocalizations)
        let digest = try CanonicalJSON.sha256(of: plan.appStore.localizations)

        try Self.validate(plan, [
            Self.entry(.syncAppStoreLocalizations, stepIDs: [step], binding: .init(
                metadataSHA256: digest, appStoreVersionID: "asv-1",
                localizationLocales: ["zh-Hans"]
            ))
        ])

        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.syncAppStoreLocalizations, stepIDs: [step], binding: .init(
                    metadataSHA256: digest, appStoreVersionID: "asv-1",
                    localizationLocales: ["en-US", "zh-Hans"]
                ))
            ])
        }
    }

    @Test("a screenshot grant may not reach a slot the sealed plan never carried")
    func screenshotGrantCannotWidenTargets() throws {
        let shots: [ReleasePlan.AppStoreIntent.ScreenshotSet] = [
            .init(
                locale: "zh-Hans", displayType: "APP_IPHONE_67",
                files: [.init(fileName: "01.png", path: "/tmp/01.png", sha256: String(repeating: "a", count: 64))]
            )
        ]
        let plan = try Self.plan(screenshots: shots)
        let step = try Self.stepID(plan, .syncAppStoreScreenshots)
        let digest = try CanonicalJSON.sha256(of: plan.appStore.screenshots)

        try Self.validate(plan, [
            Self.entry(.syncAppStoreScreenshots, stepIDs: [step], binding: .init(
                appStoreVersionID: "asv-1",
                screenshotTargets: ["zh-Hans/APP_IPHONE_67"],
                screenshotSHA256: digest
            ))
        ])

        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.syncAppStoreScreenshots, stepIDs: [step], binding: .init(
                    appStoreVersionID: "asv-1",
                    // Sorted so the unsorted-list guard does not mask this one.
                    screenshotTargets: ["zh-Hans/APP_IPHONE_65", "zh-Hans/APP_IPHONE_67"],
                    screenshotSHA256: digest
                ))
            ])
        }
    }

    @Test("a screenshot grant carrying a digest of different images is refused")
    func screenshotGrantIsBoundToExactImages() throws {
        let shots: [ReleasePlan.AppStoreIntent.ScreenshotSet] = [
            .init(
                locale: "zh-Hans", displayType: "APP_IPHONE_67",
                files: [.init(fileName: "01.png", path: "/tmp/01.png", sha256: String(repeating: "a", count: 64))]
            )
        ]
        let plan = try Self.plan(screenshots: shots)
        let step = try Self.stepID(plan, .syncAppStoreScreenshots)
        let swapped: [ReleasePlan.AppStoreIntent.ScreenshotSet] = [
            .init(
                locale: "zh-Hans", displayType: "APP_IPHONE_67",
                files: [.init(fileName: "01.png", path: "/tmp/01.png", sha256: String(repeating: "b", count: 64))]
            )
        ]
        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.syncAppStoreScreenshots, stepIDs: [step], binding: .init(
                    appStoreVersionID: "asv-1",
                    screenshotTargets: ["zh-Hans/APP_IPHONE_67"],
                    screenshotSHA256: try CanonicalJSON.sha256(of: swapped)
                ))
            ])
        }
    }

    @Test("a localization grant carrying a digest of different copy is refused")
    func localizationGrantIsBoundToExactCopy() throws {
        let plan = try Self.plan()
        let step = try Self.stepID(plan, .syncAppStoreLocalizations)
        let otherCopy = [ReleasePlan.AppStoreIntent.Localization(
            locale: "zh-Hans", whatsNew: "完全不同的文案"
        )]
        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.syncAppStoreLocalizations, stepIDs: [step], binding: .init(
                    metadataSHA256: try CanonicalJSON.sha256(of: otherCopy),
                    appStoreVersionID: "asv-1",
                    localizationLocales: ["zh-Hans"]
                ))
            ])
        }
    }

    /// Export compliance is a legal declaration; absence must never read as `false`.
    @Test("export compliance must be declared explicitly, never defaulted")
    func exportComplianceMustBeExplicit() throws {
        let plan = try Self.plan()
        let step = try Self.stepID(plan, .setExportCompliance)

        try Self.validate(plan, [
            Self.entry(.setExportCompliance, stepIDs: [step], binding: .init(
                buildUploadID: "upload-1", buildID: "build-1", usesNonExemptEncryption: false
            ))
        ])

        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.setExportCompliance, stepIDs: [step], binding: .init(
                    buildUploadID: "upload-1", buildID: "build-1"
                ))
            ])
        }
    }

    @Test("a schedule grant must agree with the plan's release policy")
    func scheduleGrantMatchesPolicy() throws {
        let plan = try Self.plan(releasePolicy: .manual)
        let step = try Self.stepID(plan, .setAppStoreReleaseSchedule)

        try Self.validate(plan, [
            Self.entry(.setAppStoreReleaseSchedule, stepIDs: [step], binding: .init(
                appStoreVersionID: "asv-1", releaseType: "MANUAL"
            ))
        ])

        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.setAppStoreReleaseSchedule, stepIDs: [step], binding: .init(
                    appStoreVersionID: "asv-1", releaseType: "AFTER_APPROVAL"
                ))
            ])
        }

    }

    /// Full availability is irreversible and not a release step.
    @Test("the phased-release grant cannot express a full rollout")
    func configureCannotRequestFullRollout() throws {
        let plan = try Self.plan(phased: .requireConfigured)
        let step = try Self.stepID(plan, .configurePhasedRelease)

        try Self.validate(plan, [
            Self.entry(.configurePhasedRelease, stepIDs: [step], binding: .init(
                appStoreVersionID: "asv-1", phasedReleaseState: "PAUSED"
            ))
        ])

        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.configurePhasedRelease, stepIDs: [step], binding: .init(
                    appStoreVersionID: "asv-1", phasedReleaseState: "COMPLETE"
                ))
            ])
        }
    }

    @Test("a review-detail grant must carry the digest of the plan's own review data")
    func reviewDetailDigestIsBoundToContent() throws {
        let plan = try Self.plan()
        let step = try Self.stepID(plan, .syncAppStoreReviewDetail)

        try Self.validate(plan, [
            Self.entry(.syncAppStoreReviewDetail, stepIDs: [step], binding: .init(
                metadataSHA256: try CanonicalJSON.sha256(of: plan.appStore.reviewDetail),
                appStoreVersionID: "asv-1"
            ))
        ])

        // Well-formed but unrelated.
        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.syncAppStoreReviewDetail, stepIDs: [step], binding: .init(
                    metadataSHA256: String(repeating: "a", count: 64),
                    appStoreVersionID: "asv-1"
                ))
            ])
        }
    }

    /// One confirmation must not authorize a write on a resource the prompt never mentioned.
    @Test("a grant carrying a binding key it has no business with is refused")
    func irrelevantBindingKeysAreRefused() throws {
        let plan = try Self.plan()
        let step = try Self.stepID(plan, .setAppStoreReleaseSchedule)
        #expect(throws: ReleasePlanValidationError.self) {
            try Self.validate(plan, [
                Self.entry(.setAppStoreReleaseSchedule, stepIDs: [step], binding: .init(
                    buildID: "build-1",
                    appStoreVersionID: "asv-1",
                    releaseType: "MANUAL"
                ))
            ])
        }
    }

    @Test("store authoring authorization must match journal-sealed remote IDs")
    func storeAuthoringAuthorizationMatchesJournal() throws {
        let plan = try Self.plan()
        let createID = try Self.stepID(plan, .createAppStoreVersion)
        let waitID = try Self.stepID(plan, .waitForBuildProcessing)
        let bindID = try Self.stepID(plan, .bindAppStoreBuild)
        let events = try Self.startEvents(plan) + [
            Self.succeededEvent(
                plan: plan, stepID: waitID, sequence: 1,
                evidence: [
                    "build_upload_id": .string("upload-sealed"),
                    "remote_build_id": .string("build-sealed"),
                ]
            ),
            Self.succeededEvent(
                plan: plan, stepID: createID, sequence: 2,
                evidence: ["app_store_version_id": .string("version-sealed")]
            ),
        ]

        func decision(
            versionID: String, uploadID: String, buildID: String
        ) throws -> ReleaseApplyAuthorizationDecision {
            let bundle = try ReleaseAuthorizationBundle.validated(
                artifact: .init(
                    planHash: plan.planHash, runID: Self.grantRunID,
                    authorizations: [Self.entry(
                        .bindAppStoreBuild,
                        stepIDs: [bindID],
                        binding: .init(
                            buildUploadID: uploadID, buildID: buildID,
                            appStoreVersionID: versionID
                        )
                    )]
                ),
                plan: plan,
                journalEvents: events,
                now: { Self.now }
            )
            let step = try #require(plan.steps.first { $0.id == bindID })
            return bundle.authorize(
                plan: plan, step: step,
                artifactFingerprint: ReleaseArtifactFingerprint?.none,
                journalEvents: events
            )
        }

        #expect(try decision(
            versionID: "version-sealed", uploadID: "upload-sealed", buildID: "build-sealed"
        ).allowed)
        #expect(!(try decision(
            versionID: "version-other", uploadID: "upload-sealed", buildID: "build-sealed"
        ).allowed))
        #expect(!(try decision(
            versionID: "version-sealed", uploadID: "upload-other", buildID: "build-other"
        ).allowed))
    }
}
