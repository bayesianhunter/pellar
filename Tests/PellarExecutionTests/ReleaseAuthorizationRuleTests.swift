import PellarCore
@testable import PellarExecution
import Foundation
import Testing

/// Plans that between them contain every grant action, and a binding value
/// for each key that the validator accepts on a fresh journal.
struct AuthorizationRuleFixtures {
    static let runID = "11111111-2222-4333-8444-555555555555"
    static let authorizedAt = "2026-08-08T00:00:00Z"

    let root: URL
    let submission: AppStoreSubmissionAuthorization

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "authorization-rules-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        submission = try AppStoreReleaseAdapterTests().submissionAuth(plan: try AppStoreFixtures.plan())
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    /// TestFlight delivery, every store-authoring step and a manual App Store release.
    func fullPlan() throws -> ReleasePlan {
        let base = try AppStoreFixtures.plan(phased: .requireConfigured, externalBeta: true)
        let screenshot = root.appendingPathComponent("a.png")
        try Data("one".utf8).write(to: screenshot)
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
                readiness: base.appStore.readiness,
                localizations: [.init(locale: "en-US", whatsNew: "Stability improvements.")],
                listing: [.init(locale: "en-US", subtitle: "Track. Plan. Train.")],
                screenshots: [.init(locale: "en-US", displayType: "APP_IPHONE_67", files: [.init(
                    fileName: "a.png", path: screenshot.path,
                    sha256: try AppStoreScreenshotChecksum.sha256(path: screenshot.path)
                )])],
                metadataAuthoring: .enabled,
                reviewDetail: try AppStoreFixtures.authoringPlan().appStore.reviewDetail,
                usesNonExemptEncryption: false
            )
        ))
    }

    func journal(for plan: ReleasePlan) throws -> ReleaseJournal {
        let directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try ReleaseJournalStore(url: directory.appendingPathComponent("run.jsonl"))
            .start(plan: plan, runID: Self.runID, at: AppStoreFixtures.now)
    }

    func entry(
        _ action: ReleaseAuthorizationAction, stepIDs: [String],
        binding: ReleaseAuthorizationArtifact.Binding = .init(),
        expiresAt: String = "2026-08-09T00:00:00Z"
    ) -> ReleaseAuthorizationArtifact.Entry {
        .init(
            authorizationID: "grant-\(action.rawValue)", action: action, stepIDs: stepIDs,
            confirmationText: "Authorize \(action.rawValue)?", authorizedAt: Self.authorizedAt,
            expiresAt: expiresAt, binding: binding
        )
    }

    /// The issues the validator raises, or an empty list when it accepts the grant.
    func issues(
        _ entry: ReleaseAuthorizationArtifact.Entry, plan: ReleasePlan, journal: ReleaseJournal
    ) -> [String] {
        let artifact = ReleaseAuthorizationArtifact(
            planHash: plan.planHash, runID: journal.runID, authorizations: [entry]
        )
        do {
            _ = try ReleaseAuthorizationBundle.validated(
                artifact: artifact, plan: plan, journalEvents: journal.events, now: { AppStoreFixtures.now }
            )
            return []
        } catch let error as ReleasePlanValidationError {
            return error.issues
        } catch {
            return ["\(error)"]
        }
    }

    /// A binding with exactly `keys`, each holding the value a valid grant for `action` carries.
    func binding(
        _ keys: [String], action: ReleaseAuthorizationAction, stepIDs: [String], plan: ReleasePlan
    ) throws -> ReleaseAuthorizationArtifact.Binding {
        var object: [String: JSONValue] = [:]
        for key in keys { object[key] = try validValue(key, action: action, stepIDs: stepIDs, plan: plan) }
        return try JSONDecoder().decode(
            ReleaseAuthorizationArtifact.Binding.self, from: CanonicalJSON.data(for: JSONValue.object(object))
        )
    }

    /// Every binding key, each with a well-typed value.
    func everyKeyBinding() throws -> [String: JSONValue] {
        let binding = ReleaseAuthorizationArtifact.Binding(
            artifactSHA256: Self.hex("a"), adoptExistingBuildUploadID: "upload-0",
            buildUploadID: "upload-1", buildID: "build-1", targetIDs: ["external-1"],
            metadataSHA256: Self.hex("b"), snapshot: submission.snapshot,
            releasePolicyHash: Self.hex("c"), acknowledgedManualGates: [],
            baselineReviewSubmissionIDs: [], adoptReviewSubmissionID: "submission-0",
            firstProductionSubmissionAcknowledged: true,
            testFlightTerminalEvidence: submission.testFlightTerminalEvidence,
            appStoreVersionID: "version-1", reviewSubmissionID: "submission-1",
            releaseSideEffectsAcknowledged: true, marketingVersion: "1.8.0", platform: "IOS",
            releaseType: "MANUAL", localizationLocales: ["en-US"],
            listingTargets: ["app_info": "info-1"], listingCreateLocales: ["en-US"], usesNonExemptEncryption: false,
            phasedReleaseState: "ACTIVE", screenshotTargets: ["en-US/APP_IPHONE_67"],
            screenshotSHA256: Self.hex("d"), readinessSealSHA256: Self.hex("e")
        )
        guard case .object(let object) = try JSONDecoder().decode(
            JSONValue.self, from: CanonicalJSON.data(for: binding)
        ) else { throw ReleasePlanValidationError(issues: ["binding is not an object"]) }
        return object
    }

    private static func hex(_ character: Character) -> String { String(repeating: character, count: 64) }

    private func json(_ value: some Encodable) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: CanonicalJSON.data(for: value))
    }

    private func validValue(
        _ key: String, action: ReleaseAuthorizationAction, stepIDs: [String], plan: ReleasePlan
    ) throws -> JSONValue {
        let store = plan.appStore
        switch key {
        case "artifactSHA256": return .string(Self.hex("a"))
        case "buildUploadID": return .string("upload-1")
        case "buildID": return .string("build-1")
        case "targetIDs":
            let targets = action == .assignBetaGroups
                ? plan.manualBetaGroupIDs(distributionStepID: stepIDs.first)
                : [plan.app.id, "build-1"].sorted()
            return .array(targets.map(JSONValue.string))
        case "metadataSHA256":
            switch action {
            case .syncBetaReviewMetadata: return .string(try CanonicalJSON.sha256(of: plan.testFlight))
            case .syncAppStoreLocalizations: return .string(try CanonicalJSON.sha256(of: store.localizations))
            case .syncAppStoreListing: return .string(try CanonicalJSON.sha256(of: store.listing))
            default: return .string(try CanonicalJSON.sha256(of: store.reviewDetail))
            }
        case "snapshot": return try json(submission.snapshot)
        case "readinessSealSHA256": return .string(Self.hex("e"))
        case "releasePolicyHash": return .string(try CanonicalJSON.sha256(of: store))
        case "acknowledgedManualGates": return try json(submission.acknowledgedManualGates)
        case "baselineReviewSubmissionIDs": return try json(submission.baselineReviewSubmissionIDs)
        case "testFlightTerminalEvidence": return try json(submission.testFlightTerminalEvidence)
        case "firstProductionSubmissionAcknowledged": return .bool(true)
        case "appStoreVersionID": return .string("version-1")
        case "reviewSubmissionID": return .string("submission-1")
        case "releaseSideEffectsAcknowledged": return .bool(true)
        case "marketingVersion": return .string(plan.release.marketingVersion)
        case "platform": return .string(store.platform.rawValue)
        case "releaseType": return .string(store.releasePolicy.ascReleaseType)
        case "localizationLocales":
            let locales = action == .syncAppStoreListing ? store.listing.map(\.locale) : store.localizations.map(\.locale)
            return .array(locales.sorted().map(JSONValue.string))
        case "usesNonExemptEncryption": return store.usesNonExemptEncryption.map(JSONValue.bool) ?? .null
        case "phasedReleaseState": return .string("ACTIVE")
        case "screenshotTargets":
            return .array(store.screenshots.map { "\($0.locale)/\($0.displayType)" }.sorted().map(JSONValue.string))
        case "screenshotSHA256": return .string(try CanonicalJSON.sha256(of: store.screenshots))
        default: throw ReleasePlanValidationError(issues: ["no fixture value for \(key)"])
        }
    }
}

