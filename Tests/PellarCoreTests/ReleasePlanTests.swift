import PellarCore
import Foundation
import Testing

@Suite("Immutable release plan")
struct ReleasePlanTests {
    private func fixtureData() throws -> Data {
        let url = try #require(
            Bundle.module.url(
                forResource: "pellar-release-plan-draft", withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    private func fixtureDraft() throws -> ReleasePlanDraft {
        try ReleasePlanFile.decodeDraft(fixtureData())
    }

    private func programmaticDraft(
        artifactPath: String = "/tmp/pellar-export/PellarSample-1.8.0-12.ipa",
        exportOptionsPath: String = "/tmp/ExportOptions.plist",
        artifactSourceCommit: String = "0123456789abcdef0123456789abcdef01234567",
        groups: [ReleasePlan.TestFlightIntent.BetaGroup] = [
            .init(id: "internal-beta", audience: .internal, distribution: .automatic)
        ],
        reviewNotes: String = "Test the release candidate."
    ) -> ReleasePlanDraft {
        ReleasePlanDraft(
            createdAt: "2026-08-08T00:00:00Z",
            app: .init(id: "6400000001", bundleIdentifier: "com.example.PellarSample"),
            release: .init(marketingVersion: "1.8.0", build: "12"),
            build: .init(scheme: "PellarSample", configuration: "Release"),
            archive: .init(path: "/tmp/PellarSample-1.8.0-12.xcarchive"),
            export: .init(optionsPath: exportOptionsPath),
            source: .init(repository: try! RepositoryIdentity(host: "github.com", path: "example-owner/sample"), commit: "0123456789abcdef0123456789abcdef01234567", dirty: false),
            artifact: .init(
                path: artifactPath,
                sourceCommit: artifactSourceCommit,
                bundleIdentifier: "com.example.PellarSample",
                marketingVersion: "1.8.0",
                build: "12"
            ),
            testFlight: .init(
                groups: groups,
                betaReviewIntent: .submit,
                reviewNotes: reviewNotes,
                reviewContact: .init(
                    firstName: "PellarSample",
                    lastName: "Team",
                    email: "release@example.com",
                    phone: "+1-555-0100"
                ),
                whatToTest: [.init(locale: "en-US", text: "Test the release candidate.")],
                reviewAccess: .init(demoAccountRequired: false)
            )
        )
    }

    @Test("fixture creates a valid plan with a stable canonical hash")
    func stableHash() throws {
        let first = try ReleasePlanFactory.create(from: fixtureDraft())
        let second = try ReleasePlanFactory.create(from: fixtureDraft())
        #expect(first == second)
        #expect(first.planHash == second.planHash)
        #expect(first.planHash == "eebb0a5146dbe6acf443c59eed984060da085e54bc3ba370dbfef9405468c5ef") // New Pellar synthetic vector.
        try ReleasePlanFactory.validate(first)
    }

    @Test("App Store intent is explicit and phased release stays orthogonal to release policy")
    func appStoreIntentSteps() throws {
        let base = try fixtureDraft()
        func plan(_ policy: ReleasePlan.AppStoreIntent.ReleasePolicy) throws -> ReleasePlan {
            try ReleasePlanFactory.create(from: .init(
                createdAt: base.createdAt, app: base.app, release: base.release,
                build: base.build, archive: base.archive, export: base.export,
                source: base.source, artifact: base.artifact,
                testFlight: .init(
                    groups: [
                        .init(
                            id: "internal-beta", audience: .internal,
                            distribution: .automatic
                        )
                    ],
                    betaReviewIntent: .none
                ),
                appStore: .init(
                    submission: .submit, platform: .iOS, releasePolicy: policy,
                    phasedRelease: .requireConfigured,
                    readiness: .init(
                        requiredLocales: ["en-US"], manualGates: [
                            .agreementsTaxAndBanking, .contentRights,
                            .finalStorefrontPreview, .firstProductionSubmission,
                            .phasedReleaseConfiguration,
                        ]
                    )
                )
            ))
        }
        let manual = try plan(.manual)
        let automatic = try plan(.automaticAfterApproval)
        #expect(manual.steps.contains { $0.kind == .requestAppStoreRelease })
        #expect(!automatic.steps.contains { $0.kind == .requestAppStoreRelease })
        #expect(manual.appStore.phasedRelease == .requireConfigured)
        #expect(automatic.appStore.phasedRelease == .requireConfigured)
        #expect(manual.steps.filter { $0.kind == .createAppStoreReviewSubmission || $0.kind == .addAppStoreReviewSubmissionItem || $0.kind == .submitAppStoreReview }.allSatisfy { $0.requiredEvidence.contains("authorization_id") })
    }

    @Test("App Store submission requires a supported TestFlight terminal producer")
    func appStoreTerminalProducerRequired() throws {
        let base = programmaticDraft(groups: [])
        let draft = ReleasePlanDraft(
            createdAt: base.createdAt, app: base.app, release: base.release,
            build: base.build, archive: base.archive, export: base.export,
            source: base.source, artifact: base.artifact,
            testFlight: .init(groups: [], betaReviewIntent: .none),
            appStore: .init(
                submission: .submit, platform: .iOS, releasePolicy: .manual,
                phasedRelease: .disabled,
                readiness: .init(
                    requiredLocales: ["en-US"], manualGates: [
                        .agreementsTaxAndBanking, .contentRights,
                        .finalStorefrontPreview, .firstProductionSubmission,
                    ]
                )
            )
        )
        #expect {
            _ = try ReleasePlanFactory.create(from: draft)
        } throws: { error in
            (error as? ReleasePlanValidationError)?.issues.contains(
                "App Store submission requires a supported TestFlight terminal producer"
            ) == true
        }
    }

    @Test("canonical encoding round-trips and retains exact bytes")
    func canonicalRoundTrip() throws {
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())
        let bytes = try CanonicalJSON.data(for: plan)
        let decoded = try ReleasePlanFile.decodePlan(bytes)
        #expect(decoded == plan)
        #expect(try CanonicalJSON.data(for: decoded) == bytes)
    }

