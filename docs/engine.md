# Release execution engine contract

This is the single normative source for release-engine state semantics. Every
adapter obeys it. Where it conflicts with [contract.md](contract.md), code or
an adapter note, **this document wins** and the other side is the defect. It
authorizes no live write.

The most damaging misreading it prevents: reporting "authorization missing" as
`.notSatisfied/.definitive`, which the engine reads as *write now*; the write's
preflight fails, the step reaches `step_failed` and the run cannot be
recovered.

Each rule has a stable ID (O-1, A-3, …) that tests and source comments cite.
IDs are append-only: never renumbered or reused. Citations name symbols, not
files or line numbers: `ReleaseExecutionAdapter`, `ReleaseExecutionEngine`,
`ReleaseStepObservation`, `ReleaseStepApplication`,
`ReleaseObservationConfidence`, `ReleaseReplaySafety`,
`ReleaseMachineProjection`, `ReleaseJournalStore`, `ReleaseJournalEvent.Kind`,
`ReleaseApplyAuthorizing` and `PermissiveReleaseApplyAuthorizer` are in
`PellarCore`; `ReleaseAuthorizationBundle` is in `PellarExecution`.

## 1. `observe` return-value semantics

`ReleaseExecutionAdapter.observe` answers one question: **is this step's
postcondition true now?** It never reports what the caller should do.

| Adapter returns | Use when | Engine consequence | Recoverable |
| --- | --- | --- | --- |
| `.satisfied` + `.definitive` | The postcondition holds and the evidence **reproduces identically on every later round** | `step_succeeded` | — |
| `.notSatisfied` + `.definitive` | The remote side is certainly not satisfied **and every local prerequisite is in place to write now** | `step_observed`, `nextAction = .apply`; `resume` applies immediately | — |
| `.notSatisfied` + `.eventuallyConsistent` | The remote side may be converging; absence is not yet provable | `step_waiting` | yes |
| `.notSatisfied` + `.unknown` | Absence cannot be proven | `step_unknown` → `require_user_action` | yes |
| `.waiting` + `.eventuallyConsistent` | Still pending; `retryAfterSeconds` required | `step_waiting` | yes |
| `.failed` | The remote side reports terminal failure of the postcondition | `step_failed` (**permanent**) | **no** |
| `.unknown` + `.unknown` | Undecidable, **or a local prerequisite is missing**; `recoverySuggestion` required | `step_unknown` → `require_user_action` | **yes** |
| `throw` | Transport/decode fault | `step_unknown` | yes |

`ReleaseExecutionEngine.validate(observation:for:)` enforces the shapes:
`.satisfied` must be `.definitive` with every `step.requiredEvidence` key;
`.waiting` must be `.eventuallyConsistent` with non-negative
`retryAfterSeconds`; `.unknown` must use `.unknown` confidence and a non-empty
`recoverySuggestion`. Adapters may not write the reserved keys
`_ops_observation_state` / `_ops_observation_confidence`.

### O-1 — `.notSatisfied/.definitive` means "write it", not "here is what is missing"

The engine reads `.notSatisfied` + `.definitive` only as *apply now*. Any
**locally repairable deficiency** (missing or expired authorization, missing
credentials, a wrong path, a nonexistent artifact) **must return `.unknown`
with a `recoverySuggestion`**.

Violating it leads to `apply` → preflight rejects → `.failed` → `step_failed`:
**the run is permanently dead**. Supplying the authorization afterwards cannot
revive it, nor can a new runID (`reconcile()` returns early once any
`step_failed` exists, journal validation refuses further events naming that
step, and a journal is bound to one runID). Rule of thumb: *if a human could
fix it in under a minute without touching the remote system, it is `.unknown`.*

### O-2 — Re-observing a sealed step must be byte-stable

Every `reconcile` re-observes **all** steps, including sealed ones. A sealed
step must still observe `.satisfied` **with byte-identical evidence**;
otherwise the engine records `step_unknown` and halts.

