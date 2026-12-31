# Changelog

Pellar has one version number, reported as `version` and as `contractVersion`
in every JSON envelope. See [docs/contract.md](docs/contract.md) §22 for the
versioning rules.

## 0.71.1 (unreleased)

- Set app prices and configure In-App Purchase and subscription prices, sales
  territories, introductory, promotional and win-back offers and offer codes
  with an authorized App Store Connect key. Download one-time codes separately
  into a private file.
- Manage team roles, invitations, app visibility, signing resources and device
  registrations. Configure app availability and end preorders.
- Submit products and subscription groups for review on their own, or product
  versions together with an app version. The preview states when approval can
  release the app to customers.
- Configure, cancel or complete a phased update. Stop a running product page
  experiment. The preview says that a stop is permanent and has not been
  verified on live App Store Connect.
- Assign a build to a manual internal TestFlight group outside release plans.
- Verify the exact result of each change with the original key, and recheck a
  delayed result without repeating the write. Save response-only evidence
  separately.
- Treat null optional fields and an absent to-one resource in an official
  response as no value, and list them, instead of reporting a schema failure.
- Explain how to recommend a custom product page before App Store Connect
  access is set up, what a linked keyword changes, and that Apple's product
  names count as trademarks.
- Explain that macOS may ask for access to Downloads during `init`, that the
  command waits for the answer, and how to avoid it.

## 0.71.0 (2026-12-29)

- Preview approved localized keyword IDs and exact changes for custom product
  pages. Inspect the source before creating a page and select an exact iOS
  version when several qualify. Page visibility has a separate confirmation and readback.
  Verify the sharing URL against the app before showing the page. Allow
  inspection and hiding when App Store Connect omits the URL. Showing a page
  binds every locale's promotional text and keyword links. A credential route
  that conflicts with the preview stops before anything is recorded or sent.
- Read legacy team access hints for app-scoped discovery. Report compatible
  nulls in version and localization reads without changing the saved response.
- Verify a custom destination in App Store Connect and Apple Ads, create a
  reusable creative and attach a paused ad under separate grants. Inspect
  ad-level attribution with `ads report --include-ads`.
- Check ad group device targeting against localized assets and eligibility,
  including iPad Pro assets. Preserve the observed activation state if a
  creative loses eligibility, eligible devices change or a check fails
  during readback. Show the last observed state and when Apple returned it.
  Failed commands repeat it and warn when the object may already deliver.
  Only a confirmed read of the same object that says PAUSED ends the warning.
- Keep the ID of a new Apple Ads object when saving it fails once. If it cannot
  be saved or verified, `ads apply` returns it for a manual check. A refused
  `ads cancel` repeats an ID that could not be verified.
- Allow only one `ads apply` or `ads reconcile` at a time on a run.
- Compare a custom destination's deep link in App Store Connect and Apple Ads.
  Different destinations block activation.
- Detect changes to parent statuses and ad destinations during budget and
  bid edits. Reconcile the original run without repeating the edit.
- Distinguish missing or unsafe Apple Ads plan and authorization files from
  invalid contents. Document first-launch checks before scheduling Pellar.
- Check whether search terms can be linked to a custom product page with
  `custom-product-pages distribution --term`. Each term is linkable now,
  waiting for a version in review, or needs an exact keyword entry in a
  release plan first. A version without a creation date is never called newer.
  Keyword coverage marks candidate entries.
- Group Detailed acquisition reports by page with `reports pages`, including
  weekly and monthly reports. A missing row stays unknown. `No page` results,
  notifications and rows without a title stay unattributed.
- The TestFlight group guide asks for every open access choice before drafting.
  A public link needs a tester cap or an explicit choice of no limit. An
  internal group with automatic access to all builds needs its own approval.
- Invite a team member to one internal TestFlight group by email with
  `api plan prepare`, including the first enrollment. The app and email are
  matched together, and an existing or ambiguous tester stops the invitation.
  A dispatched invitation is never resent. The readback confirms current
  membership, not mail delivery. Network errors leave the email out.
  `api plan create` no longer creates a tester without a group.
- Custom Ads destinations use the 1.1.0 Ads plan. Default plans retain
  their 1.0.0 format. Existing product page plans and journals remain readable.

## 0.70.0 (2026-12-25)

- Explore storefronts and categories without an owned app. Capture public
  charts, searches, competitor histories, purchase labels and reviews.
- Combine saved evidence or optional Apple Ads Insights with transparent
  category and query screens, trend checks and cross-market comparisons.
  Each query counts its newcomers and can list more than the first five results.
  Market snapshots have an independent schema.
- List products worth a closer look in one country with `market leads`: new
  products that took off, earners with low ratings, no updates or no local
  language, steady earners, and changes since an earlier snapshot. Compare with
  other countries to tell local leads from worldwide launches. Top-grossing
  charts cover free apps that earn through in-app purchases.
- Find gaps between countries with `market cross` and `market gaps`. Products
  charted in one storefront are looked up by ID in the others, in both
  directions and without a term or app ID.
- Local languages follow Apple's table for each storefront. Where Apple shows
  English first, store text is also read in the local language, and English
  alone is not a finding unless most charted products there add another one.
- Market runs save their progress, wait out short rate limits and continue
  after an interruption with `--reuse`.

## 0.69.0 (2026-12-19)

- Inspect Apple Ads paid search inventory, compare keyword and search term
  attribution and review weekly low-volume queries separately.
- Plan one search results change at a time. New serving objects start paused.
  Each write requires a short-lived grant and ID-based verification. Ads
  plans, grants and journals have independent schemas. Existing ASO and
  release files remain readable under their original rules.