    /// The strict key list only runs on JSON, so a strict-list field needs a test through `decodeDraft`.
    @Test("a draft carrying App Store screenshots survives the strict key list")
    func screenshotsAreAKnownDraftKey() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        var appStore = try #require(object["appStore"] as? [String: Any])
        appStore["screenshots"] = [[
            "locale": "zh-Hans",
            "displayType": "APP_IPHONE_67",
            "files": [[
                "fileName": "01.png",
                "path": "/absolute/01.png",
                "sha256": String(repeating: "a", count: 64),
            ]],
        ]]
        object["appStore"] = appStore
        let draft = try ReleasePlanFile.decodeDraft(
            JSONSerialization.data(withJSONObject: object)
        )
        #expect(draft.appStore.screenshots.count == 1)
        #expect(draft.appStore.screenshots.first?.displayType == "APP_IPHONE_67")
        #expect(draft.appStore.screenshots.first?.files.first?.fileName == "01.png")
    }

    @Test("draft screenshot JSON rejects unknown nested keys")
    func screenshotJSONShapeIsStrict() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        var appStore = try #require(object["appStore"] as? [String: Any])
        appStore["screenshots"] = [[
            "locale": "en-US",
            "displayType": "APP_IPHONE_67",
            "files": [[
                "fileName": "01.png",
                "path": "/absolute/01.png",
                "shaa256": String(repeating: "a", count: 64),
            ]],
        ]]
        object["appStore"] = appStore
        #expect {
            _ = try ReleasePlanFile.decodeDraft(
                JSONSerialization.data(withJSONObject: object)
            )
        } throws: { error in
            (error as? ReleasePlanValidationError)?.issues.contains(
                "unknown key at $.appStore.screenshots[0].files[0].shaa256"
            ) == true
        }
    }

    @Test("typed draft screenshot intent rejects ambiguous or unsafe files")
    func typedScreenshotIntentIsValidated() throws {
        let base = programmaticDraft()
        let screenshots = [
            ReleasePlan.AppStoreIntent.ScreenshotSet(
                locale: "en-US", displayType: "APP_IPHONE_67", files: [
                    .init(
                        fileName: "01.png", path: "/tmp/screens/../01.png",
                        sha256: String(repeating: "A", count: 64)
                    ),
                    .init(
                        fileName: "01.png", path: "/tmp/screens/01.png",
                        sha256: String(repeating: "a", count: 64)
                    ),
                ]
            ),
            ReleasePlan.AppStoreIntent.ScreenshotSet(
                locale: "en-US", displayType: "APP_IPHONE_67", files: [
                    .init(
                        fileName: "02.png", path: "/tmp/screens/02.png",
                        sha256: String(repeating: "b", count: 64)
                    ),
                ]
            ),
            ReleasePlan.AppStoreIntent.ScreenshotSet(
                locale: "zh-Hans", displayType: "APP_IPHONE_67", files: (1...11).map {
                    .init(fileName: "\($0).png", path: "/tmp/screens/\($0).png", sha256: String(repeating: "a", count: 64))
                }
            ),
        ]
        let draft = ReleasePlanDraft(
            createdAt: base.createdAt, app: base.app, release: base.release,
            build: base.build, archive: base.archive, export: base.export,
            source: base.source, artifact: base.artifact,
            testFlight: base.testFlight,
            appStore: .init(screenshots: screenshots)
        )
        #expect {
            _ = try ReleasePlanFactory.create(from: draft)
        } throws: { error in
            let issues = (error as? ReleasePlanValidationError)?.issues ?? []
            return issues.contains(where: { $0.contains("duplicates an existing locale/displayType target") })
                && issues.contains(where: { $0.contains("path must be normalized") })
                && issues.contains(where: { $0.contains("fileName duplicates") })
                && issues.contains(where: { $0.contains("canonical lowercase SHA-256") })
                && issues.contains(where: { $0.contains("between one and ten files") })
        }
    }

    @Test("unsupported schema fails closed")
    func unsupportedSchema() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object["schemaVersion"] = "7.0.0"
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect {
            _ = try ReleasePlanFile.decodeDraft(data)
        } throws: { error in
            guard let schema = error as? UnsupportedReleasePlanSchemaError else { return false }
            return schema.document == "draft"
                && schema.localizedDescription.contains("draft schema pellar/1.0.0")
                && schema.recoverySuggestion.contains("Author a new draft")
                && schema.recoverySuggestion.contains("do not relabel")
        }
    }

    @Test("older plans fail with one forward-only schema decision before shape errors")
    func olderPlanUsesForwardOnlyError() throws {
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())
        var object = try #require(
            JSONSerialization.jsonObject(with: CanonicalJSON.data(for: plan))
                as? [String: Any]
        )
        object["schemaVersion"] = "5.0.0"
        object["replayPolicy"] = ["mode": "legacy"]
        var steps = try #require(object["steps"] as? [[String: Any]])
        steps[0]["preconditions"] = ["legacy"]
        object["steps"] = steps

        #expect {
            _ = try ReleasePlanFile.decodePlan(
                JSONSerialization.data(withJSONObject: object)
            )
        } throws: { error in
            guard let schema = error as? UnsupportedReleasePlanSchemaError else { return false }
            return schema.document == "plan"
                && schema.localizedDescription.contains("(current pellar/1.0.0)")
                && schema.recoverySuggestion.contains("tool version that created")
                && schema.recoverySuggestion.contains("do not edit or regenerate")
        }
    }

    @Test("export options cannot collide with Xcode's generated export options")
    func exportOptionsAvoidGeneratedOutput() {
        #expect {
            _ = try ReleasePlanFactory.create(
                from: programmaticDraft(
                    artifactPath: "/tmp/release/PellarSample.ipa",
                    exportOptionsPath: "/tmp/release/ExportOptions.plist"
                )
            )
        } throws: { error in
            (error as? ReleasePlanValidationError)?.issues.contains(
                "export.optionsPath must not collide with Xcode's generated ExportOptions.plist"
            ) == true
        }
    }

    @Test("legacy v1 final-SHA draft is rejected instead of guessed or migrated")
    func legacyFinalSHADraftRejected() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object["schemaVersion"] = "1.0.0"
        var artifact = try #require(object["artifact"] as? [String: Any])
        artifact.removeValue(forKey: "bundleIdentifier")
        artifact.removeValue(forKey: "marketingVersion")
        artifact.removeValue(forKey: "build")
        artifact["sha256"] = String(repeating: "a", count: 64)
        object["artifact"] = artifact
        #expect {
            _ = try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
        } throws: { error in
            guard let schema = error as? UnsupportedReleasePlanSchemaError else { return false }
            return schema.schemaVersion == "1.0.0"
                && schema.document == "draft"
                && schema.recoverySuggestion.contains("Author a new draft")
        }
    }

    @Test("dirty source fails closed")
    func dirtySource() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        var source = try #require(object["source"] as? [String: Any])
        source["dirty"] = true
        object["source"] = source
        let draft = try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFactory.create(from: draft)
        }
    }

    @Test("source and artifact commit mismatch fails closed")
    func sourceMismatch() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        var artifact = try #require(object["artifact"] as? [String: Any])
        artifact["sourceCommit"] = "ffffffffffffffffffffffffffffffffffffffff"
        object["artifact"] = artifact
        let draft = try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFactory.create(from: draft)
        }
    }

    @Test("uppercase artifact source commit is not a second canonical representation")
    func uppercaseArtifactCommit() {
        let draft = programmaticDraft(
            artifactSourceCommit: "0123456789ABCDEF0123456789ABCDEF01234567"
        )
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFactory.create(from: draft)
        }
    }

    @Test("duplicate group IDs are ambiguous and rejected")
    func duplicateGroups() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        var testFlight = try #require(object["testFlight"] as? [String: Any])
        testFlight["groups"] = [
            ["id": "g1", "audience": "internal", "distribution": "automatic"],
            ["id": "g1", "audience": "internal", "distribution": "automatic"],
        ]
        object["testFlight"] = testFlight
        let draft = try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFactory.create(from: draft)
        }
    }

    @Test("group IDs with surrounding whitespace fail closed")
    func whitespaceGroup() {
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFactory.create(
                from: programmaticDraft(groups: [
                    .init(id: " internal-beta", audience: .internal, distribution: .automatic)
                ])
            )
        }
    }

    @Test("group set has one canonical ascending representation")
    func canonicalGroupOrder() throws {
        let canonical = try ReleasePlanFactory.create(
            from: programmaticDraft(groups: [
                .init(id: "external", audience: .external, distribution: .manual),
                .init(id: "internal", audience: .internal, distribution: .automatic),
            ])
        )
        #expect(!canonical.planHash.isEmpty)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFactory.create(
                from: programmaticDraft(groups: [
                    .init(id: "internal", audience: .internal, distribution: .automatic),
                    .init(id: "external", audience: .external, distribution: .manual),
                ])
            )
        }
    }

    @Test("empty TestFlight group set remains valid for later App Store-only plans")
    func emptyGroupsAllowed() throws {
        let plan = try ReleasePlanFactory.create(from: programmaticDraft(groups: []))
        #expect(!plan.steps.contains(where: { $0.kind == .distributeTestFlight }))
        #expect(plan.steps.contains(where: { $0.kind == .submitBetaReview }))
    }

    @Test("review login is explicit, Keychain-only, and never silently defaulted")
    func reviewRuntimeLoginLocator() throws {
        func draft(
            _ locator: ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator
        ) -> ReleasePlanDraft {
            let base = programmaticDraft()
            return ReleasePlanDraft(
                createdAt: base.createdAt,
                app: base.app,
                release: base.release,
                build: base.build,
                archive: base.archive,
                export: base.export,
                source: base.source,
                artifact: base.artifact,
                testFlight: .init(
                    groups: base.testFlight.groups,
                    betaReviewIntent: .submit,
                    reviewNotes: base.testFlight.reviewNotes,
                    reviewContact: base.testFlight.reviewContact,
                    whatToTest: base.testFlight.whatToTest,
                    reviewAccess: .init(
                        demoAccountRequired: true,
                        demoAccountName: "review@example.com",
                        runtimeLogin: locator
                    )
                )
            )
        }

        _ = try ReleasePlanFactory.create(
            from: draft(.init(scheme: .keychain, identifier: "com.example.PellarSample.review"))
        )
        for locator in [
            ReleasePlan.TestFlightIntent.ReviewAccess.RuntimeLoginLocator(
                scheme: .keychain, identifier: "https://example.com/login"
            ),
            .init(scheme: .keychain, identifier: " has.space.identifier "),
            .init(scheme: .keychain, identifier: "data:base64,AAAA"),
            .init(scheme: .keychain, identifier: "actual-password"),
        ] {
            #expect(throws: ReleasePlanValidationError.self) {
                _ = try ReleasePlanFactory.create(from: draft(locator))
            }
        }

        // A plan never gains a credential reference or account it was not authored with.
        let bare = ReleasePlan.TestFlightIntent.ReviewAccess(demoAccountRequired: true)
        #expect(bare.runtimeLogin == nil)
        #expect(bare.demoAccountName == nil)
        #expect(throws: ReleasePlanValidationError.self) {
            let base = programmaticDraft()
            _ = try ReleasePlanFactory.create(from: ReleasePlanDraft(
                createdAt: base.createdAt, app: base.app, release: base.release,
                build: base.build, archive: base.archive, export: base.export,
                source: base.source, artifact: base.artifact,
                testFlight: .init(
                    groups: base.testFlight.groups, betaReviewIntent: .submit,
                    reviewNotes: base.testFlight.reviewNotes,
                    reviewContact: base.testFlight.reviewContact,
                    whatToTest: base.testFlight.whatToTest,
                    reviewAccess: bare
                )
            ))
        }
        // Without the name, ASC read-back equality has nothing to compare against.
        #expect(throws: ReleasePlanValidationError.self) {
            let base = programmaticDraft()
            _ = try ReleasePlanFactory.create(from: ReleasePlanDraft(
                createdAt: base.createdAt, app: base.app, release: base.release,
                build: base.build, archive: base.archive, export: base.export,
                source: base.source, artifact: base.artifact,
                testFlight: .init(
                    groups: base.testFlight.groups, betaReviewIntent: .submit,
                    reviewNotes: base.testFlight.reviewNotes,
                    reviewContact: base.testFlight.reviewContact,
                    whatToTest: base.testFlight.whatToTest,
                    reviewAccess: .init(
                        demoAccountRequired: true,
                        runtimeLogin: ReleasePlan.TestFlightIntent.ReviewAccess
                            .keychainLocator(for: "com.example.PellarSample")
                    )
                )
            ))
        }
    }

    @Test("review Keychain service belongs to the exact Bundle ID")
    func appScopedReviewKeychainLocator() {
        let a = ReleasePlan.TestFlightIntent.ReviewAccess
            .keychainLocator(for: "com.example.PellarSample")
        let b = ReleasePlan.TestFlightIntent.ReviewAccess
            .keychainLocator(for: "com.example.PellarSecondSample")
        #expect(a.identifier != b.identifier)
        #expect(a.identifier == "com.pellar.review.com.example.PellarSample")
        #expect(b.identifier == "com.pellar.review.com.example.PellarSecondSample")
    }

    @Test("review notes enforce Apple's 4,000-character limit")
    func reviewNotesLimit() throws {
        _ = try ReleasePlanFactory.create(
            from: programmaticDraft(reviewNotes: String(repeating: "a", count: 4_000))
        )
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFactory.create(
                from: programmaticDraft(reviewNotes: String(repeating: "a", count: 4_001))
            )
        }
    }

    @Test("programmatic drafts cannot bypass secret scanning in notes or paths")
    func programmaticSecretsForbidden() {
        for draft in [
            programmaticDraft(reviewNotes: "temporary bearer eyJabc.def.ghi"),
            programmaticDraft(artifactPath: "/tmp/eyJabc.def.ghi/PellarSample.ipa"),
        ] {
            #expect(throws: ReleasePlanValidationError.self) {
                _ = try ReleasePlanFactory.create(from: draft)
            }
        }
    }

    @Test("unknown secret-bearing keys are rejected before Codable can ignore them")
    func secretsForbidden() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object["accessToken"] = "eyJabc.def.ghi"
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFile.decodeDraft(data)
        }
    }

    @Test("unknown non-secret keys are also ambiguous and rejected")
    func unknownKeysForbidden() throws {
        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object["releaseEnvironment"] = "production"
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFile.decodeDraft(data)
        }
    }

    @Test("every irreversible step has a verifiable postcondition and evidence")
    func irreversiblePostconditions() throws {
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())
        let irreversible = plan.steps.filter(\.irreversible)
        #expect(!irreversible.isEmpty)
        #expect(irreversible.allSatisfy { !$0.advisoryPostcondition.isEmpty })
        // requiredEvidence is the enforced half: the journal will not seal success without it.
        #expect(irreversible.allSatisfy { !$0.requiredEvidence.isEmpty })
    }

    @Test("plan binds expected identity while journal fingerprint binds actual bytes")
    func twoPhaseArtifactBinding() throws {
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())
        #expect(plan.schemaVersion == ReleasePlan.currentSchemaVersion)
        #expect(plan.artifact.path == "/tmp/pellar-export/PellarSample-1.8.0-12.ipa")
        #expect(
            plan.steps.first(where: { $0.kind == .validateArtifact })?.requiredEvidence
                == ReleaseArtifactFingerprint.evidenceKeys
        )
        let fingerprint = ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: String(repeating: "a", count: 64),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )
        try fingerprint.validate(against: plan)
        #expect(try ReleaseArtifactFingerprint(evidence: fingerprint.evidence) == fingerprint)

        let changed = ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: String(repeating: "b", count: 64),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: "13",
            planHash: plan.planHash
        )
        #expect(throws: ReleasePlanValidationError.self) {
            try changed.validate(against: plan)
        }

        let uppercaseSHA = ReleaseArtifactFingerprint(
            path: plan.artifact.path,
            sha256: String(repeating: "A", count: 64),
            sourceCommit: plan.source.commit,
            bundleIdentifier: plan.app.bundleIdentifier,
            marketingVersion: plan.release.marketingVersion,
            build: plan.release.build,
            planHash: plan.planHash
        )
        #expect(throws: ReleasePlanValidationError.self) {
            try uppercaseSHA.validate(against: plan)
        }

        var incompleteEvidence = fingerprint.evidence
        incompleteEvidence.removeValue(forKey: "artifact_sha256")
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleaseArtifactFingerprint(evidence: incompleteEvidence)
        }
    }

    @Test("archive and export taxonomy supports clean build or prebuilt adoption")
    func executionPaths() throws {
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())
        #expect(Set(ReleaseArtifactExecutionPath.allCases.map(\.rawValue)) == ["clean_build", "prebuilt_adoption"])
        #expect(plan.steps[0].requiredEvidence.contains("execution_path"))
        #expect(plan.steps[1].requiredEvidence.contains("execution_path"))
        #expect(plan.steps[2].advisoryPostcondition == "artifact_fingerprint_bound_to_plan")
        #expect(plan.steps[3].advisoryPreconditions == ["artifact_fingerprint_bound_to_plan"])
    }

    @Test("tampered artifact expectation invalidates the bound plan hash")
    func artifactChanged() throws {
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())
        var object = try #require(
            JSONSerialization.jsonObject(with: CanonicalJSON.data(for: plan)) as? [String: Any])
        var artifact = try #require(object["artifact"] as? [String: Any])
        artifact["build"] = "13"
        object["artifact"] = artifact
        let tampered = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ReleasePlanFile.decodePlan(tampered)
        }
    }

    @Test("direct validate and write reject secret-bearing Codable plans")
    func publicBoundariesRejectSecrets() throws {
        let valid = try ReleasePlanFactory.create(from: fixtureDraft())
        var object = try #require(
            JSONSerialization.jsonObject(with: CanonicalJSON.data(for: valid)) as? [String: Any]
        )
        var testFlight = try #require(object["testFlight"] as? [String: Any])
        testFlight["reviewNotes"] = "bearer eyJabc.def.ghi"
        object["testFlight"] = testFlight
        let bypassed = try JSONDecoder().decode(
            ReleasePlan.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        #expect {
            try ReleasePlanFactory.validate(bypassed)
        } throws: { error in
            (error as? ReleasePlanValidationError)?.issues.contains(where: {
                $0.contains("secret-like value")
            }) == true
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "secret-plan-\(UUID().uuidString).json"
        )
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: ReleasePlanValidationError.self) {
            try ReleasePlanFile.write(bypassed, to: url)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("atomic persistence is idempotent but never overwrites different content")
    func immutablePersistence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "plan-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("release-plan.json")
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())
        try ReleasePlanFile.write(plan, to: url)
        try ReleasePlanFile.write(plan, to: url)
        try Data("different".utf8).write(to: directory.appendingPathComponent("different.txt"))

        var object = try #require(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object["createdAt"] = "2026-08-08T00:00:01Z"
        let otherDraft = try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
        let otherPlan = try ReleasePlanFactory.create(from: otherDraft)
        #expect(throws: ReleasePlanValidationError.self) {
            try ReleasePlanFile.write(otherPlan, to: url)
        }
    }

    /// A plan carries the review contact's personal details, like the draft.
    @Test("a persisted plan is private, like the draft it came from")
    func persistedPlanIsPrivate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "plan-mode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("release-plan.json")

        try ReleasePlanFile.write(try ReleasePlanFactory.create(from: fixtureDraft()), to: url)

        let mode = try #require(
            FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        )
        #expect(mode.int16Value == 0o600)
    }

    /// An identical replay is otherwise a no-op, so a 0644 plan on disk would stay world-readable.
    @Test("replaying an identical plan narrows one an older build left readable")
    func replayNarrowsLegacyPlan() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "plan-legacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("release-plan.json")
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())

        try ReleasePlanFile.write(plan, to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try ReleasePlanFile.write(plan, to: url)

        let mode = try #require(
            FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        )
        #expect(mode.int16Value == 0o600)
    }

    /// Comparing bytes alone would follow the link and accept an attacker's file as the plan.
    @Test("a symlink at the plan path is refused even when its target matches")
    func symlinkIsNotAnImmutablePlan() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "plan-symlink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try ReleasePlanFactory.create(from: fixtureDraft())

        let target = directory.appendingPathComponent("elsewhere.json")
        try CanonicalJSON.data(for: plan).write(to: target)
        let url = directory.appendingPathComponent("release-plan.json")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        #expect(throws: ReleasePlanValidationError.self) {
            try ReleasePlanFile.write(plan, to: url)
        }
    }

    @Test("plan reads refuse a symlink or an oversized file; a missing plan is a no-such-file error")
    func boundedNoFollowPlanRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("plan-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appendingPathComponent("plan.json"), link = directory.appendingPathComponent("link.json")
        try CanonicalJSON.data(for: try ReleasePlanFactory.create(from: fixtureDraft())).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let oversized = directory.appendingPathComponent("oversized.json")
        try Data(repeating: 0x20, count: 4 * 1_024 * 1_024 + 1).write(to: oversized)

        _ = try ReleasePlanFile.readPlan(at: real)
        #expect(throws: ReleasePlanValidationError.self) { try ReleasePlanFile.readPlan(at: link) }
        #expect(throws: ReleasePlanValidationError.self) { try ReleasePlanFile.readDraft(at: oversized) }
        let missing = #expect(throws: CocoaError.self) {
            try ReleasePlanFile.readPlan(at: directory.appendingPathComponent("missing.json"))
        }
        #expect(missing?.code == .fileReadNoSuchFile)
    }

    @Test("streaming artifact SHA-256 matches the known digest")
    func artifactHash() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "artifact-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        #expect(
            try ArtifactHashing.sha256(of: url)
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test("canonical JSON keeps booleans distinct from integer numbers")
    func canonicalBooleanAndInteger() throws {
        struct Mixed: Codable { let enabled: Bool; let count: Int }
        let encoded = try CanonicalJSON.string(for: Mixed(enabled: true, count: 1))
        #expect(encoded == #"{"count":1,"enabled":true}"#)
        #expect(encoded != #"{"count":1,"enabled":1}"#)
    }

    @Test("tree hashing fails closed when directory enumeration reports an IO error")
    func treeEnumerationFailure() throws {
        struct ForcedFailure: ArtifactTreeEnumerating {
            func entries(at root: URL) throws -> [ArtifactTreeEntry] {
                throw ReleasePlanValidationError(issues: ["forced enumerator IO failure"])
            }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tree-enumerator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("partial".utf8).write(to: root.appendingPathComponent("visible"))
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ArtifactHashing.sha256Tree(of: root, enumerator: ForcedFailure())
        }
    }

    @Test("tree hashing includes internal symlinks but rejects escaping and dangling targets")
    func treeSymlinkConfinement() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("tree-symlinks-\(UUID().uuidString)", isDirectory: true)
        let root = parent.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try Data("payload".utf8).write(to: root.appendingPathComponent("payload.bin"))
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("payload-link").path,
            withDestinationPath: "payload.bin"
        )
        let first = try ArtifactHashing.sha256Tree(of: root)
        #expect(first == (try ArtifactHashing.sha256Tree(of: root)))

        let outside = parent.appendingPathComponent("outside.bin")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("escaping-link").path,
            withDestinationPath: outside.path
        )
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ArtifactHashing.sha256Tree(of: root)
        }
        try FileManager.default.removeItem(at: root.appendingPathComponent("escaping-link"))

        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("dangling-link").path,
            withDestinationPath: "missing.bin"
        )
        #expect(throws: ReleasePlanValidationError.self) {
            _ = try ArtifactHashing.sha256Tree(of: root)
        }
    }
}