- **O-2.1 — Sealed evidence contains only terminally stable facts**: IDs,
  hashes, terminal enum values; never version state, candidate sets,
  timestamps or counters.
- **O-2.2 — The sealed short circuit runs before any authorization check.**
  Re-verifying a sealed step is a read and needs no write grant; checking the
  grant first halts the run once the grant expires, even with nothing to write.
- **O-2.3 — The short circuit does not skip remote existence re-checking.** It
  skips the authorization work, not the read.

### R-1 — A sealed step is replaced only by a readiness re-seal

A `step_succeeded` is never rewritten, and a changed one for the same step is
rejected, with one exception: when the storefront legitimately changes after
`check-app-store-readiness` was sealed, `run reconcile --reseal-readiness` may
append a new `step_succeeded` for that step when:

- it names the evidence it replaces in `superseded_readiness_evidence_sha256`;
- the version/build identity keys are unchanged;
- no step after readiness has an `apply_started`.

Consumers read the last `step_succeeded`, so O-2 compares against the re-seal
from then on. A submission grant binds the digest of the seal it confirmed
(`readinessSealSHA256`), because the snapshot hash ignores display order; after
a re-seal, a grant naming another seal, or none, fails in both the bundle and
the adapter. Journal decode enforces the same rule.

## 2. `apply` return-value semantics

| Adapter returns | Use when | Engine consequence | Recoverable |
| --- | --- | --- | --- |
| `.accepted` | The write succeeded and evidence is complete | `apply_accepted`, then re-observe before sealing | — |
| `.failed` | **The remote side definitively refused** and a retry is certain to be refused identically | `step_failed` (**permanent**) | **no** |
| `.unknown` | The outcome is ambiguous (timeout, transport error), **or a local authorization artifact is at fault**; `recoverySuggestion` required | `step_unknown` | yes |
| `.deferred` | The endpoint definitively refused **with no side effect** (HTTP 429 only); `retryAfterSeconds` required | `step_waiting` | yes, see A-3 |
| `.abortedBeforeWrite` | **No write request of this attempt was issued** (a local prerequisite or pre-write read failed), or Apple refused the first write as A-4.4 allows; `recoverySuggestion` required | `step_waiting` (same attemptID, closes the attempt) + `step_unknown` | yes, see A-4 |
| `.failedLocally` | **A local command of an eligible reversible step definitively failed**, left no partial artifact (`partial_artifact: false`), and the step has no App Store Connect write; `recoverySuggestion` required | `step_waiting` (same attemptID, closes the attempt) + `step_unknown` carrying `_ops_local_failure`; at the attempt limit, `step_failed` | yes, within the limit, see A-5 |

`ReleaseExecutionEngine.validate(application:)` enforces the shapes.

### A-1 — The bar for `.failed`

`.failed` requires **both**: the problem is on the **remote** side, and **a
retry is certain to produce the same result**. Anything locally repairable is
`.unknown`, including an ASC 401 or 403 (an administrator repairs the key or
role and the same request then succeeds). A write whose request was accepted is
never `.failed` because a later read-back fails or disagrees, even with a 404:
ASC reads lag writes, so the outcome is `.unknown` and keeps the returned
identity (A-2). A definite local command failure of an eligible step is
`.failedLocally` (A-5).

`step_failed` is a hard ending: `reconcile()` returns immediately, journal
validation rejects further events naming that step, the run never reaches
`run_completed`, and the runID cannot be swapped. Misusing `.failed` voids the
writes that already succeeded in the run.

**Scope of the freeze.** `step_failed` freezes the failed step and the run's
ability to complete; it does not make the journal read-only. Events naming an
already-satisfied prefix step are still accepted, and projection still reports
the terminal failure. Rely on nothing beyond this.

### A-2 — Preserve identity without inventing remote evidence

