# ASO data routes and verification boundaries

An API's existence does not establish account access, report availability,
populated columns or unsuppressed data.

## Acquisition: native discovery and raw download

The `guide --topic aso` reads list the report commands. Downloads are raw
segments with checksum manifests, not aggregated ASO data. A missing report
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

Keep standard/detailed populations separate, preserve privacy suppression and
discover actual headers. Use Apple's definition for a named ASC conversion
rate. If only an aggregate ratio is supported, show numerator/denominator and
matching filters; do not label it ASC's rate or a linked user funnel. Users
may download directly from search without visiting a product page. These
report fields do not establish keyword volume, rank, difficulty or downloads.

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
