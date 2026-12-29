import ArgumentParser
import Foundation
import PellarCore
import PellarASC
import PellarExecution

struct AdsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ads",
        abstract: "Manage App Store search results ads and inspect Apple Ads attribution.",
        subcommands: [AdsInventory.self, AdsReport.self, AdsWeeklyTerms.self, AdsPrepare.self,
                      AdsStatus.self, AdsCancel.self, AdsApply.self, AdsReconcile.self])
    @OptionGroup var global: GlobalOptions

    static func emit(_ command: String, _ data: AdsFields) throws {
        ASCCommandSupport.emit(subcommand: "ads " + command, data: data, human: [try CanonicalJSON.string(for: data)])
    }
}

private struct AdsSelection: ParsableArguments {
    @OptionGroup var credentials: AdsCredentials
    @Option(name: .long, help: "Exact numeric account ID from aso accounts.") var adAccount: Int
    @Option(name: .long, help: "Numeric ID of the promoted App Store app.") var app: String
    @Option(name: .long, help: "Two-letter App Store storefront code.") var country: String

    var scope: AdsScope {
        get throws { try AdsScope(account: adAccount, market: StoreMarket(appID: app, country: country)) }
    }

    func open(writing: Bool = false) async throws -> AdsAccount {
        let target = try scope
        return try await AdsAccount.open(credentials.connect(), scope: target, writing: writing)
    }
}

private struct AdsInventory: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "inventory",
        abstract: "Inspect search campaigns and creatives, verify a localized CPP, or expand a campaign.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var selection: AdsSelection
    @OptionGroup var destination: AdsDestination
    @Option(name: .long, help: "Expand one campaign by numeric ID.") var campaign: Int?
    @Option(name: .long, help: "Inspect a product page creative and matching review records by creative ID, without --campaign.") var creative: Int?

    func run() async throws {
        guard campaign == nil || creative == nil, creative.map({ $0 > 0 }) ?? true else {
            throw OpsError(code: .usageError, message: "Choose either --campaign or a positive --creative ID.")
        }
        if destination.page != nil || destination.locale != nil || destination.asc.profile != nil {
            guard campaign == nil, creative == nil else {
                throw OpsError(code: .usageError, message: "Inspect one page independently of --campaign and --creative.")
            }
            let (binding, client) = try await destination.resolve(selection)
            guard let binding, let client else { throw OpsError(code: .usageError, message: "Choose an exact page and locale.") }
            try await AdsCommand.emit("inventory", selection.open().pageInventory(binding, asc: client))
            return
        }
        try await AdsCommand.emit("inventory", selection.open().inventory(campaignID: campaign, creativeID: creative))
    }
}

private struct AdsDates: ParsableArguments {
    @Option(name: .long, help: "First date, inclusive (YYYY-MM-DD).") var start: String
    @Option(name: .long, help: "Last date, inclusive (YYYY-MM-DD).") var end: String
    @Option(name: .long, help: "New private JSON file for this report, outside source control.") var output: String?

    func save(_ name: String, _ report: AdsFields) throws {
        if let output { try AssetLibraryFiles.write(report, to: URL(fileURLWithPath: output)) }
        try AdsCommand.emit(name, report)
    }
}

private struct AdsReport: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "report",
        abstract: "Read campaign, purchased keyword and actual search term attribution for up to 90 days in ORTZ.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var selection: AdsSelection
    @Flag(name: .long, help: "Include ad-level attribution and creative destination snapshots.") var includeAds = false
    @OptionGroup var dates: AdsDates
    @Option(name: .long, help: "Exact single-market campaign ID.") var campaign: Int

    func run() async throws {
        try await dates.save("report", selection.open().report(campaignID: campaign, start: dates.start, end: dates.end, includeAds: includeAds))
    }
}

private struct AdsWeeklyTerms: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "weekly-terms",
        abstract: "Read app-wide low-volume search terms by storefront for UTC Sundays in up to 28 days.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var selection: AdsSelection
    @OptionGroup var dates: AdsDates

    func run() async throws {
        try await dates.save("weekly-terms", selection.open().weeklyTerms(start: dates.start, end: dates.end))
    }
}

private struct AdsASC: ParsableArguments {
    @Option(name: .customLong("asc-profile"), help: "Independent ASC profile for the approved CPP. Defaults to ASC environment or configuration.") var profile: String?