An ambiguous write stays `unknown`. The adapter preserves the remote identity
and authorization binding it actually knows; the engine adds the durable
`attempt_id`, `attempt_started_at`, available authorization binding and adapter
evidence to `step_unknown` and `latestEvidence`. These identify the local
attempt; they prove no remote object and guarantee no correlation, and a
missing remote ID stays missing. Read-only reconciliation may prove the
postcondition; otherwise the exact attempt needs positive adapter recovery
proof or reviewed recovery and is never blindly resent. An adapter throw or
invalid result after durable intent is also ambiguous.

### A-3 — Proven recovery and bounded deferral

An unresolved attempt never becomes safe because an observation is
`.notSatisfied/.definitive` or because a step is marked (ir)reversible. An
adapter may return `ReleaseAttemptRecoveryProof` with the exact
`context.attemptID` and non-empty evidence when a fresh observation proves that
redispatching is safe in business terms: for an idempotent set operation,
equivalent effects for the same target and value even if an earlier request is
in flight; for a one-time effect, no duplicate. Without proof an adapter stays
observe-only.

The initial observation is kept in `context.attemptEvidence` under
`_ops_initial_observation`; the authorization binding, attempt ID and
credential identity stay unchanged. The proof-bearing observation and the
following recovery intent both compare the journal head atomically, so a stale
or consumed proof cannot authorize another dispatch, and each later observation
needs a fresh proof. Missing mandatory identity bindings make the journal
invalid.

Each `resume` holds a nonblocking, run-scoped OS file lock through observation
and dispatch; process exit releases it, and journal-head checks still protect
each append.

A `.deferred` proves only that the current dispatch had no effect. Within one
`resume` the engine waits for `Retry-After` within the caller's budget,
re-observes, and dispatches the same step at most three times in total; each
deferred attempt is closed and the next dispatch gets a new attempt ID with the
original authorization and identity bindings. When the delay or the cap
exhausts the budget it returns `waiting`, and a later `resume` honors the
remaining delay. A deferred dispatch that was recovering an older ambiguous
attempt leaves that attempt unresolved: the 429 says nothing about the earlier
call. `.abortedBeforeWrite` closes only a whole attempt proven unsent. A 429
after an accepted write in a compound App Store authoring or TestFlight
metadata attempt leaves it `unknown` with retry evidence; reconcile the exact
attempt after the recorded delay before any further write.

Lane-specific recovery proof:

- **Existing App Store settings.** Proof binds the original target IDs and the
  observed values of fields that still differ from the plan; a field may already
  equal the planned value, but a third value or changed target blocks. Listing
  observation and writes address the same unique editable app info, never a
  matching live row. A locale it lacks is created only on a first dispatch,
  only when the plan names it, and only if the target IDs and missing locales
  still equal the observation the attempt recorded; a missing locale gives no proof, and an unnamed
  one is unknown for the owner to add. Once a create lands the target set no
  longer equals the first observation, so a later ambiguous write in that
  attempt gets no proof either. An open attempt checks every localization ID
  returned by a create, even when a later operation failed. An equal row with
  a different ID cannot settle the attempt. Publication can replace rows, so
  the successful step seals the app info and copy without pinning row IDs.
  Readiness and submission check the active app info against the listing seal
  and compare its current rows with the planned fields. Localization recovery
  patches only differing fields on the original rows; missing or replaced rows
  cannot turn an ambiguous PATCH into a POST. A version can be bound only when
  its build relationship explicitly contains `data: null`; an omitted
  relationship or `data` is unknown. An ambiguous review-detail password write
  is never replayed or sealed, because ASC does not expose the password. These
  checks repeat at the adapter write boundary.
- **TestFlight manual external groups.** Proof needs exact Build Upload and build
  identity, a complete unique group list with matching app/audience/mode, and
  complete unique build relationships for every planned group. The baseline
  binds all planned groups and their prior visibility: a previously visible
  relation that disappears blocks recovery, newly visible relations are left
  alone, and only still-missing manual relationships are added. A 429 after any
  accepted group write is ambiguous, and missing-group recovery waits for its
  recorded Retry-After.
