# ASC retention messages

Use `guide --topic retention-messages` and `commands --path retention-messages`.
This configures messages shown in the App Store cancellation flow. It does not
implement the separate real-time Retention Messaging API or a decision server.

## Resolve and agree before writes

Identify the registered app, account/profile, subscriptions, their groups and
storefronts. Read `retention-messages list` and `retention-messages show` before
choosing an existing message or creating one. Show all versions; never select
the latest implicitly. Reuse the owner's settled intent and choices.

Ask for the value to communicate and which subscriptions it applies to. Image
and offers are optional: a text-only message is a complete supported path.
Draft exact localized header/body in the owner's language, using product facts.
Apple requires text to work for customers who are ineligible for an offer, so
do not put offer, discount or specific pricing claims in the universal copy.
Check the primary language and storefront language coverage with the owner;
missing translations are an explicit readiness gap, not invented copy.

Before each effect preview the exact before/after text, app/message/version,
subscription reassignment, selected image and optional offer eligibility,
territories, billing plan, duration and actual prices/currencies. Reassigning a
subscription can remove its association with another message; show that effect
explicitly. Deleting a message or offer is irreversible and independently
confirmed. Schema availability does not prove role access or acceptance.

## Configure with existing exact API plans

Discover the locked schema using `api show` and `api schema`. Each row below is
a separate exact `api plan create` / `api run start` / `api run apply` flow with
its matching confirmation and grant. Use `api plan show` for the effect preview.
Keep all plans, journals, response identities and observations in private durable
artifacts. An image or review grant does not cover these configuration writes.

| Intent | operationID | Input and read-back |
| --- | --- | --- |
| Create a message | `retentionMessages_createInstance` | Set `data.attributes.referenceName` and `data.relationships.app.data`; check the complete app message list for an existing exact match first. Apple permits up to ten messages per app. Read back the created message ID and name. |
| Create an editable version | `retentionMessageVersions_createInstance` | Set the exact `retentionMessage` relationship. For an approved message this creates a new draft alongside the published version; reuse an existing intended draft, do not duplicate it. Read back ownership and state. |
| Add localized copy | `retentionMessageLocalizations_createInstance` | Set locale, header/body and exact `retentionMessageVersion`. Verify the intended draft and absence of that locale first, then read all localizations back. |
| Edit or remove draft copy | `retentionMessageLocalizations_updateInstance`, `retentionMessageLocalizations_deleteInstance` | Read its version first, use only an editable draft, preview the exact locale/value or deletion, then verify the resulting locale set. Never edit the approved version in place. |
| Associate or clear a subscription | `subscriptions_retentionMessage_updateToOneRelationship` | Read both subscription ownership and current `retentionMessage` relationship; use one exact message linkage or explicit null. Show replacement/removal before confirmation. Read back both sides. |
| Create an optional offer | `retentionOffers_createInstance` | Gap: the locked `RetentionOfferPriceInlineCreate` exposes only type/id, with no territory or price-point fields; Apple's current reference has the same limitation. Do not invent inline relationships or claim priced-offer creation works. Offer an existing fully configured offer, or explain the ASC website handoff for creating/pricing a new offer; proceed without an offer only if that is the owner's choice. After an owner-completed handoff, read back the exact subscription, terms, complete prices and currencies before attaching it. |
| Update or delete an offer | `retentionOffers_updateInstance`, `retentionOffers_deleteInstance` | Inspect the actual update schema: name/offer identifier are not editable just because they appeared on create. Read its subscription and current use, preview allowed field changes or irreversible deletion, then read back. |
| Attach or detach an existing offer | `subscriptions_retentionMessageOffers_createToManyRelationship`, `subscriptions_retentionMessageOffers_deleteToManyRelationship` | Select exact offer IDs belonging to that subscription, compare the current associated set and preview added/removed members. Read the complete set back; an available offer is not necessarily associated. |
| Delete a message | `retentionMessages_deleteInstance` | Inspect versions and subscription associations, explain the irreversible effect and obtain a separate grant. Read back absence and affected subscription mappings; don't silently replace it after an uncertain delete. |