    func open(app: String, expected: APICredentialIdentity? = nil) throws -> (ASCClient, APICredentialIdentity) {
        var credentials = try ASCCredentialOptions.parse([])
        credentials.profile = profile
        let identity = try ASCCredentialsResolver.identity(flags: credentials.flags())
        guard expected == nil || identity == expected else {
            throw OpsError(code: .authorizationError, message: "Select the original ASC identity for this custom page.")
        }
        let route = try NativeOperationRouting(credentials: credentials, project: nil, app: app, lockedIdentity: identity)
        return (ASCClient(transport: route), identity)
    }

    func client(_ plan: AdsPlan) throws -> ASCClient? {
        guard let binding = plan.draft.change.customPage else { return nil }
        return try open(app: plan.journalAppID, expected: binding.identity).0
    }
}

private struct AdsDestination: ParsableArguments {
    @OptionGroup var asc: AdsASC
    @Option(name: .long, help: "Exact custom product page resource ID in ASC. Supply with --locale.") var page: String?
    @Option(name: .long, help: "Approved localization of --page to verify against Ads assets.") var locale: String?

    func resolve(_ selection: AdsSelection) async throws -> (AdsPage?, ASCClient?) {
        var binding: AdsPage?
        var client: ASCClient?
        if let page, let locale, [page, locale].allSatisfy(PhasedReleasePolicyContext.validResourceID) {
            let app = try selection.scope.market.appID
            let (source, identity) = try asc.open(app: app)
            client = source
            binding = try await AdsPage(page: source.approvedPage(app: app, page: page, locale: locale), identity: identity)
        } else if page != nil || locale != nil || asc.profile != nil {
            throw OpsError(code: .usageError, message: "Use --page and --locale together for a custom destination.")
        }
        return (binding, client)
    }
}

private struct AdsPrepare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "plan",
        abstract: "Preview and seal one exact change with a new private journal. No remote write.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var selection: AdsSelection
    @OptionGroup var destination: AdsDestination
    @Option(name: .long, help: ArgumentHelp("Single proposed effect.", discussion: AdsChange.Action.allCases.map(\.rawValue).joined(separator: ", ")))
    var action: String
    @Option(name: .long, help: "Three-letter ad account currency, including for enable or pause.") var currency: String
    @Option(name: .long, help: "Campaign ID for an existing campaign or any child.") var campaign: Int?
    @Option(name: .long, help: "Ad group ID within the campaign for an existing group or any child.") var group: Int?
    @Option(name: .long, help: "Existing keyword ID for bid, enable or pause.") var keyword: Int?
    @Option(name: .long, help: "Existing ad ID for enable or pause.") var ad: Int?
    @Option(name: .long, help: "Verified default or custom creative ID for create-ad.") var creative: Int?
    @Option(name: .long, help: "New campaign, group, creative or ad name.") var name: String?
    @Option(name: .long, help: "New purchased keyword text.") var text: String?
    @Option(name: .long, help: "New keyword match type, EXACT or BROAD.") var match: String?
    @Option(name: .long, help: "Positive decimal daily budget or max CPT, up to two fractional digits.") var amount: String?
    @Option(name: .long, help: "New campaign or group start in UTC, yyyy-MM-ddTHH:mm:ss.SSS.") var start: String?
    @Option(name: .long, help: "New campaign or group end in UTC, yyyy-MM-ddTHH:mm:ss.SSS.") var end: String?
    @Option(name: .long, help: "New private plan file. Its journal is created at the same path with .jsonl appended.") var output: String

    func run() async throws {
        guard let action = AdsChange.Action(rawValue: action) else {
            throw OpsError(code: .usageError, message: "Choose one supported ads action from ads plan --help.")
        }
        let (binding, client) = try await destination.resolve(selection)
        let change = try AdsChange(scope: selection.scope, action: action, currency: currency, campaign: campaign, group: group,
                                   keyword: keyword, creative: creative, ad: ad, name: name, text: text, match: match,
                                   amount: amount, start: start, end: end, customPage: binding)
        let plan = try await selection.open(writing: true).plan(change, asc: client)
        let run = AdsRun(output)
        try AssetLibraryFiles.write(plan, to: run.url)
        let journal = try run.store.start(plan: plan, at: StoreResearchOverrides.http.now())
        try run.emit("plan", plan, journal)
    }
}

private struct AdsRun {
    let url: URL
    let store: AdsJournalStore