- **Initial Beta App Review POST.** Requires an empty complete submission list,
  an explicit null exact-build submission relationship and the build's
  `READY_FOR_BETA_SUBMISSION` state; an existing submission must be unique and
  bound to that build. After an ambiguous POST the adapter waits up to 120
  seconds from the attempt start for convergence. The submission list, review
  relationship and build state may all be stale together. Without positive
  readback, the original attempt stays unknown with read-only verification
  commands. Recovery never dispatches a second POST. A read failure before
  sending, or a definitive refusal of that POST, closes the attempt when no
  earlier write is unresolved. The reads are not an atomic lock against
  another client.

A bound `APICredentialIdentity` (public identity only) is checked before
observing an unresolved or deferred step, including before accepting a
success; a changed identity returns `unknown` without reading the target.

### A-4 — A write that provably never left closes its attempt

An adapter returns `.abortedBeforeWrite` only when it proves **by
construction** that no write request of this attempt was issued (or, under
A-4.4, that Apple refused the first one): a flag set *immediately before* the
first write call (not after it returns) is still clear. Typical causes: a
missing or malformed Keychain item, a missing or mismatched local grant, a
failed read-only preflight.

In one journal update the engine publishes `step_waiting` with the same
attemptID and `retryAfterSeconds: 0` (the journal's existing "closed without
side effect" record, honored by the engine, journal validation, authorization
`flowStarted` and `run recover-beta-copy`), then `step_unknown` without an
attemptID carrying the adapter's evidence, message and recovery, so the run
stops at `unknown`/`require_user_action` rather than re-applying in a loop.
After the repair, a normal `resume` with a current exact grant observes and
applies with a **fresh** attemptID.

- **A-4.1** Anything that may have been sent, including a write whose error
  looks local (a token that failed to sign mid-request), is `.unknown`; the only
  exception is an A-4.4 refusal of the first write. Archive and export use A-4
  when the runner reports `not_started` after failing to prepare the
  command-log directory before launching Xcode; export then resumes with the
  sealed archive. A generic `spawn_failed` also covers log-capture errors after
  launch, so it leaves the attempt unresolved.
- **A-4.2** No event kind or journal schema is added. A `step_unknown` after
  `apply_started` without this closing `step_waiting` is never reinterpreted;
  that attempt keeps its exact-attempt recovery path.
- **A-4.3** The proof covers the **whole durable attempt**. The engine closes
  it only when no earlier dispatch in the attempt remains ambiguous (definitely
  deferred dispatches are fine). For a reused unresolved attempt,
  `.abortedBeforeWrite` is recorded like `.unknown`, so the journal never claims
  that an attempt with possible writes sent nothing.
- **A-4.4** A classified ASC 4xx (not 408 or 429) proves the write it answers
  took no effect. No response, a 5xx or an undecodable 2xx stays `.unknown`.
  At any write position:
  - 401, 403 and 409 are repairable (fix the key or role; repair the related
    object or conflicting state Apple's error code names; or adopt an existing
    object by exact ID). On the invocation's **first** write the adapter returns
    `.abortedBeforeWrite`; on a later write, `.unknown` with the repair in
    `recoverySuggestion`. A 409 stays repairable whatever its code, because a
    duplicate of an object an earlier attempt created may arrive as
    `ENTITY_ERROR.ATTRIBUTE…`; the code chooses the repair (`RELATIONSHIP…`: the
    related object or the key's access to it; `ATTRIBUTE…`: reconcile, then a
    new plan with corrected values; otherwise the conflicting state).
  - 400, 404 and 422 are `.failed` (A-1), except a Build Upload file reservation.
  - Every other 4xx is `.unknown`, except the Build Upload create, which is
    always the first write and closes the attempt like a 401.
  - A refused Build Upload file reservation, whatever its status and whether
    the attempt created or adopted the parent, is `.unknown` with
    `reserve_definitively_rejected`; resume retries the reservation only on that
    exact, still empty parent. A repeated refusal after repair has no terminal
    state; its recovery names a new plan.

  A closed attempt uses the A-4 record, so its fixed "before any remote write"
  message also covers this refusal.

