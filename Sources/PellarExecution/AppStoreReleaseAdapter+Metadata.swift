import PellarASC
import PellarCore
import Foundation

extension AppStoreReleaseAdapter {
    /// Apple accepts promotional text edits in review, pending release and on
    /// sale; only a replaced or pulled version is out of reach.
    private static let promotionalTextBlockingVersionStates: Set<String> = [
        "REPLACED_WITH_NEW_VERSION", "REMOVED_FROM_SALE",
    ]

    /// True when every locale carries promotional text and nothing else. One
    /// review-affecting field anywhere puts the whole write behind the full gate.
    private static func promotionalTextOnly(
        _ intents: [ReleasePlan.AppStoreIntent.Localization]
    ) -> Bool {
        !intents.isEmpty && intents.allSatisfy {
            $0.promotionalText != nil
                && $0.whatsNew == nil && $0.description == nil && $0.keywords == nil
                && $0.supportURL == nil && $0.marketingURL == nil
        }
    }

    /// What the plan wants a remote record to say. Observe and apply share these
    /// so a write's read-back is the same check the observation makes; each
    /// returns the first mismatching field so apply can name it.
    private enum DesiredState {
        /// Non-secret fields only; App Store Connect never returns the demo password.
        static func reviewDetailMismatch(
            _ attributes: ASCAppStoreReviewDetailResource.Attributes?,
            intent: ReleasePlan.AppStoreIntent.ReviewDetail
        ) -> String? {
            if attributes?.contactFirstName != intent.contact.firstName { return "contactFirstName" }
            if attributes?.contactLastName != intent.contact.lastName { return "contactLastName" }
            if attributes?.contactEmail != intent.contact.email { return "contactEmail" }
            if attributes?.contactPhone != intent.contact.phone { return "contactPhone" }
            if attributes?.notes != intent.notes { return "notes" }
            if attributes?.demoAccountRequired != intent.access.demoAccountRequired {
                return "demoAccountRequired"
            }
            let accountMatches = intent.access.demoAccountRequired
                ? attributes?.demoAccountName == intent.access.demoAccountName
                : attributes?.demoAccountName?.isEmpty != false
            return accountMatches ? nil : "demoAccountName"
        }

        /// A `nil` in the plan means "do not touch" and is not compared.
        static func localizationMismatch(
            _ attributes: ASCAppStoreVersionLocalizationResource.Attributes?,
            intent: ReleasePlan.AppStoreIntent.Localization
        ) -> String? {
            localizationMismatches(attributes, intent: intent).first
        }

        static func localizationMismatches(
            _ attributes: ASCAppStoreVersionLocalizationResource.Attributes?,
            intent: ReleasePlan.AppStoreIntent.Localization
        ) -> [String] {
            let stated: [(String, String?, String?)] = [
                ("whatsNew", intent.whatsNew, attributes?.whatsNew),
                ("description", intent.description, attributes?.description),
                ("keywords", intent.keywords, attributes?.keywords),
                ("promotionalText", intent.promotionalText, attributes?.promotionalText),
                ("supportURL", intent.supportURL, attributes?.supportUrl),
                ("marketingURL", intent.marketingURL, attributes?.marketingUrl),
            ]
            return stated.compactMap { name, wanted, actual in
                wanted != nil && actual != wanted ? name : nil
            }
        }
    }

    func observeReviewDetail(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        guard let intent = plan.appStore.reviewDetail else {
            return .init(
                state: .unknown, confidence: .unknown,
                recoverySuggestion: "The plan carries no App Store review detail to compare against."
            )
        }
        guard let version = try await existingVersion(plan: plan, context: context) else {
            return .init(state: .notSatisfied, confidence: .definitive)
        }
        let detail = try await client.getAppStoreReviewDetail(versionID: version.id)
        if context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil, intent.access.demoAccountRequired {
            return .init(state: .unknown, confidence: .unknown,
                recoverySuggestion: "The demo password cannot be read back; resolve the original review-detail attempt without rewriting it.")
        }
        guard DesiredState.reviewDetailMismatch(detail.attributes, intent: intent) == nil
        else {
            let a = detail.attributes
            let digest = try CanonicalJSON.sha256(of: [a?.contactEmail, a?.contactPhone, a?.contactFirstName,
                a?.contactLastName, a?.notes, a?.demoAccountName, a?.demoAccountRequired.map(String.init)])
            return pendingSetting(context: context, targets: ["version": version.id, "detail": detail.id],
                differences: ["detail": digest], eligible: a != nil && !intent.access.demoAccountRequired
                    && Self.versionState(version) != "UNKNOWN" && !Self.uneditableVersionStates.contains(Self.versionState(version)))
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: [
            ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
            "review_detail_observation": .string("nonsecret_fields_matched"),
        ])
    }

