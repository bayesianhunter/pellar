# Standalone Asset Library review

This workflow submits processed images/videos independently of a binary version.
It requires an app with a currently live version on the selected platform.
It sends no app version for review and never attaches or publishes an asset.
First-version assets still travel with the first version's own submission.

## Prepare from observed assets

Read the app's library, exact image/video resources and live version identity.
Use `pellar asset-library review-prepare --app <id> --platform IOS
--review-version <live-version-id> --image <image-id> --video <video-id>
--output /private/review-plan.json --json --non-interactive`.
Repeat `--image` or `--video` as needed. Pellar bounds a batch to 1...20 assets;
this is a tool bound, not a claimed Apple platform limit.

Preparation reads metadata and writes an exclusive local plan; it submits nothing.
The plan seals app, library, platform, live version ID, asset IDs/media types,
filenames, sizes, categories and specification IDs. Display these as a readable
preview with the source material when available. The assets must be in PREPARE_FOR_SUBMISSION and have no placements.
Assigned assets follow their parent review; rejected/reviewing/approved assets
are not silently re-submitted by this initial standalone-review lane.

## Confirm and send only this batch

The native store-content engine is shared with product-page workflows; this
prepared plan contains only `submit_asset_library_assets`. Use `pellar
product-pages plan show`, then `pellar product-pages run start` and
`pellar product-pages plan authorization-template`. Discover flags with
`pellar commands`. Follow [consent.md](consent.md) for the exact bounded grant.
The grant must name this plan/run and batch. Upload/placement/version-release
authority is not standalone asset-review authority, or vice versa.

After confirmation, `pellar product-pages run resume` checks ownership,
unchanged asset metadata/state, the live review version and lack of an open
submission on that platform. It creates a fresh review submission, adds only
the exact image/video items, rechecks the live version and every asset's complete
zero-placement proof, then verifies the complete item set and submits. It never
joins an unknown draft. To adopt an empty never-submitted draft (the
`draftRecovery` ID an earlier run reported), copy the prepared plan's draft,
add that ID as the operation's `submissionID` and seal it with `pellar
product-pages plan create` under fresh consent; adoption rules are in
`guide --topic product-pages`, and the draft is re-proven empty before the
first write. If another item or placement appears, the draft is not submitted.

On an uncertain response, use `pellar product-pages run reconcile` on the same
plan/journal; it only observes recorded IDs and never repeats a POST. Missing
submission/item IDs can leave a partial draft unresolved. Do not guess IDs,
create another submission, cancel over an open intent or auto-replay a partial
batch. Inspect the known resources and report the exact recovery boundary. A
failure before the first write, or a definitive refusal of it, closes the
attempt: show the action again and obtain a new grant. If the submission was
created but no item was, `draftRecovery` names the empty draft and its
`originRunID` when managed storage confirms an eligible origin for adoption.
A partially filled asset draft requires manual review.

## Follow review separately from delivery

Use `pellar asset-library review-status --plan /private/review-plan.json
--journal /private/review-journal.jsonl --json --non-interactive` to read the
recorded submission and each planned asset. A completed run proves submission
delivery, not approval. `allAssetsApproved` requires a COMPLETE submission and
every selected asset in APPROVED. Report rejected or pending states faithfully.
Approval still does not prove a placement exists or is visible to customers.

Approved assets can be reused in the existing editable-parent material lane.
The current public placement guide requires editable parents, while ASC help
describes a separate live-version Publish action. No verified public route for
that live replacement is integrated: do not relax parent-state checks, send an
unrequested browser write or claim that approval publishes the creative.

- [Standalone review conditions](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-assets-from-asset-library/)
- [Asset review states](https://developer.apple.com/help/app-store-connect/reference/app-information/app-store-asset-statuses/)
- [Public placement restrictions](https://developer.apple.com/documentation/appstoreconnectapi/placing-assets-on-your-app-store-surfaces)
- [ASC live creative update](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-your-app-store-assets/)