### A-5 — A definite local failure closes its attempt within a per-run limit

`ReleaseLocalRetryPolicy` names the eligible step kinds (archive) and the limit
(three attempts per step per run). An adapter returns `.failedLocally` only when
the local command exited nonzero on its own, the planned archive directory entry
is proven absent (a dangling link or inspection error proves nothing), and the
adapter makes no direct App Store Connect write. The engine accepts it only for
a fresh attempt of a reversible eligible step whose evidence states
`partial_artifact: false`; otherwise it records `step_unknown` and the attempt
stays unresolved.

In one journal update the engine closes the attempt with the A-4 record and
records `step_unknown` with the adapter's evidence plus the engine-owned
`_ops_local_failure` object (`attempt_id`, `failure_number`, `attempt_limit`,
`attempts_remaining`), which adapters may not supply. Reconcile can seal an
already verified archive without another dispatch. Otherwise the run stays at
`unknown`/`require_user_action`; a retry requires `--reviewed-archive-attempt`
with that attempt ID and a current exact grant for the same run and plan, uses a
fresh attempt ID and re-checks the source. A timeout, signal, cancellation or
partial archive keeps the attempt unresolved. The failure that reaches the
limit is recorded as `step_failed`, and A-1 applies; an existing `step_failed`
is never reinterpreted.

- **A-5.1** Review the recorded failure and build-phase effects before naming
  the attempt: Xcode signing updates and project scripts can reach external
  services before the archive exists. Get the owner's approval if an effect
  could be duplicated. If a successful archive was fingerprinted but its
  provenance could not be written, resume rechecks those bytes without running
  Xcode, reuses matching provenance, publishes it atomically when the sidecar
  is missing, and leaves conflicting provenance for review.
- **A-5.2** Export preparation failures before dispatch use A-4. A dispatched
  export that Xcode definitively rejected at input loading can also close its
  attempt: resume reconciles the sealed inputs, closes the attempt atomically
  against the journal head with the exact proof (contract 8.5), and reconciles
  again before a fresh export under a current exact grant. Other unproven
  exports keep their attempt for reconciliation.

## 3. Ownership of declared preconditions — P-1 (resolved: advisory)

`ReleaseStep.advisoryPreconditions` and `advisoryPostcondition` are populated
in `ReleasePlanFactory.canonicalSteps` and hashed into `planHash`, but no
execution logic reads them (only plan schema validation). They are the
human-readable record of what each step assumes and achieves, and the
`advisory` prefix says in every plan and `plan show` output that they are not
gates. Enforcement lives in `requiredEvidence` (journal seal), the
authorization artifact and each adapter's preflight. `irreversible` is consumed
(sections 1 and 2).

**Never add a safety condition to `advisoryPreconditions` and assume it runs.**

## 4. Authorization-hierarchy consistency

| Layer | Criterion | Requirement |
| --- | --- | --- |
| `ReleaseAuthorizationBundle` (CLI gateway) | `apply_started` event + binding digest + schema + exact step set + `occurredAt ∈ [authorized, expires)` + no subsequent `step_waiting` | **baseline** |
| Adapter-level `flowStarted` | the accepted create response records the SHA-256 of the full adapter grant; its exact-ID observation carries that digest into the create seal. Expired grants need a matching digest | **must match the baseline** |

- **G-1 — The adapter gate must be as strong as the bundle gate.** The engine
  is internal: the package exports only the `pellar` executable, and the CLI
  always composes `ReleaseAuthorizationBundle`. But
  `ReleaseExecutionEngine.init`'s `applyAuthorizer` defaults to
  `PermissiveReleaseApplyAuthorizer`, so any composition that omits the bundle
  leaves the adapter as the **only** gate. Adapters therefore check every grant
  themselves, as defense in depth; one that accepted an expired grant would
  perform an irreversible write with it. Reads before a write can outlast the
  grant, so each adapter checks the window again after its last read,
  immediately before the write: adding or resolving a review item, submitting
  the draft, cancelling a blocking submission, and requesting the release. An
  adopted review submission was not written under the grant, so it does not
  start the flow in either layer. Both layers read grant timestamps through
  `GrantWindow`, so they agree on every instant, fractional seconds included.