    init(_ path: String) {
        url = URL(fileURLWithPath: path)
        let journal = url.appendingPathExtension("jsonl")
        store = StoreResearchOverrides.adsJournalFiles.map { AdsJournalStore(url: journal, fileSystem: $0) } ?? AdsJournalStore(url: journal)
    }

    func read() throws -> (AdsPlan, BetaJournal) {
        let plan = try AdsPlan.read(AdsPlan.self, path: url.path)
        return (plan, try store.load(plan: plan))
    }

    /// Runs one command that can change the journal at a time, so that an older read never follows a newer one.
    /// Sign-in and identity checks can fail before any Ads read. Report the recorded state with those errors too.
    func exclusively(_ body: (AdsPlan, BetaJournal) async throws -> Void) async throws {
        // A wrong path must not leave a lock file behind.
        let before = try read()
        var claimed = false
        let busy = OpsError(code: .interactionRequired, message: "Another command is using this ads run. Wait for it to finish, then inspect ads status. This command sent nothing.")
        do {
            try await ExclusiveRun.claim(journal: store.url, busy: busy) {
                claimed = true
                let (plan, journal) = try read()
                try await body(plan, journal)
            }
        } catch {
            let error = error is ReleaseJournalError && !claimed ? OpsError(code: .configurationError,
                message: "Cannot lock this ads run. \(store.url.path).resume.lock must be a regular file that you own and can write. This command sent nothing.") : error
            let (plan, journal) = (try? read()) ?? before
            throw reporting(error, plan, journal)
        }
    }

    /// Every command that fails on an unresolved run repeats what the run recorded from Apple.
    func reporting(_ error: Error, _ plan: AdsPlan, _ journal: BetaJournal) -> Error {
        AdsObservedState.reporting(error, journal, of: plan.draft.change.resource)
    }

    func emit(_ command: String, _ plan: AdsPlan, _ journal: BetaJournal) throws {
        let draft = plan.draft
        let old = draft.context["campaign"]?[ads: "dailyBudget"][ads: "value"]
        let next = plan.desired["dailyBudget"]?[ads: "value"] ?? old
        let state = journal.status == "unknown" ? AdsObservedState.last(in: journal, of: draft.change.resource) : [:]
        func monthly(_ money: JSONValue?) -> JSONValue {
            guard let amount = AdsChange.decimal(money?[ads: "amount"].adsString) else { return .null }
            return ["amount": .string((amount * Decimal(304) / Decimal(10)).description), "currency": .string(draft.change.currency)]
        }
        var data: AdsFields = [
            "plan": try .fromEncodable(plan), "planPath": .string(url.path), "journalPath": .string(store.url.path),
            "runID": .string(journal.runID), "status": .string(journal.status),
            "resourceID": journal.resourceID.map(JSONValue.string) ?? .null,
            "lastEvent": try .fromEncodable(journal.events.last),
            "lastObservedState": state.isEmpty ? .null : .object(state),
            "after": .object(draft.before.merging(plan.desired) { _, new in new }.filter {
                !["systemStatus", "systemStatusReasons", "systemStatusLimitingReasons", "displayStatus", "modificationTime"].contains($0.key)
            }),
            "scheduleTimeZone": "UTC",
            "defaultAdNotice": .string(AdsAccount.defaultAdNotice),
            "budget": ["dailyBefore": old ?? .null, "dailyAfter": next ?? .null,
                       "fullMonthBefore": monthly(old), "fullMonthAfter": monthly(next),
                       "meaning": "Average per day. Individual days can exceed it. Unchanged full month uses 30.4 times daily. Changes and shorter schedules affect actual limits."],
            "delivery": "Enabling can start charges immediately or later under enabled parents and children. Configuration readback does not prove serving."
        ]
        if let page = draft.change.customPage?.page {
            data["storefrontLanguage"] = AdsAccount.storefrontLanguage(page.locale, country: draft.change.scope.market.country)
            let links = draft.context["customPage"]?[ads: "deepLink"]
            data["deepLink"] = links
            data["deepLinkNotice"] = .string(AdsAccount.deepLinkNotice(links))
        }
        if journal.status == "awaiting_authorization" {
            data["maximumGrantDurationSeconds"] = .int(AdsGrant.duration)
            data["authorizationTemplate"] = [
                "schemaVersion": .string(AdsGrant.schema), "planHash": .string(plan.planHash), "runID": .string(journal.runID),
                "authorizationID": .string(UUID().uuidString.lowercased()), "authority": .null, "confirmationText": .null,
                "authorizedAt": .null, "expiresAt": .null
            ]
        } else if journal.events.last?.evidence["reason"] == "readback_mismatch" {
            data["recovery"] = "Readback differs from the plan. Check lastEvent evidence, lastObservedState and current delivery immediately. Never resend. Pausing requires separate consent."
        } else if journal.status == "unknown", state["observedStatus"] == "ENABLED" {
            data["recovery"] = "Apple Ads reported ENABLED, but readback did not finish. Check lastObservedState and current delivery immediately. Use ads reconcile with the original plan. Never resend. Pausing requires separate consent."
        } else if journal.status == "unknown" {
            let evidence = journal.events.last?.evidence
            data["recovery"] = journal.resourceID == nil
                ? .string("Missing create ID. Stop and verify Apple change history with the owner. If lastEvent or the failed apply shows returnedID, check that object. Never adopt by name or issue a replacement."
                    + (evidence?["observedStatus"] == "ENABLED" ? " Apple reported it as ENABLED. Check current delivery immediately." : ""))
                : "Use ads reconcile with the original plan. Never resend."
        }
        try AdsCommand.emit(command, data)
    }
}