    func syncReviewDetail(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async -> ReleaseStepApplication {
        guard let intent = plan.appStore.reviewDetail else {
            return .init(
                state: .failed, evidence: [:],
                message: "The plan carries no App Store review detail to sync."
            )
        }
        var writes = AuthoringWrites()
        do {
            guard let version = try await existingVersion(plan: plan, context: context) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "No App Store version record to attach review detail to."
                )
            }
            // Refused locally so an in-review or on-sale version fails with a
            // legible reason instead of a remote error.
            let state = Self.versionState(version)
            guard !Self.uneditableVersionStates.contains(state) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "App Store version \(version.id) is \(state) and cannot be edited."
                )
            }
            // Update-only: App Store Connect creates the review detail with the
            // version, so a 404 here is a repairable remote condition.
            let existing = try await client.getAppStoreReviewDetail(versionID: version.id)
            if context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil {
                guard !intent.access.demoAccountRequired, let a = existing.attributes else {
                    return .init(state: .unknown, recoverySuggestion: "Resolve the original review-detail attempt without rewriting an opaque password.")
                }
                let digest = try CanonicalJSON.sha256(of: [a.contactEmail, a.contactPhone, a.contactFirstName,
                    a.contactLastName, a.notes, a.demoAccountName, a.demoAccountRequired.map(String.init)])
                guard state != "UNKNOWN", recoveryStillSafe(context: context,
                    targets: ["version": version.id, "detail": existing.id], differences: ["detail": digest]) else {
                    return .init(state: .unknown, recoverySuggestion: "Reconcile the original review-detail target and values.")
                }
            }

            // The password stays at the write boundary: never in evidence, the
            // journal or a message.
            var demoName: String?
            var demoPassword: String?
            if intent.access.demoAccountRequired {
                guard let locator = intent.access.runtimeLogin, let secrets = reviewSecrets else {
                    return .init(
                        state: .failed, evidence: [:],
                        message: "A demo account is required but no runtime login locator is configured."
                    )
                }
                let account = try await secrets.reviewAccount(for: locator)
                guard account.name == intent.access.demoAccountName else {
                    return .init(
                        state: .failed, evidence: [:],
                        message: "Keychain demo account name does not match the sealed plan."
                    )
                }
                demoName = account.name
                demoPassword = account.password
            }

            writes.begin()
            _ = try await client.updateAppStoreReviewDetail(
                id: existing.id,
                contactFirstName: intent.contact.firstName,
                contactLastName: intent.contact.lastName,
                contactEmail: intent.contact.email,
                contactPhone: intent.contact.phone,
                notes: intent.notes,
                demoAccountRequired: intent.access.demoAccountRequired,
                demoAccountName: demoName,
                demoAccountPassword: demoPassword
            )
            writes.landed()

            let readBack = try await client.getAppStoreReviewDetail(versionID: version.id)
            if let field = DesiredState.reviewDetailMismatch(
                readBack.attributes, intent: intent
            ) {
                return .init(
                    state: .unknown, evidence: [:],
                    message: "App Store review detail \(field) did not read back equal.",
                    recoverySuggestion: "Reconcile to read the review detail again; another editor may have changed \(field)."
                )
            }
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
                "review_detail_observation": .string("nonsecret_fields_matched"),
            ], message: nil)
        } catch {
            return authoringFailure(error, operation: "syncing App Store review detail", writes: writes)
        }
    }

    func observeLocalizations(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        guard let version = try await existingVersion(plan: plan, context: context) else {
            return .init(state: .notSatisfied, confidence: .definitive)
        }
        let rows = try await client.listAppStoreVersionLocalizations(versionID: version.id)
        var byLocale: [String: ASCAppStoreVersionLocalizationResource] = [:]
        for row in rows {
            guard let locale = row.attributes?.locale, byLocale.updateValue(row, forKey: locale) == nil else {
                return .init(state: .unknown, confidence: .unknown, recoverySuggestion: "Resolve the unreadable or duplicate localization for this version.")
            }
        }
        var targets: [String: String] = ["version": version.id]
        var previous: [String: String] = [:]
        // Field names only, never values; a fresh version's contents are not
        // established.
        var missing: [String] = []
        var differing: [String: JSONValue] = [:]
        for intent in plan.appStore.localizations {
            guard let a = byLocale[intent.locale]?.attributes else {
                missing.append(intent.locale)
                continue
            }
            targets["locale." + intent.locale] = byLocale[intent.locale]?.id
            let fields = DesiredState.localizationMismatches(a, intent: intent)
            let values = ["whatsNew": a.whatsNew, "description": a.description, "keywords": a.keywords,
                          "promotionalText": a.promotionalText, "supportURL": a.supportUrl, "marketingURL": a.marketingUrl]
            for field in fields {
                previous[intent.locale + "." + field] = try CanonicalJSON.sha256(of: values[field] ?? nil)
            }
            if !fields.isEmpty { differing[intent.locale] = .array(fields.map(JSONValue.string)) }
        }
        guard missing.isEmpty, differing.isEmpty else {
            let blocking = Self.promotionalTextOnly(plan.appStore.localizations)
                ? Self.promotionalTextBlockingVersionStates : Self.uneditableVersionStates
            return pendingSetting(context: context, targets: targets, differences: previous,
                eligible: missing.isEmpty && Self.versionState(version) != "UNKNOWN" && !blocking.contains(Self.versionState(version)), evidence: [
                ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
                "localization_missing_locales": .array(missing.sorted().map(JSONValue.string)),
                "localization_differing_fields": .object(differing),
            ])
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: [
            ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
            "planned_localization_hash": .string(
                (try? CanonicalJSON.sha256(of: plan.appStore.localizations)) ?? ""
            ),
            "localization_observation": .string("matched"),
        ])
    }

    func syncLocalizations(
        plan: ReleasePlan, context: ReleaseObservationContext
    ) async -> ReleaseStepApplication {
        let intents = plan.appStore.localizations
        guard !intents.isEmpty else {
            return .init(
                state: .failed, evidence: [:],
                message: "The plan carries no store copy to sync."
            )
        }
        var writes = AuthoringWrites()
        do {
            guard let version = try await existingVersion(plan: plan, context: context) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "No App Store version record to attach store copy to."
                )
            }
            // Refused locally so an in-review or on-sale version fails with a
            // legible reason. Promotional-text-only writes use the narrower gate:
            // Apple lets that field change without a new review, and the plan's
            // `metadataSHA256` binds which fields the write carries.
            let state = Self.versionState(version)
            let blocking = Self.promotionalTextOnly(intents)
                ? Self.promotionalTextBlockingVersionStates
                : Self.uneditableVersionStates
            guard !blocking.contains(state) else {
                return .init(
                    state: .failed, evidence: [:],
                    message: "App Store version \(version.id) is \(state) and cannot be edited."
                )
            }

            let existing = try await client.listAppStoreVersionLocalizations(versionID: version.id)
            var byLocale: [String: ASCAppStoreVersionLocalizationResource] = [:]
            for row in existing {
                guard let locale = row.attributes?.locale, byLocale.updateValue(row, forKey: locale) == nil else {
                    return .init(state: .unknown, recoverySuggestion: "Read the exact version's locale IDs; the response is incomplete or ambiguous.")
                }
            }
            if context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil,
               case .object(let baseline)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
               case .object(let targets)? = baseline["setting_targets"] {
                for intent in intents {
                    guard case .string(let id)? = targets["locale." + intent.locale],
                        byLocale[intent.locale]?.id == id else {
                        return .init(state: .unknown, recoverySuggestion: "Reconcile the changed or missing localization identity before applying this copy.")
                    }
                }
            }

            if context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil {
                var targets = ["version": version.id]
                var differences: [String: String] = [:]
                for intent in intents {
                    guard let row = byLocale[intent.locale], let a = row.attributes else {
                        return .init(state: .unknown, recoverySuggestion: "Reconcile the missing localization before applying.")
                    }
                    targets["locale." + intent.locale] = row.id
                    let values = ["whatsNew": a.whatsNew, "description": a.description, "keywords": a.keywords,
                                  "promotionalText": a.promotionalText, "supportURL": a.supportUrl, "marketingURL": a.marketingUrl]
                    for field in DesiredState.localizationMismatches(a, intent: intent) {
                        differences[intent.locale + "." + field] = try CanonicalJSON.sha256(of: values[field] ?? nil)
                    }
                }
                guard recoveryStillSafe(context: context, targets: targets, differences: differences) else {
                    return .init(state: .unknown, recoverySuggestion: "Reconcile the original localization targets and values.")
                }
            }
            for intent in intents {
                if let row = byLocale[intent.locale] {
                    if DesiredState.localizationMismatch(row.attributes, intent: intent) == nil { continue }
                    let fields = Set(DesiredState.localizationMismatches(row.attributes, intent: intent))
                    writes.begin()
                    _ = try await client.updateAppStoreVersionLocalization(
                        id: row.id,
                        whatsNew: fields.contains("whatsNew") ? intent.whatsNew : nil,
                        description: fields.contains("description") ? intent.description : nil,
                        keywords: fields.contains("keywords") ? intent.keywords : nil,
                        promotionalText: fields.contains("promotionalText") ? intent.promotionalText : nil,
                        supportURL: fields.contains("supportURL") ? intent.supportURL : nil,
                        marketingURL: fields.contains("marketingURL") ? intent.marketingURL : nil
                    )
                    writes.landed()
                } else {
                    // A freshly created version has no localization rows yet.
                    writes.begin()
                    _ = try await client.createAppStoreVersionLocalization(
                        versionID: version.id,
                        locale: intent.locale,
                        whatsNew: intent.whatsNew,
                        description: intent.description,
                        keywords: intent.keywords,
                        promotionalText: intent.promotionalText,
                        supportURL: intent.supportURL,
                        marketingURL: intent.marketingURL
                    )
                    writes.landed()
                }
            }

            // Every stated field is read back before success is sealed.
            let after = try await client.listAppStoreVersionLocalizations(versionID: version.id)
            var afterByLocale: [String: ASCAppStoreVersionLocalizationResource] = [:]
            for row in after {
                if let locale = row.attributes?.locale { afterByLocale[locale] = row }
            }
            for intent in intents {
                guard let row = afterByLocale[intent.locale] else {
                    return .init(
                        state: .unknown, evidence: [:],
                        message: "Locale \(intent.locale) did not read back at all.",
                        recoverySuggestion: "Reconcile to read version \(version.id)'s localizations again before any further write."
                    )
                }
                if let field = DesiredState.localizationMismatch(
                    row.attributes, intent: intent
                ) {
                    return .init(
                        state: .unknown, evidence: [:],
                        message: "\(field) for \(intent.locale) did not read back equal.",
                        recoverySuggestion: "Reconcile to read \(intent.locale) again; another editor may have changed \(field)."
                    )
                }
            }
            return .init(state: .accepted, evidence: [
                ReleaseEvidenceKey.appStoreVersionID: .string(version.id),
                "planned_localization_hash": .string(
                    (try? CanonicalJSON.sha256(of: plan.appStore.localizations)) ?? ""
                ),
                "localization_observation": .string("matched"),
            ], message: nil)
        } catch {
            return authoringFailure(error, operation: "syncing App Store version copy", writes: writes)
        }
    }

    /// `live`, `editable`, `in_review`, `replaced` or `other`, reading the deprecated `appStoreState` when `state` is absent.
    package static func appInfoRole(_ info: ASCAppInfoResource) -> String {
        let state = appInfoState(info) ?? ""
        if editableAppInfoStates.contains(state) { return "editable" }
        if submittedAppInfoStates.contains(state) { return "in_review" }
        switch state {
        case "READY_FOR_DISTRIBUTION": return "live"
        case "REPLACED_WITH_NEW_INFO": return "replaced"
        default: return "other"
        }
    }

    static let editableAppInfoStates: Set<String> = ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED"]
    static let submittedAppInfoStates: Set<String> = ["READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "PENDING_RELEASE"]

    static func appInfoState(_ info: ASCAppInfoResource) -> String? {
        if let state = info.attributes?.state { return state }
        switch info.attributes?.appStoreState {
        case "READY_FOR_SALE": return "READY_FOR_DISTRIBUTION"
        case "PENDING_DEVELOPER_RELEASE", "PENDING_APPLE_RELEASE": return "PENDING_RELEASE"
        default: return info.attributes?.appStoreState
        }
    }

    func listingInfo(_ infos: [ASCAppInfoResource], forWrite: Bool) -> ASCAppInfoResource? {
        let editable = Self.editableAppInfoStates
        let submitted = Self.submittedAppInfoStates
        let known = editable.union(submitted).union(["READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_INFO"])
        func state(_ info: ASCAppInfoResource) -> String? { Self.appInfoState(info) }
        guard infos.allSatisfy({ known.contains(state($0) ?? "") }) else { return nil }
        let candidates = infos.filter { editable.contains(state($0) ?? "") }
        if forWrite || !candidates.isEmpty { return candidates.count == 1 ? candidates[0] : nil }
        let active = infos.filter { submitted.contains(state($0) ?? "") }
        if !active.isEmpty { return active.count == 1 ? active[0] : nil }
        let live = infos.filter { state($0) == "READY_FOR_DISTRIBUTION" }
        return live.count == 1 ? live[0] : nil
    }

    /// Fields the plan states that differ from one app info localization row.
    static func listingMismatches(
        _ row: ASCAppInfoLocalizationResource.Attributes?,
        intent: ReleasePlan.AppStoreIntent.ListingLocalization
    ) -> [String] {
        var fields: [String] = []
        if let name = intent.name, row?.name != name { fields.append("name") }
        if row?.subtitle != intent.subtitle { fields.append("subtitle") }
        return fields
    }

    private static func listingValue(
        _ row: ASCAppInfoLocalizationResource.Attributes?, field: String
    ) -> String? {
        field == "name" ? row?.name : row?.subtitle
    }

    func observeListing(plan: ReleasePlan, context: ReleaseObservationContext) async throws -> ReleaseStepObservation {
        let infos = try await client.listAppInfos(appID: plan.app.id)
        let sealedID = string("app_info_id", in: context.sealed.own)
        guard let info = sealedID.flatMap({ id in infos.first { $0.id == id } }) ?? (sealedID == nil ? listingInfo(infos, forWrite: false) : nil) else {
            return .init(state: .unknown, confidence: .unknown,
                recoverySuggestion: "Resolve the unique editable app info before inspecting or changing listing copy.")
        }
        let rows = try await client.listAppInfoLocalizations(appInfoID: info.id)
        var byLocale: [String: ASCAppInfoLocalizationResource] = [:]
        // Locale codes compare case-insensitively, so a plan's `en-gb` never
        // creates a second row beside an existing `en-GB`.
        for row in rows {
            guard let locale = row.attributes?.locale,
                byLocale.updateValue(row, forKey: locale.lowercased()) == nil else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "Resolve unreadable or duplicate app info localizations.")
            }
        }
        var targets = ["app_info": info.id]
        var differences: [String: String] = [:]
        var missing: [String] = []
        for intent in plan.appStore.listing {
            guard let row = byLocale[intent.locale.lowercased()] else {
                // Only a named entry can create the locale; otherwise the owner adds it.
                guard intent.name != nil else {
                    return .init(state: .unknown, confidence: .unknown,
                        recoverySuggestion: "Add the \(intent.locale) listing in App Store Connect, or prepare a new plan that states its name.")
                }
                missing.append(intent.locale)
                continue
            }
            guard let attributes = row.attributes else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "Read the existing editable localization for \(intent.locale).")
            }
            targets["locale." + intent.locale] = row.id
            for field in Self.listingMismatches(attributes, intent: intent) {
                differences[intent.locale + "." + field] = try CanonicalJSON.sha256(of: Self.listingValue(attributes, field: field))
            }
        }
        if case .object(let initial)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
           case .object(let original)? = initial["setting_targets"],
           !original.allSatisfy({ key, id in targets[key].map(JSONValue.string) == id }) {
            return .init(state: .unknown, confidence: .unknown,
                recoverySuggestion: "Verify the original app info and listing rows before reconciling this attempt.")
        }
        // Apple may replace localization rows on publication. Correlate IDs only while the write is open.
        if let created = context.attemptEvidence["listing_created_ids"] {
            guard case .object(let ids) = created, ids.allSatisfy({ locale, id in
                guard let actual = targets["locale." + locale], !actual.isEmpty else { return false }
                return id == .string(actual)
            }) else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "Verify the localization IDs returned by creation. Do not repeat the create.")
            }
        }
        if !differences.isEmpty || !missing.isEmpty {
            guard listingInfo(infos, forWrite: true)?.id == info.id else {
                return .init(state: .unknown, confidence: .unknown,
                    recoverySuggestion: "Reconcile when an editable app info is available for the planned listing changes.")
            }
            // A missing locale is created, so a replay after an ambiguous create has no target to prove.
            return pendingSetting(context: context, targets: targets, differences: differences,
                eligible: missing.isEmpty,
                evidence: ["listing_missing_locales": .array(missing.sorted().map(JSONValue.string))])
        }
        return .init(state: .satisfied, confidence: .definitive, evidence: [
            "app_info_id": .string(info.id),
            "listing_locales": .string(plan.appStore.listing.map(\.locale).sorted().joined(separator: ",")),
            "planned_listing_hash": .string((try? CanonicalJSON.sha256(of: plan.appStore.listing)) ?? ""),
            "listing_observation": .string("matched"),
        ])
    }

    func syncListing(plan: ReleasePlan, context: ReleaseObservationContext) async -> ReleaseStepApplication {
        // Even a later write or read failure must preserve every ID Apple already returned.
        var created: [String: String] = [:]
        let result = await syncListing(plan: plan, context: context, created: &created)
        guard !created.isEmpty else { return result }
        var evidence = result.evidence
        evidence["listing_created_ids"] = .object(created.mapValues(JSONValue.string))
        return .init(state: result.state, evidence: evidence, message: result.message,
                     retryAfterSeconds: result.retryAfterSeconds, recoverySuggestion: result.recoverySuggestion)
    }

    private func syncListing(
        plan: ReleasePlan, context: ReleaseObservationContext, created: inout [String: String]
    ) async -> ReleaseStepApplication {
        let intents = plan.appStore.listing
        // Only a first dispatch can prove nothing of this attempt was sent.
        let firstDispatch = context.attemptEvidence[ReleaseEvidenceKey.attemptID] == nil
        guard !intents.isEmpty else {
            return .init(state: .failed, message: "The plan carries no listing copy.")
        }
        var writes = AuthoringWrites()
        do {
            guard let info = listingInfo(try await client.listAppInfos(appID: plan.app.id), forWrite: true) else {
                return .init(state: firstDispatch ? .abortedBeforeWrite : .unknown,
                    recoverySuggestion: "Resolve the unique editable app info before changing listing copy.")
            }
            let rows = try await client.listAppInfoLocalizations(appInfoID: info.id)
            var byLocale: [String: ASCAppInfoLocalizationResource] = [:]
            for row in rows {
                guard let locale = row.attributes?.locale,
                    byLocale.updateValue(row, forKey: locale.lowercased()) == nil else {
                    return .init(state: firstDispatch ? .abortedBeforeWrite : .unknown,
                        recoverySuggestion: "Resolve unreadable or duplicate listing localizations.")
                }
            }
            var targets = ["app_info": info.id]
            var differences: [String: String] = [:]
            var missing: [ReleasePlan.AppStoreIntent.ListingLocalization] = []
            for intent in intents {
                guard let row = byLocale[intent.locale.lowercased()] else {
                    missing.append(intent)
                    continue
                }
                guard let attributes = row.attributes else {
                    return .init(state: firstDispatch ? .abortedBeforeWrite : .unknown,
                        recoverySuggestion: "Read the existing editable localization for \(intent.locale).")
                }
                targets["locale." + intent.locale] = row.id
                for field in Self.listingMismatches(attributes, intent: intent) {
                    differences[intent.locale + "." + field] = try CanonicalJSON.sha256(of: Self.listingValue(attributes, field: field))
                }
            }
            if let unnamed = missing.first(where: { $0.name == nil }) {
                return .init(state: firstDispatch ? .abortedBeforeWrite : .unknown,
                    message: "No app info localization for \(unnamed.locale), and the plan states no name to create it with.",
                    recoverySuggestion: "Add the \(unnamed.locale) listing in App Store Connect, or prepare a new plan that states its name.")
            }
            // The owner confirmed the rows observed before this attempt; a row
            // removed or replaced since would turn an update into a create.
            if case .object(let initial)? = context.attemptEvidence[ReleaseEvidenceKey.initialObservation],
               initial["setting_targets"] != .object(targets.mapValues(JSONValue.string))
                || (initial["listing_missing_locales"] ?? .array([]))
                    != .array(missing.map(\.locale).sorted().map(JSONValue.string)) {
                return .init(state: firstDispatch ? .abortedBeforeWrite : .unknown,
                    message: "The listing rows changed after they were observed; missing now: \(missing.map(\.locale).sorted().joined(separator: ", ")).",
                    recoverySuggestion: "Reconcile to observe the current listing and confirm the locales it would create, then resume.")
            }
            if context.attemptEvidence[ReleaseEvidenceKey.attemptID] != nil, !missing.isEmpty {
                return .init(state: .unknown,
                    recoverySuggestion: "Reconcile the missing listing localization before applying; an earlier create may have landed.")
            }
            guard recoveryStillSafe(context: context, targets: targets, differences: differences) else {
                return .init(state: .unknown, recoverySuggestion: "Reconcile the original listing targets and values.")
            }
            for intent in intents {
                if let row = byLocale[intent.locale.lowercased()] {
                    let fields = Set(Self.listingMismatches(row.attributes, intent: intent))
                    guard !fields.isEmpty else { continue }
                    writes.begin()
                    do {
                        _ = try await client.updateAppInfoLocalization(
                            id: row.id,
                            name: fields.contains("name") ? intent.name : nil,
                            subtitle: fields.contains("subtitle") ? intent.subtitle : nil
                        )
                    } catch {
                        return authoringFailure(
                            error, operation: "updating the \(intent.locale) listing", writes: writes
                        )
                    }
                    writes.landed()
                } else if let name = intent.name {
                    writes.begin()
                    do {
                        created[intent.locale] = try await client.createAppInfoLocalization(
                            appInfoID: info.id, locale: intent.locale, name: name, subtitle: intent.subtitle
                        ).id
                    } catch {
                        return authoringFailure(
                            error, operation: "creating the \(intent.locale) listing", writes: writes
                        )
                    }
                    writes.landed()
                }
            }
            guard let afterInfo = listingInfo(try await client.listAppInfos(appID: plan.app.id), forWrite: true), afterInfo.id == info.id else {
                return .init(state: .unknown, recoverySuggestion: "Reconcile the changed editable app info.")
            }
            let after = try await client.listAppInfoLocalizations(appInfoID: info.id)
            for intent in intents {
                let matches = after.filter { $0.attributes?.locale?.lowercased() == intent.locale.lowercased() }
                guard matches.count == 1,
                    matches[0].id == (byLocale[intent.locale.lowercased()]?.id ?? created[intent.locale]),
                    Self.listingMismatches(matches[0].attributes, intent: intent).isEmpty else {
                    return .init(state: .unknown, message: "Listing copy did not read back equal for \(intent.locale).",
                                 recoverySuggestion: "Reconcile the exact editable localization.")
                }
            }
            return .init(state: .accepted, evidence: [
                "listing_locales": .string(intents.map(\.locale).sorted().joined(separator: ",")),
                "planned_listing_hash": .string((try? CanonicalJSON.sha256(of: intents)) ?? ""),
                "listing_observation": .string("matched"),
            ])
        } catch {
            return authoringFailure(error, operation: "syncing App Store listing copy", writes: writes)
        }
    }
}
