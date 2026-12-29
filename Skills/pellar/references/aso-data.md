# ASO data routes and verification boundaries

An API's existence does not establish account access, report availability,
populated columns or unsuppressed data.

## First use

Start with the user's question. Check the installed CLI with
`pellar guide --topic aso --json` and resolve the selected commands before
collecting any credentials. If a command is missing, report the installed
version and the missing route. Keep other authorized routes available.

| Question | What the agent needs | First useful result |
| --- | --- | --- |
| Which apps surface for these terms? | Public app ID, country and public terms. No Apple login. | One dated search sample and a listing comparison. |
| Where did first downloads change? | Existing verified downloads, or Analytics access to that app. | Equal windows by market and source, or the exact missing dates. |
| Which terms have more relative demand? | Optional [Apple Ads setup](#apple-ads-setup), market, genre and period. | One small popularity query with coverage. |
| Which demanded terms does our listing miss? | Exact marketing version, ASC read access and saved popularity. | Uncovered, unqueried and duplicate terms with field usage. |

Reuse local observations with `pellar aso assess`. For Analytics, check
`pellar reports doctor` for the app. If needed, use `guide --topic setup`
and the reports goal in [credentials](credentials.md). Discover existing
reports before asking for any new authorization. Never create a request
or prepare Ads keys just to answer a download question.

## Store research

Download analysis alone requires neither public queries nor Apple Ads.
Resolve each selected command with `pellar commands --path` and keep a private
history directory for the same app and country across reviews.

1. Use `pellar aso observe` for a small set of public terms and optional
   competitor app IDs. This sends the terms and IDs to Apple's public Search
   API. Exclude confidential text. Record actual returned counts, date, country
   and limit. The observed position describes this API response only. A
   missing result has no position. Repeat on distinct days under like settings
   before discussing direction. Inspect actual screenshots and copy separately.
   A change to the ordered URL digest can result from a CDN change.
2. If authorized for relative demand research, use `pellar aso accounts` with
   the selected Apple Ads profile. Select the exact accessible
   account. If access is missing or ambiguous, keep it an explicit gap.
   Never substitute a release key, request a higher role or initiate a campaign.
   Use `pellar aso popularity` for one country, genre and UTC month or
   Sunday-start week. Omit the term filter for discovery. Record the period,
   returned rows and any page limit. Compare like periods and scales only.
   Repeated captures of one period are separate readings of the same period.
   An absent term has unknown popularity. A genre rank ranks terms, not apps.
3. For keyword coverage, take the live version string from the app's own
   lookup in an `aso observe` sample (`version`), or the version the owner is
   preparing, and confirm it with `app-store-versions list
   --marketing-version`. When neither is known, list the app's versions with
   `api read` for `GET /v1/apps/{id}/appStoreVersions`. Run `pellar aso listing` with that exact
   `--marketing-version` and the same history. It reads Apple's documented
   storefront languages unless the owner names locales. With several app
   infos, choose by the returned `role`: `live` for the released version,
   `editable` for the one in preparation. Coverage reads the latest listing
   capture, so review a draft in its own history or capture the version you
   report on last. Query `not_queried` keyword entries with exact terms for
   one published period. A grouped keyword displays one spelling. Check the
   original locale entries before claiming that a specific spelling was
   queried. `queried_not_returned` means Apple reported no
   popularity for that genre and period, not that nobody searches. Keep
   `queried_unresolved` open. Judge relevance before proposing
   any `popularNotInMetadata` term; many are other apps' names, which Apple
   does not allow as keywords. Containment is textual. Field counts are raw,
   so check Apple's rules before calling a field full.
4. Use `pellar aso competition` for the sampled terms. Report ratings count,
   seller and name containment per result, with capture date and returned
   count. Subtitles are unavailable from the Search API. Do not turn these
   facts into a difficulty score or claim device rank.
5. Run `pellar aso assess` offline, optionally including the saved
   `reports acquisition` file for exactly that country. Review the returned
   gaps and reopen the source files for details. Keep the dated output outside
   the history's app/country subdirectory. For pending dates use the returned
   `acquisition.continuations.compare` with new verified manifests and a fresh
   destination, then assess the new comparison. Never assign downloads to a
   term from these separate samples.

## Apple Ads setup

Use this flow only for requested Ads research or onboarding. It works on
an empty Mac and as an addition to existing ASC profiles. The agent runs
all commands. Never ask the owner to edit a file or send an identifier
block, a private key or a token to chat. Use `pellar profiles list` to
find an existing Apple Ads label. With several, resolve the exact profile
before proceeding. Keep the same profile across all reads.

When the owner asked for research with an existing connection or agreed to
it, check access before setup. A saved profile or key alone is not consent. Run
`pellar aso accounts --profile LABEL --json`. If no Ads profile is registered,
a legacy connection the owner names can still work. Use
`pellar aso accounts --ads-directory DIR --json` with its
known directory (the legacy default is `~/.config/pellar/apple-ads`). Use the
same option instead of `--profile` on subsequent reads. Let Pellar read the
credentials. Never inspect key contents, change configuration, or start
enrollment as part of a market scan. Resolve ambiguous identities first.
Continue below only for requested setup.

1. **Choose the key**. Run `pellar init --goal apple-ads` with JSON and
   non-interactive mode. `pellar aso setup` resumes that same flow. Follow
   `data.setup.nextAction` or `error.details.setup.nextAction`. For an
   `ads_key` question, show the proposed file and effect. Append only the
   approved answer. Import references an existing key and saves parsed
   identifiers without moving legacy files. Reuse binds a retained key.
   Generate creates a local P-256 key and saves a pending profile. Never
   regenerate on a missing invitation or failed paste. Existing users of
   earlier binaries should upgrade before saving an Ads profile.
   If the directory check blocks setup, show the exact path and repair.
   Confirm ownership and ask before changing permissions. A default legacy
   folder without a private key is left alone. If the owner expects an
   import, locate the original key before approving any generation.
2. **Owner registration**. For a new registration confirm an API user
   exists. The admin follows Apple's [API user setup](https://ads.apple.com/app-store/help/campaigns/0022-use-the-apple-ads-platform-api)
   in **Account Settings → User Management** and designates or invites an
   **API Read Only** user for the intended campaign group for research.
   Only for separately requested [campaign management](ads.md), register
   a distinct write-capable user for the selected account. The invitee
   accepts and signs in. Give the API user only the returned public PEM
   for **Account Settings → API**, including both header and footer.
   Reconcile existing registrations before acting. Never replace or revoke
   a key. Follow Apple's [OAuth instructions](https://developer.apple.com/documentation/apple-ads-platform-api/implementing-oauth-for-the-apple-ads-platform-api).
   For `register_apple_ads_public_key`, tell the owner “Copy the complete
   labeled clientId, teamId and keyId block on this Mac. Once copied,
   confirm Pellar may read the clipboard once and save it to this profile.”
   Original line breaks are fine. Only after that confirmation run the
   returned command. Never inspect the clipboard yourself. A failed paste
   requires a new copy and new confirmation. The owner can replace clipboard
   contents after success. If the saved block needs correction, explain the
   replacement and use `pellar profiles update` with the exact label and
   `--import-ads-clipboard` only after fresh approval.
3. **Verify access**. Follow the returned `pellar doctor --goal apple-ads`
   command for authorized verification. Preserve `--no-probe` when set.
   Offline status remains unknown. On success read `pellar aso accounts`
   and select the intended account. If OAuth fails, check key and user
   pairing. If access is denied or no account is available, check the
   invitation and group scope. Never change roles or try a different
   identity on failure. Continue independent work with demand unknown.
4. **Verify a reading**. With a confirmed account, public app and market,
   run `aso popularity` for a relevant genre and completed UTC month.
   For a connectivity check use a single row with no term filter. For a
   requested lookup use the actual terms. Use a private history path and
   follow `continuations.assess`. Report local readiness, account access,
   and returned rows separately. An empty result proves a successful query
   with no matching rows. If no market was selected, report account access
   only and leave the reading unverified. No campaign or spend is required
   by these commands.

## Acquisition discovery

Use the `guide --topic aso` report reads. Keep the exact request, report and
instance chain, each complete download directory and its manifest. A missing report
request needs separate creation authority (`guide --topic reports`).
Select the returned report ID and inspect its actual name and headers. Apple's
API directory may call the downloads report `App Downloads Standard` while
the documentation calls it App Store Downloads; do not require a literal
documentation-title match or guess IDs from names. Inspect actual event labels
and preserve unknown categories rather than silently dropping them.

| Official report | Documented useful fields | Boundary |
| --- | --- | --- |
| App Store Discovery and Engagement | Date, Event, Page Type, Source Type, Device, Platform Version, Territory, Counts, Unique Counts; detailed adds Page Title, Source Info and Campaign | Impressions differ from page views; engagement is not proof of installation. Do not freely sum uniques across overlapping dimensions/dates. |
| App Store Downloads | Date, Download Type, Source Type, Page Type, Device, Platform Version, Territory, Counts; detailed adds attribution fields | Separate first-time downloads, redownloads, updates and restores; download counts are not an impression-device cohort. |

Both have daily data. Discovery also has weekly/monthly; downloads has those
in its detailed report. Documented daily completeness is within three days
for discovery and two for downloads; weekly/monthly are complete by default.
`processingDate` is generation time, not event Date. For a given report,
population, granularity and event Date, use that date's records from the latest
processingDate containing it; replacement batches supersede older batches.
Assemble all segments, do not add old and replacement batches, mix daily and
monthly versions of the same events, or drop an older date merely because
the newest instance does not contain it.

For page-level questions such as a custom product page, use `reports pages`
with Detailed instances of one granularity instead of `reports acquisition`.
Keep standard/detailed populations separate, preserve privacy suppression and
discover actual headers. Use Apple's definition for a named ASC conversion
rate. If only an aggregate ratio is supported, show numerator/denominator and
matching filters; do not label it ASC's rate or a linked user funnel. Users
may download directly from search without visiting a product page. These
report fields do not establish keyword volume, rank, difficulty or downloads.

## Compare and resume

1. Reuse verified downloads. Paginate instance discovery for both Standard
   DAILY families. Include snapshots for older coverage and subsequent
   corrections through the latest available processing date. A processing
   date outside the requested window can still replace events inside it.
   Record the listing horizon and any unavailable instances. The offline
   comparison only knows the inputs supplied. If an older snapshot lacks
   a request type, retain the original `pellar reports requests list --app <id> --json`
   response and pass its path with `--requests` on the initial comparison or
   once on resume. Do not infer the request type from the date range.
2. Resolve parameters with `pellar commands --path 'reports acquisition' --json`.
   Run `pellar reports acquisition --app <id> --end <date> --days 30 --manifest <path> --output <new-file> --json`
   with each additional manifest in a separate `--manifest`. Apply the same
   exact report territories and devices to both windows. Do not infer language
   from territory. For an unspecified recent month use 30 event days against
   the preceding 30 and disclose that choice. Honor explicit calendar dates.
3. For a store review, verify actual exposure, version, market, copy and asset
   order. Use `--exposure-date` instead of `--end` to omit the whole partial
   date, preferably with windows in multiples of seven. Preserve the original
   comparison and disclose concurrent interventions. If exposure is unverified,
   report standalone trends only.
4. Read the [contract](../../../docs/contract.md#181-analytics-reports).
   For `pending`, identify the family and missing or provisional dates in
   coverage. Check for omitted DAILY instances between downloads as well
   as later processing batches. Append new manifests and a fresh output
   path to `continuations.compare`. If no evidence is available, name the
   unresolved dates and stop until something changes. A maturity date never promises
   delivery. For a rolling question, explicitly label any separate comparison
   ending on `latestContiguousEnd`. Never slide a specified or release window.
   A mature report can still have sparse or suppressed rows. Report each
   `no_rows` date, family and `noRowsBasis` as a gap. Mark counts with `hasNoRowDates` as
   partial, even in a contiguous window. Never fill in zero or recompute
   withheld changes. Stop waiting for these dates unless a correction arrives.
   Inspect `daysWithRows` and `unavailableRows` and keep nulls unknown.
5. For `observed` or `insufficient`, compare only supported counts and event
   ratios. For sparse windows give the `comparableDays` counts per metric,
   matched days over requested days, and the dates excluded. Describe the
   change only for those weekday pairs. The sample may favor active days.
   Never extend the change to the whole period or divide metrics from
   different pairs. With no pairs say the change is unknown.
   Search may include ads. Inspect large daily changes with a separate
   one-day comparison to a matched weekday. Keep screenshots, copy, coincident
   events, interpretation and next validation alongside the private output.

## Known gap: PPO outcome statistics

`experiments list`, `experiments show` and `experiments localization` return
structure, assets and lifecycle, not outcome statistics. In the pinned Apple
OpenAPI, experiment attributes are name,
platform, trafficProportion, state, reviewRequired, startDate and endDate;
treatment attributes are name, appIcon, appIconName and promotedDate. No PPO
result/metric route was found there. The two acquisition schemas above have
no treatment ID, lift or confidence fields. This is a checked public-surface
gap, not a claim that Apple has no results or will never expose another route.

Apple documents ASC Analytics results: variant name, unique impressions,
estimated conversion rate, improvement/relative lift, confidence and performance
labels. Low-volume results may not appear yet. COMPLETED is not a positive
outcome. Do not reconstruct Apple's estimated rate/confidence from rounded
values or pooled acquisition totals.

That documentation describes the ASC Analytics UI, not a public statistics
endpoint. Don't turn it into a required user navigation/export/screenshot task,
a browser fallback or a private web endpoint. When Apple's public API or
reports add outcome metrics tied to experiments and variants, verify the fields
and route before integrating. Owner-supplied results are optional input, not a
fix for the gap.

Bind results to app, experiment/treatment IDs (or an unambiguous structural-read
mapping), selected comparison baseline, capture time, test dates, displayed
population/filters and original evidence. Preserve available metrics and units;
missing fields remain unknown. Names alone or captures without identity/window
are insufficient for a winner decision: request the smallest missing evidence.
Baseline/filter/window changes require compatible evidence. Report Apple's
labels/confidence and uncertainty; applying a treatment is a separate action
through the independently authorized [PPO promotion workflow](official-api.md#product-pages-and-ppo); a supported promotion does not supply missing result statistics.

The Analytics results help mentions descriptions; the configuration overview
and checked native schema do not establish randomized text/keyword treatment
writes. Discover an actual supported route before promising a new test element;
do not infer it from result-help prose.

## Persistent comparison packet

Retain source IDs/URLs, captures, fetch times, raw manifests and analysis
choices with the artifacts in [aso.md](aso.md#7-collect-outcomes-and-close-the-loop).
A pending result is not a closed loop. For each event date, save the selected instance and its processing date, plus
the latest date known complete in each report. A recent fetch is not proof of
complete recent events. Exclude the exposure day when its timezone or partial
day cannot be aligned. Reuse a previously confirmed, verifiably exposed change
when appropriate; do not make another store write merely to exercise ASO.

## Official references

- [Discovery fields and completeness](https://developer.apple.com/documentation/analytics-reports/app-store-discovery-and-engagement)
- [Download fields and completeness](https://developer.apple.com/documentation/analytics-reports/app-download)
- [Replacement batches](https://developer.apple.com/documentation/analytics-reports/data-completeness-corrections)
- [Analytics API access](https://developer.apple.com/help/app-store-connect-analytics/overview/analytics-reports-api/)
- [Displayed PPO outcomes](https://developer.apple.com/help/app-store-connect-analytics/acquisition/product-page-optimization/)
- [PPO configurable elements](https://developer.apple.com/help/app-store-connect/create-product-page-optimization-tests/overview-of-product-page-optimization/)
- [Public OpenAPI](https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip)
