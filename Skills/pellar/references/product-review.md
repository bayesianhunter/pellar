# Product-version App Review

Use `guide --topic product-review` and the current `product-review` commands.
This workflow submits exact subsequent IAP/subscription versions and required
subscription-group versions through review submissions/items. It does not
submit a binary, accept agreements, change prices/availability or prove sale.
The old three product-submission endpoints stay closed.

## Discover facts before asking

Run `pellar product-review inspect` for the exact app with its selected identity.
Resolve the registered app/project when available, app/bundle/platform, complete
owned parents/groups and version candidates. Show recognizable product names,
types and states; the owner chooses business targets and platform. Never
select the latest implicitly or silently include all products or groups.

Independent submission requires readable approved-app and same-product-type
approval evidence, exact ownership/group relationships, editable selected
versions, complete localizations, ready parent review screenshots and required
price/availability facts. A new subscription's required group version belongs
in the explicit target set; group-only localization review is for an existing
group, not approval of all its subscriptions. Optional promotional images are
not parent review screenshots and do not become a new universal prerequisite.

Missing, contradictory or incomplete collection evidence is a blocker, not
absence. The first product of a type requires joint binary submission, whose
API workflow is unconfirmed here. Report that specific gap; do not take an
owner assertion as approval evidence, use an old endpoint or add a product to
a binary grant. Continue independent supported preparation. A website route,
if the owner chooses it for that unsupported step, remains a distinct handoff,
not a claim that this CLI executed or verified joint submission.

## Prepare missing metadata and review material

For a missing editable version or localization, use
`pellar product-review metadata-prepare` and inspect its exact API plan. The
owner supplies intended wording/locales and chooses whether to create a draft;
the agent constructs technical inputs and follows API start/template/grant/
apply/readback. Inspect existing drafts first. Rejected content does not make
a version editable, and this preparation does not authorize review submission.
Read back the resulting version/localization and repeat inspection.

For a missing parent review screenshot use
`pellar product-review screenshot-prepare` with the selected owned parent and
business material file. Pellar seals file name/size/hashes and ownership. Show
those facts and obtain one independent upload confirmation covering this exact
file/parent/hash and reserve/transfer/commit. Technical byte ranges are not new
owner decisions. The calling host saves the matching product-pages grant only
after the direct confirmation. Existing review screenshots are not silently
replaced or deleted; this upload plan does not authorize that effect.

Execute through the returned original product-review run. The reservation ID
and transfer progress remain durable; never expose signed upload URLs/headers
or send ASC bearer credentials to binary transfer hosts. Observe the exact
recorded screenshot and parent relationship until processing is proven complete.
An ACK, transfer or commit alone does not prove readiness. If reserve response
is lost without an ID, or a partial transfer cannot be proved safely resumable,
report unknown/blocked and preserve the original run. Do not reserve again,
blindly re-PUT ranges, repeat commit or invent a curl/manual-upload handoff.
After material completion prepare a fresh review snapshot; do not swap the
image inside an already sealed submission plan.

## Preview, authorize and submit

`pellar product-review prepare` rereads readiness and seals the exact ordered
product/group-version targets, content/material/pricing facts, approval proofs,
platform, selected credential identity and applicable project policy. It saves
a plan in the managed **product-pages** lane. Its output and the guide provide
the current start, template and resume argv; use `pellar product-review run`
with its actual `--stage` interface, not invented run subcommands.

Start the exact plan, then follow the returned product-pages authorization
template command. A template is not consent. Preview the full target set and
content, selected identity, app/platform, create-submission/add-item/submit
effects and explicit exclusions. One direct submission confirmation covers
that complete action scope and its separately journaled effects. It does not
authorize metadata edits, screenshot uploads, a binary, another key, prices,
sale or release. The host records that confirmation in the exact bounded grant
and passes it explicitly on resume; no caller/harness or role gate is relaxed.

Drive the original run through its returned continuations. Fresh facts and
signer must still match the sealed scope before writes. Changed contents,
identities or product selections require a new plan and applicable direct
consent. Never switch to a more powerful profile after a denial or blend a
foreign/open submission into the plan. Missing readiness is repaired through
its own supported plan, then preparation is repeated.

## Readback, failure and recovery

Use `pellar product-review status` to read the original known submission,
complete items and every selected version, or screenshot processing. Report
local run status, submission state, item states, version states and readable
rejection reasons separately. Submitted/WAITING_FOR_REVIEW/IN_REVIEW or a
COMPLETE submission is not version APPROVED; item ACCEPTED is not version
approval. Even APPROVED does not establish current sale: report sale unverified
until the independent availability/pricing/agreement evidence supports it.

For interruption use original-run reconcile before resume. Known exact IDs
can be read back; matching observations may close their original intent.
Unknown POST without a recorded returned ID stays unknown: never attribute a
same-named/recent object to the write, resend it or edit journal history. An
open intent cannot be assigned a replacement grant. Expired authority for
undispatched effects follows the existing lane's fresh-confirmation rules.

A same-platform submission that is not COMPLETE blocks preparation; the error's
`blockingSubmission` and `nextAction` name it. Adopt it only through
`--recover-run-id` when an earlier product-review run recorded it; otherwise the
owner finishes or empties it in App Store Connect first.

Known-draft recovery is explicit `prepare --recover-run-id` from the original
managed run. It requires its known submission ID, unchanged app/platform/
identity/content, editable draft and a complete item set exactly equal to the
original intended targets. A supported recovery creates a new sealed plan and
new grant for the exact remaining submission effect, preserving old history.
Missing/foreign items, incomplete evidence, submitted drafts or content drift
are specific blockers; do not add/delete items or recreate an unknown POST to
make recovery fit. Status/reconcile remains the safe continuation.

Supported discovery, metadata preparation, screenshot upload and subsequent
version review are agent work, not website tasks. For an unsupported
prerequisite, follow [the handoff rules](runbook.md#7-apple-errors-and-owner-handoffs).