@Suite("release authorization rules")
struct ReleaseAuthorizationRuleTests {
    private struct TemplateEntry {
        let action: ReleaseAuthorizationAction
        let stepIDs: [String]
        let reviewedBindingKeys: [String]
        let knownBindingKeys: [String]

        init(_ value: JSONValue) throws {
            guard case .object(let entry) = value,
                  case .string(let rawAction)? = entry["action"],
                  let action = ReleaseAuthorizationAction(rawValue: rawAction),
                  case .array(let steps)? = entry["stepIDs"],
                  case .array(let fields)? = entry["requiredReviewFields"],
                  case .object(let known)? = entry["knownBinding"]
            else { throw ReleasePlanValidationError(issues: ["malformed template entry"]) }
            self.action = action
            stepIDs = steps.compactMap { if case .string(let id) = $0 { id } else { nil } }
            reviewedBindingKeys = fields.compactMap {
                guard case .string(let field) = $0, field.hasPrefix("binding.") else { return nil }
                return String(field.dropFirst("binding.".count))
            }
            knownBindingKeys = known.keys.sorted()
        }
    }

    private func templateEntries(
        plan: ReleasePlan, journal: ReleaseJournal
    ) throws -> [TemplateEntry] {
        try ReleaseAuthorizationTemplate.entries(
            plan: plan, journal: journal, state: ReleaseMachineProjection.state(for: plan, journal: journal)
        ).map(TemplateEntry.init)
    }

