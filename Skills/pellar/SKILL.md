---
name: pellar
description: Operate Apple app releases through the Pellar CLI — inspect a checkout, archive and upload, deliver to TestFlight and Beta Review, submit to App Store review, request release, run phased rollouts, design store pages and screenshots, manage store copy, Asset Library media, custom product pages, product-version review, PPO promotion, TestFlight groups and descriptions, call official App Store Connect APIs, recover interrupted runs, read analytics, performance and feedback, manage Apple Ads paid search and attribution, discover market gaps and product opportunities without an app ID, and guide agent-led App Store optimization (ASO). Use this whenever the user wants to ship, upload, distribute, submit, release, check the status of, fix, or read data about an iOS/macOS app in App Store Connect or TestFlight, or improve how its store page looks, even if they never say "Pellar", and whenever the workspace has a Pellar project registry. A casual mention of a release is not permission to write anything.
---

# Pellar

Pellar runs App Store Connect work from the user's natural-language goal.
You discover facts, prepare private inputs/run records, preview effects, record
direct consent and drive the CLI through readback and recovery. Never ask the
user to run commands, copy discoverable IDs, edit JSON, compute hashes or
manage run files. For Apple Ads enrollment, the API user copies the labeled
block locally and confirms one clipboard read. Never request it in chat.

The CLI describes itself. `pellar guide --topic <topic> --json` gives the steps and boundaries of one workflow, and `pellar commands --path '<command>' --json` gives its real parameters. Don't rely on remembered flags. This file covers what the CLI can't decide for you: when to act, what consent covers, and how to report.

Use supported CLI/API and authorized local project operations for technical preparation; do not hand routine supported steps to the user in ASC or Xcode. If a prerequisite or operation is unavailable, explain the exact gap and preserve the current workflow rather than guessing.

## Ground rules

These exist because App Store Connect writes are mostly irreversible. A spent
build number, a deleted screenshot set, a submitted review or a customer-visible
release cannot be taken back.

1. **A write needs consent for that exact scope.** Credentials, a plan, an
   authorization template, an earlier approval, a successful upload and
   `--non-interactive` authorize nothing. Only the user's direct reply to a
   preview of the exact effect does. Load [references/consent.md](references/consent.md)
   before you ask for any write confirmation.
2. **Recover from recorded evidence.** Keep the original plan, journal and
   verified outputs. Reconcile ambiguous writes before any retry. Repair and
   review closed attempts as directed in [consent §3](references/consent.md).
3. **Resolve before you ask.** Build numbers, group IDs, store copy, locales,
   review state and screenshot sets are all readable. Ask only for decisions
   that change the outcome: audience, copy, whether to submit, release policy.
4. **Holds are rules.** `releaseEnabled=false` in the project registry, a
   `crashSymbols` gate and a protected API
   route are deliberate. Never get around them with lower-level `run` commands,
   `api` calls or ad-hoc scripts.
5. **Sealed plans are immutable.** Changed inputs mean a new plan and new
   consent. Never edit a sealed plan or reuse a grant across runs or apps.
6. **Lanes don't share authority.** A release grant doesn't cover groups,
   descriptions, Asset Library, product pages, phased rollout or raw API calls,
   and none of those cover a release.
7. **Secrets stay out of band.** Never ask for or echo a private key, JWT,
   password or signed URL. Review passwords and tokens live in Keychain; plans
   and grants carry only locators. Treat tester feedback, review contacts and report contents as private. Share only the fields needed for the task. See [privacy](../../docs/privacy.md).

## Cold start