## 0.68.0 (2026-12-15)

- Keep the first observation of a resubmission as the source of its tag
  message through later polls and approval. Keyword coverage recognizes
  exact queries for every spelling present in the selected locales.
- Readiness and submission check the active app info and planned copy.
  Listing recovery keeps the localization IDs returned before a partial
  failure. A future submission date cannot seal a review.
- `aso listing` checks the returned platform and stops if it cannot list
  the history directory. Competition and assessment continuations retain
  the selected `--top`.
- Compare an exact version's name, subtitle and keywords with saved Apple Ads
  popularity using `aso listing`. It reads the languages Apple documents for
  the storefront and reports uncovered popular terms with their best score
  (a phrase whose words all appear across name, subtitle and keywords counts
  as placed; Hangul matches inside words like Han and kana), keyword entries
  never queried or queried without a result, duplicates
  across fields, raw field usage and which layer lacks a locale. With several
  app infos it labels each as live, editable or in review.
- Store observations are saved in format 1.1.0, which keeps the sample
  directly under its kind (`evidence.popularity`) instead of `_0`. Existing
  1.0.0 search and popularity files stay readable; earlier binaries cannot
  read a history once it holds a 1.1.0 file.
- `aso assess` names the acquisition comparison it read as
  `acquisition.artifacts.comparisonPath`; `assessmentPath` is only the new
  file `--output` writes.
- `app-store-versions store-copy` labels each listing row with its app info
  ID, state and role, so live and draft rows with equal text are
  distinguishable.
- `aso popularity --help` lists the accepted genre codes, and a refused query
  returns them.
- `bin/pellar` builds quietly and runs the binary, so SwiftPM messages such as
  lock waits stay out of the output unless the build fails.
- List public facts about the top saved search results per term and their
  overlap with `aso competition`: ratings count, seller, name containment and
  whether the target was shown, returned further down or not returned.
  No difficulty score. `aso assess` includes both reviews in store
  assessment format 1.1.0.
- Release plans can state a listing `name`, and `sync_app_store_listing`
  creates a listing locale the app lacks when its entry has one, as Apple
  requires. Earlier binaries refuse a plan with a listing name; plans without
  one keep their bytes and hashes.
- Listing sync matches locales case-insensitively and rejects plans whose
  locales differ only in case. For listings with a name, reconcile before
  granting access. The grant specifies which locales to create and which rows
  to update. Changed targets require fresh confirmation. A live-only listing
  can wait for an editable record without opening a write attempt. Sealed
  listing steps drop out of the authorization template.
- `aso listing` reports a missing popularity score as null, after scored
  terms, and treats a selected localization without name, subtitle or keywords
  as no copy (`localesWithoutText`). `aso competition` names overlapping apps
  as their most recent capture shows them. A store observation with an unknown
  evidence kind or a stray `_0` wrapper is an integrity error.
- Read a wrapped 1.1.0 listing alongside flat captures without changing the
  original files. Keyword matching handles dotted uppercase I. Negative query
  evidence requires exact filter spelling. The listing command publishes its
  four supported platforms.
- A review the owner submitted in App Store Connect, and an automatic release
  that follows it, are reported outside Pellar: their follow-up is
  `report_only` by default (`submittedOutsidePellar`, `releasedOutsidePellar`).
  The owner can take one run's outside milestone back with `--owner-approved
  <milestone>` on `tags plan` and `completion plan`, which then return the tag
  and release commands. A release tag no longer cites a review-candidate tag
  that was only reported.
- Recover a release run after the owner finishes its submission in App Store
  Connect, for example after Apple refused to add the version to the run's
  draft. `run reconcile`, with or without a grant, records the item and the
  submission once Apple has them, moves the run to review monitoring and sends
  no writes. Reconciliation can also recover a completed review first seen
  after approval and stop before manual release. Each step records whether
  it came from outside Pellar. Conflicting IDs, dates, review states or release
  types keep the run unresolved.
- A web submission during preflight can be reconciled without another write.
  Review monitoring can follow the same item and build after resubmission.
  A later submission requires fresh manual release consent. A manual release
  completed on the web is reported outside Pellar.
- `pellar-dev rehearse` keeps Git's automatic maintenance from repacking the
  exported public source while it is being checked.

## 0.67.0 (2026-12-13)

- Compare acquisition reports offline by date, territory and source. Reuse
  verified downloads and resume a private assessment when more data arrives.
  Identify consecutive gaps from historical snapshots or verified daily
  listings. Compare matching weekdays with known counts on both sides and
  show how many days support each change.
- Sample public store search results and compare watched listings over time.
  Optionally query Apple Ads for relative term popularity with a separate
  read-only identity. Review the evidence together offline with `aso assess`.
- Add Apple Ads at first use or later with `init --goal apple-ads`.
  Manage both providers through `profiles`, import the owner's copied block
  with one explicit clipboard read and verify access with `doctor`. Reuse
  existing keys and retain legacy credential files during cleanup. Check
  permissions before asking for a key action and skip automatic import
  when the legacy private key is absent, including under a linked config directory.

## 0.66.1 (2026-12-12)

- Assign new archive build numbers from the App Store Connect version train.
  The app and its extensions can keep their checked-in build settings.

## 0.66.0 (2026-12-05)

First public release of Pellar.

- Archive and export Xcode projects, distribute builds to TestFlight, and
  manage App Store releases.
- Use App Store Connect from the terminal with JSON output and a bundled agent
  skill.
- Preview release changes before approval and resume interrupted workflows from
  verified checkpoints.
