import ArgumentParser
import PellarCore
import PellarExecution

public enum GuideTopic: String, CaseIterable, ExpressibleByArgument, Sendable {
    case overview, setup, credentials, testflight
    case betaGroups = "beta-groups"
    case betaDescriptions = "beta-descriptions"
    case appStore = "app-store"
    case screenshots
    case promotionalText = "promotional-text"
    case recovery, reports
    case performance, availability
    case subscriptionReports = "subscription-reports"
    case assetLibrary = "asset-library"
    case productPages = "product-pages"
    case productReview = "product-review"
    case retentionMessages = "retention-messages"
    case phasedReleases = "phased-releases"
    case api
    case milestones
    case aso, ads, market

    static func available(for tool: String) -> [GuideTopic] {
        allCases
    }
}

/// Human-authored workflow semantics complement the code-derived parameter
/// catalog. Every `reads` path must resolve in the catalog (GuideCommandTests).
enum WorkflowGuide {
    struct Read {
        let path: String
        let reason: String
        var options: [String] = []

        static func inspectPost(_ resource: String, reason: String) -> Self {
            .init(path: "api show", reason: reason, options: ["--method", "POST", "--path", resource])
        }

        var command: String { ([path] + options).joined(separator: " ") }
        var json: JSONValue {
            var entry: [String: JSONValue] = ["key": .string(path), "text": .string(reason)]
            if !options.isEmpty {
                let arguments = path.split(separator: " ").map(String.init) + options
                entry["arguments"] = .array(arguments.map(JSONValue.string))
            }
            return .object(entry)
        }
    }
    struct Topic {
        let purpose: String
        let reads: [Read]
        let steps: [String]
        let boundaries: [String]
    }

