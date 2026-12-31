# Official App Store Connect API: catalog, reads, mutations and limits

Load this file before guessing API support or parameters, before any `api read`,
and before planning or applying any official-API mutation. Steps are in
`guide --topic api`; parameters in `commands --path '<command>' --json`; output
fields in [contract §16](../../../docs/contract.md).

## Catalog and specification

- `api summary`, `api scenarios` and `api list` read the bundled catalog.
  Commands that need exact definitions fetch Apple's public schema on a cold
  cache, without credentials; the download authorizes no ASC request.
- Apple replaces the published file in place. Pellar then uses only the
  operations and schemas whose fingerprints match the pinned release
  (`officialSpecification.mode` is `fingerprint_verified`). A refusal naming an
  operation or schema means Apple changed it: report it with the pinned SHA-256
  from the message. Existing plans need that pinned JSON through
  `PELLAR_OPENAPI_SPEC_PATH`. Never change the pin, edit the cache or pick
  another operation to work around it. See
  [dependencies.md](../../../docs/dependencies.md#apple-specification-source).
- An operation missing from the catalog is absent from the pinned snapshot, not
  proof that Apple's live API lacks it.
- `universalAccess` decides the route: `read_cli` through `api read`,
  `write_plan` through `api plan create`, `native_workflow_required` through the
  returned `executionRoute`, `api plan prepare`, or a reported gap. Use the specific operation for the intended effect. Integration
  and verification labels are independent of it, and a native route may cover
  only some fields or states. `synthetic` is fixture coverage, not live
  verification; `production_verified` covers one exact operation and scope and
  authorizes nothing.

## Discover and validate

```sh
pellar api scenarios --json
pellar api list --resource webhooks --method PATCH --json
pellar api show --method PATCH --path '/v1/webhooks/{id}' --json
pellar api schema --name WebhookUpdateRequest --json
```

### Request input format

The validator, read client and mutation planner share one input format. Take
the operationID from `api show`:

```json
{
  "operationID": "webhooks_updateInstance",
  "path": { "id": "THE_REVIEWED_WEBHOOK_ID" },
  "body": {
    "data": {
      "type": "webhooks",
      "id": "THE_REVIEWED_WEBHOOK_ID",
      "attributes": { "name": "The owner reviewed name" }
    }
  }
}
```

Inputs contain `operationID` and optional `path`, `query`, `body` and `accept`;
anything else is rejected. Array query values are JSON arrays, not
comma-joined strings. Path values are one resource segment; Pellar escapes
them. Keep input files private (`chmod 600`).

```sh
pellar api validate --input /absolute/private/request.json --json
```

Validation uses no credentials, never echoes values and authorizes nothing.
Apple's explicit `nullable` is honored, and explicit null stays distinct from
omission; a schema that accepts null does not prove Apple accepts that clear.

## Explicit reads

```sh
pellar api read --input /absolute/private/request.json --output /absolute/private/response.json --json
```

One GET, no pagination and no retry. For the next page, copy the `cursor` from
the saved response's `links.next` into `query.cursor` and read again. The
response goes to a new 0600 file, never stdout. It may contain review
credentials, signed URLs, tester or financial data: keep it private and share
only the fields the task needs. The schema check describes the local file only;
a successful read is not readiness, approval or release.

## Seal an exact mutation

```sh
pellar api plan create --input /absolute/private/request.json --output /absolute/private/plan.json --profile YOUR_PROFILE --json
pellar api plan show --plan /absolute/private/plan.json --json
pellar api run start --plan /absolute/private/plan.json --journal /absolute/private/journal.jsonl --json
```

Planning resolves only public identifiers (see [credentials.md](credentials.md));
it never opens the signing key, reads Keychain or contacts Apple. The plan binds
the request, operation, specification hash, identity and runtime locators. It is
not a grant. A different input, identity or locator needs a new plan and a new
confirmation.

When `api show` names a native route (release, build delivery, group
enrollment, experiment lifecycle, material deletion), use that workflow. The
generic run refuses such plans, and an `api` grant cannot replace readiness,
rollout, crash-symbol or placement proofs or enable a disabled action. Fixed
protected routes use [`api plan prepare`](#protected-and-fixed-operations-api-plan-prepare).

### Resource verification

For each edit read the original resource and its owner first. Check
`api show` for the readback path. For a parent list or parent resource pass
the original ID with `api plan create --parent-id`. For a Game Center leaderboard
set member localization also supply `--leaderboard-id`. The ID is sealed with the
plan. A missing child under another parent cannot establish deletion.
Preview the exact fields, complete ordered relationships, recipients and
downstream effects. A new resource requires its typed receipt to match.

For a response-only operation, pass a new private `--output` to
`api run apply` and check it with `api run status --response`. This verifies the original
HTTP bytes. Follow the operation's recovery guidance. Verify delivery,
processing, purchase history, review or publication independently. Keep the
original journal after an uncertain result. Never repeat a write for evidence.

## Terminal confirmation vs external grant

Both paths use the same `api run` engine.

### Agent or CI

The default for agent-led work. Prepare the input, plan and journal privately
and show the full intended effect in the owner's language. Only after their
direct confirmation of that preview, build the grant from the current template
([consent §7](consent.md#7-building-the-grant)) and apply:

```sh
pellar api plan authorization-template --plan /absolute/private/plan.json --journal /absolute/private/journal.jsonl --json
pellar api run apply --plan /absolute/private/plan.json --journal /absolute/private/journal.jsonl --authorization /absolute/private/grant.json --json --non-interactive
```

The template's confirmation and time fields are null; it authorizes nothing. A
grant binds the planHash, runID, an authorization ID, the confirmation text and
an original window of at most seven days; a longer window has no authority. A
wrong or expired grant or changed identity fails before secrets load, and the
window is checked again at dispatch. A journal with an intent never accepts
another claim.

### Human terminal

Only when the owner chooses it ([consent §7](consent.md#7-building-the-grant)).

```sh
pellar api run apply --plan /absolute/private/plan.json --journal /absolute/private/journal.jsonl --confirm
```

The terminal shows the sealed plan and requires `APPLY <planHash> <runID>`
typed exactly. Piped input and `--non-interactive` cannot create terminal
consent. The resulting 15-minute grant is saved beside the journal as
`<runID>.authorization.json`, or at `--authorization-output`. Runtime locators
are shown; their values are not.

## Runtime secrets

Never put review passwords, webhook secrets, private keys or tokens in a
request or plan. A sensitive field holds the string `$pellar.runtime`, and a
private bindings file passed to `api plan create --runtime-bindings` names the
Keychain item:

```json
[
  {
    "bodyPointer": "/data/attributes/secret",
    "service": "com.example.webhook",
    "account": "pellar",
    "valuePointer": "/secret"
  }
]
```

`bodyPointer` is a JSON pointer to an existing placeholder in a secret-bearing
field. Public IDs, targets and reviewed copy stay literal; a locator cannot hide
them. `valuePointer` selects a string from the item's JSON; without it the whole
item is used. Values are resolved only after authorization, redacted and
validated again, and never enter the plan, grant or journal; consent binds the
locator, not the value.

## Outcomes and recovery

One journal is one attempt, dispatched once. A definitive 4xx records
`http_rejected` with sanitized Apple diagnostics. A 408, 429, 5xx, lost response
or crash leaves the run `unknown`: inspect it and read the resource, never
resend, and never create a new plan to route around it. Any further dispatch is
a separately authorized run. Cancel works only before intent.

```sh
pellar api run status --plan /absolute/private/plan.json --journal /absolute/private/journal.jsonl --json
pellar api run observe --plan /absolute/private/plan.json --journal /absolute/private/journal.jsonl --json
pellar api run cancel --plan /absolute/private/plan.json --journal /absolute/private/journal.jsonl --json
```

Apply reports the response status, size and checksum. Use a new private
`--output` path for recovery when Apple sets a free trial's start date.
For other operations save the full response only when needed.
A response can contain a signed upload URL or private account details.

A 2xx records `http_succeeded`. It does not mean a job, review or release
finished, nor Beta Review approval, invitation acceptance, installation,
rollout completion or stability. Check the effect with `businessObservation`,
the operation's observation route or exact resource GETs. If no business
readback exists, report that boundary; don't claim completion or send the owner
to a web page instead. If saving the response fails after a 2xx, read the
journal and do not resend.

## Key-authorized changes

Use `guide --topic api`, `api list` and `api show` with the exact operation.
Apple evaluates the selected key's access at dispatch. A key does not supply
the owner's consent to a particular change. Use the exact plan and grant
flow above. Report an Apple refusal for this identity and operation. Never
substitute another key or change roles to make a failed request succeed.

Before writing, read all pages of the relevant collection. Record the exact
parent, target and current relationships privately. Show the before and after
values and affected resources. Confirm removal, revocation, ending preorders
and submission individually. Keep requests, plans, responses and personal
details private.

| Intent | Discovery, preview and verification |
| --- | --- |
| Team invitations and members | Identify the team, email or user ID, roles, provisioning access, all-apps flag and visible apps. Compare added, removed and replaced app IDs. Confirm potential loss of access before removing a member. Verify the returned invitation ID or the member's current state. Report delivery and acceptance separately. |
| Signing and identifiers | Identify the team, app, bundle, capability settings, device and any merchant or pass associations. Check dependent profiles, certificates and services before revoking or disabling anything. Use a CSR for certificate creation and a public key for alternative distribution. Never provide private key bytes. Inspect the issued certificate, active profile, linked bundle, certificates and devices. Issuance alone cannot prove signing on a Mac. |
| App availability and preorders | Read the app availability and all territory availability records. Confirm all markets, future markets, dates, preorder state and exact records to end. Recheck the entire requested set. Price plans are separate. |
| Subscription prices and offers | Read the subscription, billing plan, prices and affected offers. Confirm price or relationship IDs to remove, end dates, customer eligibility, durations and prices in every territory. Use explicit promotional or win-back operations with `targetSubscriptionPlanType` for automatic verification. Check inline win-back prices independently. |
| Standalone submission | Use `inAppPurchaseSubmissions_createInstance`, `subscriptionSubmissions_createInstance` or `subscriptionGroupSubmissions_createInstance` for the selected product or group. Check ownership, readiness, existing reviews and binary requirements first. Review state can confirm a pending review only. For a subsequent version follow [product-review](product-review.md). Never duplicate a submission or reuse release consent. |

Check `businessObservation` after apply. For a delayed match use
`api run observe` with the original signer. If a create lacks a required
receipt ID, reconcile the original response and scoped list before any new
decision. An explicit resource-not-found response describes visibility to
that signer. Check related resources separately. Never infer that a 403
means deletion.

When a child has no direct GET, use the sealed parent as above. Without it, follow the reported
manual check with `api read` using the original parent. Inspect all pages
of the bundle's capabilities, the app availability's territories or the
subscription's prices or introductory offers. Compare the original child
IDs, settings, dates or absence and report the evidence separately. The
journal keeps automatic verification pending. Never repeat a write to
obtain readback.

## Product configuration

Use `guide --topic api` for pricing, sales territories, introductory offers
and offer codes. The selected App Store Connect key needs access to the app and
operation. No Account Holder role check runs locally. Report a 403 for that
key and operation. Never change signers or repeat the request automatically.

1. For an app price, resolve the app ID and its own price points. For
   products identify the product ID and ASC resource ID. Check the IAP under
   the app or subscription under its group. Read all pages of the current
   schedule, available territories and offers. Use `subscriptions inspect`
   for a plan and market cross-check. Treat a partial read as unknown.
2. Resolve prices to Apple's product-specific price points by territory.
   Show the customer price and currency, plan, effective dates, base territory,
   manual overrides and automatically equalized markets. Include current
   subscriber price preservation when applicable. For availability show
   additions, removals and whether future markets are included. Confirm a
   complete replacement set, including any decision to withdraw from sale.
3. Specify `planType` for prices and `targetSubscriptionPlanType` for
   introductory offers so readback can distinguish billing plans.
   Before setting a subscription price, verify that the matching plan
   already includes the target territory. A returned price point alone
   cannot prove availability. If absent, preview and authorize the territory
   change separately, then read back the complete territory set. On a
   rejected price request, use a new plan and fresh consent for another
   attempt. Never resend the rejected run.
   For trials confirm eligible products, territories, plan and offer dates.
   A 14-day free trial uses `offerMode=FREE_TRIAL`, `duration=TWO_WEEKS`
   and `numberOfPeriods=1`. Check for conflicting offers. Trial duration and
   the calendar window for enrollment are separate decisions.
   A standalone trial with an Apple-selected start date requires `--output`.
   If the first observation is inconclusive, use `api run observe --response`
   with that run's original file to verify the assigned date and offer ID.
   Never resubmit a trial to obtain a missing receipt.
4. Use the exact mutation flow above for each approved request. Separate
   metadata edits, review submissions and releases from commercial terms.
   Prefer the plan-specific availability API over deprecated subscription
   availability. Never substitute an app price for an IAP price.

| Change | Operation |
| --- | --- |
| App schedule, including existing manual prices to retain | `appPriceSchedules_createInstance` |
| IAP schedule, including existing manual prices to retain | `inAppPurchasePriceSchedules_createInstance` |
| IAP territories | `inAppPurchaseAvailabilities_createInstance` |
| Subscription price or introductory offer | `subscriptionPrices_createInstance`, `subscriptionIntroductoryOffers_createInstance` |
| Multiple prices or introductory offers on one subscription | `subscriptions_updateInstance` with matching inline entries or explicit empty sets |
| Plan availability | `subscriptionPlanAvailabilities_createInstance`, `subscriptionPlanAvailabilities_updateInstance`, `subscriptionPlanAvailabilities_availableTerritories_replaceToManyRelationship` |

Check `businessObservation.state` after apply. A match confirms the configured
terms visible to that key. A scheduled price may take effect later. Check
automatically calculated app and IAP prices separately before quoting a specific
local price. If the result is unknown, inspect the original journal and use
`api run observe` with the same key. Resolve read access or wait out any
reported retry delay first. For omitted plans, unresolved price tiers or preservation choices, compare all affected fields using `api read`.
Report missing evidence explicitly. A later match after a lost response
does not establish which request created the state. Never repeat that write.

### Offer codes

Apple's [paid app promo codes](https://developer.apple.com/help/app-store-connect/offer-promo-codes/request-and-manage-promo-codes)
use App Store Connect on the web. The pinned API exposes offer codes for
IAPs and subscriptions. Subscription promotional offers use separate APIs.

1. Read the product's campaigns, prices and existing codes. For a new campaign
   inspect `inAppPurchaseOfferCodes_createInstance` or
   `subscriptionOfferCodes_createInstance`. Preview the name, eligibility,
   all territories and price points. For subscriptions include the plan,
   renewal, duration and interaction with introductory offers. Specify
   `targetSubscriptionPlanType` for automatic verification.
2. Before issuing codes verify the exact campaign ID, product and active
   terms. A same-name match without a receipt cannot establish which campaign
   was created. Resolve the target independently. Authorize one custom code
   or one batch with its own plan. Check the redemption count, expiration
   and, for a one-time batch, explicit sandbox or production environment.
   Keep custom code requests and previews private. For a status change,
   identify the exact campaign, custom code or batch and confirm the effect
   on outstanding redemptions before deactivation.
3. Check the receipt and readback. If issuance lacks a confirmed ID, inspect
   the original offer and resolve the request manually. Never select a batch
   by quantity or date, or issue a replacement automatically. A matched
   one-time batch provides `businessObservation.valuesReadInput`. Save that
   object to a private request file and download separately when requested.

   ```sh
   pellar api read --input /absolute/private/values.json --output /absolute/private/codes.csv --profile YOUR_PROFILE --json
   ```

   Use the same signer. Keep the CSV private and report only its location.
   Sharing codes requires separate permission. A failed download never
   authorizes another issuance.

## Protected and fixed operations (`api plan prepare`)

A protected operation either has a native workflow (follow its
`executionRoute`) or is a fixed guarded route sealed by `api plan prepare`.
Phased-release mutations use `guide --topic phased-releases`. No raw grant
bypasses a protected route.

```sh
pellar api show --method POST --path '/v1/betaGroups/{id}/relationships/betaTesters' --json
pellar api plan prepare --project PROJECT_ID --input /private/request.json --output /private/plan.json --json
pellar api plan show --plan /private/plan.json --json
pellar api run start --plan /private/plan.json --journal /private/journal.jsonl --json
pellar api plan authorization-template --plan /private/plan.json --journal /private/journal.jsonl --json
# Only after the owner directly confirms the exact preview and its grant is saved:
pellar api run apply --plan /private/plan.json --journal /private/journal.jsonl --authorization /private/grant.json --json --non-interactive
```

Preparing reads the registry and exact ASC proofs and seals them. It writes
nothing to ASC and is not consent; never invent policy witnesses. A
non-default registry needs the same `--registry-directory` at apply. Apply reads
policy, ownership, states and complete collections again before intent; a hold,
changed fact, expired grant or unavailable proof stops before the write.

Relationship members are unique, sorted IDs, 1–100 per mutation, with no inline
resource creation. A collection beyond the proof budget refuses preparation
rather than checking a subset; that is a Pellar limit, not an Apple absence.
Apple has no atomic read-and-write, so a concurrent ASC change can still fail
the write, which stays single-dispatch.

### Supported fixed routes

Read each route's supported scope and closed states from `api show`
`limitations` before preparing.

- First internal enrollment by email through `betaTesters_createInstance`.
  Use one internal group. Standalone creation, external groups at creation,
  inline builds and team account changes are outside this route.
- Tester membership and access:
  `betaGroups_betaTesters_createToManyRelationship`,
  `betaTesters_betaGroups_createToManyRelationship`,
  `betaTesters_builds_createToManyRelationship`,
  `builds_individualTesters_createToManyRelationship` and
  `builds_betaGroups_createToManyRelationship`. Before individual build
  access, a build still processing, in review or in an unknown state goes
  through the native delivery and review flow. Release plans require automatic
  access for internal groups. For an independently requested manual internal
  assignment, disclose that the build-to-group write has no live verification.
  Check the app and build state, name each group and confirm the audience change
  separately. Never switch routes to retry a rejected assignment. Automatic
  groups use observation only.
- `appStoreVersions_createInstance` (through `app-store-versions prepare-draft`),
  `appStoreVersions_deleteInstance`, `buildUploads_deleteInstance` and
  `appStoreVersionExperimentsV2_deleteInstance`.
- `reviewSubmissionItems_deleteInstance`, with `--parent-id` naming the review
  submission. Withdrawing an active submission uses the native cancellation
  flow.
- App Clip default experience binding, from either side:
  `appStoreVersions_appClipDefaultExperience_updateToOneRelationship` and
  `appClipDefaultExperiences_releaseWithAppStoreVersion_updateToOneRelationship`.
  Readiness binds the experience ID, so a changed binding needs a new seal and
  confirmation.

### Group enrollment and internal eligibility

For “invite me”, resolve the owner's team account. Use the app and email
together as shown in `guide --topic api`. Stop on ambiguous or incomplete
results. Skip existing memberships. Reuse the unique app-scoped tester ID
or prepare first enrollment for one team email and one internal group.
Keep the request private. A changed target or route needs a fresh preview
and consent.

If preflight fails before intent, correct the problem and apply with a valid
grant or cancel. After dispatch never resend. Check `businessObservation`.
If blocked, resolve the reported problem before using `api run observe`
on the same run. Stop when membership matches, even if a lost response
leaves the write `unknown`. Report only current membership. It does not
prove who added the tester, email delivery or acceptance.

Enrollment gives the tester eligible current and future builds in the group,
and Apple may send invitations; say so in the preview. Builds that are expired,
not VALID, for the wrong audience or not yet ready (processing, waiting for or
in beta review, approved but not yet available) are skipped, not blocking.
Skipped builds stay in the group, and enrolled testers receive a pending build
once Apple makes it available. A build with a missing state, from another app or
unreadable stops preparation, as does a group whose existing builds are all
ineligible. An empty group enrolls for future builds only.

Internal eligibility needs the exact tester email matching one ASC user, a
current eligible role (Account Holder, Admin, App Manager, Developer,
Marketing) and access to the app. Aliases are not guessed. A key that cannot
read Users stops rather than weakening the proof. Group configuration grants
(`guide --topic beta-groups`) never cover enrollment.

## Product pages and PPO

Use `guide --topic product-pages` and the current commands to read pages,
experiments, treatments and their exact parent, version, localization and
media before authoring. Ask only which page or audience, copy and locales,
traffic, treatment or icon and which action the owner wants; reuse settled
choices. The agent builds the inputs and plans. Preview the before/after content
and the customer-visible consequence, get that action's direct confirmation and
run it in its own lane. Read back the exact objects and states, not just a
successful PATCH.

For search intent, keyword links, page visibility, sharing and paid destinations follow [Custom pages](custom-pages.md).

**Icons.** Preview the draft treatment's current and chosen `appIconName`;
creating a treatment with an icon and changing one are separate scopes. A local
plist proves nothing about the remote binary. Read back `appIconName` and keep
field acceptance, binary validation and store visibility apart. Don't send the
owner to Xcode for a supported field change, and never replay an uncertain
write or switch to a raw PATCH.

**Promotion.** `ppo-promotions prepare` reads one exact experiment, treatment,
target App Store version and the complete ordered source and target media, and
creates a managed **api** plan; continue with the API start, template and
external-grant apply. The owner chooses the treatment and target and confirms
the complete, irreversible media replacement; an experiment-edit or icon grant
does not cover it. A running or unproven experiment, existing promotion,
foreign target or incomplete media blocks preparation. Never stop an experiment
to get past that gate.

Read `businessObservation` and `ppo-promotions status` on the original plan and
run. HTTP success, matching media, attribution and customer visibility are
separate claims. After a lost response, use only that readback: no new POST and
no fresh plan. PPO result statistics are a
[separate gap](aso-data.md#known-gap-ppo-outcome-statistics): never infer a
winner from COMPLETED, promote automatically or make the owner export from the
ASC website because a results API is missing.

A missing operation or missing evidence is a scoped blocker: report it and
continue independent work. Supported authoring, icons and promotion need no
website handoff. For a running experiment use `experiments stop-prepare`,
follow the [stop confirmation rules](consent.md#6-material-product-page-and-group-lanes)
and reconcile the same plan.

## Closed, unimplemented and deprecated scopes

This lists what Pellar will not execute, not what Apple lacks. These scopes have
no real-account validation.

### Explicit effects and limits

Keep release safeguards in place until the relevant Apple behavior is verified.
Any live verification that changes state needs an explicit target, effect and
separate approval. Record the result for that operation and scope only.

- Preview every cleared manual price or inline subscription term, including
  promotional offers and retained prices. An empty array can remove terms.
  Confirm the exact resulting set. Apple evaluates eligibility.
- Use the dedicated flows for experiment start and stop. An exact PATCH
  may edit only the name or traffic split outside those lifecycle actions.
- Use the eligible version and rollout transitions in `guide --topic phased-releases`.
  A phase change does not authorize initial public release.

### Protected review and release routing

```sh
pellar api list --access native_workflow_required --integration not_integrated --limit 100 --json
```

- Use [product review](product-review.md) to submit a first product with its bound binary. A binary
  grant never covers a [standalone submission](#key-authorized-changes).
- `appStoreVersionPromotions_createInstance` runs only through
  `ppo-promotions prepare`.
- Game Center release and unrelease (create and delete for
  `gameCenterAchievementReleases`, `gameCenterLeaderboardReleases`,
  `gameCenterLeaderboardSetReleases`, `gameCenterActivityVersionReleases` and
  `gameCenterChallengeVersionReleases`) are deprecated and have no integrated
  component, lifecycle and consent gate. Deprecation does not permit a bypass.

### Deprecated exclusions

The three v1 `appStoreVersionExperiments` mutations and DELETE
`appStoreVersionSubmissions/{id}` are excluded; use v2 experiments and review
submissions. Presence in the snapshot is not a Pellar route, and deprecation
does not mean Apple removed them.

### First-party sources

- [Beta Groups](https://developer.apple.com/documentation/appstoreconnectapi/beta-groups)
- [Internal testers and eligible roles](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/)
- [Build access and audience](https://developer.apple.com/documentation/appstoreconnectapi/builds)
- [Delete a version](https://developer.apple.com/documentation/appstoreconnectapi/delete-v1-appstoreversions-_id_)
- [Remove a Build Upload](https://developer.apple.com/documentation/appstoreconnectapi/delete-v1-builduploads-_id_)
- [Remove a review item](https://developer.apple.com/documentation/appstoreconnectapi/delete-v1-reviewsubmissionitems-_id_)
- [Delete a v2 experiment before start](https://developer.apple.com/documentation/appstoreconnectapi/delete-v2-appstoreversionexperiments-_id_)
- [App Clips and version relationships](https://developer.apple.com/documentation/appstoreconnectapi/app-clips-and-app-clip-experiences)

Apple documents several of these deletions only briefly; that is why their
execution scope stays narrow.

## Sales and Trends INSTALLS reports

Apple deprecated the Sales and Trends `INSTALLS` report type and stopped
producing new reports of that type on November 4, 2026; historical reports can
still be downloaded. A missing new `INSTALLS` report is not zero installations.
Inspect the requested data and the available Analytics Reports before proposing
a replacement measurement.

Source: [ASC API 4.6 release notes](https://developer.apple.com/documentation/appstoreconnectapi/app-store-connect-api-4-6-release-notes).
