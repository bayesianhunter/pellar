import Foundation

/// Draft rules shared by plan creation and sealed-plan validation. Issue order is output.
extension ReleasePlanFactory {
    static func validateDraft(
        _ draft: ReleasePlanDraft,
        predecessor: ReleasePlan.PromotionPredecessor?, remoteBuild: RemoteBuildReference? = nil
    ) -> [String] {
        let checks: [[String]] = [
            schemaVersionIssues(draft),
            requiredFieldIssues(draft),
            localPathIssues(draft),
            releaseIdentityIssues(draft),
            sourceIssues(draft),
            artifactIdentityIssues(draft),
            draft.appStore.copyForward.map {
                copyForwardIssues($0, marketingVersion: draft.release.marketingVersion)
            } ?? [],
            readinessOrderingIssues(draft.appStore.readiness),
            promotionIntentIssues(draft, predecessor: predecessor),
            metadataAuthoringIssues(draft.appStore),
            storeCopyIssues(draft.appStore),
            appStoreSubmissionIssues(draft, predecessor: predecessor, remoteBuild: remoteBuild),
            testFlightGroupIssues(draft.testFlight),
            betaReviewIssues(draft.testFlight),
        ]
        if let hash = draft.export.generatedOptionsSHA256,
           hash.utf8.count != 64 || !hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            return checks.flatMap { $0 } + ["export.generatedOptionsSHA256 must be a lowercase SHA-256 digest"]
        }
        return checks.flatMap { $0 }
    }

    private static func schemaVersionIssues(_ draft: ReleasePlanDraft) -> [String] {
        guard draft.schemaVersion != ReleasePlan.currentSchemaVersion else { return [] }
        return ["unsupported schemaVersion \(draft.schemaVersion); expected \(ReleasePlan.currentSchemaVersion)"]
    }

    private static func requiredFieldIssues(_ draft: ReleasePlanDraft) -> [String] {
        let required: [(String, String)] = [
            ("createdAt", draft.createdAt),
            ("app.id", draft.app.id),
            ("app.bundleIdentifier", draft.app.bundleIdentifier),
            ("release.marketingVersion", draft.release.marketingVersion),
            ("release.build", draft.release.build),
            ("build.scheme", draft.build.scheme),
            ("build.configuration", draft.build.configuration),
            ("archive.path", draft.archive.path),
            ("export.optionsPath", draft.export.optionsPath),
            ("source.commit", draft.source.commit),
            ("artifact.path", draft.artifact.path),
            ("artifact.sourceCommit", draft.artifact.sourceCommit),
            ("artifact.bundleIdentifier", draft.artifact.bundleIdentifier),
            ("artifact.marketingVersion", draft.artifact.marketingVersion),
            ("artifact.build", draft.artifact.build),
        ]
        return required
            .filter { $0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { "\($0.0) is required" }
    }

    private static func localPathIssues(_ draft: ReleasePlanDraft) -> [String] {
        var issues: [String] = []
        let paths = [
            ("archive.path", draft.archive.path),
            ("export.optionsPath", draft.export.optionsPath),
            ("artifact.path", draft.artifact.path),
        ]
        for (name, path) in paths where !path.hasPrefix("/") {
            issues.append("\(name) must be absolute")
        }
        for (name, path) in paths
        where path.hasPrefix("/") && URL(fileURLWithPath: path).standardized.path != path {
            issues.append("\(name) must be normalized without . or .. components")
        }
        if draft.export.optionsPath.hasPrefix("/"), draft.artifact.path.hasPrefix("/") {
            let exportDirectory = URL(fileURLWithPath: draft.artifact.path)
                .deletingLastPathComponent().standardized.path
            let generatedOptionsPath = URL(fileURLWithPath: exportDirectory)
                .appendingPathComponent("ExportOptions.plist").standardized.path
            if draft.export.optionsPath == generatedOptionsPath {
                issues.append(
                    "export.optionsPath must not collide with Xcode's generated ExportOptions.plist"
                )
            }
        }
        return issues
    }

    private static func releaseIdentityIssues(_ draft: ReleasePlanDraft) -> [String] {
        var issues: [String] = []
        if ISO8601DateFormatter().date(from: draft.createdAt) == nil {
            issues.append("createdAt must be an unambiguous ISO-8601 timestamp")
        }
        let versionComponents = draft.release.marketingVersion.split(
            separator: ".", omittingEmptySubsequences: false)
        if versionComponents.isEmpty || versionComponents.count > 3
            || !versionComponents.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) })
        {
            issues.append("release.marketingVersion must contain one to three numeric components")
        }
        if Int(draft.release.build).map({ $0 > 0 }) != true {
            issues.append("release.build must be a positive integer string")
        }
        return issues
    }

    private static func sourceIssues(_ draft: ReleasePlanDraft) -> [String] {
        var issues: [String] = []
        if (try? draft.source.repository.validated()) == nil {
            issues.append("source.repository must be a canonical repository identity")
        }
        let commit = draft.source.commit.lowercased()
        if ![40, 64].contains(commit.count) || !commit.allSatisfy({ $0.isHexDigit }) {
            issues.append("source.commit must be an unambiguous full Git object ID")
        }
        if draft.source.commit != commit {
            issues.append("source.commit must use canonical lowercase hexadecimal")
        }
        if draft.source.dirty || draft.source.dirtyPolicy != .requireClean {
            issues.append("dirty source is forbidden; source must satisfy require_clean")
        }
        return issues
    }

    private static func artifactIdentityIssues(_ draft: ReleasePlanDraft) -> [String] {
        var issues: [String] = []
        if draft.artifact.sourceCommit != draft.artifact.sourceCommit.lowercased() {
            issues.append("artifact.sourceCommit must use canonical lowercase hexadecimal")
        }
        if draft.artifact.sourceCommit != draft.source.commit {
            issues.append("artifact.sourceCommit does not match source.commit")
        }
        if draft.artifact.bundleIdentifier != draft.app.bundleIdentifier {
            issues.append("artifact.bundleIdentifier does not match app.bundleIdentifier")
        }
        if draft.artifact.marketingVersion != draft.release.marketingVersion {
            issues.append("artifact.marketingVersion does not match release.marketingVersion")
        }
        if draft.artifact.build != draft.release.build {
            issues.append("artifact.build does not match release.build")
        }
        return issues
    }

    private static func copyForwardIssues(
        _ copyForward: ReleasePlan.AppStoreIntent.CopyForward, marketingVersion: String
    ) -> [String] {
        func exact(_ value: String) -> Bool {
            !value.isEmpty && value.trimmingCharacters(in: .whitespacesAndNewlines) == value
        }
        var issues: [String] = []
        if !exact(copyForward.sourceVersion) || copyForward.sourceVersion == marketingVersion {
            issues.append("appStore.copyForward.sourceVersion must name a different, earlier version")
        }
        if !exact(copyForward.sourceVersionID) {
            issues.append("appStore.copyForward.sourceVersionID must be an exact identifier")
        }
        for (name, sets) in [("screenshotSets", copyForward.screenshotSets), ("previewSets", copyForward.previewSets)] {
            let keys = sets.map { "\($0.locale)\u{0}\($0.displayType)" }
            if Set(keys).count != keys.count {
                issues.append("appStore.copyForward.\(name) must hold one set per locale and display type")
            }
            for set in sets {
                let ids = set.assets.map(\.id)
                if !exact(set.locale) || !exact(set.displayType)
                    || !ids.allSatisfy(exact) || Set(ids).count != ids.count
                {
                    issues.append("appStore.copyForward.\(name) needs a locale, a display type and unique asset IDs")
                }
            }
        }
        return issues
    }

    private static func readinessOrderingIssues(_ readiness: ReleasePlan.AppStoreIntent.Readiness) -> [String] {
        var issues: [String] = []
        let locales = readiness.requiredLocales
        if locales.contains(where: {
            $0.isEmpty || $0.trimmingCharacters(in: .whitespacesAndNewlines) != $0
        }) || locales != locales.sorted() || Set(locales).count != locales.count {
            issues.append("appStore.readiness.requiredLocales must be trimmed, unique, and sorted")
        }
        let gates = readiness.manualGates
        if gates.map(\.rawValue) != gates.map(\.rawValue).sorted()
            || Set(gates).count != gates.count
        {
            issues.append("appStore.readiness.manualGates must be unique and canonically sorted")
        }
        return issues
    }

    /// A promotion may submit an already-uploaded build to App Store review; the step
    /// taxonomy, not this check, keeps it from building or uploading.
    private static func promotionIntentIssues(
        _ draft: ReleasePlanDraft, predecessor: ReleasePlan.PromotionPredecessor?
    ) -> [String] {
        guard predecessor != nil,
            draft.testFlight.groups.isEmpty,
            draft.testFlight.betaReviewIntent != .submit,
            draft.appStore.submission != .submit
        else { return [] }
        return ["a promotion plan must promote at least one TestFlight or App Store action"]
    }

    /// Authoring steps write these values; a missing one would only surface at apply
    /// time, after the plan is sealed.
    private static func metadataAuthoringIssues(_ appStore: ReleasePlan.AppStoreIntent) -> [String] {
        guard appStore.metadataAuthoring == .enabled else { return [] }
        var issues: [String] = []
        if appStore.usesNonExemptEncryption == nil {
            issues.append(
                "appStore.usesNonExemptEncryption is required when metadataAuthoring is enabled; it is a declaration, never inferred"
            )
        }
        if appStore.readiness.reviewDetailRequired, appStore.reviewDetail == nil {
            issues.append(
                "appStore.reviewDetail is required when metadataAuthoring is enabled and reviewDetail is required"
            )
        }
        return issues
    }

    /// A duplicate locale would still match the grant's locale set after `Set` folds it,
    /// leaving the adapter to pick which copy ships.
    private static func storeCopyIssues(_ appStore: ReleasePlan.AppStoreIntent) -> [String] {
        var issues: [String] = []
        let localizations = appStore.localizations
        let locales = localizations.map(\.locale)
        if localizations.contains(where: {
            $0.locale.trimmingCharacters(in: .whitespacesAndNewlines) != $0.locale
                || $0.locale.isEmpty
        }) {
            issues.append("appStore.localizations locales must be explicit and trimmed")
        }
        if Set(locales).count != locales.count || locales != locales.sorted() {
            issues.append(
                "appStore.localizations locales must be unique and canonically sorted"
            )
        }
        if localizations.contains(where: {
            [$0.whatsNew, $0.description, $0.keywords, $0.promotionalText,
             $0.supportURL, $0.marketingURL]
                .allSatisfy { ($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }) {
            issues.append("each appStore.localizations entry must set at least one field")
        }
        let listing = appStore.listing
        let listingLocales = listing.map(\.locale)
        if listing.contains(where: {
            $0.locale.trimmingCharacters(in: .whitespacesAndNewlines) != $0.locale
                || $0.locale.isEmpty
        }) {
            issues.append("appStore.listing locales must be explicit and trimmed")
        }
        // The grant template is built from this array and requires a sorted locale set.
        if Set(listingLocales.map { $0.lowercased() }).count != listingLocales.count
            || listingLocales != listingLocales.sorted()
        {
            issues.append("appStore.listing locales must be unique ignoring case and canonically sorted")
        }
        // An entry without a subtitle would patch `nil` and clear the live subtitle.
        if listing.contains(where: {
            ($0.subtitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            issues.append("each appStore.listing entry must set a non-empty subtitle")
        }
        if listing.contains(where: {
            $0.name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        }) {
            issues.append("an appStore.listing name, when set, must be non-empty")
        }
        if appStore.metadataAuthoring == .enabled, !localizations.isEmpty {
            let required = Set(appStore.readiness.requiredLocales)
            if !required.isEmpty, !required.isSubset(of: Set(locales)) {
                issues.append(
                    "appStore.localizations must cover every readiness requiredLocale"
                )
            }
        }
        return issues
    }

    private static func appStoreSubmissionIssues(
        _ draft: ReleasePlanDraft,
        predecessor: ReleasePlan.PromotionPredecessor?, remoteBuild: RemoteBuildReference?
    ) -> [String] {
        guard draft.appStore.submission == .submit else { return [] }
        var issues: [String] = []
        let gates = draft.appStore.readiness.manualGates
        let required: Set<ReleasePlan.AppStoreIntent.ManualGate> = [
            .agreementsTaxAndBanking, .contentRights,
            .finalStorefrontPreview, .firstProductionSubmission,
        ]
        if !required.isSubset(of: Set(gates)) {
            issues.append("App Store submission requires every non-queryable manual gate")
        }
        if draft.appStore.reviewDetail?.access.demoAccountRequired == true,
            !gates.contains(.reviewDemoCredentialsConfigured)
        {
            issues.append("App Store review with a demo account requires the review_demo_credentials_configured manual gate")
        }
        if draft.appStore.phasedRelease == .requireConfigured,
            !gates.contains(.phasedReleaseConfiguration)
        {
            issues.append("configured phased release requires its explicit manual gate")
        }
        // A promotion's TestFlight terminal is its predecessor run; a remote build's is its adoption step.
        if predecessor == nil, remoteBuild == nil,
            draft.testFlight.betaReviewIntent != .submit,
            !draft.testFlight.groups.contains(where: { $0.audience == .internal })
        {
            issues.append(
                "App Store submission requires a supported TestFlight terminal producer"
            )
        }
        return issues
    }

    private static func testFlightGroupIssues(_ testFlight: ReleasePlan.TestFlightIntent) -> [String] {
        var issues: [String] = []
        let normalizedGroups = testFlight.groups.map {
            $0.id.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if normalizedGroups != testFlight.groupIDs {
            issues.append("testFlight.groups IDs must be exact trimmed IDs")
        }
        if normalizedGroups.contains(where: \.isEmpty) {
            issues.append("testFlight.groups may not contain empty IDs")
        }
        if Set(normalizedGroups).count != normalizedGroups.count {
            issues.append("testFlight.groups are ambiguous or duplicated")
        }
        if normalizedGroups != normalizedGroups.sorted() {
            issues.append("testFlight.groups must use canonical ascending ID order")
        }
        if testFlight.groups.contains(where: {
            $0.audience == .external && $0.distribution == .automatic
        }) {
            issues.append("automatic distribution is valid only for internal groups")
        }
        if testFlight.groups.contains(where: {
            $0.audience == .internal && $0.distribution == .manual
        }) {
            issues.append("release plans require automatic internal distribution. Manual internal assignment requires a separate operation.")
        }
        if testFlight.groups.contains(where: { $0.audience == .external }),
            testFlight.betaReviewIntent != .submit
        {
            issues.append("external TestFlight groups require Beta App Review submission")
        }
        return issues
    }

    private static func betaReviewIssues(_ testFlight: ReleasePlan.TestFlightIntent) -> [String] {
        guard testFlight.betaReviewIntent == .submit else { return [] }
        var issues: [String] = []
        if testFlight.reviewNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            != false
        {
            issues.append("reviewNotes are required when betaReviewIntent is submit")
        }
        if let notes = testFlight.reviewNotes, notes.count > 4_000 {
            issues.append("reviewNotes may not exceed Apple's 4,000-character limit")
        }
        guard let contact = testFlight.reviewContact else {
            issues.append("reviewContact is required when betaReviewIntent is submit")
            return issues
        }
        if [contact.firstName, contact.lastName, contact.email, contact.phone]
            .contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        {
            issues.append("reviewContact fields must all be non-empty")
        }
        if testFlight.whatToTest.isEmpty {
            issues.append("whatToTest is required when betaReviewIntent is submit")
        }
        let locales = testFlight.whatToTest.map(\.locale)
        if testFlight.whatToTest.contains(where: {
            $0.locale.trimmingCharacters(in: .whitespacesAndNewlines) != $0.locale
                || $0.locale.isEmpty
                || $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            issues.append("whatToTest locale/text must be explicit, trimmed, and non-empty")
        }
        if Set(locales).count != locales.count || locales != locales.sorted() {
            issues.append("whatToTest locales must be unique and canonically sorted")
        }
        guard let access = testFlight.reviewAccess else {
            issues.append("reviewAccess is required when betaReviewIntent is submit")
            return issues
        }
        return issues + reviewAccessIssues(access)
    }
}