- **G-2 — Every irreversible ASC write needs a TTL ceiling.** The artifact
  validator gives every ASC mutation grant a seven-day maximum original window
  (every action except local `archive` and `export`) and keeps shorter
  action-specific limits. This covers `submit_app_store_review_flow`,
  `request_app_store_release`, `upload`, `assign_beta_groups` and
  `submit_beta_review`.

Authorization field rules have one table, in
`Sources/PellarExecution/ReleaseAuthorizationRules.swift`; the agent-facing
template is `ReleaseAuthorizationTemplate`.

## 5. Error classification across command surfaces

| Situation | Code | Exit |
| --- | --- | --- |
| Input file missing / unreadable / permission denied | `configuration_error` | 78 |
| Credentials missing / invalid | `configuration_error` | 78 |
| Content-level integrity failure (parse, hash mismatch, journal-event or authorization schema mismatch, overwrite conflict) | `integrity_error` | 81 |
| Remote state ambiguous / undecidable | `remote_state_error` | 80 |

- **E-1** — a local input mistake is `configuration_error` / 78.
- **E-2** — a content-level integrity failure is `integrity_error` / 81.

A well-formed plan or draft from an unsupported schema is an E-1 input mistake,
not E-2 ([contract.md](contract.md) §3.5).

An agent must be able to tell "I passed the wrong path" (fixable by itself)
from "the ledger was tampered with" (stop). Codes and numbers are append-only
(`OpsError`).

## 6. Executability requirement — X-1

Every rule above is locked by an **engine-driven** test: the real
`ReleaseExecutionEngine` against a real journal in a real temporary directory,
with fake adapters and an injected clock. Adapter-only unit tests do not count.
These suites make no real ASC calls, use no real credentials, perform no real
writes and never run `xcodebuild archive`.

- `Tests/PellarCoreTests/EngineContractConformanceTests.swift` — O-1, O-2,
  A-1, A-2, A-3, A-4, A-5, P-1, G-1.
- `Tests/PellarExecutionTests/AuthorizationHierarchyTests.swift` — G-1 (a flow
  deferred before its first write or begun from an adopted submission needs a
  current grant; one whose create was written in time finishes after expiry
  under either layer; cancel and release grants that expire during preflight
  reads send nothing; both layers read fractional seconds alike), G-2.
- `Tests/PellarExecutionTests/TestFlightDeliveryAdapterTests.swift` and
  `PromotionRunTests.swift` — A-4, through the real Beta Review adapter (a
  malformed Keychain login closes the attempt; a PATCH timeout after sending
  does not).
- `Tests/PellarExecutionTests/AppStoreReleaseAdapterTests.swift` — A-4.3, on the
  `safeToRepeat` localization sync (a reused attempt whose pre-write read fails
  stays unresolved).
- `Tests/PellarExecutionTests/AppStoreBuildUploadAdapterTests.swift` and
  `AppStoreWriteRejectionTests.swift` — A-1 and A-4.4: a 403 on the Build Upload
  or review-submission create closes the attempt and the repaired run proceeds;
  a conflicting 409 resumes only by explicit adoption, and every 409's repair
  follows Apple's error code.
- `Tests/PellarExecutionTests/LocalStepRetryTests.swift` — A-5, through the Xcode
  adapter and run-bound authorization bundle.
- `Tests/PellarExecutionTests/AppStoreSubmissionRegressionTests.swift` — R-1.
- `Tests/PellarCLITests/EngineContractErrorClassTests.swift` — E-1, E-2 (command
  surface; the engine is not involved).

### Open conflicts and ambiguities in the contract itself

