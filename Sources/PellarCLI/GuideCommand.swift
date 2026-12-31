import ArgumentParser
import PellarCore
import Foundation

/// Offline orientation: what the tool can do and which writes cannot be undone,
/// which `--help` cannot say. Per-workflow steps live in `WorkflowGuide`; consent
/// judgment lives in the packaged skill.
public struct GuideCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "guide",
        abstract: "Print the operational guide: paths, irreversible steps, and what to read."
    )

    @OptionGroup public var global: GlobalOptions

    @Option(name: .customLong("topic"), help: "Read only one workflow; omit for the overview and topic index.")
    public var topic: GuideTopic = .overview

    @Option(name: .customLong("app"), help: "Show operations available for this ASC app, including writes whose permission is unknown.")
    public var app: String?
    @Option(name: .customLong("project"), help: "Project whose capability routes apply to this app.")
    public var project: String?
    @OptionGroup public var credentials: ASCCredentialOptions
    public init() {}

    private struct Entry {
        let key: String
        let text: String
    }

    private static let principles: [String] = [
        "Query before asking the user. Build numbers, group IDs, current store copy and accepted screenshot sizes are all readable. Seal the next build number from the App Store Connect version train and apply it during Archive. Preserve the marketing version unless explicitly changed.",
        "For a normal TestFlight delivery, show What to Test and the exact plan/run scope once, then proceed under that recorded confirmation. Each write still needs its own exact grant. App Store actions, changed scope and future builds are outside this delivery approval; see guide --topic testflight.",
        "run reconcile observes remote state and may append local journal observations; it never applies a remote write.",
        "unknown is not failure. It means the remote effect is undetermined. Observe the real state instead of repeating the write.",
        "Report stages separately: archive, upload, processing, TestFlight assignment, Beta Review, App Store submission, release request, customer-visible release. Never collapse them into one claim.",
        "Steps whose remote state already matches seal themselves during reconcile, so a run usually needs far fewer confirmations than it has steps.",
        "Use --json --non-interactive. --non-interactive is an I/O mode, never authority.",
        "For setup, select the user's goal and follow the single setup.nextAction. Preserve target/profile and offline constraints; ready or complete never grants an Apple write, and unchanged input must not loop.",
    ]

    private static let irreversible: [Entry] = [
        .init(
            key: "api run apply",
            text: "Check who loses access, which signing assets and services are affected, and the exact market, offer or submission. Removal, revocation and ending preorders can have immediate effects."
        ),
        .init(
            key: "sync-app-store-screenshots",
            text: "Replaces the targeted locale/device sets by deleting their images before uploading. Read the current sets first and prepare local files with `assets screenshots prepare`. Apple specifications and previously accepted assets provide size evidence; a stored size is not an exhaustive list of accepted sizes."
        ),
        .init(
            key: "upload",
            text: "A build number is spent forever."
        ),
        .init(
            key: "submit-app-store-review",
            text: "The version record becomes uneditable: screenshots and copy can no longer change."
        ),
        .init(
            key: "request-app-store-release",
            text: "Customer-visible, with no automated rollback. Always its own high-impact grant; never bundled with submission."
        ),
    ]

    private static let paths: [Entry] = [
        .init(key: "setup", text: "Reuse task credentials with init --goal configure|testflight|app-store|reports|apple-ads, configure project identity/policies through projects configure, and verify through doctor --goal. Start with guide --topic setup; reports can use an exact --app without an Xcode registry."),
        .init(key: "ads", text: "For Apple Ads paid search, start with guide --topic ads and Skills/pellar/references/ads.md. Distinguish campaign reports from ASO research. Every ad change needs independent consent."),
        .init(key: "market", text: "For product discovery without an app ID, follow guide --topic market and Skills/pellar/references/discovery.md. Start with market cross and market leads. Explain the storefront choice. Without dated evidence or agreed Apple Ads research, search demand is unknown."),
        .init(key: "aso", text: "For recent downloads, acquisition changes or a post-release review, use reports acquisition with guide --topic aso and Skills/pellar/references/aso.md. For public keyword and competitor research, use aso observe, aso competition and aso assess without credentials. Compare an exact version's copy with saved popularity through aso listing. For optional Apple Ads demand research, use init --goal apple-ads at first use or later and follow Skills/pellar/references/aso-data.md."),
        .init(key: "reports", text: "Find an existing Analytics Report request, or prepare its separately authorized creation. Start with guide --topic reports."),
        .init(key: "api", text: "For team access, signing assets, identifiers, devices, review replies, prices, territories, preorders, subscription offers, offer codes or standalone product submissions, guide --topic api identifies the exact operation and workflow."),
        .init(
            key: "testflight",
            text: "plan scaffold → plan create/validate → run start → reconcile → authorization-template.testFlightDelivery → one complete What-to-Test/delivery confirmation → reconcile and derive exact grants → resume until planned beta groups are available. Processing/review waits do not require another confirmation."
        ),
        .init(
            key: "app-store",
            text: "With a predecessor TestFlight run, a promotion plan adopts that uploaded build and composes no build or upload step. Without one, release --channel app-store composes archive, export, upload and TestFlight steps first. Then: create version record, bind build, export compliance, release schedule, localizations, screenshots, listing name and subtitle, review detail, readiness, then the three-step submission grant. Customer release stays separate."
        ),
    ]

    private static let reads: [Entry] = [
        .init(key: "projects list", text: "Resolve exact registered project identities; a missing registry is setup work, not permission to guess from the current directory."),
        .init(key: "projects configure", text: "Preview project identity or explicit release policies; only --write saves and --online permits remote reads."),
        .init(key: "doctor", text: "Goal-scoped setup verification; --no-probe retains unknown evidence without private-key/JWT, network, Keychain or checkout commands."),
        .init(key: "apps performance", text: "Field performance overview, metric populations and signatures."),
        .init(key: "apps availability-preflight", text: "Current availability for exact target territories, including unknown states and CHN portal-only compliance checks."),
        .init(key: "asset-library reference", text: "Dynamic Duo and other Asset Library specifications; independent material workflow."),
        .init(key: "custom-product-pages list", text: "Custom product pages, versions, localizations and deep links; guide --topic product-pages."),
        .init(key: "experiments list", text: "Product page optimization v2 experiments and treatments; guide --topic product-pages."),
        .init(key: "builds list", text: "The next build number."),
        .init(key: "beta-groups list", text: "Exact group IDs, audience, distribution and planEligibility."),
        .init(key: "beta-review show", text: "What a Beta Review metadata sync would overwrite."),
        .init(key: "beta-review status", text: "One build's submission state, independent of any plan."),
        .init(key: "app-store-versions list", text: "Which build a marketing version points at."),
        .init(key: "app-store-versions store-copy", text: "Current listing and per-version copy."),
        .init(key: "app-store-versions screenshots", text: "Per device class: existing files, processed dimensions, delivery state and diagnostics."),
        .init(key: "app-store-versions review-submissions", text: "Which submission already holds a version, when a write conflicts."),
    ]

    private static let traps: [String] = [
        "Xcode 26 creates an empty Build Upload reservation during export; the upload must adopt it or a duplicate appears.",
        "One UUID is reused as build ID, Build Upload ID and submission ID. Expected, not a collision.",
        "submittedDate can be null on an APPROVED submission; evidence records not_reported_by_asc rather than inventing one.",
        "Apple may approve a later build of a reviewed marketing version quickly; query beta-review status instead of inferring failure or approval from elapsed time.",
        "Apple keeps processing a screenshot after accepting the commit; read-back is UPLOAD_COMPLETE with a null checksum until it finishes.",
        "Promotional text is exempt from the release cycle: a plan carrying only promotionalText writes during review and after release. Any other localized field in the same plan restores the full gate.",
    ]

    private static let documents: [Entry] = [
        .init(key: "Skills/pellar/SKILL.md", text: "Agent rules: when to act, what a confirmation must state, how to report. Load references/consent.md before asking for any write confirmation."),
        .init(key: "docs/contract.md", text: "Machine contract: envelope, error codes, schemas and authorization actions. Read only when touching machine semantics."),
    ]

    private static func array(_ entries: [Entry]) -> JSONValue {
        .array(entries.map { .object(["key": .string($0.key), "text": .string($0.text)]) })
    }

    public func run() throws {
        let context = OpsContext.current
        let command = "\(context.toolName) guide"
        let available = GuideTopic.available(for: context.toolName)
        guard available.contains(topic) else {
            throw OpsError(
                code: .usageError,
                message: "Topic \(topic.rawValue) is not available on \(context.toolName).",
                details: ["topics": .array(available.map { .string($0.rawValue) })]
            )
        }
        let operations: [String]? = try app.map { id in
            let denied = try OperationAccess.deniedOperations(app: id, project: project, credentials: credentials)
            return try OfficialAPICatalog.bundled().operations.map(\.operationID).filter { !denied.contains($0) }
        }
        if topic != .overview {
            try WorkflowGuide.emit(topic: topic, tool: context.toolName, available: available, operations: operations)
            return
        }
        if context.mode.json {
            var data: [String: JSONValue] = [
                    "principles": .array(Self.principles.map(JSONValue.string)),
                    "irreversible": Self.array(Self.irreversible),
                    "paths": Self.array(Self.paths),
                    "reads": Self.array(Self.reads),
                    "traps": .array(Self.traps.map(JSONValue.string)),
                    "documents": Self.array(Self.documents),
                    "topics": .array(available.map { .string($0.rawValue) }),
                    "nextCommand": .string("\(context.toolName) guide --topic <topic> --json"),
            ]
            if let operations { data["availableOperations"] = .array(operations.map(JSONValue.string)) }
            context.channels.out(EnvelopeEncoding.encode(.success(command: command, data: data)))
            return
        }
        var lines: [String] = []
        func section(_ title: String, _ body: [String]) {
            lines.append("")
            lines.append(title)
            lines.append(String(repeating: "─", count: title.count))
            lines.append(contentsOf: body)
        }
        lines.append("\(context.toolName) — operational guide")
        lines.append("Topics: \(available.map(\.rawValue).joined(separator: ", ")). Use guide --topic <topic>.")
        section("PRINCIPLES", Self.principles.map { "• \($0)" })
        section(
            "IRREVERSIBLE (in order of regret)",
            Self.irreversible.enumerated().map { "\($0.offset + 1). \($0.element.key)\n   \($0.element.text)" }
        )
        section("PATHS", Self.paths.map { "• \($0.key)\n   \($0.text)" })
        section("READ CURRENT TRUTH", Self.reads.map { "• \($0.key) — \($0.text)" })
        if let operations { section("AVAILABLE OPERATIONS", operations) }
        section("TRAPS", Self.traps.map { "• \($0)" })
        section("READ NEXT", Self.documents.map { "• \($0.key)\n   \($0.text)" })
        context.channels.out(lines.joined(separator: "\n"))
    }
}