    @Test("a grant holding exactly the template's fields is accepted, and dropping any of them is refused")
    func templateAndValidatorCoverTheSameFields() throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let plan = try fixtures.fullPlan()
        let journal = try fixtures.journal(for: plan)
        let entries = try templateEntries(plan: plan, journal: journal)
        #expect(Set(entries.map(\.action)) == Set(ReleaseAuthorizationAction.allCases))

        for entry in entries {
            let allowed = entry.action.rule.allowedKeys
            #expect(Set(entry.reviewedBindingKeys).isSubset(of: allowed), "\(entry.action)")
            #expect(Set(entry.knownBindingKeys).isSubset(of: allowed), "\(entry.action)")
            let binding = try fixtures.binding(
                entry.reviewedBindingKeys, action: entry.action, stepIDs: entry.stepIDs, plan: plan
            )
            let grant = fixtures.entry(entry.action, stepIDs: entry.stepIDs, binding: binding)
            #expect(fixtures.issues(grant, plan: plan, journal: journal) == [], "\(entry.action)")

            // Required only once readiness was re-sealed; this journal has no seal.
            for key in entry.reviewedBindingKeys where key != "readinessSealSHA256" {
                let partial = try fixtures.binding(
                    entry.reviewedBindingKeys.filter { $0 != key },
                    action: entry.action, stepIDs: entry.stepIDs, plan: plan
                )
                let issues = fixtures.issues(
                    fixtures.entry(entry.action, stepIDs: entry.stepIDs, binding: partial),
                    plan: plan, journal: journal
                )
                #expect(!issues.isEmpty, "\(entry.action) accepted a grant without \(key)")
            }
        }
    }

    @Test("a remote build selected without an upload record is neither asked for nor bound to a Build Upload ID")
    func remoteBuildWithoutUploadBindsNoUploadID() throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let plan = try RemoteBuildAdoptionTests.plan()
        #expect(plan.remoteBuild?.buildUploadID == nil)
        let journal = try fixtures.journal(for: plan)

        for entry in try templateEntries(plan: plan, journal: journal)
        where entry.action.rule.reviewedKeys.contains("buildUploadID") {
            #expect(!entry.reviewedBindingKeys.contains("buildUploadID"), "\(entry.action)")
            let binding = try fixtures.binding(
                entry.reviewedBindingKeys, action: entry.action, stepIDs: entry.stepIDs, plan: plan
            )
            #expect(fixtures.issues(
                fixtures.entry(entry.action, stepIDs: entry.stepIDs, binding: binding), plan: plan, journal: journal
            ) == [], "\(entry.action)")
            let withUpload = try fixtures.binding(
                entry.reviewedBindingKeys + ["buildUploadID"], action: entry.action, stepIDs: entry.stepIDs, plan: plan
            )
            #expect(!fixtures.issues(
                fixtures.entry(entry.action, stepIDs: entry.stepIDs, binding: withUpload), plan: plan, journal: journal
            ).isEmpty, "\(entry.action)")
        }
    }

    @Test("the shape check refuses exactly the binding keys outside each action's rule")
    func shapeCheckRefusesKeysOutsideTheRule() throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let everyKey = try fixtures.everyKeyBinding()
        for action in ReleaseAuthorizationAction.allCases {
            let artifact: JSONValue = .object([
                "schemaVersion": .string(ReleaseAuthorizationArtifact.currentSchemaVersion),
                "planHash": .string(String(repeating: "f", count: 64)),
                "authorizations": .array([.object([
                    "authorizationID": .string("grant"), "action": .string(action.rawValue),
                    "stepIDs": .array([]), "confirmationText": .string("Authorize?"),
                    "authorizedAt": .string(AuthorizationRuleFixtures.authorizedAt),
                    "expiresAt": .string("2026-08-09T00:00:00Z"), "binding": .object(everyKey),
                ])]),
            ])
            var refused: Set<String> = []
            do {
                try ReleaseAuthorizationArtifactFile.validateSerializedInput(CanonicalJSON.data(for: artifact))
            } catch let error as ReleasePlanValidationError {
                let prefix = "unknown key at $.authorizations[0].binding."
                refused = Set(error.issues.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
            }
            #expect(refused == Set(everyKey.keys).subtracting(action.rule.allowedKeys), "\(action)")
        }
    }

    @Test("an assign_beta_groups grant naming no step is refused instead of trapping")
    func assignGrantWithoutStepsIsRefused() throws {
        let fixtures = try AuthorizationRuleFixtures()
        defer { fixtures.cleanUp() }
        let plan = try fixtures.fullPlan()
        let grant = fixtures.entry(.assignBetaGroups, stepIDs: [], binding: .init(
            buildUploadID: "upload-1", buildID: "build-1", targetIDs: ["external-1"]
        ))
        let issues = fixtures.issues(grant, plan: plan, journal: try fixtures.journal(for: plan))
        #expect(issues.contains("authorization grant-assign_beta_groups must bind the exact canonical step set for assign_beta_groups"))
    }
}