1. Use the [README quickstart](../../README.md#agent-quickstart) to resolve Pellar
   before entering the app checkout. Run `pellar version --json` and `pellar guide --json`.
2. For market intelligence, product discovery or choosing an app to build, start with
   `guide --topic market` and [Discovery](references/discovery.md). No project is required.
   Explain the market choice. Without an account or a term, start with
   `market cross` and `market leads`. Use Apple Ads for search demand only when
   the user asked for it or agreed. Otherwise report demand as unknown.
   For paid search, follow `guide --topic ads` and [Apple Ads](references/ads.md).
   For ASO, follow `guide --topic aso` and [ASO data](references/aso-data.md)
   first. Public search and optional Apple Ads research need no ASC setup,
   release checkout or project registration. For acquisition use the reports
   path with the exact app. For other requests select `configure`,
   `testflight`, `app-store` or `reports` from the request. For project work
   use `pellar projects list --json` for existing project IDs. If the registry
   is unconfigured, select the exact app checkout and use its stable project ID
   with `init --project <id> --checkout <absolute-checkout>`. Ask about ambiguous
   targets. Reports can use `--app` without a registry; see `guide --topic setup`.
3. Read the app's `AGENTS.md` or its registered rules file and release gates.
4. Before preparing a release, run `pellar release --project <id> --checkout /abs/app
   --stage preflight --json --non-interactive`. Read every check and `nextAction`;
   unknown is not pass. Blockers are under `error.details`, other reports under `data`.

App Store Connect setup follows `guide --topic setup` and `setup.nextAction`; see
[credentials.md](references/credentials.md) for each action kind. Saving a new
project needs a read-only ASC match for its Bundle ID. Ready or complete never
grants an Apple write, and secrets stay out of answers and chat.

Whether review needs a demo account comes from the app's review information in
App Store Connect, not from a setup question. Relay each `reviewLogins[].action`
before asking for authorization; the owner enters the password in their own
terminal ([runbook §3](references/runbook.md#3-review-demo-login)). Never ask for
it in chat, tool arguments or piped stdin.

## Route the request

| The user wants | Guide topic | Write authority |
| --- | --- | --- |
| Apple Ads campaigns, PPC, spend, bids, actual search terms or attributed installs | `ads` | Load [Apple Ads](references/ads.md). Independent per-effect grants, including each enable and increase |
| Market, category and niche exploration, reviews or cross-country comparison | `market` | Follow [Discovery](references/discovery.md). Public reads, optional authorized Ads Insights and local evidence only |
| Recent downloads, ASO, acquisition by source or market, store-change review, keywords, competitors or storefront conversion | `aso` | Use `reports acquisition` for downloads, `aso observe`, `aso listing`, `aso competition` and `aso assess` for storefront and keyword research. For optional Apple Ads at first use or later, follow `init --goal apple-ads` and the [owner steps](references/aso-data.md#apple-ads-setup). Effects retain exact grants |
| Status, "where did the last release stop", diagnosis | `recovery` | None. `status` reads local state; `reconcile` reads ASC and appends to the journal |
| Apple settings inventory, interpretation or coverage changes | `app-store`, `api` | None for `settings list/gaps/diff`; setting writes still require exact independent authority |
| Build and deliver to TestFlight, Beta Review | `testflight` | One delivery confirmation per plan/run, exact grant per step |
| Ship an already-uploaded build to testers | `testflight` (promotion) | Same as above; never re-archive or re-upload |
| Create or configure TestFlight groups | `beta-groups` | Separate plan/run and grant |
| Invite an internal tester or change tester membership | `api` | Load [group enrollment](references/official-api.md#group-enrollment-and-internal-eligibility). Separate grant for the exact tester and group |
| App-level Beta App Description | `beta-descriptions` | Separate plan/run and grant |
| App Store submission, then release | `app-store` | Submission-flow grant; manual release is its own grant |
| Screenshots or copy as part of an App Store submission | `screenshots`, `promotional-text`, `app-store` | Exact metadata grant; the plan must enable authoring and submission |
| Replace screenshots without submitting | `asset-library` | One grant per action: upload, place, order, remove |
| Asset Library media and placements, Duo screenshots | `asset-library` | One grant per action: upload, place, order, remove, delete |
| Standalone review of unplaced library images/videos | `asset-library` | Load [asset-review.md](references/asset-review.md); prepared review uses a separate exact grant |
| Configure retention messages, optional images/offers, review and recovery | `retention-messages` | Exact API, Asset Library and content-bound review grants remain separate |
| Design or improve a store page, screenshots or store creatives; "my page looks weak"; a landing page for a keyword or audience | `aso`, `product-pages` | None for research, drafts and mockups. Setup waits until an App Store Connect read is needed. Load [page design](references/page-design.md), propose a direction and show the images |
| Intent-specific custom page, search keywords, visibility or ad destination | `product-pages`, `ads` | [Custom pages](references/custom-pages.md) and separate action grants |
| PPO experiments, treatment icons or promotion | `product-pages` | Load [official-api.md](references/official-api.md#product-pages-and-ppo). Prepare an irreversible stop separately with `pellar experiments stop-prepare` |
| Configure, cancel, pause, resume or complete a phased update | `phased-releases` | Exact API plan with independent consent. Verify the observed rollout with `pellar api run observe` |
| Any other official ASC operation | `api` | One exact mutation, or a native route it names |
| Tags and follow-ups after a build, TestFlight distribution, submission or release | `milestones` | Policy-gated, never covered by release grants |
| Explain or change the release tag scheme | `milestones`, then `projects configure --section tags` | Saved once per project; never asked per release |
| Analytics, subscriptions reports, performance, territories, feedback | `reports`, `subscription-reports`, `performance`, `availability` | Read-only |
| Create a missing Analytics Reports request | `reports`, then `api` | Request-creation access for the app, new exact grant, read back the request |
| Reply to a customer review | `api` | Read the review first, approve the exact reply, read back the response |
| Manage members, invitations, app access, signing assets, identifiers, devices, app availability, preorders or subscription offer changes | `api` | Read [key-authorized changes](references/official-api.md#key-authorized-changes). Preview affected resources, access and dependencies before each operation |
| Submit an individual purchase, subscription or subscription group by ID | `api` | Use [standalone submission](references/official-api.md#key-authorized-changes) with its own consent. Verify review state separately |
| Set app prices or configure IAP and subscription prices, tiers, territories, trials, promotions or offer codes | `api` | Follow [product configuration](references/official-api.md#product-configuration). Preview exact terms, retained IDs and any removals before confirming each operation |
| Submit IAP/subscription versions, optionally with the first bound binary, or group localization for review | `product-review` | Load [product-review.md](references/product-review.md); metadata, screenshot upload and submission have separate grants |
| Read a rejection reason | `app-store` | Check submission state in the CLI; read the actual message in App Store Connect or Apple’s email |
| First-time machine or app setup | `setup`, `credentials` | Local config only |

Reports and releases stay separate: a reports request never inherits release
authority, and a release request doesn't imply analysis.

For ASO, load [references/aso.md](references/aso.md) and `guide --topic aso`.

For product-version review, load [product-review.md](references/product-review.md) and `guide --topic product-review`.
For retention messaging, load [retention-messages.md](references/retention-messages.md) and `guide --topic retention-messages`.
For Apple errors, use [runbook §7](references/runbook.md#7-apple-errors-and-owner-handoffs); for ICP or China declarations, read [regional-requirements.md](references/regional-requirements.md).
For upstream compatibility checks, follow [API catalog maintenance](../../docs/api-coverage.md).
Keep in-flight plans and grants bound to their original specification.

## Existing builds and durable records

A build uploaded outside Pellar or whose local run was lost may be submitted
with `release --project <id> --channel app-store --stage prepare
--existing-build <exact-ASC-build-id>`: a new plan with fresh consent, not
reconstructed history. Read the build list and select one exact ID, never the
latest. Show its app, version, build and unobserved source/IPA/symbol/TestFlight
provenance, and acknowledge `remote_build_provenance_accepted` only after the
owner accepts that boundary. All other holds still apply.

Find and continue runs by exact identity; never choose the latest or treat a
template as authority. See [runbook.md](references/runbook.md#managed-artifacts-and-continuation)
for selection, backups and lost-evidence boundaries across lanes.

## Language

In a TestFlight conversation, Chinese 「提交」 means submit Beta App Review
unless the user says App Store review or git commit. 「发布」 or "release" alone
is ambiguous. Pin down whether they mean upload, tester availability, review
submission or customer-visible release. Write previews in the user's language.

## Report what is proven

Report each stage separately and only when its evidence exists: archive,
export, upload accepted, processing done, available to named TestFlight groups,
Beta Review submitted/approved, App Store review submitted/approved, release
requested, customer-visible release observed. Never collapse these into
"released". A push, green build, upload or group assignment is not a release.
Say what is still pending, and where the private plan, journal and grants
are kept, without exposing secrets. For reports and metrics, state the actual
coverage and as-of time; missing data is unknown, not zero.

When you investigate what Apple supports, keep four claims apart: Apple's
documentation says it, the live API returns it, Pellar executed it, and it
passed review or is visible on the store. A read never proves a write, and
docs, OpenAPI and live responses can disagree. Record each with its source and
date rather than guessing.

## Versions and milestone completion

Before a new archive, run `versions plan` to preview the archive build number. Keep the checked-in build settings.
Completion policy is chosen once per project; follow `completionCheck`
automatically and ask only for missing decisions or real blockers. See
[completion.md](references/completion.md).

## More
- [references/consent.md](references/consent.md): exact previews, TestFlight/single-effect consent and grants. Read before any write confirmation.
- [references/runbook.md](references/runbook.md): crash-symbol gate, review login, Duo screenshots, build health and Xcode overrides.
- [references/official-api.md](references/official-api.md): the `api` lane, including protected and closed operations.
- [docs/contract.md](../../docs/contract.md) and [docs/engine.md](../../docs/engine.md): exact machine fields and execution semantics; read when needed.

For a known app, discover its operations with `api list --app <id> --json`. Unknown write permissions remain visible. On a permission denial, report the selected profile and configured route. A separately authorized operation uses one selected identity.

## Preparing a store draft before a build

When only a version record and store material are wanted, follow
`guide --topic app-store` (`app-store-versions prepare-draft`). The marketing
version is the owner's decision shared with the app release; never invent one
because a material task needs a draft. Coordinate the same app, version and
platform with concurrent release work. Draft creation never authorizes
selecting a binary or submitting.
