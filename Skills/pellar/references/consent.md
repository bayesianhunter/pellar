# Consent and authorization

How to turn a request into a confirmed, exactly scoped write. Pellar validates
a grant's structure and text digest. Whether the prompt truthfully described
every effect is on you, and no parser can check that.

For Apple Ads follow the separate [paid search preview and grant](ads.md#confirm-each-effect). Release inputs and grants do not apply.

## Contents

1. What a write intent must resolve
2. The preview
3. TestFlight delivery: one review, one run
4. Single-effect confirmations
5. App Store submission and release
6. Material, product page and group lanes
7. Building the grant
8. Reference flows

## 1. What a write intent must resolve

Before any artifact that leads to a write, resolve:

- source commit, and clean build versus adopting a reviewed earlier build;
- app, platform, marketing version, build;
- TestFlight audience and exact group IDs (from `pellar beta-groups list`, with
  `planEligibility=eligible`; eligible is not the same as selected);
- whether Beta App Review is submitted;
- whether App Store review is submitted;
- release policy after approval (`manual` or `automatic_after_approval`) and
  phased release;
- review metadata and the demo login locator when review is involved.

Defaults may only remove writes. If the user didn't mention Beta Review, don't
submit it. If they didn't mention the App Store, don't submit or release. Never
silently choose external distribution, App Store submission, automatic release,
phased release or prebuilt adoption.

The demo account name lives in the sealed plan; its password is read from the
app's own Keychain item at the write boundary. If the item is valid, don't ask
for credentials. If it's missing, invalid or names another account, stop and
explain the fix ([runbook §3](runbook.md#3-review-demo-login)) without printing
its contents. Never borrow another app's item.

## 2. The preview

Before the first write, describe the plan in plain language:

- exact app, version, build, source;
- target groups and internal/external audience;
- whether Beta Review is submitted;
- whether App Store review is submitted;
- release policy, phased release, anything customers will see;
- **what will not happen** in this request.

Show every localized What to Test string exactly as it will be sent. The user
confirms that exact copy in their next reply. "Update the test notes" is not a
confirmation of text they haven't seen. The remote What to Test locale set must
equal the plan's. If App Store Connect has an extra locale, stop before any
write and either remove it through its own reviewed operation or add its exact
copy to a new plan.

Hashes, IDs, paths and JSON are evidence, not the confirmation surface. Show
them only to disambiguate or when asked.

## 3. TestFlight delivery: one review, one run

For a normal "deliver this build to TestFlight" request, one complete
confirmation covers one immutable plan and its journal run, through to the
planned groups. It is not standing permission for future builds. Explicit
archive-only, upload-only or step-by-step requests keep their smaller scope. A
plan containing App Store actions cannot use this shortcut.

1. Resolve everything in section 1 and pass explicit `--group` IDs to
   scaffold. Create the plan and journal, reconcile, and read
   `pellar run authorization-template` → `testFlightDelivery` (its `scope`,
   `scopeSHA256` and verbatim What to Test).
2. Show the preview once: source, version, build, groups, every localized
   What to Test, review contacts and notes and the non-secret demo identity if
   they're written. If the preview includes `provisioningUpdates`, include it
   in the approval request. Explain that the run may archive, export, upload,
   sync this metadata, submit Beta Review if needed, wait for approval and assign the
   groups, and that it will not touch the App Store listing, submit for App
   Store review or release. State an expiry (default seven days, to allow a
   first review) and that the user can cancel. Ask for one direct confirmation.
3. Keep a private `0600` consent record next to the plan and journal, outside
   source control: `scope`, `scopeSHA256`, the exact `confirmationText` you
   showed, the real `authorizedAt` and the agreed `expiresAt`. No password goes
   in it. This is your audit context. `run resume` doesn't accept it.
4. Before each step, reconcile and derive that step's own grant from the
   current template and sealed evidence, reusing the original text, time and
   expiry. IDs and hashes learned later must come from this run's verified
   output. Discovering them doesn't change the scope.
5. Keep going without asking again while scope, run and copy are unchanged.
   Processing and review waits don't need a new confirmation. Stop on a failed
   check, `unknown`, rejection, changed source/plan/build/groups/copy/demo
   identity, revocation or expiry. Investigate first, and ask again only when
   the fix needs a new scope or renewed authority. After expiry with unchanged
   content, an explicit renewal is enough.

   After a failure, reconcile the original plan and journal, reuse verified
   results and continue at the first unmet step with the current grant; the
   repair paths are in `guide --topic recovery`. Before repeating an archive
   attempt (`--reviewed-archive-attempt`), review any external build-phase
   effects, and ask the owner first if a non-idempotent write may already have
   happened. Tell the owner what failed, what was repaired and what will run
   again. When the attempt budget is exhausted, further dispatch needs a new
   run and grant; reuse the sealed plan if it still describes the exact
   release.
6. Trust observed Apple state. Already `APPROVED` seals without another
   submission. Report completion only when the planned groups have the build.

Example preview (append each localized What to Test block verbatim):

> I'll take commit <sha> of <App> <version> (<build>) to external group
> <name / ID>: archive, export, upload, sync the test notes below and the listed
> review details, submit Beta Review if needed, and assign the group once
> approved. I'll keep watching through processing and review. This won't change
> the App Store page, submit for App Store review or release anything. The
> approval covers only this plan and run, lasts seven days, and you can cancel
> any time. Shall I go ahead?

## 4. Single-effect confirmations

Outside the delivery scope, each confirmation is short and bound to the exact
next effect. It states every fact that will be acknowledged in the grant:

- the app and the source/version/build identity this action touches;
- exact groups and audience, including whether external testing is included;
- whether Beta Review, App Store review or a customer-visible release is
  included, and the release policy;
- every manual gate being acknowledged (agreements/tax/banking, content
  rights, final storefront preview, first production submission, phased
  release, export compliance, demo login availability).

For archive or export, also show the template's `provisioningUpdates`
disclosure. State the signing style only when it has been verified for the
selected project. Otherwise describe what Xcode may do under each style.
Clarify what the confirmed action covers.

Examples:

> I'll create an archive of <App> 1.8 build 12 from the current commit.
> Xcode may contact Apple for signing updates. With automatic signing it
> can update profiles, App IDs and certificates. With manual signing it can
> download profiles. This approval covers archive only. Go ahead?

> I'll export the archive as the 1.8 build 12 IPA. Xcode may apply
> provisioning updates and create an empty Build Upload reservation in
> App Store Connect. Pellar records its exact ID for the separately approved
> upload. Go ahead?

> I'll upload the verified 1.8 build 12 IPA, reusing the reservation <id> if
> export created one, so no duplicate upload record is created. No group
> assignment or review submission. Go ahead?

> I'll assign build 12, already approved in Beta App Review, to external group
> "Example External". No other groups, no App Store review, nothing released.
> Go ahead?

A direct reply ("yes", "go ahead", 「确认」, 「继续」) approves only the
preview immediately before it. Without a real reply, no consent or grant
exists. A scheduled or resumed task can use valid recorded consent but can't
create or renew it.

## 5. App Store submission and release

- The submission flow (`submit_app_store_review_flow`: create, add item,
  submit) is one grant and is never part of TestFlight consent.
- Ask about first production submission only while the sealed readiness still
  lists that gate. If ASC shows an earlier released version, it's dropped; don't
  ask. Show the final storefront from the template's
  `finalStorefrontPreview.manifest`: every locale's copy and each display
  type's screenshots. Include `manifest.appSettings.observed`: names/subtitles,
  age-rating answers and territory ratings, and show its explicit verification
  scope and portal-only checks. A manifest without appSettings did not seal
  them; never claim those settings were confirmed. For `sync_app_store_listing`
  show each planned locale's name and subtitle. When any entry states a name,
  reconcile first, then show existing rows and the exact locales to create
  from `listingTargets` and `listingCreateLocales`. Wait for an editable app
  info if either field is null. If the targets change, refresh the template
  and confirm the new scope with the owner. If the listing already matches,
  its step is sealed and the template omits it. Do not add a grant for it.
- For an unresolved Apple setting, read the current value and official help
  first; explain the options, relevant product evidence, recommended answer
  and uncertainty, then ask the owner to decide. Do not fill every null with
  false: conditional and optional answers differ from unanswered questions.
  Social sharing through a system share sheet alone is not evidence of an
  in-app social feed. Health/wellness subject matter and regulated medical
  device status are separate declarations. Never optimize answers merely to
  obtain a lower age rating. Show observed territory ratings rather than
  predicting them or using the deprecated aggregate AppInfo rating.
- `settings list` and `settings gaps` show which API fields and help-only
  requirements Pellar tracks, not the app's current values or what applies to
  it. Call a value verified only from exact authorized live evidence. Resolve a
  relevant gap from official definitions and project facts, or ask for a scoped
  owner decision. Never infer not-applicable from an unavailable endpoint, a
  category guess or missing credentials.
- Before relying on that coverage against changed Apple requirements, fetch
  Apple's public OpenAPI JSON and required-properties help page from the
  official sources and compare them with `settings diff`. Local files are
  candidates, not authenticated Apple evidence; verify provenance separately.
  Never change a pinned source, declaration, sealed plan or grant just to make
  it pass. It cannot see unpublished requirements or untracked portal pages;
  disclose the pinned version and that remaining scope.
- Without a public API, mark the setting as unverified and explain the exact
  official portal check; do not use private endpoints or silently treat an
  existing content-rights acknowledgement as proof. Any authorized declaration
  change needs its own exact API/portal scope and read-back before a new seal;
  it never changes an already submitted review under an earlier grant.
- If the storefront changes after readiness was sealed and nothing after
  readiness has started, re-seal with `pellar run reconcile --reseal-readiness` and
  confirm again from the new template. The old grant stops validating.
- Copy the terminal TestFlight reference from the sealed readiness snapshot
  into the binding unchanged. Current ASC build state doesn't substitute for
  sealed evidence.
- Submission and manual-release grants expire at most 24 hours after
  authorization. Use a shorter window by default.
- If the owner finished the run's submission in App Store Connect (for example
  after Apple refused the item), run `pellar run reconcile` on the original
  plan and journal; no grant is needed. Report `review_submission_item_origin`
  and `review_submission_origin`: `outside_pellar`, or `unattributed` when a
  Pellar attempt for that step was still open. If a manual version is already
  approved, reconcile can record the completed review and stop at the separate
  release decision. Never resubmit just to recover a missing seal.
  Check the submitted date and planned release type. Warn the owner promptly
  if a manual plan now shows automatic release. Conflicting evidence stays
  unknown. Never adopt another submission or issue a grant to clear it.
  After a rejection, reconcile an owner's resubmission of the same item and
  build on the original run if it is still open. Report the new submission
  date and ask for a fresh manual release decision after approval. A different
  item or build needs a new plan. A manual release already completed by the
  owner needs no release grant.
  For a submission made outside Pellar and its subsequent automatic release,
  follow the project's outside permissions. When the milestone is report-only,
  ask the owner before tagging or publishing a GitHub Release. Only approval
  for that run and milestone permits `--owner-approved <milestone>`.
- Customer-visible manual release always gets its own prompt, including that
  there is no automated rollback. Never bundle it with submission.

Example:

> I'll submit the existing App Store version of <App> (com.example.App) 1.8
> build 12 for review, with manual release after approval. Nothing goes to
> customers in this step. You're also confirming: agreements, tax and banking
> are in order, content rights are cleared, you've reviewed the final store
> page, and this is the first production submission. Go ahead?

## 6. Material, product page and group lanes

- **Asset Library:** upload, placement creation, ordering, placement removal
  (`remove_asset_library_placements`) and media deletion
  (`delete_asset_library_media`) are separate confirmations. Before each, show
  app/library, files and specs, target locale/version/group, the full existing
  members and new order, whether customers will see a change, and the expiry.
  For removal, show the template's `confirmationFacts` (each placement, asset,
  page or group, remaining members, final count, witness). Deletion is stated
  as irreversible and names each asset. Removal never deletes library media.
  Uploading doesn't authorize placing, and placing doesn't authorize ordering,
  deletion, review or release.
- **Product pages and experiments:** each action (create page, version,
  localization, promotional text, keyword addition, keyword removal, page-wide visibility, experiment, treatment, submit, start, stop) gets
  its own preview from `pellar product-pages plan show` and its own confirmation.
  Creating doesn't authorize submitting, and submitting doesn't authorize
  starting. Treatment icon changes and PPO promotion have their own previews
  and grants ([product pages and PPO](official-api.md#product-pages-and-ppo)).
  Before stopping a test, show the app, experiment ID, observed start date
  and signer. Disclose that Pellar has not verified this stop on live ASC.
  Explain that a successful stop ends the test for customers permanently.
  Confirm that stop separately. On an ambiguous reply use
  `pellar product-pages run reconcile` on the original run.
- **Phased updates** need separate consent for each change. Identify the app,
  version, build, observed rollout and exact new state. Completing a rollout
  makes the update available to all users through automatic updates. Report
  this effect before asking to complete it.
- **Subscription terms** share one confirmation only when the exact request
  explicitly includes all of them. Show any metadata changes, prices,
  quantity tiers, dates, territories, billing plans, offers and retained IDs.
  Explain every empty relationship list and which terms it may remove.
  Reconcile incomplete observations before considering another dispatch.
- **Product-version review:** metadata edits, review-screenshot upload and
  submission each have their own grant; see [product-review.md](product-review.md).
- **Groups and Beta App Descriptions:** a preference answer ("make an
  external group called Beta") is not a grant. Preview the exact effect and
  record the confirmation. If the user's direct instruction already stated the
  complete exact scope, that instruction is the confirmation; don't ask again
  just because the grant file is written afterwards.

## 7. Building the grant

In an agent-led task, the owner reviews the concrete effect and confirms it in
natural language. The agent then builds the private artifact from the current
lane's template; the owner does not edit JSON, copy hashes or manage run files.
For the exact API lane, use its existing external authorization path rather
than sending the owner to a terminal. The optional human-terminal confirmation
still requires the owner's genuine input; never type its phrase for them.

After the confirmation:

1. Copy binding values only from the current template and verified official
   state. Fill acknowledgements only from the confirmed prompt.
2. Store the displayed prompt byte-for-byte as `confirmationText`. Never
   summarize, normalize or broaden it afterwards.
3. Write the grant in a private directory with mode `0600`. Keep it out of
   argv, shell history, chat, logs and tickets.
4. Use the lane's actual validation gate: `pellar run authorization-validate`
   with the matching `--journal` for release runs; exact API apply validates
   the external grant itself. Pass the artifact unchanged to the matching run
   and keep waits bounded. Do not invent a validate command for another lane.

"Short-lived" refers to the validity window, not deleting the file. Keep the
grant with its plan and journal for audit. On validation failure, expiry,
binding drift or an ambiguous attempt, go back to reconcile. Never patch the
journal or mint a broader grant to force progress.

## 8. Reference flows

**Internal TestFlight, no Beta Review.** Resolve the internal group (eligible,
automatic access). Preview included and excluded effects, then take one
delivery confirmation. Derive the archive, export and upload grants as the run
proves each binding. An automatic internal group needs no assignment write, so
report the observed availability. Internal groups without access to all builds
are unsupported in release plans. Report Beta Review as not requested.

**External TestFlight with Beta Review.** Before the delivery confirmation,
check metadata, localized What to Test, contacts, Beta App Descriptions
(`guide --topic beta-descriptions`) and the demo login. Metadata sync, Beta
Review submission and group assignment are three distinct grants from the same
approval. `APPROVED` means no submission write. Assignment waits for approval.

**Promoting an already-uploaded build.** The earlier plan is immutable and
doesn't contain the new intent. Don't edit it or re-run archive/upload. Create a
promotion plan with `pellar plan create --predecessor-plan --predecessor-journal`; the
build identity comes from sealed evidence, never typed by hand. Start a new
journal, reconcile and confirm the promotion scope once. Report that the
existing build was promoted, not rebuilt. The honest correlation is the sealed
Build Upload ID.

**App Store manual release.** After approval, reconcile the approved
submission and version state, then ask a new confirmation for the release.