private struct AdsStatus: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Inspect a private ads plan, journal and pending grant template offline.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Original sealed Apple Ads plan file.") var plan: String
    func run() throws {
        let run = AdsRun(plan)
        let (sealed, journal) = try run.read()
        try run.emit("status", sealed, journal)
    }
}

private struct AdsCancel: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cancel", abstract: "Close an undispatched ads proposal locally. Active ads are unaffected.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Original sealed Apple Ads plan file.") var plan: String
    func run() throws {
        let run = AdsRun(plan)
        let (sealed, journal) = try run.read()
        guard journal.status == "awaiting_authorization" else {
            // Without an ID, as after a lost response to a creation, there is nothing to reconcile.
            let next = journal.status == "unknown" && journal.resourceID == nil
                ? "ads reconcile cannot find a creation without its ID. Inspect ads status." : "Reconcile unknown writes."
            throw run.reporting(OpsError(code: .interactionRequired, message: "Only pending proposals can be cancelled. \(next) Pausing needs a new plan."), sealed, journal)
        }
        let closed = try run.store.append(plan: sealed, expectedHead: journal.head, at: StoreResearchOverrides.http.now(), kind: .cancelled)
        try run.emit("cancel", sealed, closed)
    }
}

private struct AdsApply: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "apply", abstract: "Dispatch one granted ads change once and verify it by ID.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var credentials: AdsCredentials
    @OptionGroup var asc: AdsASC
    @Option(name: .long, help: "Original sealed Apple Ads plan file.") var plan: String
    @Option(name: .long, help: "Private 15-minute grant recording direct consent for this action, plan and run.") var authorization: String

    func run() async throws {
        let run = AdsRun(plan)
        try await run.exclusively { sealed, journal in
            guard journal.status == "awaiting_authorization" else {
                try run.emit("apply", sealed, journal)
                return
            }
            let grant = try AdsPlan.read(AdsGrant.self, path: URL(fileURLWithPath: authorization).path)
            try grant.authorize(sealed, journal: journal, at: StoreResearchOverrides.http.now())
            let execution = try await AdsExecution(api: credentials.connect(), plan: sealed, store: run.store, asc: asc.client(sealed))
            try await run.emit("apply", sealed, execution.apply(grant))
        }
    }
}

private struct AdsReconcile: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reconcile", abstract: "Verify by recorded ID without replaying any ads change.")
    @OptionGroup var global: GlobalOptions
    @OptionGroup var credentials: AdsCredentials
    @OptionGroup var asc: AdsASC
    @Option(name: .long, help: "Original sealed Apple Ads plan file.") var plan: String
    func run() async throws {
        let run = AdsRun(plan)
        try await run.exclusively { sealed, journal in
            guard journal.status == "unknown", journal.resourceID != nil else {
                try run.emit("reconcile", sealed, journal)
                return
            }
            let execution = try await AdsExecution(api: credentials.connect(), plan: sealed, store: run.store, asc: asc.client(sealed))
            try await run.emit("reconcile", sealed, execution.reconcile())
        }
    }
}
