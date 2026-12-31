# From search intent to a custom product page

Read [consent](consent.md) before requesting any change. Resolve the CLI
syntax with `commands --path`. Keep evidence and run files private.

If the owner has not approved finished copy and images, start with
[page design](page-design.md). Learn the app, recommend a page and show it.

Tell the owner what the page does. When someone searches a keyword linked to
it and the app is in the results, Apple [shows this page instead of the default
one](https://developer.apple.com/help/app-store-connect/create-custom-product-pages/configure-multiple-product-page-versions/).
The page must be approved and visible first. Do not promise a higher rank.

App Store Connect access is not needed to recommend a page. Without it, read
the public store page and sample terms with `aso observe`. Call every term a
candidate and say that keyword linking is unchecked. Ask for access when the
owner wants to check or link keywords, or build the page.

## Choose and prepare the page

1. Agree on app ID, storefront, locale, intent cluster and the promise visible
   in the first screenshot. For example, US English “quick notes” and “capture
   ideas” might warrant a widget screenshot and “Capture a thought from your
   Home Screen.” Verify the app actually provides that feature. Follow
   [ASO](aso.md) to sample results, inspect approved copy and check demand.
   The storefront scopes the research and ad campaign. ASC links keywords to
   a localization that can serve multiple storefronts.
2. Read `custom-product-pages list`, `show` and `localization` through the
   complete result sets. Match the app and page IDs, version, locale, promo,
   deep link and placements. Reuse a suitable draft. Otherwise prepare
   `create_custom_product_page` with name and localized promotional text,
   or `create_custom_product_page_version` for new media on an existing
   page. Inspect the returned children before adding missing locales.
   Preview and grant each action via `product-pages plan show`, `run start`,
   `plan authorization-template` and `run resume`. A live promotional text
   update can change the store immediately.
3. Use `guide --topic asset-library`. Inspect dynamic reference data and
   `target-placements --feature CUSTOM_PRODUCT_PAGES` for each localization
   and device group. Save compatible existing identities with `asset-library
   asset --output`. On an empty group pass repeated `--asset` in the chosen
   order to `asset-library prepare --feature CUSTOM_PRODUCT_PAGES` with
   the exact target, reference, group and baseline. For a mixed group,
   prepare the draft order explicitly before sealing. Preserve all existing
   placement IDs. Preview the complete order, first screenshot, text and
   any missing device coverage. Placement and ordering need separate grants.
   Read back the target and compare the ordered IDs. This verifies metadata
   and order. A rendered storefront preview is unavailable here; the owner can
   look at the page in App Store Connect.
4. Preview and separately authorize `submit_custom_product_page_version`
   for the exact version after material readback. Keep submission and item
   IDs. Follow `custom-product-pages show` through review, checking the same
   version. A rejection needs a new content decision. A replacement may go
   live on approval. Only APPROVED qualifies here. Share the page's Apple
   URL once visible and available in the intended store. Check that
   `shareLinkEnabled` is true and `publicPageID` matches the URL's unique
   `ppid`. Resolve a mismatched app or invalid link before showing the page.
   If ASC omits the sharing URL, inspection and hiding remain available.
   Keep sharing, showing the page and ad binding blocked. A version deep link
   opens in-app content. It is not the sharing URL.

## Independent traffic choices

**App Store search.** Inspect `custom-product-pages distribution --app ID
--locale en-US` to verify the keyword source even before a page exists.
Apple only offers keywords from the latest approved app version. ASC can
report every historical iOS version as distributable, so several versions
usually qualify. Inspect `error.details.sourceVersions`, confirm the latest
approved release with the owner and use `--source-version-id ID` throughout
keyword inspection and planning. Never choose by list order. Check research
terms with repeated `--term TEXT` before choosing a group. `bindable` terms
carry their ID. A `newer_source` term means a newer approved version should
be the source. An `unordered_source` term is in a version whose creation date
is missing, so confirm the latest approved release before switching to it.
A `pending_version` term waits for that version's approval.
An `absent` term needs the exact entry in that locale's keywords through a
release plan, confirmed by the owner, and a reviewed version before linking.
A term only in the name or subtitle cannot be linked. Do not compose the
field for the owner. Add `--page PAGE`
for the actual relationships. This works only once the page has an approved
localization. While it is a draft or in review the read is refused, so overlap
with that page's keywords stays unchecked. Compare the complete current IDs, approved
source and other approved pages in that locale. The pinned schema supplies
opaque IDs. Never invent IDs from copy or guess a phrase from an encoding.
If the meaning cannot be established, keep that choice unresolved. Check
`availableToAdd` for single additions and `singleAdditionConflicts` for
conflicting page IDs. A multi-word selection may produce a different,
unique combination. Review the complete set in the preview. Use
`--action add` or `--action remove` and repeat `--keyword ID` for the exact
delta. Show the before and after sets. Each direction has a separate grant.
Keyword links take effect without review on a visible page, but Apple
refuses changes while the page is in review. Re-read after each step. For a change of visibility use `--action show` or
`--action hide` separately. Explain the page-wide impact on every locale,
shared links, search and existing ads. Before showing, review the promotional
text and keyword links for each locale in `proposed.publication`. Promotional
text can change without a new version. Apple does not document whether
hiding a page keeps or clears them. Refresh the plan
and consent if any changed. Check for serving ads before hiding. Hiding
does not require keyword discovery. If ASC stops returning the sharing URL
of a hidden page, only App Store Connect can show it again. Say so before
hiding.
Follow each returned product-pages plan through the same grant and run
steps above. After interruption reconcile the original run by ID. Preserve
completed changes and never retry an uncertain POST, DELETE or PATCH.
Recovery verifies the target relationship. Reread distribution for
`currentConflicts` and changes to the approved source.
Configuration does not establish impressions, rank or attribution.

**Apple Ads search results.** Keyword assignment is optional. Follow
[Apple Ads](ads.md), using `--profile` for Ads and `--asc-profile` for ASC
when selecting named profiles. Verify the exact account, app, country,
currency, eligible devices and independent identities. Use `ads inventory
--page PAGE --locale en-US` with the ASC resource ID. Compare the approved
version and public ppid, Ads assets in order and localized promo. The locale
checks content only. Inspect `storefrontLanguage` and choose a documented
localization before enabling. Verify the first asset with the owner when
the ASC and Ads views cannot establish the same order. Read `deepLink` in
the plan. A `conflict` blocks enabling until both services report the same
in-app destination. For `unverified`, test the ad's destination on a device.
Check device targeting on each group using the custom creative, including
groups that share one creative ID. A tablet target needs tablet eligibility
and assets, which can include an `ipadPro` entry. If Ads lacks assets,
eligibility or the matching UUID, stop that path.

Reuse a matching creative or prepare `ads plan --action create-creative`
with name, currency, app, account, country, page, locale and private output.
After readback inspect `ads inventory --creative ID` for review status.
Wait for VALID and explicit eligibility. With campaign and group paused,
use a new `ads plan --action create-ad` with both parent IDs, creative ID,
name and the same destination selectors. Confirm PAUSED on readback.
Use a separate grant for every create, budget change and enable. Repeat
the original ASC profile on `ads apply` and `ads reconcile`. On activation
or financial edits include the verified page and locale for active CPP
creatives. Match the specific ad or the selected group's enabled ad.
Campaign-wide changes support one distinct active CPP. Campaign activation
checks destinations and review status in enabled groups. Confirm that the
remaining groups stay paused. Check each affected ad before enabling a parent. Apple
may [serve the default ad](https://ads.apple.com/app-store/help/ads/0078-manage-ad-variations)
when a custom ad is paused or on hold.
Pause remains independent. Check the full tree including default ads before
enabling parents. A missing creation ID requires change-history investigation.

## Review the evidence

Use [Analytics discovery](aso-data.md#acquisition-discovery) and `reports
download` for the detailed Discovery and Engagement and Downloads instances
of one granularity, then `reports pages --app ID --page-title NAME` with
every manifest. Check `observedPageTitles` for the page's name and report
the page only when its title and history distinguish it. Daily rows are
often suppressed for a small app; weekly or monthly instances keep more.
Search result impressions and direct downloads carry `No page` and are not
attributable to a page. Neither are notifications or rows without a title. Keep suppressed, absent or ambiguous data unknown. Compare full windows and
separate impressions, views and first downloads. Standard totals alone
cannot identify this page. For ads use `ads report --include-ads` by
campaign, checking ad ID, creative ID and productPageId against the journal.
Report-time destinations may have changed. Preserve the reporting zone and
attribution lag. Never add ad and keyword totals or subtract Ads installs
from App Store Search to infer organic results.

Apple references cover [page publication and keyword assignment](https://developer.apple.com/help/app-store-connect/create-custom-product-pages/configure-multiple-product-page-versions/),
[unique keyword combinations](https://developer.apple.com/app-store/search/),
[Ads product pages](https://developer.apple.com/documentation/apple-ads-platform-api/product-pages-endpoints),
[creative destinations](https://developer.apple.com/documentation/apple-ads-platform-api/post-creatives)
and [ad reporting](https://developer.apple.com/documentation/apple-ads-platform-api/get-app-ad-reports).