    static func content(_ topic: GuideTopic, tool: String) -> Topic {
        switch topic {
        case .market:
            return .init(
                purpose: "Discover independent product opportunities from a storefront or category without an app ID.",
                reads: [
                    .init(path: "market cross", reason: "Start here without a term or app ID. Sample free, paid and top-grossing charts in 1–5 countries and look every product up in all of them."),
                    .init(path: "market leads", reason: "List products in one country that merit a closer look, with the evidence. Add search snapshots, --baseline for changes over time and --compare for other countries."),
                    .init(path: "market scan", reason: "Search for a job in local words without signing in. With agreed Apple Ads research, discover search terms."),
                    .init(path: "market report", reason: "Inspect sample coverage and category rankings, filter terms and compare markets or dates."),
                    .init(path: "market research", reason: "Read public competitor listings, version history, price labels, portfolios and reviews."),
                    .init(path: "market gaps", reason: "Classify charted products offline in both directions. Drill into one with --app."),
                    .init(path: "market replay", reason: "Import a private manifest of saved public responses or ASO evidence offline."),
                    .init(path: "profiles list", reason: "Only for requested or agreed Apple Ads research, find the existing profile."),
                    .init(path: "aso accounts", reason: "Only for that research, confirm the exact account with --profile or a legacy --ads-directory.")
                ],
                steps: [
                    "Read Skills/pellar/references/discovery.md. Explain the question and storefront choice. Use the requested market or justify each choice by audience, distribution or a comparison to test. State assumptions.",
                    "Without an account, app ID or seed term, run market cross --country CODE --output-directory DIR, then the command in its next field, market leads --snapshot DIR/CODE.json. Leads leave games out. Keep the --genre GAMES that next adds after a games-only run, or add --games to include games in a mixed sample. Leads are places to look.",
                    "Search for each job before showing it. Run market scan --country CODE --skip-charts --term WORDS --output sample.json and market report --snapshot sample.json --all-terms. Then run market leads with both snapshots and the same --genre or --games. Its sameSearch compares each new product with the others in the same results.",
                    "Show a varied handful with evidence for and against, sample sizes and how you chose the terms. Do not rank them. Agree with the user which ones to take apart and how.",
                    "Search demand is unknown without dated evidence or Apple Ads Insights. Insights reads the user's own account, so use it only when the user asked for it or agreed. Distinguish ambiguous accounts, request failures and omitted terms. Keep unverified leads separate.",
                    "With that consent run market scan --country CODE --profile LABEL --ad-account ID --period PERIOD --skip-charts --depth 0 --output demand.json. For a legacy identity replace --profile LABEL with --ads-directory DIR. Omit --term to discover queries. Inspect market report --snapshot demand.json --all-terms. Repeat with a new output and positive --depth or explicit --term values to sample supply.",
                    "Inspect sources, unavailable fields and failures. A run waits out short rate limits by itself, so let it finish. For a failure that remains respect its retry delay, then repeat the same settings with --reuse and a new output.",
                    "For gaps between countries run market cross, then market gaps. Turn each product into a user task and check it with local queries before recommending it.",
                    "For a lead the user picks, group related queries by intent, compare alternatives, a baseline and recent reviews, identify barriers, propose a small validation and specify a stopping rule."
                ],
                boundaries: [
                    "Public GETs send queries and IDs to Apple. Use separate Ads credentials only for research the user requested or agreed to. No enrollment, campaign changes or Apple writes.",
                    "Keep snapshots private. Separate API order, free charts and relative popularity. Missing evidence stays unknown. Never infer installs or revenue."
                ])
        case .ads:
            return .init(
                purpose: "Review Apple Ads attribution and manage single-storefront App Store search results campaigns with manual CPT bids.",
                reads: [
                    .init(path: "profiles list", reason: "Resolve the dedicated Apple Ads profile."),
                    .init(path: "doctor", reason: "Verify OAuth and ACL discovery using the apple-ads goal."),
                    .init(path: "aso accounts", reason: "Select the exact account and check roles."),
                    .init(path: "ads inventory", reason: "Check currency, time zone, eligibility and IDs. Use --campaign for the delivery tree or --creative for matching creative review records."),
                    .init(path: "ads report", reason: "Compare spend, taps and attributed installs by purchased keyword and matched search term."),
                    .init(path: "ads weekly-terms", reason: "Inspect low-volume terms separately across campaigns in a storefront."),
                    .init(path: "ads status", reason: "Inspect the local preview and run state. No remote request.")
                ],
                steps: [
                    "Read Skills/pellar/references/ads.md. Use init --goal apple-ads if needed. Keep research read-only. Select one ad account, app and country. Check active delivery, eligibility, budget, ad groups, creatives and existing keywords before proposing changes.",
                    "Use ads report over comparable ORTZ periods. Rank keyword spend, distinguish tap and total installs and check sample size, lag and search intent. Compare tap CPI with an owner target. Keep suppressed terms unknown. Use ads weekly-terms for independent UTC week discovery.",
                    "For a new search campaign use ads plan for create-campaign (name, amount and bounded UTC start/end), create-group (campaign, name, default bid amount and schedule), then create-keyword (campaign, group, text, EXACT or BROAD match and bid amount). Complete each separately and use its verified ID.",
                    "For a custom destination read Skills/pellar/references/custom-pages.md. Verify the approved visible page with ads inventory --page --locale. Use the same selectors and independent ASC profile for create-creative and create-ad under paused parents, and for changes involving active custom creatives. Use ads report --include-ads for attributed results.",
                    AdsAccount.defaultAdNotice + " Only plan create-creative (account-wide default or custom page) or create-ad (campaign, group, creative ID and name) for an explicitly requested and supported association. Check the dashboard and reuse verified creatives.",
                    "Use budget with campaign, group-bid with campaign and group, or keyword-bid with campaign, group and keyword. Give one amount and the account currency. For pause or enable select exactly one target with all parent IDs. For a new campaign enable children individually while the campaign remains paused. Confirm the entire active tree before enabling the campaign last.",
                    "Show the ads plan output and record the owner's direct reply in one short-lived grant. Use ads apply once or retire an unused proposal locally with ads cancel. Read ads status after interruption and ads reconcile for an unknown ID-bound result. Check system status, then compare reports against the saved baseline."
                ],
                boundaries: [
                    "Daily budget is an average. A day may exceed it. A full unchanged month uses 30.4 days. A CPT bid limits price per tap. Neither is an experiment-wide stop.",
                    "Every enable, resume and spending increase requires its own explicit consent. Never replay an intent or infer a missing creation ID from a name. Configured ENABLED does not prove serving.",
                    "No automated bidding, negative keywords, deletions, billing changes or revenue attribution. Match type is immutable. Use an independent pause and new paused keyword."
                ])
        case .aso:
            return .init(
                purpose: "Research keywords and storefront opportunities, agree on concrete proposals, execute exact authorized changes and evaluate available acquisition evidence.",
                reads: [
                    .init(path: "projects show", reason: "Resolve the registered app and its project policy."),
                    .init(path: "app-store-versions list", reason: "Check one known marketing version's state and build."),
                    .init(path: "api read", reason: "List every App Store version of the app when no version string is known yet; load references/official-api.md first."),
                    .init(path: "app-store-versions store-copy", reason: "Snapshot exact localized listing and version copy, with the app info each listing row belongs to."),
                    .init(path: "app-store-versions screenshots", reason: "Snapshot current locale/device screenshot order and delivery state."),
                    .init(path: "reports doctor", reason: "Check the configured Analytics identity and access independently of release or Finance access."),
                    .init(path: "reports requests list", reason: "Discover existing report requests for the exact app."),
                    .init(path: "reports list", reason: "Discover available report names and IDs before selecting acquisition data."),
                    .init(path: "reports instances list", reason: "Select the actual report period and granularity."),
                    .init(path: "reports download", reason: "Keep every relevant DAILY instance and its completed manifest, including later corrections."),
                    .init(path: "reports acquisition", reason: "Compare equal event-date windows offline by territory and source. Save private evidence for follow-up."),
                    .init(path: "reports pages", reason: "Group Detailed reports of one granularity by Page Title offline, such as a custom product page's views and downloads."),
                    .init(path: "aso observe", reason: "Sample public Search API order, watched app listings and competitors in one country."),
                    .init(path: "profiles list", reason: "Select a local Apple Ads profile separately from App Store Connect."),
                    .init(path: "init", reason: "Use --goal apple-ads on first use or later. Follow setup.nextAction and pause for the owner."),
                    .init(path: "doctor", reason: "Verify only the selected Ads profile with --goal apple-ads."),
                    .init(path: "aso setup", reason: "Resume the same local setup as init --goal apple-ads."),
                    .init(path: "aso accounts", reason: "Only for authorized Apple Ads research, check the separate OAuth identity and account roles."),
                    .init(path: "aso popularity", reason: "Read a bounded sample of relative term popularity for one country, genre and week or month."),
                    .init(path: "aso listing", reason: "Save an exact version's name, subtitle and keywords for the storefront's languages and compare them with saved popularity."),
                    .init(path: "aso competition", reason: "List public facts about the top saved search results per term and their overlap. No difficulty score."),
                    .init(path: "aso assess", reason: "Review private history offline, optionally with a verified acquisition comparison for that country."),
                    .init(path: "custom-product-pages list", reason: "Inspect existing custom product pages before proposing audience variants."),
                    .init(path: "experiments list", reason: "Inspect experiment state; a running experiment is not evidence of uplift."),
                    .init(path: "experiments show", reason: "Bind experiment and treatment identities to separately observed outcome evidence; this read has no outcome statistics."),
                ],
                steps: [
                    "Establish enough product context and show the owner a sourced understanding. Load Skills/pellar/references/aso.md; it owns the owner checkpoints of every stage.",
                    "Agree on the objective and market: app, audience, locale, territory, platform and discovery, download or page-conversion objective.",
                    "For download trends or a store change, load Skills/pellar/references/aso-data.md. Discover and download both Standard DAILY families. Pass each manifest to reports acquisition with one app, territory/device scope and --output. Use --end for trends or --exposure-date for a verified change. Use aso observe for public keywords without credentials. Only for requested relative demand, follow init --goal apple-ads or resume with aso setup. Verify access with doctor --goal apple-ads, select from aso accounts and test with aso popularity. For keyword research save the exact version's copy with aso listing, query its not_queried keywordTerms with aso popularity and read aso competition for the sampled terms.",
                    "Use aso assess for saved research. Keep capture dates distinct from report dates. Inspect status, daily coverage, absolute changes by territory and source, and single-day spikes. Compare live and prior localized copy and ordered screenshots with the product context, exposure dates, concurrent releases and traffic mix. Separate observations from hypotheses and propose a check that could disprove each priority.",
                    "Prepare a concrete proposal and measurement plan: exact localized copy or ordered visual variants, hypothesis, metric, guardrails and decision rule. Separate metadata before/after observation from randomized PPO tests.",
                    "Execute only the confirmed scope through guide --topic app-store, promotional-text, screenshots, asset-library or product-pages, keeping their plans, grants and drift checks.",
                    "Reopen the private comparison and exposure evidence. For missing or provisional dates check skipped and later DAILY instances. Follow continuations.compare with new --manifest inputs and a fresh --output. For older snapshots add the saved request listing with --requests once. Explain no_rows using noRowsBasis. Report comparableDays per metric with coverage and selection bias. Keep whole-window deltas separate. Resume on corrections and report worse, inconclusive or blocked results without replaying any effect.",
                ],
                boundaries: [
                    "Choose reads for the question. The CLI computes observed counts and event ratios. The agent owns product interpretation and proposals. Search can include ads. Downloads can bypass the product page. Before/after evidence cannot isolate a keyword or creative effect.",
                    "Everything up to and including the proposal is read-only. Report-request creation needs its own authority; Finance access is not required.",
                    "Public result order does not establish device rank. Apple Ads popularity is relative demand, never absolute volume, competitor sales or keyword-attributed downloads. Missing or suppressed data stays unknown.",
                    "PPO reads expose structure and state, not result metrics, and no public API or report provides PPO outcome statistics: record the gap, recheck on an official API or report update, and use no browser or manual-user fallback. ppo-promotions prepare/status promotes media of a non-running treatment; experiments icon-prepare selects a draft treatment icon; experiments stop-prepare seals a separate irreversible stop. Disclose that Pellar has not verified the stop on live App Store Connect. Promotion requires a non-running experiment.",
                    "On a missing permission, metric or execution route, report the exact gap. Ask before preparing or importing a key. Only the owner can approve a single local clipboard read after copying the identifier block. Diagnosis-only authority never creates a key, buys a data source, submits a release or starts an experiment.",
                ]
            )
        case .productReview:
            return .init(
                purpose: "Prepare and submit exact In-App Purchase, subscription and group versions with an optional bound binary through independent, recoverable review effects.",
                reads: [
                    .init(path: "product-review inspect", reason: "Discover owned parents and exact version candidates without selecting the latest."),
                    .init(path: "product-review metadata-prepare", reason: "Prepare a separate exact API plan for a draft version or localization."),
                    .init(path: "product-review screenshot-prepare", reason: "Seal one owned parent review screenshot and its exact local file for independent upload authorization."),
                    .init(path: "product-review prepare", reason: "Seal the exact review targets, content, prerequisites and complete submission effect set."),
                    .init(path: "product-pages plan authorization-template", reason: "Preview the original plan/run action scope before deriving an external grant from direct confirmation."),
                    .init(path: "product-review status", reason: "Read original submission, items, version outcomes or screenshot processing without applying a write."),
                ],
                steps: [
                    "Resolve the exact app and configured identity, then inspect its products and versions. Present readable product/type/version choices only when ambiguous; construct IDs, target arguments and paths for the owner. Reuse an appropriate draft instead of creating another.",
                    "Prepare missing version metadata through metadata-prepare or an exact generic API update. Preview content and obtain its independent authorization. Price and availability changes are separate effects; preparing or submitting a review never authorizes them.",
                    "If a required review screenshot is missing, use screenshot-prepare with the exact owned parent and verified file. The screenshot grant covers that file's reservation, transfer and commit, with durable phase evidence; server upload ranges are technical work for the agent. Observe processing before preparing review. Optional promotional images are not an additional universal prerequisite.",
                    "Prepare the explicit product-version target set and required group version. Verify app/parent/version ownership, prior approval prerequisites, complete content, identity and project policy. For a first product inspect with --platform, then select --app-store-version-id and --build-id for a joint submission. Confirm release timing, phased release, ordered storefront media and all review items.",
                    "Show the complete review effect set and collect direct confirmation. Use the returned managed plan/run argv and the existing product-pages grant protocol. Each submission creation, item addition and submit has its own durable intent, while the owner's approval covers the exact complete action scope. Never include an unrelated item or binary submission.",
                    "Observe the original run. Report local execution, submission state, item state, version approval and sale visibility separately. An unknown write is observed, never replayed. A recoverable fully known draft requires a newly sealed exact recovery plan and grant; do not discover ownership by name or creation time.",
                ],
                boundaries: [
                    "For a standalone submission by product or group ID see guide --topic api. Joint submission needs the exact bound build and app version together with the product targets.",
                    "Review screenshot upload, metadata/pricing edits, product submission, app binary submission and customer-visible release keep distinct authority. A group review is not approval of every subscription in that group.",
                    "Plans and journals use the existing typed product-pages engine and managed artifacts. Preparation, stored files and successful reads grant no Apple write authority.",
                    "ACK, accepted review items and completed local effects are not proof of approved products or current sale visibility. Tests are synthetic unless exact live evidence is recorded separately.",
                ]
            )
        case .assetLibrary:
            return .init(
                purpose: "Prepare and manage exact Asset Library media and App Store version placements without releasing a binary.",
                reads: [
                    .init(path: "asset-library reference", reason: "Read and save exact dynamic features/groups/specs, including Duo display classes."),
                    .init(path: "asset-library show", reason: "Resolve the intended app's library ID."),
                    .init(path: "asset-library target-placements", reason: "Read the complete existing localization/group baseline and order."),
                    .init(path: "asset-library review-prepare", reason: "Seal an exact standalone review plan for processed, unplaced images/videos against this app's live version; no remote writes."),
                    .init(path: "asset-library review-status", reason: "Observe recorded review IDs and individual approval states, not storefront publication."),
                    .init(path: "asset-library prepare", reason: "Validate local image/video bytes against a saved dynamic reference snapshot."),
                    .init(path: "asset-library plan create", reason: "Seal the independent material plan; no IPA or release predecessor is required."),
                    .init(path: "asset-library plan authorization-template", reason: "Inspect the exact action scope for this material plan/run."),
                    .init(path: "asset-library run reconcile", reason: "Observe the exact recorded resources without replaying an uncertain effect."),
                ],
                steps: [
                    "Header and Search are independent creative slots. prepare seals orderingPolicy=independent_slots only when the exact reference limits each type/group to one asset; these plans verify membership without an ordering POST. Never rank Header against Search or omit screenshot/preview ordering through this policy.",
                    "For a legacy singleton ordering unknown, reconcile is observe-only. Fresh exact identity/membership/reference proofs may append ordering_not_applicable and finish as complete_with_non_applicable_ordering. Report orderingResolutions separately; this does not verify the old request succeeded, and no original plan or journal event is rewritten.",
                    "Use reference --output to save the typed snapshot, then prepare files and an explicit target fragment with verified dynamic group selection. Omit --spec-id to uniquely match each file; this supports mixed Duo inner/outer sizes in one ordered target. Pin --spec-id if matching is ambiguous.",
                    "For standalone asset review, use asset-library review-prepare with exact app/platform/live review-version and repeated image/video IDs. Load Skills/pellar/references/asset-review.md. The prepared plan runs through product-pages plan/run with its separate submit_asset_library_assets grant; only an isolated asset-only review is sent, never an app version or publication. Follow approval through asset-library review-status.",
                    "Create a new immutable material plan and start its journal. Preview app/library, exact files/specs, targets, baseline and intended order.",
                    "Obtain separate exact confirmation for upload, placement creation and ordering; validate the corresponding original bounded grant before resume.",
                    "To replace inherited media, prepare with one --remove per exact baseline placement ID plus --witness-localization-id/--witness-baseline (the live previous version's same group), save with --output, and compose with plan create --prepared. Removal runs after upload and before create/order, under its own remove_asset_library_placements grant; the template's confirmationFacts list every placement, asset, page and witness.",
                    "If the first write gate rejects before dispatch and its original intent CAS succeeds, aborted_no_write returns this effect to awaiting_authorization. Review the same scope and obtain new direct confirmation and a new grant ID; resume creates a new attempt.",
                    "On unknown, cancellation, expiry after any write or drift, stop writes and reconcile this same plan/journal; never infer missing resource IDs or repeat a reservation. An unknown attempt, or an intent left by a crash, cannot be closed as no-write.",
                ],
                boundaries: [
                    "Material plans do not archive/export/upload a binary, submit review or release. Standalone review has its own prepared plan and exact grant in the store-content engine. Library media deletion still requires delete_asset_library_media and zero-placement proof; removing a placement does not delete media. There is no group-wide clear.",
                    "The writable parent is an editable PREPARE_FOR_SUBMISSION localization selected by feature: APP_STORE_VERSIONS (version), CUSTOM_PRODUCT_PAGES (page localization) or PRODUCT_PAGE_OPTIMIZATIONS (treatment localization). In-app event authoring and approved live-version replacement are outside this surface.",
                    "Processing readiness, asset review, placement state and storefront visibility are separate. A matched material run is not review approval or a verified storefront appearance.",
                    "Existing baseline members must be preserved. Apple commit uses uploaded:true; local SHA evidence does not invent a remote checksum field.",
                ]
            )
        case .retentionMessages:
            return .init(
                purpose: "Configure ASC retention messages through exact API plans, reuse Asset Library images, submit sealed content for review and observe outcomes.",
                reads: [
                    .init(path: "retention-messages list", reason: "Find the exact app's existing messages before creating or selecting one."),
                    .init(path: "retention-messages show", reason: "Read all versions, copy and subscription associations; select an exact draft, never latest implicitly."),
                    .init(path: "api show", reason: "Inspect retention message, localization, subscription and retention offer schemas before constructing exact inputs."),
                    .init(path: "api read", reason: "Resolve subscriptions, price points, existing offers and their eligibility/prices from Apple."),
                    .init(path: "asset-library reference", reason: "Discover RETENTION_MESSAGING image specifications and singleton placement policy."),
                    .init(path: "asset-library target-placements", reason: "Read the selected retention version's exact current image baseline."),
                    .init(path: "retention-messages review-prepare", reason: "Seal localized text, image, subscription/offer facts and exact independent review scope; writes only a private plan."),
                    .init(path: "retention-messages review-status", reason: "Observe original review IDs and exact version approval separately from customer visibility."),
                ],
                steps: [
                    "Resolve the exact app, message, version and subscriptions, then load Skills/pellar/references/retention-messages.md; it owns the owner previews, the per-operation order and the offer-pricing gap.",
                    "Inspect before authoring: read every message version and association, existing offers, price points and storefront languages. Preserve an approved version and work in a separate editable draft.",
                    "Configure one exact operation at a time with api plan create and api run, reading back each returned identity, localization and relationship.",
                    "For an image, reuse asset-library prepare/plan/run with the dynamic RETENTION_MESSAGING reference, the exact version as parent and its baseline.",
                    "Seal review with retention-messages review-prepare, start a product-pages run and obtain its exact submit_retention_message_version grant.",
                    "Reconcile the original product-pages run and read retention-messages review-status; report submitted, in review, rejected and version-approved separately.",
                ],
                boundaries: [
                    "Configuration writes, image upload and placement, review submission, subscription reassignment and deletion each keep an independent exact plan and grant. Deleting a message or offer is irreversible.",
                    "This reuses generic API execution and product-pages review journals. Approval may replace published content automatically; subscriber display and retention uplift remain unverified.",
                    "The real-time Retention Messaging API and server-to-server decisioning are outside this ASC workflow.",
                ])
        case .productPages:
            return .init(
                purpose: "Inspect and author custom product pages and v2 experiments, and execute separately prepared asset-only review plans; media upload and placements stay in Asset Library.",
                reads: [
                    .init(path: "custom-product-pages list", reason: "Pages with name, sharing URL and visibility."),
                    .init(path: "custom-product-pages distribution", reason: "Inspect approved localized keyword IDs or prepare an exact keyword or page visibility change."),
                    .init(path: "custom-product-pages show", reason: "One page's versions (state, deepLink) and localizations."),
                    .init(path: "custom-product-pages localization", reason: "Promotional text, placements and legacy screenshot sets of one page localization."),
                    .init(path: "experiments list", reason: "v2 experiments with state, platform and trafficProportion."),
                    .init(path: "experiments show", reason: "One experiment's treatments and their localizations."),
                    .init(path: "experiments localization", reason: "Placements and legacy screenshot sets of one treatment localization."),
                    .init(path: "experiments stop-prepare", reason: "Read the running experiment and prepare one irreversible stop for separate consent. Live stop behavior is unverified."),
                    .init(path: "experiments icon-prepare", reason: "Prepare one exact draft treatment icon change with credential identity and baseline."),
                    .init(path: "ppo-promotions prepare", reason: "Seal complete before/after media for one non-running experiment treatment."),
                    .init(path: "ppo-promotions status", reason: "Observe the original promotion run without dispatching another write."),
                    .init(path: "product-pages plan show", reason: "Per-operation human preview before any confirmation."),
                    .init(path: "product-pages plan authorization-template", reason: "Exact scope of the next action; it is not consent."),
                    .init(path: "product-pages run reconcile", reason: "Observe exact recorded IDs without replaying an uncertain write."),
                ],
                steps: [
                    "Without approved copy and images, start with Skills/pellar/references/page-design.md: learn the app, recommend a page and show it. For an intent-specific page read Skills/pellar/references/custom-pages.md. Without App Store Connect access, recommend from the public store page and aso observe, and say that keyword linking is unchecked. Choose app, market, localization, first screenshot and promotional text. After submission follow the exact version through custom-product-pages show to APPROVED. Use the ASC page URL for sharing.",
                    "Use custom-product-pages distribution --app --locale to check the iOS keyword source. If several versions qualify, verify the intended release and pass --source-version-id. Check research terms with repeated --term: an absent term needs an exact keyword entry through a release plan and approval first. Add --page to compare current links and singleAdditionConflicts. Prepare --action add or remove with repeated --keyword, or show or hide for ALL locales. Review every locale's promotional text and links in proposed.publication before showing. Use a separate product-pages grant per change. Reread configuration. When the app appears in a search for a linked keyword, an approved and visible page shows instead of the default one. Do not promise a higher rank. Search exposure is unknown. Read the page's views and downloads with reports pages on weekly or monthly Detailed instances. Apple Ads can independently use the visible page via guide --topic ads.",
                    "Read current pages/experiments first. Write a draft of operations (create page with localizations and promotional text, versions, localizations, promotional text updates, experiments, treatments, treatment localizations, submit, start); later operations may reference earlier ones.",
                    "plan create seals it; run start creates the journal without contacting ASC. Preview each action in natural language and obtain a separate direct confirmation per action.",
                    "After the structural run, read the created localization IDs from the completed evidence or custom-product-pages/experiments show, then author screenshots with asset-library prepare/plan/run --feature CUSTOM_PRODUCT_PAGES or PRODUCT_PAGE_OPTIMIZATIONS.",
                    "Submit for review and start are separate actions with exact grants. Start needs an APPROVED experiment; use experiments stop-prepare for an irreversible stop. Explain that the stop has not been verified on live App Store Connect before requesting separate consent. Use product-pages run reconcile on the original experiment if the result is uncertain. Experiments are IOS only, one per plan, never while another is a draft, at most 3 treatments. Promotional text updates seal page, version and locale. Submission never joins an unknown open review submission; an error's draftRecovery names a never-submitted draft, recorded by an unresolved local run of the same submit (originRunID), that a new plan may adopt as the submit operation's submissionID (empty, or holding only that target) under fresh consent; adoption is refused while another unfinished local run references the draft.",
                    "For a draft treatment icon, use experiments icon-prepare and preview the exact old/new names. A complete readable published-build icon list that disproves the name blocks; missing or partial evidence is notValidated, not a requirement to provide an archive. For non-running treatment media promotion, use ppo-promotions prepare, obtain its separate API grant and follow the returned status command. Running promotion remains blocked because its implicit stop effect is outside that scope.",
                    "On unknown, cancellation or drift, stop and reconcile; a lost create response is never re-POSTed and a new resource is never guessed from a list. Cancel is refused while any write is open (in flight, unknown or crashed): reconcile first. A failure before the first write, or a definitive 4xx refusal of it, closes the attempt. Follow its recorded next action. If a 429 has no usable retry deadline, inspect the rate limit. Other closed attempts need a new grant ID.",
                ],
                boundaries: [
                    "No screenshot upload here: material is Asset Library placements (no legacy screenshot-set upload is added).",
                    "The native product-pages workflow provides no page deletion, rename, traffic update or deprecated v1 experiments. Draft treatment icon selection does not replace the default binary icon or start an experiment. Treatment media promotion uses its separate native API preparation and grant; generic execution cannot bypass that protected route.",
                    "start uses started:true. stop uses started:false, which is not yet established by observation; its completion requires an observed STOPPED/COMPLETED state or endDate.",
                    "A matched run is not review approval or a verified storefront appearance.",
                ]
            )
        case .setup:
            return .init(
                purpose: "Configure the selected goal, reuse machine credentials and verified project identity, and follow one setup action without any Apple write.",
                reads: [
                    .init(path: "projects list", reason: "List registered apps. On first use an empty list includes instructions for registering the selected app."),
                    .init(path: "projects show", reason: "One project's repository, Xcode container, identity, holds and policies."),
                    .init(path: "init", reason: "Reuse or discover task credentials, save confirmed machine configuration and orchestrate project configuration for the requested goal."),
                    .init(path: "projects configure", reason: "Preview project identity or explicit release-policy choices; only --write saves locally and --online permits provider/ASC reads."),
                    .init(path: "profiles list", reason: "Local credential profile labels and the routes that reference them."),
                    .init(path: "doctor", reason: "Verify the selected goal through one setup projection; --no-probe avoids private-key/JWT, network, Keychain and checkout commands."),
                    .init(path: "release", reason: "--stage inspect checks origin, clean HEAD, Bundle ID and team against the registry; no ASC write."),
                ],
                steps: [
                    "Choose configure, testflight, app-store or reports from the user's request. Optional Apple Ads profiles use init --goal apple-ads independently at first use or later. Follow Skills/pellar/references/aso-data.md for owner registration, a single consented clipboard import and doctor --goal apple-ads. Skip project and release steps for Ads. Resolve the exact project and its rules; never infer one from the current directory. Reports can use an explicit numeric --app without an Xcode registry.",
                    "Run init --goal <goal> with the exact project/checkout or reports app and chosen profile. Reuse configured credentials; explicit --key imports only that path. Confirmed credentials remain saved if project selection still needs an answer.",
                    "Read the single setup under data or error.details. For nextAction.answer, present its questions and append --answer id=value to the returned argv. For act, complete the authorized work before reentry; for run, execute the authorized local/read step. Blocked or unknown requires changed input, completed actions or new external evidence; never loop unchanged commands.",
                    "Project creation and edits use projects configure, preview by default and save reviewed local changes with --write. Discovery verifies shared archive-enabled schemes and identities; answer xcode_candidate only with an exact returned option. Init uses the same service and binds the saved registry path to machine configuration.",
                    "If setup is blocked by SwiftPM, run the xcodePackageRecovery command once in its workingDirectory with its environment overrides. After successful resolution, retry the same setup continuation. Preserve the checkout and cache paths.",
                    "The configure goal stops short of release-only decisions. With a release goal, projects configure --section crash-symbols asks sentry or none only when unresolved; none stores crashSymbols:null, while pending Sentry keeps its non-secret progress. Reuse saved choices without silently rebinding an active provider.",
                    "For Sentry, select exact organization/project/region; remote creation needs separate authority. Implement and locally validate the returned SDK/symbol-upload actions under the app's rules before answering done. The owner enters the org:ci token directly in the named Keychain item. --online allows a read-only provider probe, which proves no actual upload or runtime UAT.",
                    "For release goals, projects configure --section completion records the owner's GitHub Release, follow-up and, for a project without tags, release tag scheme choices with --write. Present the tag_scheme question's recommendation and differences as returned. New projects keep releaseEnabled=false; only an explicit release-section choice can change that policy, without granting a release run.",
                    "Follow doctor --goal <goal> for verification. Preserve explicit --no-probe: init skips ASC and Sentry reads. Xcode discovery can still resolve Swift packages and write build caches. With --no-probe, doctor also skips private-key/JWT, Keychain and checkout commands. A complete setup ends only the requested scope. When release was requested, continue to the existing release preflight and authorization workflow.",
                ],
                boundaries: [
                    "The machine config holds key paths and locators, never key bytes, passwords or grants.",
                    "Project configuration writes only the resolved registry entry; machine binding is a separate resumable save. Invalid existing entries are rejected, not shadowed. Preview never writes a registry or lock, and identity setup never enables release.",
                    "Pending symbols/completion or a release hold still blocks release work. Configure/reports goals do not inherit unrelated release gates. Setup ready/complete and readable credentials never authorize an Apple write.",
                    "Profile names are local labels, not Apple roles; a key that can read apps is not proven able to release.",
                    "profiles delete refuses a referenced label and never removes a key file or revokes a key.",
                ]
            )
        case .betaGroups:
            return .init(
                purpose: "Create TestFlight groups or configure a group's name and public link through an independent plan/run.",
                reads: [
                    .init(path: "beta-groups setup", reason: "Decision payload for first TestFlight setup: questions about audience, names, automatic access and public link."),
                    .init(path: "beta-groups list", reason: "Exact group IDs, audience, configuration and planEligibility."),
                    .init(path: "beta-groups prepare", reason: "Turn a PATCH of an existing group into a draft sealed against its live baseline."),
                    .init(path: "beta-groups plan create", reason: "Seal one new group with its access settings or a prepared update to an existing group."),
                    .init(path: "beta-groups plan authorization-template", reason: "Exact scope to confirm; null confirmation fields mean it is not a grant."),
                    .init(path: "beta-groups run reconcile", reason: "Read back the recorded group ID without resending."),
                ],
                steps: [
                    "Run beta-groups setup and ask the owner about every unresolved choice before drafting. Reuse exact IDs or confirm the new group names and audience (internal, external or both). For an internal group, ask for explicit approval of automatic access to all existing and future builds. If they decline, leave the internal group uncreated. For an external group, confirm invitation-only access or a public link. There are no Alpha/Beta defaults.",
                    "Keep the owner's choices. If only the public link limit is missing, ask only for a cap of 1–10000 testers or explicit approval for no group limit.",
                    "Use a fresh 0700 directory for each plan. Create draft.json, patch.json and grant.json as needed with mode 0600, owned by the current user. In a shell, set umask 077 before creating these files.",
                    "For a new group, write draft.json directly. Set isInternalGroup and hasAccessToAllBuilds to true only for an approved automatic internal group. Set both to false for external groups. Omit public link fields for internal groups and invitation-only external groups.",
                    #"Enable a requested public link in the same create draft. This example creates an external Beta group with a 50-tester cap in one request. Substitute the actual app identity, timestamp, name and limit. {"schemaVersion":"pellar/1.0.0","createdAt":"2026-01-01T00:00:00Z","appID":"app-1","bundleID":"com.example.app","action":"create","attributes":{"name":"Beta","isInternalGroup":false,"hasAccessToAllBuilds":false,"publicLinkEnabled":true,"publicLinkLimitEnabled":true,"publicLinkLimit":50}}"#,
                    "If the owner explicitly chose no group limit, use publicLinkEnabled=true and publicLinkLimitEnabled=false, and omit publicLinkLimit.",
                    "For an existing group, use beta-groups prepare --app APP_ID --bundle-identifier BUNDLE_ID --group EXACT_ID --input patch.json --output draft.json. PATCH accepts only name, publicLinkEnabled, publicLinkLimitEnabled and publicLinkLimit. Include the explicit limit policy when opening a link.",
                    "Run beta-groups plan create --input draft.json --output plan.json, then plan show → run start → plan authorization-template. Preview the app, bundle, group name, audience, automatic access to existing and future builds, public exposure and limit.",
                    "Compare desired with the owner's latest reply before recording a grant. If the scope changes, such as switching from invitation-only to a public link, resolve missing choices, seal a new plan and start a new run. Show the revised preview for fresh confirmation. Never reuse the previous grant.",
                    "Bind direct consent to planHash, runID, authorizationID, confirmationText and a window of at most seven days.",
                    "run resume --authorization grant.json, then run status. On timeout, error or mismatched readback, reconcile the same journal.",
                ],
                boundaries: [
                    "Enabling a public link sends no invitations and assigns no builds. Group deletion and membership changes are outside this workflow. For exact tester enrollment and external build assignment use guide --topic api (api plan prepare).",
                    "A same-name group blocks creation; Pellar never adopts an existing identity. A lost create response stays unknown: never correlate by name, create again or delete a possible group.",
                    "A new internal group's hasAccessToAllBuilds null is unknown, not false. Completion is verified configuration, not enrollment, Beta Review approval or installability.",
                    "release --stage prepare returns interaction_required with error.details.betaGroupSetup when no group selection is resolved; answer it with this lane or --group, never by selecting all groups.",
                ]
            )
        case .betaDescriptions:
            return .init(
                purpose: "Create or update one locale of the app-level Beta App Description (not build-level What to Test).",
                reads: [
                    .init(path: "beta-descriptions prepare", reason: "Read the app's locale baseline and write a create or update draft; rejects no-op and empty text."),
                    .init(path: "beta-descriptions plan show", reason: "Full old and new text, locale, action, ID and plan hash for review."),
                    .init(path: "beta-descriptions plan authorization-template", reason: "Exact scope to confirm; not a grant."),
                    .init(path: "beta-descriptions run reconcile", reason: "Read back by the original ID without resending."),
                ],
                steps: [
                    "Have the owner review the full localized text. Save {\"locale\":…,\"description\":…} privately (0600 in a 0700 directory).",
                    "prepare --app --bundle-identifier --input --output → plan create → plan show → run start → plan authorization-template.",
                    "Show full old/new text, app, locale, action and ID; record direct consent in a run-bound grant (at most seven days), then run resume and run status.",
                    "Finish this before preparing a Beta Review delivery: Apple requires every beta app localization to have a description before submission.",
                ],
                boundaries: [
                    "One plan changes one locale. No deletion, feedback email or privacy/marketing URL writes.",
                    "A lost POST response without a recorded ID stays unknown: no adoption by locale, no fresh grant, no resend.",
                    "Completion is not Beta Review approval, build assignment or installation.",
                ]
            )
        case .phasedReleases:
            return .init(
                purpose: "Configure, pause, resume, complete or cancel a phased rollout of an App Store update through the guarded API lane.",
                reads: [
                    .init(path: "app-store-versions list", reason: "Exact version ID, state and linked build."),
                    .init(path: "phased-releases prepare", reason: "Check registry policy, ownership, build validity, prior public version and phase baseline, then seal an API plan."),
                    .init(path: "api plan show", reason: "Review the concrete rollout effect."),
                    .init(path: "api plan authorization-template", reason: "Exact scope for an external grant; not consent."),
                    .init(path: "api run status", reason: "Local journal state; inspect the version and phase afterwards."),
                ],
                steps: [
                    "Actions: configure_inactive (eligible update, phase absent), cancel_unstarted (INACTIVE, never started), pause (ACTIVE), resume (PAUSED), complete (INACTIVE, ACTIVE or PAUSED); the last three need READY_FOR_DISTRIBUTION.",
                    "phased-releases prepare --project --version-id --action --output, then api plan show and api run start.",
                    "Apply with api run apply --confirm in an interactive terminal, or with --authorization carrying recorded direct owner consent. Pass the same --registry-directory at apply when a non-default registry was used.",
                    "A 2xx is http_succeeded, not a verified rollout state; use api run observe to verify the version and phase.",
                ],
                boundaries: [
                    "Not for an app's first public version; that uses the native release flow. INACTIVE→ACTIVE, reset/restart, unknown or contradictory states stay closed.",
                    "Creating a phase does not expand an earlier submission grant planned without one; that grant then fails before writing.",
                    "Apple caps cumulative pause at 30 days; Pellar records totalPauseDuration without computing a remaining budget.",
                ]
            )
        case .api:
            return .init(
                purpose: "Discover App Store Connect operations locally, validate against the pinned schema or its fingerprint-verified parts, and execute an exact authorized operation.",
                reads: [
                    .inspectPost("/v1/customerReviewResponses", reason: "Look up the exact operation to reply to a customer review."),
                    .inspectPost("/v1/appPriceSchedules", reason: "Check the paid app's own base territory, price points and manual schedule."),
                    .inspectPost("/v1/inAppPurchaseOfferCodes", reason: "Set terms for an In-App Purchase offer code campaign."),
                    .inspectPost("/v1/subscriptionOfferCodes", reason: "Set terms and eligibility for a subscription offer code campaign."),
                    .inspectPost("/v1/inAppPurchasePriceSchedules", reason: "Check the base territory, manual prices and schedule for an In-App Purchase."),
                    .inspectPost("/v1/subscriptionPrices", reason: "Assign a subscription price point for a territory and plan."),
                    .inspectPost("/v1/subscriptionPlanAvailabilities", reason: "Choose the full territory set for a subscription plan."),
                    .inspectPost("/v1/subscriptionIntroductoryOffers", reason: "Configure an introductory offer such as a two-week free trial."),
                    .inspectPost("/v1/betaTesters", reason: "Check first enrollment by team email into one internal TestFlight group."),
                    .inspectPost("/v1/userInvitations", reason: "Check the team, invitation address, roles and exact scope of app access."),
                    .inspectPost("/v1/certificates", reason: "Check certificate type and CSR before requesting a signing certificate."),
                    .inspectPost("/v2/appAvailabilities", reason: "Plan the app's territories, dates, preorder and future-market policy."),
                    .inspectPost("/v1/subscriptionPromotionalOffers", reason: "Review promotional terms, price points, dates and eligibility."),
                    .inspectPost("/v1/subscriptionSubmissions", reason: "Check the target and eligibility of a standalone subscription submission."),
                    .init(path: "api scenarios", reason: "Official scenarios mapped to Pellar workflows and gaps."),
                    .init(path: "api list", reason: "Search every operation with its access, executionRoute and verification filters."),
                    .init(path: "api show", reason: "Exact schemas, limitations and the native route an operation requires."),
                    .init(path: "api validate", reason: "Validate a request JSON without credentials; fetch the public schema when absent."),
                    .init(path: "api read", reason: "One explicit GET saved to a new private file; no pagination or retry."),
                    .init(path: "api plan create", reason: "Seal a generic mutation; resolves only issuer/key identifiers."),
                    .init(path: "api plan prepare", reason: "Seal a protected fixed operation after reading registry and ASC proofs."),
                    .init(path: "api run apply", reason: "Dispatch once with --confirm (terminal) or --authorization (external grant)."),
                    .init(path: "api run observe", reason: "Recheck supported outcomes read-only with the original plan and signer."),
                ],
                steps: [
                    "Write a private request {operationID, path, query, body, accept} from api show/api schema and run api validate.",
                    "For team, signing, availability, offer, removal or standalone submission requests follow Skills/pellar/references/official-api.md. Read the complete baseline and record parent IDs before writing. Preview each grant, removal, revocation or submission separately. Apple evaluates the selected key. Never switch keys to recover from a refusal.",
                    "Check api show readback before planning. For parent-scoped verification provide --parent-id to api plan create. Confirm all removals, recipients and irreversible side effects. Save a private --output for a response-only operation.",
                    "After apply check businessObservation. A missing direct GET requires reading the original parent collection and comparing the exact IDs. Observe with the same key or follow the manual check in nextAction. Never resubmit an uncertain request.",
                    "For product configuration, follow Skills/pellar/references/official-api.md. Read the app, product, current schedule, plan, offers and complete territory sets. Resolve the owner's price to an Apple price point. Preview the effective dates, old and new terms, removals and future territory policy before sealing one exact change.",
                    "Use api plan create for app and IAP schedules, IAP availability, subscription prices, plan territories, introductory offers and offer codes. App Store Connect checks the selected key. Check businessObservation after apply and recheck with api run observe if needed. A match verifies configuration only.",
                    "Authorize the campaign, custom code or one-time batch and any deactivation separately. Verify eligibility, price points, plan, environment, quantity and expiry. Save a matched batch's businessObservation.valuesReadInput as a private request for api read and keep the CSV private. Never retry issuance after an uncertain result.",
                    "Secrets never go in the request: put \"$pellar.runtime\" in the field and pass --runtime-bindings with Keychain locators to plan create.",
                    "For a protected operation, read its integration and executionRoute. Follow an available native workflow; if it is not integrated, stop before creating a grant. Fixed protected operations (standalone version draft creation, tester membership/access, empty draft deletion, App Clip binding) use api plan prepare --project, plus --parent-id for review item removal.",
                    "For an internal invitation, resolve the team account and exact group. Query betaTesters with filter[apps] and filter[email] together. Never pick from email-only results. Stop on multiple matches or incomplete results. If already enrolled, do nothing. For one existing tester prepare betaGroups_betaTesters_createToManyRelationship with that ID.",
                    #"For zero app matches prepare one email and one internal group with api plan prepare --project PROJECT_ID --input /absolute/private/request.json. Use the absolute path to your private request and substitute the verified values. {"operationID":"betaTesters_createInstance","body":{"data":{"type":"betaTesters","attributes":{"email":"synthetic@example.invalid"},"relationships":{"betaGroups":{"data":[{"type":"betaGroups","id":"group-1"}]}}}}}"#,
                    "Preview the app, email, group, access to current and future eligible builds and possible invitation separately from upload. If enrollment checks fail before intent, correct the problem and apply with a valid grant or cancel.",
                    "Check businessObservation for membership. If blocked, resolve the cause before using api run observe on the same run. Stop when membership matches, even after a lost response. Membership alone cannot prove who added the tester or whether mail arrived.",
                    "api plan show → api run start → apply. Terminal consent requires typing APPLY <planHash> <runID>; an agent supplies an external grant recording actual direct owner consent (window at most seven days).",
                    "Check api run status after an error. If a preflight GET fails before intent, including HTTP 429, no write was sent and the run stays awaiting_authorization. Cancel is allowed only before intent.",
                    "After intent, a definitive refusal of the write such as HTTP 409 closes the attempt as http_rejected. HTTP 408, 429 or 5xx on the write leaves the outcome unknown, as does a timeout, lost response or crash before the outcome is recorded. Never resend the write. Read back the resource before any new decision.",
                    "If a readback GET fails after a recorded 2xx, even with HTTP 429, the run stays http_succeeded. Follow nextAction to verify the business result without repeating the write.",
                ],
                boundaries: [
                    "List and summary need no schema fetch. Definitions and validation fetch the public schema on a cold cache and use only parts whose fingerprints match the pinned release. A 2xx is http_succeeded, not job, review or release completion.",
                    "To reply to a review, read the exact review with feedback reviews, preview the intended reply and use its own authorized API plan. Read the response relationship afterward to confirm the result.",
                    "Use guide --topic product-review for product versions, including a first submission with a bound build. The standalone inAppPurchaseSubmissions, subscriptionSubmissions and subscriptionGroupSubmissions operations take an exact product or group ID and independent consent. An observed review state cannot prove approval, joint submission with a binary or which request caused it.",
                    "Version review submissions, release and ppo-promotions keep their dedicated workflows. Running PPO promotion and deprecated Game Center release paths remain unsupported.",
                    "Coverage labels are scoped: synthetic request construction or mock transport is not live verification.",
                ]
            )
        case .milestones:
            return .init(
                purpose: "Automatically check milestone tags and GitHub Releases using the saved project policy and tag scheme; ask only for missing choices or conflicts.",
                reads: [
                    .init(path: "run status", reason: "data.agentTasks lists reached milestones: submitted_for_review and released, plus build_processed and testflight_distributed when the project's tag scheme tags them."),
                    .init(path: "completion plan", reason: "Observe tag and GitHub Release completion; return only the next permitted commands, never execute writes."),
                    .init(path: "projects configure", reason: "Preview the completion section for a release goal, or the tags section for the tag scheme; save the owner's one-time choices with --write."),
                    .init(path: "tags plan", reason: "Compute tag name, target, message and exact git commands from the sealed plan and journal; read-only git."),
                ],
                steps: [
                    "Key each task by (runID, milestone); tasks are re-derived on every status. Follow completionCheck automatically after a reached milestone. Unknown kinds or milestones require reporting, never execution.",
                    "Run completion plan --plan --journal --checkout using the exact run and project. Reuse the saved policy; if missing, use projects configure --section completion --goal testflight or app-store with the exact project, answer the owner's returned questions and save with --write. Private App Store apps can choose disabled; draft and publish remain explicit choices.",
                    "Execute ready commands in the returned checkout under existing project and harness permission, then check again. Resume with reads after interruption or a lost response. Draft creation, missing asset uploads and publication are separate observed phases. A configured draft is a completed outcome, not a reason to request publication.",
                    "Report unknown evidence as unverified; repair read/authentication failures before deciding that a release is absent. Only missing product choices, conflicts or permissions require owner decisions. Keep app release success separate from completion status.",
                    "Act only when followUp.permission is act and your harness allows it; otherwise report the milestone to the owner. A review submitted or a release made in App Store Connect is report-only unless policy says otherwise. Ask the owner whether to take it back, the review before the release since no candidate tag follows a final one; on their yes, pass --owner-approved <milestone> to completion plan and tags plan on every check until done. Their yes covers that run and milestone only.",
                    "With followUp.tagPolicy, run tags plan --plan --journal --checkout. ready: run the returned commands; push_pending: push; needs_fetch: fetch then recompute; done, blocked, report_only, not_declared: no commands.",
                    "The tag scheme is a saved project choice: apply it on every release without asking. Explain or change it only when the owner asks, through projects configure --section tags, whose preview lists each scheme's difference and the detected repository convention.",
                    "Raise a tagSchemeSuggestion once, in the release report, with its evidence; whatever the owner decides, save it with projects configure --section tags --write so it is not raised again. For commit_not_on_base on a hotfix or release branch, offer to add that branch pattern with release_branches.",
                    "Run commands as argv without a shell, or shellCommands verbatim in a POSIX shell. Never re-quote them; messages carry free text.",
                ],
                boundaries: [
                    "Release grants never cover follow-up work. A tag policy computes tags; it does not authorize writes.",
                    "Never move, delete or force-push a release tag to resolve a conflict. Never overwrite conflicting release assets or silently edit a published release. Recheck material hashes immediately before executing returned commands.",
                    "Projects without an explicit tags policy use the default in docs/tag-policy.md. Never tag an event the saved scheme does not declare, and never back-fill runs observed before the scheme's adoptedAt.",
                ]
            )
        case .subscriptionReports:
            return .init(
                purpose: "Discover App Store subscription state/event report families, then download an exact raw report instance.",
                reads: [
                    .init(path: "reports subscriptions catalog", reason: "Read official family documentation, standard/detailed variants and documented granularities offline."),
                    .init(path: "reports requests list", reason: "Resolve an existing analytics request for the intended app."),
                    .init(path: "reports list", reason: "Use --category COMMERCE; then --name with an exact name actually returned by ASC."),
                    .init(path: "reports instances list", reason: "Select the explicit report instance and granularity."),
                    .init(path: "reports download", reason: "Download the exact request/report/instance chain with the existing verified raw-segment manifest."),
                ],
                steps: [
                    "Do not invent a report name by adding a Standard or Detailed suffix to a documentation title.",
                    "Resolve report and instance IDs from actual discovery; never silently choose latest, merge variants or assume unavailable data exists.",
                    "Use commands --path 'reports list' and 'reports download' for parameters; inspect the completed manifest before reporting success.",
                ],
                boundaries: [
                    "Subscription report discovery only reads ASC. For a missing request, see guide --topic reports. The catalog alone does not establish account access.",
                    "Download remains raw segments; no CSV-column inference, decompression, aggregation or analysis is implied.",
                    "Do not expose signed download URLs.",
                ]
            )
        case .performance:
            return .init(
                purpose: "Read Apple's Xcode performance overview for one exact app.",
                reads: [.init(path: "apps performance", reason: "Read categories, insights and signatures with the dedicated Xcode overview media type and decoder.")],
                steps: [
                    "Resolve the app ID and use optional repeatable --device-type only for an explicit device filter.",
                    "Retain returned versions, populations and metric units; missing optional metrics mean not reported, never zero.",
                ],
                boundaries: [
                    "GET only. Availability and metric coverage depend on Apple's account data.",
                    "This observes field performance; it neither profiles a local build nor grants release authority.",
                ]
            )
        case .availability:
            return .init(
                purpose: "Inspect current storefront availability and preflight exact target territories.",
                reads: [
                    .init(path: "territories list", reason: "Discover current territory identifiers and currency codes."),
                    .init(path: "apps availability", reason: "Read the app availability resource and paginated territory restrictions."),
                    .init(path: "apps availability-preflight", reason: "Observe each explicitly requested --territory, including unknown or missing entries."),
                ],
                steps: [
                    "Use explicit target territory IDs; metadata languages and sales territories are separate dimensions.",
                    "Inspect contentStatuses and observedStatus rather than treating an enabled toggle as current customer availability.",
                    "For CHN, availability-preflight also reports AI-Generated or Synthetic Content and Security Assessment as not_verified_by_public_api. Have the Account Holder or Admin complete both Yes/No declarations in App Store Connect > the exact app > General > App Compliance and verify Active; public APIs cannot read or submit them.",
                ],
                boundaries: [
                    "GET only. No sales-region changes or automatic expansion to new territories.",
                    "Current availability is not a promise that a future release will be available; missing, pending and unrecognized states remain unresolved.",
                ]
            )
        case .overview, .reports:
            return .init(
                purpose: "Discover and download App Analytics reports and compare acquisition evidence offline.",
                reads: [
                    .init(path: "reports requests list", reason: "Resolve the app's existing analytics request."),
                    .inspectPost("/v1/analyticsReportRequests", reason: "If no matching request exists, inspect its creation schema and execution route."),
                    .init(path: "reports list", reason: "Resolve a report under that request."),
                    .init(path: "reports subscriptions catalog", reason: "Discover the official subscription state/event families without guessing live report names."),
                    .init(path: "reports instances list", reason: "Select an instance and granularity."),
                    .init(path: "reports segments list", reason: "Inspect the instance's downloadable segments."),
                    .init(path: "reports download", reason: "Download verified raw segments to a local directory."),
                    .init(path: "reports acquisition", reason: "Compare verified Standard DAILY Discovery and Engagement and Downloads manifests offline."),
                    .init(path: "reports pages", reason: "Group verified Detailed manifests of one granularity by Page Type and Page Title offline."),
                ],
                steps: [
                    "Run commands --path '<command>' --json for its exact required identifiers.",
                    "Resolve app → request → report → instance → segment IDs through the read commands.",
                    "Download the exact selected request/report/instance using its managed default directory or an explicit dedicated destination. The agent follows returned paths and argv; the owner does not name internal files. Inspect the completed manifest before claiming completion.",
                    "For recent downloads and store-change reviews, follow guide --topic aso. Use reports acquisition with all relevant manifests and keep pending or sparse outcomes explicit.",
                ],
                boundaries: [
                    "The reports commands read existing requests. To create one, inspect analyticsReportRequests_createInstance with api show and authorize an exact api plan.",
                    "Files remain raw segments; download does not imply decompression, aggregation or analysis.",
                    "Do not expose signed download URLs. Authentication setup is available through guide --topic credentials.",
                ]
            )
        case .credentials:
            return .init(
                purpose: "Configure App Store Connect or optional Apple Ads credentials and verify each identity independently.",
                reads: [
                    .init(path: "profiles list", reason: "Inspect configured identity labels, paths and task routes without probing private keys."),
                    .init(path: "init", reason: "Reuse task credentials or discover/import a needed key with explicit owner choices."),
                    .init(path: "doctor", reason: "Verify the requested goal and exact app through setup; --no-probe preserves unavailable observations as unknown."),
                ],
                steps: [
                    "Reuse a typed profile or select team/individual with --key-kind or ASC_KEY_KIND, plus exact key ID and private-key path. Team identities require issuer; individual identities never ask for one. Without a kind, an issuer from --issuer-id or ASC_ISSUER_ID identifies a team key, otherwise the key's AuthKey_/ApiKey_ filename decides; a missing issuer alone never means individual. With no key configured at all, start with init.",
                    "Use init --goal <goal> to reuse the selected configured identity first; only discover keys when needed, or pass --key explicitly. Standard AuthKey and ApiKey filenames identify team and individual downloads. Confirm move into the corresponding 0600 standard runtime path, keep an external reference or ignore it. Preserve a separate owner-managed archive; init does not back up keys.",
                    "profiles list distinguishes App Store Connect and Apple Ads profiles. Add Ads at any time through init --goal apple-ads. For App Store Connect it shows key kind and public identity metadata, runtime path, storage kind, default selection, global and project operation routes. Routes describe credential selection, never verified Apple permissions. See Skills/pellar/references/credentials.md.",
                    "Use doctor --goal reports --app <numeric-id> for unified setup verification of the selected report-read identity. Other goals do not request Analytics or automatically route to another key. The separate reports doctor diagnostic retains its domain protocol; report-request creation still needs its exact profile/plan and independently authorized write.",
                    "Follow setup.nextAction without a second completion flag. Ask only unresolved non-secret choices, perform authorized integration work and preserve target/profile/offline constraints. A denied or unknown read is not permission to switch identities or infer write access.",
                    "After a 401, setup asks issuer_<KEYID> again for a team issuer Apple never accepted; a verified issuer or individual key means a new key. profiles update <name> --issuer-id <uuid> changes an issuer explicitly; the next online read verifies it.",
                    "For a reusable non-secret profile, set ASC_CONFIG_PATH to an absolute JSON path. Schema 1.0.0 requires typed identity plus privateKeyPath; canonical identity is kind/team issuer/key ID or kind/individual key ID. The agent serializes metadata, never private-key bytes.",
                    "Flags override environment fields, then ASC_CONFIG_PATH replaces the local profile. The standard private-key directory is the final fallback; no app-specific discovery is used.",
                    "Private key files must be normalized absolute regular files, owned by the current user, without group/other access. Standard discovery uses AuthKey_<keyID>.p8 for team and ApiKey_<keyID>.p8 for individual under ~/.appstoreconnect/private_keys; init moves a key there only when asked. Pellar never deletes key files.",
                ],
                boundaries: [
                    "Profiles contain identifiers and paths only. Never put private key bytes, tokens or review passwords in them.",
                    "Individual keys follow their user's permissions and cannot use Provisioning, Sales/Finance or notaryTool. Exact app reads do not prove other writes; diagnose the selected identity without silently switching to another key. A renamed key with no kind evidence needs an explicit choice, not a guessed issuer.",
                    "guide and commands work offline with no credentials. Doctor is online by default; --no-probe avoids private-key/JWT, network, Keychain and checkout commands, leaving applicable observations unknown.",
                    "Credentials grant API access, not authority to publish or mutate a release.",
                ]
            )
        case .testflight:
            return .init(
                purpose: "Build, upload and distribute a TestFlight build with separate evidence for every stage.",
                reads: [
                    .init(path: "versions plan", reason: "Preview the next archive build from the ASC version train and check source marketing versions."),
                    .init(path: "release", reason: "Aggregate scoped release checks as pass, blocked or unknown; explicit read probes, never write authority.", options: ["--stage", "preflight"]),
                    .init(path: "projects check-build-paths", reason: "Check current local Xcode working-path conflicts without starting Xcode or contacting Apple; unknown coverage is not a pass."),
                    .init(path: "builds list", reason: "Discover existing builds in the intended marketing-version train."),
                    .init(path: "builds health", reason: "Read exact-build TestFlight usage counters, Apple's time window and separate tester-submitted feedback counts; this does not decide or authorize release."),
                    .init(path: "beta-groups setup", reason: "Read initial/on-demand group choices and questions for the owner; never creates groups or selects an audience implicitly."),
                    .init(path: "beta-groups list", reason: "Resolve exact audience, IDs and eligibility."),
                    .init(path: "beta-groups plan", reason: "Create a group with its chosen public link settings or update an existing group with a separate group grant. See guide --topic beta-groups."),
                    .init(path: "beta-descriptions prepare", reason: "Read an app locale baseline and prepare creation/update of its full Beta App Description."),
                    .init(path: "beta-review show", reason: "Read the metadata a sync would overwrite."),
                    .init(path: "beta-review status", reason: "Read one build's approval state independently of immutable-plan drift."),
                    .init(path: "plan scaffold", reason: "Prepare draft and export options from current facts; local files only."),
                ],
                steps: [
                    "Before a new archive, run versions plan --project --checkout. Archive uses the sealed build number without editing source build settings. For source_update_required, align marketing versions across shipped targets before preparing. Preserve marketing version unless the owner or existing project rules select a new one. Promotions reuse the sealed predecessor build and do not bump.",
                    "For a registered app, drive the run with release --project <id> --channel testflight --stage prepare, status, authorization-template, reconcile and resume (--output-directory keeps the run). The steps below are what those stages do; plan and run commands are the low-level equivalents. Both honor the registry release hold.",
                    "First inspect beta-groups setup. Ask the owner about internal/external/both, names, automatic internal access and external access/limit when unresolved. Reuse explicit/default existing IDs; do not create Alpha/Beta or open a public link by default.",
                    "If a group must be created or its public link configured, use beta-groups plan/run with separate direct consent (guide --topic beta-groups). Never route around the missing group through an ad-hoc API script. Group completion is not public build availability.",
                    "For an internal tester invitation use guide --topic api and api plan prepare. Resolve the tester by app and email, including first enrollment. Obtain separate consent and verify group membership independently of build delivery.",
                    "If Beta App Descriptions are missing or need changes, use beta-descriptions prepare/plan/run with the exact locale and owner-reviewed full text; separate consent, never an ad-hoc API script. Do this before preparing the build review flow (guide --topic beta-descriptions).",
                    "Use plan scaffold with explicit --group IDs resolved from beta-groups list for the intended audience; eligibility is not selection. Let scaffold resolve Xcode identity/build number. Use commands --path 'plan scaffold' --json for parameters.",
                    "Create and validate the immutable plan; run start creates its local journal.",
                    "Reconcile, then inspect authorization-template.testFlightDelivery. For a normal TestFlight-only delivery, show verbatim What to Test once with exact source/app/version/build, groups and planned Beta metadata/review/distribution. State consent expiry (default seven days) and obtain one direct confirmation.",
                    "Retain the returned scope/hash/run, original prompt, actual approval time and expiry privately. For each later step, derive a distinct exact grant from this run's current template and proven evidence; reuse that original confirmationText, authorizedAt and expiry without another prompt.",
                    "Keep template schema 3.1.0 and exact runID in each grant; validate with the matching --journal, then resume toward planned beta availability. require_user_action caused by a missing step grant does not require a new question while valid recorded delivery consent already covers it. Never fabricate missing evidence or renew consent automatically.",
                    "Processing/review waits need no new approval. Observe Apple state: a first build needs full review; later builds may still need it. Already APPROVED seals without another POST. Stop for changed scope/copy/run, unknown effects, rejection, revocation or expiry.",
                    "For an already-uploaded build use predecessor plan/journal promotion; do not archive or upload again.",
                ],
                boundaries: [
                    "Archive, export, upload, Beta metadata, Beta submission and external assignment are separate effects.",
                    "One confirmation covers only this exact TestFlight plan/run, not future builds or App Store authoring/submission/customer release. A plan containing App Store actions cannot use the delivery shortcut.",
                    "Confirm all localized What to Test verbatim immediately after the complete delivery preview; changed copy needs another review. Retained consent can survive a routine Apple review wait, but cannot authorize an expired or changed scope.",
                    "Release plans observe automatic internal availability and assign eligible external groups. Manual internal groups are excluded from release plans. A separate builds_betaGroups_createToManyRelationship request needs its own confirmation and membership check. APPROVED does not prove external assignment.",
                ]
            )
        case .appStore:
            return .init(
                purpose: "Prepare the storefront, submit an existing build, observe review and release separately.",
                reads: [
                    .init(path: "release", reason: "Preflight the chosen App Store project or existing run without applying its effects; unknown is not ready.", options: ["--stage", "preflight", "--channel", "app-store"]),
                    .init(path: "settings list", reason: "Inventory pinned API fields and tracked official-help properties before assuming a setting is covered."),
                    .init(path: "settings gaps", reason: "Identify schema-only, unmapped and manual requirements; no current app state is read."),
                    .init(path: "settings diff", reason: "Compare newly obtained public Apple specification/help files before relying on pinned coverage; --check makes review gaps fail explicitly."),
                    .init(path: "app-store-versions list", reason: "Read the exact version/build relationship."),
                    .init(path: "app-store-versions store-copy", reason: "Inspect the copy before overwriting any stated field."),
                    .init(path: "app-store-versions screenshots", reason: "Inspect localized asset sets and their processing state."),
                    .init(path: "app-store-versions review-submissions", reason: "Diagnose which submission already holds this version."),
                    .init(path: "apps age-rating", reason: "Read questionnaire answers, completeness issues and current territory ratings; never infer answers or use deprecated aggregate ratings."),
                    .init(path: "apps availability-preflight", reason: "Check explicit distribution targets; CHN includes mandatory portal-only AI content and security assessment declaration handoffs."),
                ],
                steps: [
                    "To prepare store material before selecting a binary, use app-store-versions prepare-draft --project <id> --marketing-version <explicit-version> --platform IOS --output <new-private-plan>. It identifies an existing editable draft or seals only creation, with no build dependency or source version change. Review api plan show, start its API journal and authorize that single effect. Read back with api run observe; an uncertain dispatch is never replayed.",
                    "Use sealed predecessor plan/journal promotion when available. Otherwise use release --project <id> --channel app-store --stage prepare --existing-build <exact-ASC-build-id> to select a processed App Store eligible build; its owning app and version train are read live, with no archive/export/upload.",
                    "The current authoring taxonomy requires metadataAuthoring=enabled and submission=submit. This release-plan authoring path is distinct from standalone draft creation: inspect the entire plan and authorize only intended steps.",
                    "Reconcile version record, build binding, compliance, release schedule, requested copy/assets/review details and readiness in plan order. Already-matching steps seal without another write.",
                    "Before confirmation, show finalStorefrontPreview.manifest.appSettings alongside version copy and screenshots: listing names/subtitles, age answers and territory ratings. Any later change requires a new readiness seal and consent.",
                    "Explain each unresolved Apple setting using its current answer, official definition, applicable product facts and effect. Recommend an answer only with evidence; the owner decides content/compliance declarations. Public-API-only observations cannot verify portal-only declarations such as regulated medical device status.",
                    "For China mainland distribution, follow guide --topic availability and run apps availability-preflight with --territory CHN. Complete its two App Compliance website handoffs before claiming mainland release readiness; current availability or a successful API read cannot verify those declarations.",
                    "Use the exact submission-flow grant for create/add/submit. Observe approval; a manual customer release requires a new independent grant.",
                ],
                boundaries: [
                    "When a version is rejected, read the submission and item state here. Obtain the guideline and rejection message from App Review in App Store Connect or Apple's email before preparing a correction.",
                    "Never authorize submission merely to update material. A plan is not authority to execute its later steps.",
                    "Screenshot preparation and replacement details: guide --topic screenshots. Promotional text: guide --topic promotional-text.",
                    "Existing-build selection records unobserved local source, IPA digest, symbols and TestFlight history explicitly. The remote_build_provenance_accepted manual gate must be acknowledged with the exact App Store submission scope; choosing a build grants no write.",
                ]
            )
        case .screenshots:
            return .init(
                purpose: "Prepare and replace exact locale/device screenshot sets on an existing App Store version.",
                reads: [
                    .init(path: "app-store-versions screenshots", reason: "Read current slot IDs, dimensions, filenames, order and delivery diagnostics."),
                    .init(path: "assets screenshots prepare", reason: "Validate local images and return an ordered ScreenshotSet with SHA-256 values; no ASC calls or writes."),
                    .init(path: "run authorization-template", reason: "Resolve the sealed version, screenshotTargets and screenshotSHA256 for the exact replacement."),
                ],
                steps: [
                    "Resolve the intended locale/displayType explicitly. Consult Apple screenshot specifications and existing accepted assets; a stored image is evidence for one size, not every allowed size.",
                    "Run assets screenshots prepare with repeatable --file in display order and --expected-size WIDTHxHEIGHT values taken from verified requirements. It rejects invalid formats, alpha, wrong dimensions and duplicate files.",
                    "Place returned screenshotSet in the draft's appStore.screenshots array with metadataAuthoring enabled and submission submit, then create/validate a new immutable plan. Do not edit an already-sealed plan.",
                    "Reconcile and preview the exact targeted sets and ordered images. Confirm the replacement, validate its exact screenshot grant, then resume.",
                    "Read-back must match planned files, order, checksums and COMPLETE state. On uncertain processing or interruption, reconcile instead of repeating the replacement.",
                ],
                boundaries: [
                    "Replacement deletes existing images in targeted sets before uploading. Other sets are outside this intent.",
                    "Local preparation checks supplied dimensions; it does not prove Apple accepts this displayType or that the final storefront preview is correct.",
                    "Only screenshot upload is implemented. App-preview video and review-attachment upload are not exposed by this path.",
                    "This path is part of an App Store submission plan: a draft with screenshots but without metadataAuthoring enabled and submission submit is refused. To replace screenshots without submitting, use the Asset Library lane (guide --topic asset-library).",
                ]
            )
        case .promotionalText:
            return .init(
                purpose: "Inspect and update promotional text without changing unrelated localized copy.",
                reads: [
                    .init(path: "app-store-versions store-copy", reason: "Read promotionalText and other currently stored fields for the intended version and locales."),
                    .init(path: "run authorization-template", reason: "Resolve the exact localized metadata digest and version binding."),
                ],
                steps: [
                    "Create a new draft whose localization intents state locale and promotionalText only; omit other fields rather than sending empty strings.",
                    "Use the existing plan/promotion authoring path. It includes potential later submission steps; only authorize the requested metadata action.",
                    "Reconcile, preview the exact localized text and affected version, obtain confirmation, validate the narrow metadata grant and resume.",
                    "Read the text back to establish completion; no submission or customer-release grant is implied.",
                ],
                boundaries: [
                    "Only promotionalText-only payloads receive the relaxed version-state gate. Any other stated localized field restores the full gate.",
                    "Omission preserves a field; an explicit empty string is a requested write and must be reviewed.",
                ]
            )
        case .recovery:
            return .init(
                purpose: "Recover an interrupted run using its immutable plan and append-only journal.",
                reads: [
                    .init(path: "artifacts list", reason: "Find readable lane/plan/run candidates without choosing the latest or loading grants."),
                    .init(path: "artifacts show", reason: "Validate one exact managed selector and follow its original typed journal and returned argv."),
                    .init(path: "run status", reason: "Inspect local machine state without contacting ASC."),
                    .init(path: "run reconcile", reason: "Observe current local/remote truth and append convergence evidence; never applies."),
                    .init(path: "run authorization-template", reason: "Read planned action bindings and currentStepID/status/nextAction after reconciliation; only the needed step may be granted."),
                    .init(path: "app-store-versions review-submissions", reason: "Plan-free: which submission holds a version, and its state."),
                    .init(path: "beta-review status", reason: "Plan-free: one build's Beta App Review state."),
                    .init(path: "builds status", reason: "Plan-free: one build's processing and TestFlight state."),
                ],
                steps: [
                    "Find the run using release-records list --app <id>. Prepare defaults to durable per-user storage; every CLI journal advance saves a private durable copy and a versioned backup checkpoint even when an explicit output directory is temporary. If the original is absent, release-records restore --run-id <uuid> --output-directory <new-private-directory> validates and restores the latest complete prefix-consistent history. It refuses corrupt, incomplete or divergent backups and an original run that still exists.",
                    "Reuse the original or exactly restored plan and journal; inspect status, then reconcile with the original project/predecessor paths. Restore never grants release authority. Reconcile appends observations to the journal but never writes to App Store Connect.",
                    "Read currentStepID, nextAction, latestEvidence and recoverySuggestion. Resume retries a definitively deferred write within the wait budget, up to three dispatches per step. If it returns waiting, honor the remaining delay. For an ambiguous write, reconcile the recorded attempt; continue under the original grant only when step-specific evidence proves it is safe. A failed step is terminal for that run.",
                    "An unknown whose message says nothing was written (a 401/403 or 409 from App Store Connect, a dirty or wrong source checkout, a changed review-submission baseline) needs only the stated repair, then a normal resume: an administrator fixes the API key's role, or the checkout is cleaned. When the Build Upload create returns 409, follow the Apple error code its message names: for a refused app relationship, fix the key's app access or the plan; otherwise list the app's Build Uploads for that version and build and, with the owner's confirmation, grant explicit adoption of the exact ID that is this release, or prepare a new plan with a higher build number.",
                    "After a failure, reconcile the original run and reuse each verified result. If archive completed and the recorded archive fingerprint still matches, resume can repair its provenance locally. For _ops_local_failure, inspect the redacted logs and build-phase effects, fix the cause, and pass the exact attempt_id as --reviewed-archive-attempt with the current grant. If an external write could be duplicated, get owner approval first. Preserve partial archives and investigate interrupted attempts. A failed prerequisite before export dispatch can resume from the sealed archive. A dispatched export with an uncertain outcome retains its exact attempt for reconciliation.",
                    "For a successfully exited export whose local outcome could not be sealed, inspect its exact logs and use run recover-export. Recovery requires the original attempt-bound distribution manifest and unchanged logs; pending recovery also requires the original IPA digest. Without that evidence the export stays under investigation. It repairs only the protected sidecar; then reconcile and resume.",
                    "If the original export logs prove Xcode rejected a missing archive or export-options file before distribution, restore the exact sealed inputs and resume with the current export grant. Resume can close the failed attempt and export the same archive again. An empty Build Upload list alone does not settle an ambiguous attempt.",
                    "After explicit user resume of interrupted Beta metadata sync, recover-beta-copy may finish only existing What to Test locales with the same original grant and pending attempt; matching review details and credentials are preserved. Normal resume never replays the compound ambiguous write.",
                    "For an ambiguous Beta Review submission, reconcile the original run and use beta-review status on the exact build. An empty submission list, null relationship and ready build can all be stale. Keep the original attempt pending. Do not resend the POST or start another run to submit that build.",
                    "If an exact write remains needed, first check for valid retained TestFlight delivery consent for this same scope/run. Derive its exact grant without another prompt; otherwise preview and confirm the effect. Validate authorization and resume with a finite wait budget.",
                ],
                boundaries: [
                    "Do not patch hashes, fabricate predecessor IDs or edit the journal to force progress.",
                    "Do not report a completed upload as a completed TestFlight distribution or customer release.",
                ]
            )
        }
    }