1. **O-2.1 contradicts the canonical step taxonomy.** O-2.1 forbids timestamps
   in sealed evidence, but `ReleasePlanFactory.canonicalSteps` makes
   `observed_at` a *required* evidence key for `wait-for-build-processing`, and
   journal validation requires every `requiredEvidence` key in
   `step_succeeded`. A real observation time halts the run on the second
   reconcile; a constant satisfies both rules while making the field
   meaningless. `group_visibility` on `distribute-testflight` is arguably the
   same. **The taxonomy or O-2.1 must change; this is a decision.** Locked by
   `transientSealedEvidenceHaltsRun`, which passes *because the engine halts*.

### App Store review and manual release

Review creation reconciles against the authorized app, platform and baseline
submission IDs. A lost create with no uniquely correlated draft or item stays
unresolved; an empty list cannot authorize another POST. Item reads exhaust
pagination and keep version linkage: an explicit null version relationship
proves an item does not hold this version, while missing or links-only
relationships and malformed version identities need readback. Submission
requires the exact authorized submission and its single sealed version item; a
historical submitted date on a draft is insufficient. The owner may add the
version to the run's own draft and submit it in App Store Connect. Once that
sealed submission holds exactly one READY_FOR_REVIEW item for this version,
the item step can record it while both submission and version are
WAITING_FOR_REVIEW or IN_REVIEW. At first observation the submitted date must
be at least as recent as both plan creation and submission authorization.
It cannot be later than the observation. Compare to the second. The version must
keep the planned release type. A manual plan can also first observe the review
after approval. The submission must be COMPLETE, its only item APPROVED or
ACCEPTED, and the exact version MANUAL and PENDING_DEVELOPER_RELEASE. The
engine checks these conditions together.
The item step inherits the create step's binding. With or without a grant,
recovering a submission checks the same conditions against the sealed item
and inherits its binding. Any item ID already returned by the open attempt
must match. A change in review state before an item or submit write closes
the first attempt as `abortedBeforeWrite`. Reconcile the run before retrying.
An ambiguous earlier dispatch stays open.

Review monitoring keeps the same submission, single item, platform, version,
build and release type. A rejection that can be resolved with the same item
leaves the monitor open for reconciliation. A removed item or invalid binary
is terminal. Before approval the monitor may follow a later, non-future
submitted date only when both resources are pending with a ready item or a
completed submission has an approved or accepted item and an approved version.
The later date belongs to an external resubmission. It cannot go backwards,
and the date sealed at approval must match on all subsequent reads. A manual
release grant must cover the latest submission. Reconciliation never
dispatches the manual release. The item and submit steps record their origins
(`review_submission_item_origin`, `review_submission_origin`): `outside_pellar`,
or `unattributed` while that step's own attempt is still open. Anything else
stays unknown; version state alone never adopts another submission. For a pending state
transition, wait at least 60 seconds from the latest dispatch and compare the
current target and states with the journaled observation before redispatch.
Multiple plausible targets or conflicting reads return an actionable unknown.
Manual release has no release-request GET: the exact response ID or an advanced
state of the bound version proves completion, and an unchanged pending version
cannot authorize a second POST. An already released manual version observed
without an open request records an external release without a grant. It must
still pass the approved review and final distribution checks.

### Compound writes and export recovery

A normal resume can repair a pending local export receipt from the original
successful Xcode command, sealed logs, archive and IPA hash, without exporting
again.

For screenshots, an interrupted dispatch records the last target it could have
touched. Advancing to another target persists explicit nulls for cleared
checkpoint fields, so merging journal evidence cannot restore a previous
target's created-set identity. Resume verifies locale, device class, order,
names, checksums and completed assets. A definitive no-effect rejection can
authorize the remaining operations on the last target after its checkpoint is
validated; later targets must still match their original snapshot, and a hard
crash without that dispatch's checkpoint cannot authorize replacement.

For IPA transfers, resume may finish the exact pending file on the original
app-scoped upload after revalidating the sealed IPA and file identity. Build
Upload create and file-reservation refusals follow A-4.4. Unidentified
reservations and inconsistent responses need precise readback before any
further write.