Read routes include `apps_retentionMessages_getToManyRelated`,
`retentionMessages_versions_getToManyRelated`,
`retentionMessageVersions_localizations_getToManyRelated`,
`retentionMessages_subscriptions_getToManyRelated`,
`subscriptions_retentionOffers_getToManyRelated`,
`subscriptions_retentionMessageOffers_getToManyRelated` and
`retentionOffers_prices_getToManyRelated`. `api list --search retention`
discovers them. Use the existing subscription price-point/territory reads for
pricing. Require complete pagination before treating a list as absence or a
complete baseline.

For example, one create input has the normal API input shape:

```json
{
  "operationID": "retentionMessages_createInstance",
  "body": {
    "data": {
      "type": "retentionMessages",
      "attributes": {"referenceName": "Reviewed value statement"},
      "relationships": {"app": {"data": {"type": "apps", "id": "APP_ID"}}}
    }
  }
}
```

Build the next input from the returned response ID and fresh reads, and keep
the response's non-secret identities in the private workflow evidence. If a
create response is lost, read the complete app or parent list and compare it
with the intended resource; a match authorizes no further POST, and the
original journal is preserved ([outcomes](official-api.md#outcomes-and-recovery)).

## Optional image through Asset Library

Read `asset-library reference` and reuse an appropriate existing image in this
app's library when possible. Otherwise prepare/upload through the existing
Asset Library plan/run with its independent grants. Reference data, not a
remembered image size or display group, selects the supported specification.
Select feature `RETENTION_MESSAGING`, placement type `RETENTION_MESSAGE_ASSET`,
and the exact retention version as `--parent-id` (the existing
`--localization-id` spelling is an alias). Use the actual intended locale for
the material preview; the parent is the version rather than a localization.

Read `asset-library target-placements` to save the complete baseline, then
`asset-library prepare`, `asset-library plan create` and the native run/grants.
Singleton ordering is omitted only when the sealed dynamic reference proves
maxCount=1 for this exact type/group. The parent must still be this app's
editable `PREPARE_FOR_SUBMISSION` version. A changed approved message gets a
new draft and its own image; preserve the current approved content. Read back
the exact version placement and image identity before review.

## Preview, review and observe

`retention-messages review-prepare --app <app> --message-version <exact-version>
--platform IOS --output /abs/private/review-plan.json` reads and seals all
current localized text, image metadata and selected subscription/offer/price
facts. It writes only the private plan. Resolve any copy, ownership, pricing,
processing or conflicting-submission error before asking for authority.

Show the complete sealed content and the fact that approval can automatically
replace published retention content. Start the existing `product-pages run`
and obtain independent exact authority for `submit_retention_message_version`.
Use its existing authorization template, immutable plan and journal. Execution
re-reads sealed facts and app ownership before creating an isolated submission,
adding only this version and submitting it; unrelated items block the write.
The release, raw API and Asset Library lanes grant no such authority.

After dispatch use `product-pages run reconcile` and
`retention-messages review-status` on the original plan/journal. Report the
actual submission state and retention version state separately. A submitted
review is not approval, and an approved version is not measured subscriber
visibility or improved retention. Sandbox testers may see unpublished drafts;
do not present that as production display evidence.

For an unknown write, inspect the original journal's recorded identities;
never replay it or guess IDs. If an owner wants to finish
a known never-submitted `READY_FOR_REVIEW` draft containing only this version,
use a new `review-prepare` with both `--existing-submission` and
`--existing-item`, show the exact adoption/PATCH effect and obtain fresh consent.
This recovery never repeats the submission/item POSTs. A failure before the
first write, or a definitive refusal of it, closes the attempt instead of
leaving it unknown; show the action again and obtain a new grant. Missing identities,
extra items, prior submission or changed content remain blockers. Rejection
requires reading the actual reported reason and editing a supported draft;
follow [common error guidance](runbook.md#7-apple-errors-and-owner-handoffs).

Live roles, approval and real cancellation-flow display need separately
authorized evidence.

Sources: [Apple's retention message workflow](https://developer.apple.com/help/app-store-connect/manage-subscriptions/configure-retention-messages);
pricing schema boundary: [RetentionOfferPriceInlineCreate](https://developer.apple.com/documentation/appstoreconnectapi/retentionofferpriceinlinecreate).
A corrected Apple schema arrives through the API catalog update, never by
patching or bypassing the locked request validator.