    static func emit(topic: GuideTopic, tool: String, available: [GuideTopic], operations: [String]? = nil) throws {
        let content = content(topic, tool: tool)
        let context = OpsContext.current
        var data: [String: JSONValue] = [
            "topic": .string(topic.rawValue),
            "purpose": .string(content.purpose),
            "topics": .array(available.map { .string($0.rawValue) }),
            "reads": .array(content.reads.map(\.json)),
            "steps": .array(content.steps.map(JSONValue.string)),
            "boundaries": .array(content.boundaries.map(JSONValue.string)),
            "nextCommand": .string("\(tool) commands --path '<command>' --json"),
        ]
        if let operations { data["availableOperations"] = .array(operations.map(JSONValue.string)) }
        if context.mode.json {
            context.channels.out(EnvelopeEncoding.encode(.success(command: "\(tool) guide", data: data)))
        } else {
            context.channels.out(([content.purpose, "", topic == .aso ? "CLI EVIDENCE ROUTES (AFTER PRODUCT CONTEXT)" : "READ FIRST"]
                + content.reads.map { "\(tool) \($0.command) — \($0.reason)" }
                + ["", "STEPS"] + content.steps.enumerated().map { "\($0.offset + 1). \($0.element)" }
                + ["", "BOUNDARIES"] + content.boundaries.map { "• \($0)" } + (operations ?? [])).joined(separator: "\n"))
        }
    }
}
