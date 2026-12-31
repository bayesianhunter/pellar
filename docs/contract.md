# Pellar Agent Contract

This is Pellar's machine contract (`contractVersion` **0.71.1**). Code and tests
conform to it; a machine-behavior change lands here first (see
[Versioning](#22-versioning-capabilities-and-verification)). Engine semantics
(`observe`/`apply` results, precondition ownership, authorization hierarchy,
error classification) are normative in [`engine.md`](engine.md); **where the
two conflict, `engine.md` wins** and the text here is the defect.

## Contents

1. [Scope and conventions](#1-scope-and-conventions)
2. [Command index](#2-command-index)
3. [Output contract](#3-output-contract)
4. [Configuration, credentials and identities](#4-configuration-credentials-and-identities)
5. [Projects, registry and high-level release](#5-projects-registry-and-high-level-release)
6. [Release plans](#6-release-plans)
7. [Release journals and execution](#7-release-journals-and-execution)
8. [Build, export and upload](#8-build-export-and-upload)
9. [Release authorization](#9-release-authorization)
10. [TestFlight](#10-testflight)
11. [App Store submission and release](#11-app-store-submission-and-release)
12. [Store metadata and screenshots](#12-store-metadata-and-screenshots)
13. [Asset Library](#13-asset-library)
14. [Custom product pages and experiments](#14-custom-product-pages-and-experiments)
15. [Beta groups and beta descriptions](#15-beta-groups-and-beta-descriptions)
16. [Official API catalog, reads and mutations](#16-official-api-catalog-reads-and-mutations)
17. [Phased releases](#17-phased-releases)
18. [Reports and read-only App Store Connect data](#18-reports-and-read-only-app-store-connect-data)
19. [Milestones (agentTasks) and release tags](#19-milestones-agenttasks-and-release-tags)
20. [Observed App Store Connect semantics](#20-observed-app-store-connect-semantics)
21. [Known limitations](#21-known-limitations)
22. [Versioning, capabilities and verification](#22-versioning-capabilities-and-verification)

## 1. Scope and conventions

- One command, `pellar` (modules `PellarCore`, `PellarASC`, `PellarExecution`,
  `PellarCLI`); no other entry point, alias, configuration fallback or
  migration bridge.
- Agents MUST use `--json` and SHOULD use `--non-interactive`; human-mode output
  has no stability guarantee.
- Related (non-contract): [`engine.md`](engine.md),
  [`dependencies.md`](dependencies.md), [`tag-policy.md`](tag-policy.md) and the
  skill [`Skills/pellar/SKILL.md`](../Skills/pellar/SKILL.md) and its
  references.

Invariants (later sections do not restate them):

1. Sealed artifacts (plans, grants, journals, state, evidence, manifests) use
   `pellar/…` schema strings. Any other schema is rejected, including in
   promotion predecessors; nothing sealed is rewritten, migrated or replayed.
2. Nothing authorizes a write implicitly: no `--yes`, prompt, TTY state,
   credential, environment value or mere presence of a plan. Every remote write
   needs an exact grant bound to text the user directly confirmed (see each
   lane's authorization rules).
3. An unknown write is observed and reconciled, never replayed or re-POSTed
   without the recovery proof of engine.md A-3; a lost create is never adopted
   by name, list position or creation time (engine.md A-2).
4. Selecting a plan, run, artifact, build, report or remote resource never
   defaults to the latest or to whichever candidate is still readable; remote
   identities are never guessed from names, lists or timestamps.
5. A 2xx, a completed local effect, a submitted review or a lifecycle state does
   not prove a downstream outcome (approval, release, customer visibility,
   uplift); each is observed and reported separately.
6. Private files Pellar creates (plans, journals, grants, evidence, prepared
   inputs, downloads) are `0600`, in `0700` directories. An explicit output
   file is created exclusively and never overwrites an existing file, unless a
   section says otherwise.
7. Preparation, plans, templates, returned commands, stored files and
   successful reads grant no Apple write authority.
8. CLI envelopes, plans, journals and configuration exclude secret values.
   An explicitly requested raw Apple response is saved verbatim at the selected
   private path. Its contents can include temporary upload credentials.

## 2. Command index

`pellar commands --json` is authoritative for flags, defaults and values. ASC
requests time out after 30 seconds (`transport_error`).

- `version` / `--version`: version and capabilities (22).
- `help [subcommand]`: help for the target, root help with none or an unknown
  name; exit 0 (3.1).
- `skill`: absolute path of the installed skill (`data.path`);
  `configuration_error` if absent.
- `commands`, `guide`: offline discovery (3.8).
- `artifacts list` / `show`: managed plan/run discovery (3.9).
- `init` (4.4), `profiles …` (4.5), `doctor` (4.7).
- `projects …`, `release` (5); `release-records …` (5.1.1).
- `plan scaffold` / `create` / `show` / `validate` (6);
  `plan setup-review-logins` (9.5).
- `run start` / `status` / `reconcile` (7); `run resume`,
  `run authorization-template` / `authorization-validate` (9);
  `run recover-export` (8.5); `run recover-beta-copy` (10.5).
- `beta-groups list` / `show` (10.1); `beta-review …` (10.6);
  `builds health` (10.7).
- `settings …` (11.1); `app-store-versions review-submissions` (11.2).
- `assets screenshots prepare` (12.4); `asset-library …` (13).
- `custom-product-pages …`, `experiments …` (14.1); `product-pages …` (14.2);
  `product-review …` (14.5); `ppo-promotions …` (14.6).
- `beta-groups` setup/prepare/plan/run (15.1); `beta-descriptions …` (15.2).
- `api …` (16.1–16.3); `phased-releases prepare` (17).
- `reports …` (18.1); `apps performance` / `availability` /
  `availability-preflight`, `territories list` (18.2); `subscriptions inspect`
  (18.3); `apps …`, `app-store-versions list` / `screenshots`, `builds list` /
  `show` / `status` (a poll target), `sandbox-testers list` (18.4);
  `feedback …` (18.5), `aso …` (18.6), `ads …` (18.7), `market …` (18.8).
- `tags plan` (19.3); `completion plan` (19.4); `versions plan`
  (19.5).
- `retention-messages …` ("Retention message workflow", after 22.3).
- `projects check-build-paths`: [dependencies.md](dependencies.md#xcode-build-paths).

Plan create/show/validate, run start/status and authorization
template/validate are local-only; `run reconcile` is observe-only.

## 3. Output contract

### 3.1 Global flags

Accepted on every command, **before or after** the subcommand name:

| Flag | Meaning |
| --- | --- |
| `--json` | Machine mode (3.3). |
| `--non-interactive` | Never prompt (3.6). |
| `--help`, `-h` | Help for the **resolved target subcommand**, exit 0 (`--help version` equals `version --help`); stdout in human mode, `data.help` of an `ok:true` envelope attributed to the target in `--json` mode. |
| `--version` | Same as `version`, at any position; `--help` wins over it. |

The mode comes from scanning raw argv for exactly `--json`,
`--non-interactive`, `--version`, `--help`, `-h`, stopping at `--` and
**skipping value slots** (3.2): position never matters, and a value spelling a
global flag toggles nothing. `--version` (without `--help`) **outside a value
slot** short-circuits **before parsing**: other arguments are not validated
(`frobnicate --version` exits 0). `--version`/`--help` placed before a
value-taking option still short-circuit.

### 3.2 Value-taking options

Value-taking options are long-form only and accept `--flag value` and
`--flag=value`. Their frozen registry is `KnownValueOptions` in
[`Sources/PellarCLI/KnownValueOptions.swift`](../Sources/PellarCLI/KnownValueOptions.swift);
a test enforces that it covers every catalog option. Pre-parse scans (global
flags, subcommand attribution) skip the token after a registry option, so
(regression-tested):

- `doctor --key-id --version` is a **usage error** (missing value), not a
  `version` success; likewise `--help` in a value slot.
- `doctor --cursor --json` runs in human mode (`--json` is the cursor). Agents
  SHOULD use `--flag=value`.

Maintenance rule: a new `@Option` joins the registry and its test in the same
commit.

### 3.3 stdout / stderr

- **stdout**: in `--json` mode exactly one single-line envelope per invocation,
  on success **and** failure (help included); in human mode a concise result on success, **nothing** on
  failure.
- **stderr**: diagnostics, progress, warnings, error text (in `--json` mode
  possibly an error mirror). Never parse it.
- Exit code is non-zero iff `"ok": false`.
- Streaming never changes `--json`; it would be a new opt-in surface.

### 3.4 JSON envelope

```json
{
  "ok": true,
  "command": "pellar version",
  "data": { "tool": "pellar", "version": "0.71.1", "capabilities": { "acquisitionReports": "implemented", "storeResearch": "implemented", "marketDiscovery": "implemented", "appleAds": "implemented", "apiCatalog": "implemented", "apiMutations": "implemented", "apiProtectedPreparation": "implemented", "apiRead": "implemented", "apiValidation": "implemented", "testflight": "implemented", "appStore": "implemented", "assetLibrary": "implemented", "betaDescriptions": "implemented", "betaGroupManagement": "implemented", "customProductPages": "implemented", "productPageExperiments": "implemented", "productReview": "implemented", "retentionMessaging": "implemented", "performance": "implemented", "phasedReleases": "implemented", "availability": "implemented", "subscriptionMarkets": "implemented", "reports": "implemented", "subscriptionReportDiscovery": "implemented" } },
  "error": null,
  "contractVersion": "0.71.1"
}
```

```json
{
  "ok": false,
  "command": "pellar builds list",
  "data": null,
  "error": { "code": "rate_limited", "message": "App Store Connect rate limit hit (HTTP 429). Retry after 30s.", "details": { "httpStatus": 429, "retryAfterSeconds": 30, "path": "/v1/builds" } },
  "contractVersion": "0.71.1"
}
```

Rules:

- All five top-level keys are always present. `data` is an object or `null`
  (always `null` on failure); `error` is `{ "code": string, "message": string }`
  or `null`; `ok` is `true` iff `error` is `null`.
- `error.details` is optional, **omitted** when empty. Fields, each only when
  applicable: `httpStatus` (int), `path` (string), `ascDiagnostics` (array),
  `retryAfterSeconds` (int, RFC 9110 §10.2.3; 3.5), `missing` (credential
  identifiers), `privateKeyPath` (string), `setup` (4.4), `checks`
  (reports doctor), `reason` (decode), `urlErrorCode` (int), `nextLink` /
  `repeatedCursor` / `pageRequests` / `itemsFetched` (3.7), `issues` (local
  integrity). Command-specific details (e.g. `references`, `betaGroupSetup`)
  are documented with their command. Fields may be added; published ones keep
  name and type.
- `ascDiagnostics` hold only validated codes and statuses, allowlisted resource
  types and pointers `/data/attributes/<identifier>` or
  `/data/relationships/<identifier>` (identifier: ≤128 ASCII letters, digits or
  underscores, not starting with a digit), also in nested
  `meta.associatedErrors`. Raw ASC titles, descriptions, submitted values and
  malformed `Retry-After` headers are omitted. App Store and TestFlight write
  adapters persist `httpStatus` and diagnostics under a stricter allowlist,
  with durable messages from local category, status and safe codes.
  Diagnostics never change failure, deferral or replay semantics.
- `command` is `<executable> <subcommand path>` (e.g. `pellar doctor`;
  `--version` reports `pellar version`). On parse failures it is the **deepest
  subcommand chain resolved recursively** from positional tokens, else the bare
  executable; the runner attributes every failure this way.
- Serialization (frozen bytes): single line, UTF-8, keys sorted at every level,
  forward slashes unescaped. Canonical JSON (envelopes, hashes, authorization
  bindings) keeps booleans as `true`/`false`, never bridged `NSNumber` `1`/`0`.
- Evolution is **additive only** (minor bump): keys and `data` fields may be
  added, never renamed, removed or re-typed.

### 3.5 Error codes and exit codes

| `error.code` | Exit code | Meaning |
| --- | --- | --- |
| — (success) | 0 | Command completed. |
| `usage_error` | 64 | Unknown/missing/conflicting option, unknown or missing subcommand, invalid argument value. |
| `interaction_required` | 66 | Command needs interactive input but `--non-interactive` is set. |
| `not_implemented` | 69 | Command scaffold exists but the functionality is not available. Never fakes success. |
| `internal_error` | 70 | Unexpected failure inside the tool. |
| `transport_error` | 75 | Network/connection failure, timeout, ASC 5xx, or an undecodable ASC response. Generally safe to retry. |
| `authentication_error` | 76 | ASC rejected the credentials (HTTP 401): key revoked, wrong issuer/key ID, bad signature. |
| `authorization_error` | 77 | Credentials are valid but lack permission (HTTP 403). |
| `configuration_error` | 78 | Local configuration or a required local input is missing or incompatible (credentials not found, unreadable/invalid key file, absent input path, or a well-formed plan/draft from an unsupported schema). Diagnosed before any network call. |
| `rate_limited` | 79 | ASC rate limit (HTTP 429). `error.details.retryAfterSeconds` carries the server's `Retry-After` normalized to non-negative seconds (both delay-seconds and HTTP-date forms); the field is omitted if the header is missing or invalid. Read-only commands are safe to rerun. |
| `remote_state_error` | 80 | ASC refused the request against current remote state (404 not found, and other 4xx). Release preflight also reports it for a run whose failed step recorded such a refusal or failed on observed remote state, never for a failed local build step. |
| `integrity_error` | 81 | A current-schema immutable plan, fingerprint, checksum, journal, or other persisted artifact is malformed, invalid, or changed. The operation fails before any remote write. |

Codes and numbers are append-only: never renamed, renumbered or reused.
`interaction_required` also reports a pending user decision (e.g. TestFlight
`prepare` with unresolved group setup, 15.1) or a run changed under recovery
(10.5). Missing local inputs and a well-formed plan or draft from an
unsupported schema are `configuration_error`; a release journal event or
release authorization with another schemaVersion, and malformed or changed
current-schema evidence, are `integrity_error` (engine.md E-1, E-2). On 429
Pellar fails fast with `rate_limited` and retry evidence, never sleeping and
retrying; identical read-only reruns are safe. A 429 on a
release-run write follows 7.3.

### 3.6 `--non-interactive`

A path that would prompt fails with `interaction_required` (exit 66, envelope
in `--json` mode) **before** reading input; blocking on stdin is a contract
violation.

### 3.7 List pagination

`--limit N` (default 50, **range 1–1000**) counts items **across pages**; Pellar
follows ASC cursors, sizing requests to what is missing, so the cursor resumes
exactly after the returned items. Out of range (including page-budget overflow)
is `usage_error` (exit 64); no `--limit` value escapes the envelope. `--cursor`
resumes; walk cursors past 1000. List `data`:

```json
{
  "items": [ { "...": "..." } ],
  "pagination": { "count": 3, "hasMore": true, "nextCursor": "opaque-token-or-null" }
}
```

Call again with the opaque `nextCursor` while `hasMore`. Frozen invariants:

- `hasMore` is `true` **iff** `nextCursor` is non-null.
- Empty pages with an advancing cursor are followed; sparse pages never
  truncate.
- A next page with a missing or unparseable cursor, a **revisited cursor**
  (including the caller's; A→A and A→B→A), or more than `limit` + 16 page
  requests fails with `remote_state_error` carrying `nextLink` /
  `repeatedCursor` / `pageRequests` + `itemsFetched`.

### 3.8 Discovery: `commands` and `guide`

`commands` is offline and credential-free; `--path`, `--search` and `--all` are
mutually exclusive. No selector and `--path` return
`data.{schemaVersion,tool,path,description,discussion,parameters,commands}`;
parameters have `kind`, `names`, nullable `valueName`/`defaultValue`,
`required`, `repeating`, `allowedValues`, `description`. `--all` and
`--search` return `{schemaVersion,tool,commands}`, rows `path`, `description`,
`hasSubcommands`. Schema `1.0.0`. Unknown path or empty search is
`usage_error`. Metadata comes from registered commands via an isolated, pinned
ArgumentParser adapter; upstream help JSON is not public API.

`guide --topic` is offline; `pellar guide` lists topics; an unknown topic is
`usage_error`. `overview` returns its keys plus `topics` and `nextCommand`;
other topics return `topic`, `purpose`, `topics`, `reads` (key/text rows,
optional `arguments` = ready-to-run argv), `steps`, `boundaries`,
`nextCommand`. Neither command authorizes or executes writes. ASO guidance:
[`aso.md`](../Skills/pellar/references/aso.md),
[`aso-data.md`](../Skills/pellar/references/aso-data.md).

### 3.9 Managed artifacts and continuations

Managed artifacts live under `ReleaseRecordArchive.root`
(`PELLAR_RECORDS_DIRECTORY`, else the per-user release-records root). Release
outputs/runs/backups keep their typed storage; the `api`, `product-pages` and
`asset-library` lanes use `artifacts/<lane>/<full-planHash>/plan.json` plus one
default `journal.json`, read by the lane's journal store. Managed defaults are
idempotent only for identical canonical plan bytes; a repeated start of the
same pair returns its original journal/run. The directory name is a plan hash,
never authority or a substitute for journal validation.

`--plan-hash` (before start) or `--run-id` (existing run) select managed
artifacts, exclusive with explicit paths. `artifacts list` returns readable
candidates (and release records); `artifacts show` validates the lane's typed
evidence; missing or corrupt originals stay visible blockers. Release
`--run-id` verifies plan, app/project, channel and journal identity; restore
creates a new private location via the verified backup protocol, without
grants.

Preparation and run output has one `artifacts` object
(`lane,planHash,planPath,journalPath`, plus `runID,outputPath` when applicable)
and one `nextAction`; a runnable continuation is
`{kind:"run",command:[argv...]}`, and read-only `continuations` may name other
safe queries. An unknown dispatch never leads to an implicit apply, new journal or
retained-grant search. An in-memory
`artifacts.context` may carry explicit non-secret account/project arguments
for later argv; it is not persisted.

`artifacts show` takes explicit non-secret credential, project and registry
context, kept in continuations; it loads no PEM and contacts no Apple
service. API inspection needs a verified local specification; without one, an
unfiltered `artifacts list` still returns other lanes plus a `laneErrors` entry
(`lane`, `code`, `message`; plus `planHash` for a single unreadable API
record, the rest still listed), and an explicit API lane query returns the
schema error. Without explicit context, discovery resolves the exact configured
identity or reports the missing context before execution.

`--input -` uses the same bounded typed reader. External grants are never
backed up or restored with release records. Asset references, baselines and
prepared inputs are saved by content hash and referenced by exact paths/argv;
a filtered discovery is not a complete baseline. Ordinary reads are not
automatically persisted. API apply saves the raw body only at an explicit new private `--output` path.
Report download defaults key on canonical credential identity and exact
request/report/instance, with manifest/checksum and resume checks.

## 4. Configuration, credentials and identities

### 4.1 Layers and machine identities

Organization project policy lives in a user-supplied **project registry**,
machine locations and identifiers in the **machine-local configuration** (4.3). Pellar-specific environment variables, paths and file
names: [`dependencies.md`](dependencies.md); Keychain services: 4.6.

Upstream names (`ASC_*`, Apple key paths and filenames, Apple API names and
fields) are service interfaces, not fallback routes. No profile or product name
is special-cased. Pellar never reads a Markdown
`.appstoreconnect/README.md` credential index (environment flag or not) and
never migrates or borrows secrets.

### 4.2 Credential resolution

Keys are loaded per invocation. Per identifier: **flag > environment > explicitly selected
`ASC_CONFIG_PATH` profile > machine-local profile**, then the standard key path:

| Item | Flag | Environment | Discovery |
| --- | --- | --- | --- |
| Key kind | `--key-kind` | `ASC_KEY_KIND` | `team` or `individual`; see below |
| Issuer ID (team only) | `--issuer-id` | `ASC_ISSUER_ID` | — |
| Key ID | `--key-id` | `ASC_KEY_ID` | — |
| Private key (.p8) path | `--private-key` | `ASC_PRIVATE_KEY_PATH` | `~/.appstoreconnect/private_keys/AuthKey_<keyID>.p8` (team), `ApiKey_<keyID>.p8` (individual) |

A non-empty `ASC_CONFIG_PATH` excludes the machine-local profile. With it, or
with a complete typed identity and key path from flags/environment, unused
profile files are not opened, but an existing machine-local configuration is
still validated (permissions, owner, structure).

Machine-local profile order: `--profile`, project capability route, global
capability route, project profile, default profile; there is no active profile
or `PELLAR_PROFILE`. A denial never triggers a retry with another credential.
Read probes measure only the scoped read; unknown write permissions stay
visible. `api list --app` and `guide --app` use recorded denials for the same
app, operation and signing identity without opening a key; a later success
for that scope supersedes them. Legacy access records containing only
`issuerID` and `keyID` as their identity are team observations. When both
formats exist, the newest observation wins, with denial winning ties.
This compatibility does not apply to credentials, plans or grants. Doctor's `credentials` check reports the
source: `flag`, `env`, `config` (`ASC_CONFIG_PATH`), `local_config` or
discovery.

`ASC_CONFIG_PATH` names an absolute normalized, regular non-symlink JSON file
≤64 KiB with exactly:

```json
{"schemaVersion":"1.0.0","identity":{"kind":"team","issuerID":"your-issuer-id","keyID":"your-key-id"},"privateKeyPath":"/absolute/path/AuthKey_KEY.p8"}
```

Unknown/missing keys, other schemas, wrong types, empty/padded strings or a
noncanonical key path are `configuration_error`, even if flags could resolve
credentials. No repository profile is searched. `identity` is exactly
`{kind:"team",issuerID,keyID}` or `{kind:"individual",keyID}`: unknown or
missing kind, an individual issuer (even null), extra fields and flat shapes
are rejected. Inline machine profiles use the same `identity` plus
`privateKeyPath`.

Kind comes from flag, environment, then the selected profile. Otherwise an
issuer (`--issuer-id` or `ASC_ISSUER_ID`) means team, unless the key file is
`ApiKey_`, which is rejected naming the fix (drop the issuer or pass
`--key-kind`). Otherwise the filename decides: an explicit
`--private-key`/`ASC_PRIVATE_KEY_PATH` named `AuthKey_<keyID>.p8` (team) or
`ApiKey_<keyID>.p8` (individual), else the only one of those present in
`~/.appstoreconnect/private_keys` (checked by name and type, not opened). Both,
neither or another name require an explicit kind; a missing issuer never
implies individual. Individual kind rejects an explicit issuer flag, and
`ASC_KEY_KIND=individual` with `ASC_ISSUER_ID` is rejected; individual kind from
`--key-kind` or a profile ignores ambient `ASC_ISSUER_ID`. A kind switch never
reuses a different-kind profile's key/path.

Team JWTs use `iss`; individual JWTs use `sub:"user"`, no `iss`. Canonical
identity, kind included, enters API plan hashes, signer comparisons and
permission hints. Individual keys follow their user's permissions minus
Provisioning, Sales/Finance and notaryTool. Release grants keep their scope;
typed signer evidence adds no credential pinning.

- Missing/unreadable credentials are `configuration_error` (78) before any
  network traffic; Apple rejections are `authentication_error`/
  `authorization_error`. A missing key ID, or a team key without issuer, points
  to `pellar init` with `details.missing`; key-file errors carry
  `details.privateKeyPath`.
- Registered secrets are redacted (`[REDACTED]`) from stdout and stderr,
  envelopes included.
- Tokens: ES256 JWT, aud `appstoreconnect-v1`, 15-minute lifetime, cached in
  process, refreshed under 60 seconds remaining; nothing persists across
  invocations.
- Key paths are absolute and normalized; the file is opened `O_NOFOLLOW` and
  must be regular, current-user owned, `0600` or stricter and ≤64 KiB, checked
  on that descriptor. Anything else, or invalid UTF-8, is `configuration_error`
  before parsing.

### 4.3 Machine-local configuration file

`PELLAR_CONFIG` (absolute) or `$HOME/.config/pellar/config.json`, never in a
repository: a regular, non-symlink file owned by the current user with no
group/other permissions, else `configuration_error`; missing means none. Schema
`pellar/1.0.0`, strict keys
`{schemaVersion, profiles?, defaultProfile?, capabilityProfiles?, projects?, registryDirectories?}`:

- `profiles.<name>`: `{ascConfigPath}` (an `ASC_CONFIG_PATH`-format file) or
  `{identity, privateKeyPath, issuerStatus?}`; `issuerStatus` (team keys only)
  is `verified` or `rejected`, absent meaning unverified (4.4).
- An Apple Ads entry in that same map uses
  `{provider:"apple-ads",privateKeyPath,publicKeySHA256,identifiers?}`.
  The optional object contains exactly `clientId`, `teamId` and `keyId`.
  Absence means pending registration. The SHA-256 binds the raw public key.
  A key and label may belong to only one Ads profile. ASC routes, defaults
  and project bindings cannot reference an Ads profile. Older strict
  readers reject the extended file. Upgrade clients sharing the file first.
- `defaultProfile` selects the default App Store Connect identity.
- `capabilityProfiles`: `analytics_reports` or an exact locked operation ID →
  profile. Probes may suggest an analytics route; operation routes are explicit.
- `defaultProfiles` is rejected by every command, `init` included.
- `projects.<id>`: `{checkout?, profile?, capabilityProfiles?, keychainLocators?: [{purpose: review_demo_account|crash_symbols, service, account}]}`.
- `registryDirectories`: absolute directories.
- Paths are absolute and canonical; PEM- or JWT-shaped values are rejected.
- Profile names match `^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$`, case-sensitive;
  `none` and keyID-shaped names (`^[A-Z0-9]{10}$`) are forbidden; a dot is not
  a path separator. Project ID validation is separate.

### 4.4 `pellar init`

Configures credentials and the goal through the `projects configure` service;
no Apple write. Goals:

- `configure` (default): credentials and project identity; no
  crash-symbol/completion decision, hold removal or clean-source gate.
- `testflight` / `app-store`: plus crash-symbol/completion choices and release
  policy; a saved hold stays, and enabling release is a separate policy choice.
- `reports`: exact app/profile and Analytics read access, without an Xcode
  registry or synthesized descriptor (a registered project's app/routes may be
  reused). `--checkout` is unused for reports.

Use `--app` with `--project` to verify an exact App Store Connect app during
project setup, or on its own for the reports goal. App IDs (`--app`, `app`
answer, registered target) must be nonempty ASCII digits before probing. A
conflict with the registered app stops setup.

#### Shared setup projection

`init`, `projects configure` and `doctor --goal` expose one `setup` (in `data`,
or `error.details` on a classified failure). A successful envelope may still
need an answer, action or observation.

| Field | Meaning |
| --- | --- |
| `goal` | `configure`, `testflight`, `app-store`, `reports` or `apple-ads` |
| `stage` | `credentials`, `project`, `crash_symbols`, `completion`, `verification` or `complete` |
| `status` | `needs_answer`, `needs_action`, `ready`, `blocked`, `unknown` or `complete` |
| `nextAction` | One tagged action below, or null on completion |
| `identity` | Facts keyed by name; each has `value`, `provenance` (`configured`, `discovered`, `observed`) and `source` |
| `checks` | Applicable checks with unique `id`, `status` (`pass`, `blocked`, `unknown`), `summary` and `evidence` object |
| `notValidated` | Explicit unverified scopes, including applicable upload/submission/release/signing or report-request creation permissions |

Exclusive actions:

- `answer`: `{kind:"answer", questions:[{id,prompt,options|null}], command:[argv…]}`;
  append non-secret `--answer id=value` entries.
- `act`: `{kind:"act", actions:[{kind,…}], command:[argv…]}`; the owner acts
  before reentry.
- `run`: `{kind:"run", command:[argv…]}`; a local/read continuation.
- `blocked`: `{kind:"blocked", reason:string, command:[argv…]|null}`; the
  command is for after the condition changes.

`needs_answer`/`needs_action`/`ready` pair with answer/act/run; `blocked` and
`unknown` with blocked. `complete` needs agreeing stage/status, nonempty
applicable passing checks and null `nextAction`. Verification aggregates
blocked > unknown > complete; no checks is unknown. Callers supply the goal's
checks. Configured expectations never become observed identities; read access
and Keychain presence do not prove write permission. Rerunning unchanged input
is not progress. `ready`/`complete` never authorize upload, submission,
release or a policy change.

#### Optional Apple Ads credentials

`init --goal apple-ads` works independently of ASC configuration at first
use or later. It accepts a profile label and no app, project or ASC key.
The result includes `configPath`, `provider`, `profile`, `configurationWritten`,
`projectConfigurationWritten:false`, `secretsWritten` (new private key)
and `setup`. Local onboarding makes no network requests.

- `ads_key` offers the applicable answer. `generate` publishes a new private
  PEM exclusively and records pending registration. `reuse` binds a retained
  key. `import` references a legacy directory's key and stores any valid
  identifiers without rewriting files. Use `--ads-directory` to select
  a nonstandard legacy location. A saved profile takes precedence.
  Before offering a key action, check the selected directory and key
  metadata without reading key material or changing permissions. Check again
  on confirmation. A non-private owned directory blocks with its path and
  a permission repair. An implicit legacy location without `private-key.pem`
  stays untouched and does not select import, even under a symlinked
  config parent. Actual keys still require a physical directory. An
  explicitly requested import with a missing key blocks with the expected path.
- `register_apple_ads_public_key` returns the public PEM, owner instructions
  and a command requiring a single approved clipboard read. Only a pending
  profile accepts that continuation. Parse the complete labeled block
  (16 KiB maximum) with whitespace, colons or equals signs as separators,
  one occurrence of each label in any order. Failed input leaves the profile
  unchanged. Do not replay a clipboard read after failure.
- A configured profile returns `ready` and a doctor command. Only a successful
  OAuth exchange and a nonempty accessible account list complete
  `doctor --goal apple-ads`. A configured profile with `--no-probe` remains
  `unknown` without a private-key read. Term popularity and all campaign
  actions remain unverified. No account is selected by doctor.

#### Credential and project phases

- **Discovery.** The task profile and configured identities are reused first;
  `--key` or a `key_path` answer limits import to those paths; otherwise the
  locations in [`dependencies.md`](dependencies.md) are scanned. Both
  `AuthKey_` and `ApiKey_` files are configured.
- **Selection and reads.** Existing choices are reused; several unresolved
  identities require a choice, and readability does not make a key preferred.
  When registering a project, configure/release goals verify the selected
  local profile with the project app lookup itself. With `--app` the lookup
  checks that exact app's Bundle ID. Otherwise it filters by the Bundle ID
  discovered in Xcode and requires a unique match. Setup of credentials
  without a project can use a basic app list to verify access.
  Only reports probes the app's Analytics requests (operation route or
  Analytics fallback); no route is created automatically. `route_<capability>`
  and `project_route_<capability>` answers select profiles, `none` clears;
  global Analytics routes require the reports goal.
- **Kind, issuer, imports.** Individual keys get no issuer question; team keys reuse known pairings or ask
  `issuer_<KEYID>`. A downloaded key asks `key_<KEYID>` move/keep/ignore (chmod
  replaces keep when exposed); exposed standard files ask chmod/ignore.
  Move/chmod touches only that file; moves use the standard filename and refuse
  occupied destinations. With no key, init asks `key_path`. Continuations
  re-emit every non-ignored key as `--key` at its current path; afterwards a
  key in a standard directory carries no `key_<KEYID>` answer, one outside
  carries `keep`, and its `key_path` answer is dropped.
- **Issuer pairing.** An inline team profile's `issuerStatus` records Apple's
  answer to the app read for that issuer and key: unverified (never read, or
  `--no-probe`), `verified` (200/403) or `rejected` (401). Timeouts and other
  failures change nothing. Verified is final for that pair, so a later 401
  means the key itself is revoked or wrong. Only a new issuer resets the status
  to unverified: an `issuer_<KEYID>` answer replaces an unverified or rejected
  issuer of the configured profile with that key (the task profile when
  several share it; otherwise ambiguity is `usage_error`), and
  `profiles update` (4.5) replaces any. An answer differing from a verified
  issuer, naming no configured or discovered team key, an ignored key or an
  individual key is `usage_error`; for an `ascConfigPath` profile it is
  `configuration_error`. Answers are never ignored.
- **401 recovery.** When init's read of the task profile gets 401, an
  unverified or rejected inline team pairing is marked `rejected` and
  `issuer_<KEYID>` is asked again; the prompt names the rejected issuer and that
  a revoked key needs a new key via `--key`, and the returned command drops the
  old answer. An individual key or a verified pairing is `blocked` with a null
  command: the reason gives `pellar init --key <path> --answer
  default_profile=<NEW_KEY_ID>` and any projects bound to the old profile.
  A new key awaiting placement does not yet have a profile. The next action
  keeps the key path and requested default while asking how to place it. An
  `ascConfigPath` profile is `blocked`, naming its file. For first project
  verification, recovery refreshes the offline review with the corrected
  credential before another lookup. Doctor (4.7) returns the same action and
  writes nothing.
- **Names.** New profiles take suggestions or `name_<KEYID>=<name>`; existing
  names stay. Suggestions: `default` for the default key, `analytics` for a
  routed Analytics key, else file hint or key ID; they gain a numeric suffix on
  collision, explicit names fail. Selection matches a name, then an exact
  10-character uppercase alphanumeric key ID; ambiguous IDs need a name.
  Unknown/ignored targets, implicit renames and conflicting answers are
  rejected; tokens/passwords/DSNs are never answers.
- **Prompts.** Machine mode returns questions in `setup.nextAction`; a terminal
  asks them. Machine configuration is not saved while credential questions
  remain, except corrections to existing profiles (an issuer answer and Apple's
  verdict on it); reentry uses current file facts, since an approved move/chmod
  may have happened.
- **Saving.** Credentials are saved before project selection. Machine-config
  writes are atomic under one per-target lock (shared by parent-directory
  aliases, not redirectable by ambient selection) covering secure reread,
  baseline comparison, no-op detection and publication; invalid or changed
  baselines are refused and no-ops do not rewrite. The registry save is
  separate.
- **Projects.** `projects configure` (5.1) creates/edits the project entry.
  Discovery verifies shared archive-enabled schemes and configurations with
  Xcode build settings, supports normalized nested containers and excludes
  ambiguous definitions; rejected candidates carry a safe probe reason, and
  with no verified candidate the error message leads with the first reason and
  counts the others (a missing `DEVELOPMENT_TEAM` names Xcode's Signing &
  Capabilities). Candidates excluded only by explicit selections are reported
  as unmatched. A
  probe timeout or SwiftPM resolution failure stops discovery; for SwiftPM,
  `error.details.xcodePackageRecovery` gives `command` (resolution argv,
  honoring `Package.resolved`), `workingDirectory` and home/toolchain
  `environment`. A timeout without package evidence is an Xcode timeout. Raw
  build settings and tool output are omitted. Machine configuration binds
  checkout/profile/routes and the registry directory only after the registry
  save; if that fails, reentry reuses the saved registry. Configure/reports
  neither query nor change Keychain locators.
- **Offline.** `--no-probe` disables ASC/Sentry probes; Git/Xcode discovery
  still runs. The machine can have a saved credential profile while a new
  project is waiting for identity verification. Its blocked action carries
  an init command for use **after the owner allows online reads**. That command
  retains the checkout, project, registry and selected profile, plus an
  `app_lookup_credential` answer that binds the reviewed profile's key
  identifiers and path to the reviewed Git origin, Xcode target, bundle ID, team
  and selected ASC app. It omits `--no-probe` to perform the lookup. Project
  verification uses that local profile directly. Changes to the reviewed
  credential or project identity require a fresh offline review before sending an Apple request.
  Offline doctor continuations retain `--no-probe` (4.7).

Other ASC setup output: `configPath`, `credentialStorage`, `profiles`, `keys`,
`defaultProfile`, `capabilityProfiles`, `profileNames` (naming provenance:
`nameSource`, `suggestionReason`, collision and pending-name facts),
`configurationWritten` (machine), `projectConfigurationWritten`,
`registryDirectories`, `notes`, `keyFilesMoved`, `secretsWritten:false`, and
optionally `projectConfiguration` (project/path/change/save facts, no second
setup). `keyFilesMoved` lists `{keyID,from,to}` for each key file this
invocation moved (also in `error.details` on failure); a move writes no secret,
so `secretsWritten` stays false. Placement answers are validated before any
file moves.
Profile metadata includes key kind and `issuerStatus`. Save flags report
writes, not readiness.

`pellar uninstall` inventories the default Pellar data directories. It checks
file ownership individually using known filenames and, for structured data
and downloads, the corresponding schema, record or checksum. It lists unknown
entries in `unrecognized`, including symlinks, linked files, and files that
contain or are referenced as a private key. Unknown fields anywhere in a
project descriptor make the entire file unrecognized. `--purge` stops before cleanup if
`unrecognized` or `openRuns` is nonempty. It unlinks only the verified files,
keeps legacy Ads directories in `retainedCredentialDirectories`,
removes directories only when empty, and removes demo logins marked as created
by Pellar. The response includes `purged`, `managedPaths`, `verifiedFiles`,
`unrecognized`, `openRuns`, `externalOverrides`, `retainedBuildArtifacts` and
`xcodeDerivedData`. Each open run has `lane`, `path`, `status` and
`nextAction`. The next action can identify an exact local cancellation,
status check or recovery command, or explain why manual inspection is needed.
Generated drafts and export options must match the sealed plan and its
`export.generatedOptionsSHA256` when present. Verified archives and IPAs are
kept. With a verified IPA in the run's `export/` directory, Xcode's
`DistributionSummary.plist`, `ExportOptions.plist` and `Packaging.log` are also
kept when present as regular files with a single directory link. The preview
reports these products in `retainedBuildArtifacts`. If cleanup is interrupted
during a rename, the retained item keeps its original filename in a private
`.pellar-uninstall-*` directory beside its original location.
Custom locations and Xcode DerivedData are left for the owner.
See [complete uninstall](../INSTALL.md#uninstall-completely).

### 4.5 `profiles list | rename | update | delete`

These commands operate offline. Profiles share a case-sensitive namespace.
The provider is `app-store-connect` or `apple-ads`. Ads entries return
`keyID:null`, the private key path, and `metadataStatus` of `needs_registration`
or `configured`. The list omits Ads identifiers. Rename and delete retain key
files. `profiles update NAME --import-ads-clipboard` checks the registered
public-key fingerprint, replaces only that profile's identifiers after a
fresh approved paste, then returns the Ads verification continuation.
It cannot be combined with `--issuer-id`.

- **`profiles list`** reads the configuration and credential-JSON identity
  metadata only; no configuration gives an empty list (no file created);
  unreadable metadata gives `keyID=null`, `metadataStatus=unavailable`; an
  invalid root configuration is `configuration_error`. `data`:
  `{configPath,defaultProfile,capabilityProfiles,profiles}`, profiles sorted by
  name as `{name,keyID,kind,default,routes,projects,metadataStatus}`
  (`projects`: explicit bindings) plus `issuerStatus` (4.4; null for individual
  keys and `ascConfigPath` profiles). `available` does not prove the key works.
- **`profiles rename OLD --new-name NEW`** atomically renames the profile and
  its references in `defaultProfile`, `capabilityProfiles`, project routes and
  `projects.*.profile`; nothing else changes, no alias remains. OLD missing or
  NEW taken: `configuration_error`; invalid NEW: `usage_error`; OLD==NEW: no-op
  without write; case-only change: a rename. `data`:
  `{configPath,oldName,newName,changed,updatedReferences,defaultProfile,capabilityProfiles,secretsWritten:false}`
  (`updatedReferences`: sorted JSON Pointers actually changed).
- **`profiles update NAME --issuer-id UUID`** replaces an inline team
  profile's issuer and resets `issuerStatus` to unverified, so the next online
  read verifies it; the same issuer is a no-op without write. Malformed UUID or
  an individual key: `usage_error`; unknown profile or `ascConfigPath` profile
  (its file holds the issuer): `configuration_error`. A key is never read and
  no reference changes. `data`:
  `{configPath,name,keyID,previousIssuerID,issuerID,issuerStatus,changed,secretsWritten:false}`.
- **`profiles delete NAME`** deletes only an unreferenced label; a referenced
  one (default, route, project) is `configuration_error` with sorted JSON
  Pointers in `error.details.references` and no write; unknown is
  `configuration_error`. No force, cascade or reselection; keys, credential
  JSON and Apple keys are untouched; deleting the last entry is allowed. `data`:
  `{configPath,name,changed:true,removedReferences:[],secretsWritten:false}`.

### Credential inventory and permission evidence

`credentialStorage` (init) states that configuration holds identifiers, paths
and routes only, runtime imports use
`~/.appstoreconnect/private_keys/AuthKey_<KEYID>.p8`, and archives are
owner-managed. Imports need the explicit move/reference decision and refuse
occupied destinations atomically; configured paths stay valid.

`profiles list` adds `issuerID`, `privateKeyPath`, `storageKind`,
`projectRoutes`, `roleStatus=unverified`, `permissionStatus=not_probed`,
`configuredUsesArePermissions=false`. `init` profile metadata omits `issuerID`
but keeps `issuerStatus`; only a rejected-issuer question names the issuer.

`doctor --goal reports` puts app/Analytics read evidence in `setup.checks` and
report-request creation in `setup.notValidated`. `reports doctor` keeps
`permissionScope`: `reportRequestRead` (exact GET/status),
`reportRequestCreation` (exact POST, `requiredRole=Admin`,
`status=unverified`), `roleStatus=unverified`, `writeProbePerformed=false`.
Only a definitive authorization error proves denial; rate limits, server
errors and unavailable observations stay unverified. No creation probe is
sent.

### 4.6 Keychain usage

Generic passwords, account `pellar`:

- Review demo login: service `com.pellar.review.<bundle-id>`; strict JSON with
  exactly `name` and `password`, ≤16 KiB (9.5).
- Crash-symbol token: service `com.pellar.<provider>.<organization>` (8.7).

Presence checks (doctor, init) read no data or attributes and show no UI.
Runtime secrets come only from Keychain, never environment variables.

### 4.7 `doctor`

Projects one setup (4.4) with the task's credential resolution, without
enumerating profiles or operations. Release goals require an exact project.
With `--project`, `--registry-directory` selects the descriptor directory for
verification and subsequent project checks. Init carries its selection to
doctor and refuses a machine binding if an earlier registry would resolve
the same ID to a different project.

- `configure`: credentials, optional project/checkout identity and an exact-app
  read when a target is known; clean source, release enablement, Sentry and
  completion policy are not required.
- `testflight` / `app-store`: also release hold, crash-symbol and completion
  choices, clean checkout/root/origin and required Keychain presence. Invalid
  configured locators are blocked and never override the queried locators. A
  declared Sentry gate needs its token; configured review logins are checked.
- `reports`: explicit or registered app plus the report-read identity; no Xcode
  registry read without a project, no release/Xcode gates with one. A missing
  app blocks before requests; explicit and configured app IDs cannot conflict.
- `--no-probe`: no private keys, JWTs, Apple contact, Keychain queries or
  checkout commands; local configuration/registry and identifier metadata only.
  Unperformed observations are unknown; reentry commands keep the flag.
- With no key, or a team key without issuer, `nextAction` is the matching
  `pellar init`; an absolute `--private-key` to an Apple-named file becomes
  `--key`. A 401 for a configured profile returns the 4.4 recovery action
  (stage `credentials`) with the `authentication_error`.

Online, doctor resolves credentials, signs and verifies ES256 locally, then
reads `GET /v1/apps/<id>` (checking returned ID/bundle and the project bundle
when known) or `GET /v1/apps` without a target; the app ID is validated (4.4)
before key loading. Only reports also reads the app's
`analyticsReportRequests`. The observed app is reused in `setup.identity`.

Independent project checks keep their evidence after an ASC failure; dependent
reads stay unknown. `setup.checks` uses only pass/blocked/unknown, no derived
counts. Credential, identity, JWT, auth-rejection and unavailable-observation
failures keep their own error code, with context in `error.details.setup`.
Without a classified error, an offline unknown result may exit 0; it is not
complete. Diagnostics never change policy.

`pellar reports doctor` is a separate report-domain diagnostic: `data` keeps
status/checks/unverified and `permissionScope` (above); failures carry checks in
`error.details`. Without an app, `analytics_access` is skipped, never pass;
with one it reads exact app then Analytics. Setup uses `doctor --goal reports`.

## 5. Projects, registry and high-level release

### 5.1 Registry lookup and descriptors

The first registry directory containing a project ID wins: only
`--registry-directory` when given, else machine-local `registryDirectories`,
then `PELLAR_REGISTRY_DIR`
([dependencies.md](dependencies.md#environment-configuration-and-secrets)).
`projects list/show` need no Apple credentials. With no directory selected,
`projects list` returns `items: []`, an empty `tagSchemes` object and a setup
`hint`. Every reader (list, show, project lookup, release-hold and
product-review checks) returns `configuration_error` for a selected directory
that is missing, not a directory or unreadable, naming it, so a missing
registry never hides a project or hold. Only `init` and `projects configure`
accept a missing explicit `--registry-directory`, which they create on save; a
new project without one goes to `projects/` beside the machine
configuration. A project in no selected directory is `configuration_error`
listing the directories searched.

Descriptor schema is `pellar/1.0.0`. Keys this contract uses:

- `repository` — canonical `{host,path,endpoint?}`: explicit lowercase host;
  path keeps namespace/repository case and may nest GitLab groups;
  `endpoint` `{transport:"ssh"|"https",port}` only for ports other than SSH 22
  and HTTPS 443. Persisted objects must be canonical. Parsing normalizes
  HTTPS/SSH/scp-like origins, stripping one trailing `/` then one `.git`.
  - An HTTPS username without password is dropped; one that looks like a token
    (prefix `ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `github_pat_`, `glpat-`,
    `gloas-`, `gldt-`, or 40+ characters unless equal to the first path
    segment, as for Azure DevOps) is rejected with a `git remote set-url` fix.
  - Passwords or other userinfo, local paths, file URLs, ambiguous paths and
    unsupported forms are rejected without echoing the URL.
  - A Bitbucket Server `~user` namespace stays the first segment (after a
    leading `scm` in HTTPS). The `scm/` prefix and SSH port are part of the
    identity, so HTTPS and SSH remotes differ; bind and run with the same form.
  - Multiple origin URLs must name the same canonical repository. A checkout
    without the remote is `configuration_error` naming
    `git remote add <remote> <url>`; init repeats it as the blocked reason.
  - An SSH host with one label or a hyphenated final label (other than
    `xn--`) is rejected as an alias (no SSH-config/DNS inference), with the
    `git remote set-url` fix. A descriptor or sealed plan bound to one decodes
    but matches no SSH remote, and checkout verification, `projects
    configure`, completion and archive name it. After the fix, set
    `repository.host` in the descriptor; seal plans again.
- `releaseEnabled` — `false` is a release hold: `release --stage resume`,
  `run resume` and `run recover-beta-copy`
  refuse with `configuration_error` (`run` commands match the plan's bundle ID
  against the configured registry; no registry, no hold). Invalid or missing
  registry paths, invalid descriptor filenames and unreadable registries fail
  with `configuration_error` before checkout or credential access.
  Phased-release and protected API actions also require it enabled (16.4,
  17). Only an explicit release-section choice changes it; init and identity
  setup never enable release.
- `ascAppID` — `prepare` validates this ID instead of searching by bundle.
- `testFlight.defaultGroups` — group IDs TestFlight `prepare` uses without
  `--group`.
- `followUp` — per-milestone follow-up permissions (19.1), including
  `followUp.rulesSection`, `followUp.releasedOutsidePellar` and
  `followUp.submittedOutsidePellar`.
- `sourcePolicy` — repository-relative rules file for `agentTasks.rules`.
- `tags` — release tag policy (19.2); invalid templates are
  `configuration_error` at registry load.
- `crashSymbols` — plan-field shape (8.7), kept canonical by `projects show`.
  JSON null is a durable "none"; omission is unanswered.
- `crashSymbolsSetup` — pending Sentry onboarding with only `organization?`,
  `project?`, `regionURL?`, `sdkIntegrated?`, `symbolUploadIntegrated?`;
  never alongside active `crashSymbols`. Unknown nested fields and invalid
  non-null coordinates are rejected.

Optional keys may be absent. Release prepare/resume require a crash-symbol
choice and no pending setup. Crash-symbol and completion recovery commands
use the current doctor goal or release channel. Policy files inside app
repositories are not read.

#### `projects configure`

Only `--write` saves. `--online` allows ASC/Sentry reads only; local
discovery may run Git/Xcode and update tool caches regardless. Engineering
selectors belong to identity, `--release-enabled` and `--asset` to their
sections; answers apply to the selected section.

- **Identity.** A new or changed selection verifies checkout root/GitHub
  origin, shared application scheme/archive configuration, build bundle/team
  and exact ASC app; existing expected identity and build overrides stay
  binding. Several verified candidates return `xcode_candidate`. New projects
  save `releaseEnabled=false`. Without online ASC evidence, a new or changed
  identity stays an unsaved proposal.
- **Crash-symbols** (release goal). `crash_symbols=none` records null without
  Sentry reads; `sentry` starts pending setup via `sentry_organization`,
  `sentry_project`, `sentry_region`, `sentry_sdk`, `sentry_symbol_upload`.
  Integration values are `done` (declared, locally validated) or `pending`;
  `none` alone stops pending setup. Saved choices are reused; rebinding an
  active provider and conflicting answers are rejected.
- **Completion** (release goal). `github_release`, `permission`, optional
  `github_prerelease`/`outside_pellar`/`notes_file`, repeatable `--asset`;
  without `tags`, also `tag_scheme` once (19.2). Nothing is inferred from the
  setup goal.
- **Tags** (any goal). Previews effective scheme and detected convention;
  `tag_scheme`, `tag_prefix`, `tag_counter_separator`, `release_branches`
  change it (19.2).
- **Release.** Only `--release-enabled true|false` or `release_enabled`
  changes the policy. Enabling checks checkout origin, observed Xcode identity
  and online ASC identity; `false` needs none of them.

An existing project's registry directory is used, else the explicit or
standard one. Invalid, unreadable or symlink entries are errors, never
shadowed. Only that record is written; preview creates no registry or lock.
Saves use a private per-path lock, bounded 64 KiB regular-file reads, owner
checks, compare-before-replace and atomic no-overwrite creation. Configure
continuations carry the selected registry, explicit credential selectors
(including the key path), and the effective JSON and noninteractive flags. No-ops are
not rewritten. Unsupported fields are rejected, never migrated.

Output: `projectID`, canonical `project`, `registryPath`, `changes`
(path/before/after, a preview), `configurationWritten`, `remoteWrites:false`,
the setup projection.
`projects show` adds `tagScheme`, `projects list` adds `tagSchemes` keyed by
project ID, each `{scheme, source, milestones}` (19.2).

Sentry tokens live only in the named Keychain item. With integrations done
and a token present, `--online` GETs the exact provider debug-file list; only
a valid response activates pending Sentry configuration, and failures never
switch the choice to none. It proves neither SDK behavior nor upload
permission (8.7).

Checkout: `--checkout` > machine-local `projects.<id>.checkout` >
`PELLAR_CHECKOUTS_ROOT`. Registry `xcode.path` is a normalized
checkout-relative container path (nesting allowed; absolute, empty, `.` and
`..` segments rejected) that must resolve beneath the real checkout root by
components; the container must be a directory, not a symlink.

### 5.1.1 Durable release records

`release-records list` reads the private run index offline, ignoring dotfiles.
A run directory with a missing or unreadable index is listed (without hiding
others) as `status: incomplete_record` with `reason`, `runDirectory`,
`hasBackup` and `nextAction` `blocked`, since a backup manifest's journal path
cannot prove no other journal is active: resume the original journal or
repair the index manually.

`release-records restore` verifies plan hashes, journal hash chains, checkpoint
checksums and prefix consistency and restores the newest exact plan/journal
bytes. It refuses an existing original, an occupied destination, a second
active journal, and (before creating anything) a run ID lacking a durable
record and a backup. It restores no authority; reconcile first. An incomplete
or corrupt checkpoint stops; it never rolls history back. Restore shares the
run record lock and requires the active-path index. The indexed sequence, event
head and journal digest must agree with retained history before restore writes
its output. A primary whose history is
behind or diverges from the durable head is refused.

CLI journal starts/appends also persist plan/journal under the per-user record
root (dependencies.md, "Durable release records"); listing waits on first
publication's lock. An unusable root stops before the primary journal write; a
later backup error stops processing, and the committed append must be read
back, never replayed. Temporary outputs get durable records too. These are
local backups only.

### 5.2 `pellar release`

`pellar release --project <id>` selects an exact registered repository.
`inspect` (default) is read-only; `status` is local; `reconcile` reads current
truth; `resume` writes only with an exact run-bound authorization (9). Output
carries `agentTasks` (7.5).

`prepare` observes ASC and creates the plan and journal. `reviewLogins`
lists each review demo login a step will send (`service`, `account`,
`demoAccountName`, `present` from an existence-only Keychain check), plus,
when missing, a `create_keychain_item` `action` with `valueShape` and a
`setupCommand` argv array that `nextAction` names first. TestFlight
review-access rules also apply to the App Store review detail; two demo
account names in one Keychain item are refused.

`release --stage preflight` returns `status`, `checks` (`id`, `status`,
`summary`, `nextAction`, `evidence`), `counts`, `plannedStepKinds`. Statuses:
`pass`, `blocked`, `unknown`; overall precedence blocked > unknown > pass.
Independent checks continue after a blocker; missing prerequisites skip
dependent probes. Blocked: failure envelope, classified nonzero exit, report in
`error.details`. Otherwise exit 0, report in `data`.

- Local mode checks registry hold, crash-symbol setup, clean Git source,
  Xcode paths and pinned xcconfig, without API credentials; `--online` reads
  the exact app via the prepare Bundle ID lookup.
- Unperformed probes, transport/rate-limit failures and incomplete lookups
  are `unknown`; explicit HTTP read rejections are `blocked`. Sentry access
  and review-login secrets are always `unknown`. Error prose, argv and
  environment are not copied.
- With `--output-directory`, plan and binding are validated and the
  journal's projection read without appending; screenshot sources use the
  upload validator. Unknown, waiting and cancelled runs are `unknown`. A
  terminal `step_failed` is `blocked` with its `error_code`, else its HTTP
  status's code (4xx: `remote_state_error`), else `configuration_error` for
  local build steps (archive, export, artifact validation, predecessor
  adoption) and `remote_state_error` otherwise. Explicit ASC build selection
  skips local Xcode prerequisites and invents no provenance. The sealed plan's
  Sentry requirement beats later registry changes.
- `createsRun`, `remoteWrites`, `authorizationGranted`, `readsKeychainSecrets`
  are false; `notValidated` lists signing, archive/export,
  upload/processing/review, mutation permissions and submission readiness.
  Preflight advances no plan, journal or checkpoint.

TestFlight `prepare` first runs the beta-group setup assessment (15.1);
unresolved setup returns `interaction_required` with `betaGroupSetup`. Valid
explicit or `defaultGroups` IDs, production submission and sealed runs skip
it.

App Store `prepare`:

- `--predecessor-plan/--predecessor-journal` adopt the predecessor's sealed
  build into a promotion plan (`adopt-predecessor-build`, no
  archive/export/upload; 10.4). Same app and marketing version, predecessor
  source commit equal to the checkout, build listed in the ASC train.
  `reconcile`/`resume` need the same two options.
- Without a predecessor, a new build at max+1 is refused when the train
  already has builds.
- `--copy-forward-from <version>` reads description, keywords,
  promotionalText, supportURL, marketingURL and whatsNew of every locale into
  `appStore.localizations` (`--whats-new` overrides per locale) and seals the
  screenshot/preview sets as `appStore.copyForward` (6.4), previewed in
  storefront manifest shape. Readiness and `final_storefront_preview` stay
  authoritative; no `copy-forward.json` is written.

`run start` validates a promotion plan's predecessor before creating the
journal. Only one predecessor option, or either on a non-promotion plan, is
`usage_error`.

## 6. Release plans

### 6.1 `plan scaffold`

Writes a `plan create` draft and `ExportOptions.plist` from observed truth: the
next build number **in the resolved marketing-version train**; eligible group
IDs per the `beta-groups list` rule (10.1); review contact/notes/demo account
identity from the current review detail. Scaffold and release preparation create
a private output directory or use an existing current-user-owned private directory.
An occupied draft path stops preparation. The draft is published last; a retry
can reuse a private export-options file with identical bytes. Existing files
and directory permissions are preserved.

Omitted Xcode identifiers (product name, team ID, marketing version, bundle
identifier) come from `xcodebuild -showBuildSettings` for the archived scheme,
configuration and container; stated values win
(`data.resolved.xcodeIdentitySource`: `stated`, `probed`, `mixed`). The probe
runs after option and git checks (a dirty tree stops before package
resolution) and refuses zero or several application targets. Without
`MARKETING_VERSION`, versions come from each Info.plist
`CFBundleShortVersionString`; one `$(SETTING)` reference is resolved, any
other is refused quoting the value. Every probe failure, from any
command, names the target's build settings/xcconfig as the fix and these four
flags as `plan scaffold`'s only override.

Container selection (scaffold, identity probe, archive): exactly one explicit
`--project-path` or `--workspace`, else an unambiguous top-level `.xcodeproj`
/ `.xcworkspace`.

Besides catalog option constraints, scaffold refuses a dirty tree, review
notes containing the demo password, and an omitted `--group` when the resolved
candidates include external targets (a preparation-time check; sealed plans
are unaffected). `--export-compliance` is refused
with authoring disabled and never inferred. Release notes are capped at
4,000 characters per locale. A review detail requiring a demo account adds
the `review_demo_credentials_configured` gate. Scaffold creates no remote
state.

### 6.2 `plan create | show | validate`

- `plan create` adds canonical steps and plan hash to a valid draft and
  atomically creates the plan. Exact replay is a no-op; other content at
  the path is `integrity_error`. Predecessor options must come together
  (`usage_error`) and make a promotion plan (10.4), adding `isPromotion` and
  the derived `predecessor` to `data`.
- `plan show` returns `data.plan` only once valid.
- `plan validate` returns `{valid,planHash,schemaVersion}` after schema,
  expected identity, taxonomy and hash checks.

All three are local, need no IPA and perform no remote or build action.
Drafts and plans are read only as regular, non-symlink files of at most 4 MiB.

### 6.3 Plan contents

Draft: `schemaVersion`, `createdAt`, `app` (`id`, `bundleIdentifier`),
`release` (`marketingVersion`, `build`), `scheme`/`configuration`, absolute
archive/export/artifact paths, source commit and dirty policy, expected
artifact identity, typed TestFlight groups, Beta App Review
intent/notes/contact/What-to-Test/runtime-access locator, App Store intent and
optional keys (6.4); never an artifact SHA-256.

The plan adds:

- `planHash`: lowercase SHA-256 of sorted-key, slash-preserving canonical JSON
  of every field except `planHash` (including `schemaVersion`).
- `steps`: the canonical taxonomy. `requiredEvidence` is enforced at seal
  time (changing it is a schema change); `irreversible` gates the pre-write
  re-hash (7.3); `advisoryPreconditions`/`advisoryPostcondition` are not gates
  (engine.md P-1).

Step IDs are hyphenated kinds (`validate_artifact` → `validate-artifact`;
internal/external `distribute_testflight` → `distribute-internal-testflight` /
`distribute-testflight`). Kinds:

- build: `archive`, `export`, `validate_artifact`, `upload`,
  `wait_for_build_processing`; a promotion plan has only
  `adopt_predecessor_build` (10.4).
- TestFlight, each optional: internal `distribute_testflight`,
  `sync_beta_review_metadata`, `submit_beta_review`, external
  `distribute_testflight`.
- metadata authoring, only with `appStore.metadataAuthoring=enabled`, always
  **before** readiness: `create_app_store_version`, `bind_app_store_build`,
  `set_app_store_release_schedule`, `sync_app_store_localizations` (with
  `appStore.localizations`), `sync_app_store_listing`,
  `sync_app_store_screenshots` (with `appStore.screenshots`),
  `sync_app_store_review_detail`, `set_export_compliance`,
  `configure_phased_release` (with `phasedRelease: require_configured`).
- App Store: `check_app_store_readiness`, `cancel_blocking_review_submission`,
  `create_app_store_review_submission`, `add_app_store_review_submission_item`,
  `submit_app_store_review`, `monitor_app_store_review`,
  `request_app_store_release` (manual release), `monitor_app_store_release`.

Step outcomes: `succeeded`, `failed`, `unknown` (fail-closed). Replay is fixed:
repeat = reconcile then resume; remote already done = record evidence, no
write; a missing journal or changed journal-bound artifact fails closed.

### 6.4 Schema and validation rules

- Plan schema `pellar/1.0.0` is the only one executed or read as a
  predecessor. Identifiable unsupported versions fail with
  `configuration_error` before shape validation, with observed/current schema
  and document kind in `error.details`.
- Absent/empty optional keys are omitted, so unused features leave steps and
  bytes unchanged: `appStore.localizations`, `appStore.listing`,
  `appStore.metadataAuthoring` (`disabled` | `enabled`; default and omitted
  when `disabled`), `appStore.reviewDetail`, `appStore.usesNonExemptEncryption`,
  `appStore.screenshots` (12.3), `appStore.copyForward`, `crashSymbols` (8.7),
  `predecessor` (10.4).
- `source.repository` is a required canonical `RepositoryIdentity` (5.1),
  hashed with the source fingerprint; registry, origin, predecessor and
  execution checks compare full host/path/endpoint. Missing or string
  identities are rejected, never defaulted to github.com. Archive provenance
  binds the plan hash; no repository sidecar.
- Source commit: full 40/64-character lowercase hex object ID, equal to the
  expected artifact source commit; `dirty` false under `require_clean`.
  Expected bundle ID, marketing version and build match the plan.
- Archive, export-options and artifact paths are absolute; export options must
  not be the artifact directory's generated `ExportOptions.plist`. Before
  dispatching Xcode, local export checks the options' destination and any
  sealed options digest, then supplies Xcode a private copy of those bytes.
  Upload is a separate authorized step.
- TestFlight targets: exact-trimmed, non-empty, unique, ascending group IDs,
  each with `internal|external` audience and `automatic|manual` distribution.
  Internal groups must have automatic distribution. Manual internal targets
  fail release plan validation. External groups are manual and require
  `betaReviewIntent=submit` and a grant for the exact build and groups.
  Waiting on a missing Beta Review step fails
  validation. An empty list is allowed unless App Store submission is enabled,
  which needs an internal-group terminal step or Beta App Review.
- Beta Review `submit`: notes (max 4,000 characters), all contact fields,
  sorted localized What-to-Test, explicit demo-account intent. Read-back must
  match the planned locale set and text exactly; an extra remote locale is a
  mismatch, apply stops before any PATCH, and it is never deleted (remove it
  or plan its exact copy).
- Demo logins: a required account uses only an explicit typed runtime locator
  (no default) to Keychain service `com.pellar.review.<bundle-id>`, account
  `pellar`; the non-secret `testFlight.reviewAccess.demoAccountName` is
  compared on read-back.
- App Store intent: `none|submit`, explicit platform, one existing marketing
  version, `releasePolicy` `manual|automatic_after_approval`, orthogonal
  `phasedRelease` `disabled|require_configured`, required locales/media,
  review-detail expectations, canonical manual gates. Scheduled release is
  unsupported; phased release is not a release type. A submission whose
  review detail needs a demo account requires the
  `review_demo_credentials_configured` gate.
- Secret-bearing keys/values (including JWT-like values) are rejected before
  decoding and again at the factory, validate and write boundaries; other
  unknown keys are rejected as ambiguous.
- Archive/export require `execution_path` `clean_build` or
  `prebuilt_adoption`; both converge at `validate_artifact`, whose binding
  (7.1) upload requires.

`appStore.copyForward` (5.2):
`{sourceVersion, sourceVersionID, screenshotSets, previewSets}`, each set
`{locale, displayType, assets: [{id, fileName?}]}` in Apple's order. A sealed
observation, not write intent: no step, no effect on readiness or
authorization. `final_storefront_preview` shows it in
`finalStorefrontPreview.copyForward`.

## 7. Release journals and execution

### 7.1 Journal format

A canonical JSON Lines journal binds one lowercase UUID `runID` and one
`planHash`; event schema `pellar/1.0.0`. Each event has a contiguous
one-based `sequence`, canonical timestamp, kind, optional step/attempt,
evidence, previous event hash and its own SHA-256; a final newline is
required. Unknown keys, secrets, malformed/truncated lines, gaps, binding or
chain changes are `integrity_error`; nothing is repaired or truncated.
Appends atomically rewrite the validated prefix plus one canonical event;
events are never edited or removed. A journal is read only as a regular,
non-symlink file of at most 64 MiB, the bound of its durable record copy.

- `run_started` is first.
- `step_failed` is terminal for its step: no later event names it and no
  `run_completed` follows (engine.md A-1).
- Repeated `step_succeeded` evidence must equal the first (except a readiness
  re-seal, engine.md R-1); `apply_started` after success is invalid.
- `run_completed` requires every step's latest event to be trusted
  `step_succeeded`; a regression must be resealed.
- Archive/export success records one `execution_path`. `validate_artifact`
  success becomes the typed fingerprint (path, SHA-256, source commit, bundle
  ID, marketing version, build, `planHash`), validated against the plan;
  upload and later steps cannot precede it. It is re-hashed before writes
  (7.3) but proves nothing about remote bytes (8.3).

### 7.2 `run start | status | cancel-prepared`

- `run start` (local) validates the plan and atomically creates its journal,
  never touching the expected IPA or adopting an existing journal. Exact
  replay is a no-op; another run or plan at the path is `integrity_error`.
- `run cancel-prepared --plan <path> --journal <path> --run-id <uuid>` closes a
  local release whose exact run ID matches and whose journal contains only its
  original start. It uses the resume
  lock, appends a terminal `preparation_cancelled` event, and reports
  `cancelled`. Repeating the command is safe. A run with subsequent journal
  activity must use its normal status or reconciliation workflow.
- `run status` (local) validates plan, journal chain and binding and returns
  stable `data.state`; a terminal step failure decides the status even if a
  later observation of another step is ambiguous.

Neither invokes adapters.

### 7.3 Execution engine

Observe/apply semantics are normative in [engine.md](engine.md).
`run reconcile`/`run resume` compose every production adapter (promotion runs
fewer, 10.4).

- `run reconcile` observes and may append observation events, never calls
  `apply`, accepts no write authorization, and is safe to repeat.
  `--reseal-readiness`: engine.md R-1.
- `run resume` reconciles first, then applies only the first unsatisfied step.
  Without authorization it returns `state.nextAction=require_user_action`. A
  zero `--max-wait-seconds` (default) never sleeps or retries.
- With `--authorization`, a `clean_build` non-promotion run about to dispatch
  a fresh archive (not sealed or failed, no unresolved archive attempt, grant
  allows it) first requires `--project-directory` to have the plan's origin,
  exact commit and empty `git status --untracked-files=normal`, else
  `configuration_error` before any journal event. Reconciling an unresolved
  archive attempt skips this; the adapter's source gate still applies.

Observations map to events per engine.md section 1 and O-1. A 429 is
`deferred` (engine.md A-3: at most three dispatches per step per resume, then
`waiting`). A local attempt ID is
not an Apple idempotency key; a throttle during readback or after partial
progress does not prove zero side effects. `aborted_before_write` and
`failed_locally`: 7.4.

`apply_started` is durable before the adapter call. Cancellation is journaled
and resumable. Adapter errors, partial responses, ambiguous timeouts,
regression after success and consistency expiry fail closed with recovery
guidance; unknown remote enum values never approve.

Reconcile hashes a satisfied `validate_artifact` locally before journaling its
fingerprint, which adapters receive on observe/apply and upload and later steps
require. Immediately before an `irreversible` step applies (upload, TestFlight
distribution, Beta Review metadata sync and submission, the three App Store
submission writes, manual release request), the engine reloads the binding and
re-hashes local bytes; missing or changed bytes fail before durable intent. A
promotion taxonomy has no `validate_artifact`, so nothing there requires the
binding.

`SealedEvidence` gives adapters `own` (this step's seal) and `nearest`,
`nearestTuple`, `from` (earlier steps, plan order), never "the most recently
succeeded predecessor". `nearestTuple` takes all keys from one step.

### 7.4 Failure classification

Classes follow engine.md O-1, A-1 (locally repairable is never `failed`) and
A-4.4 (ASC 4xx).

`aborted_before_write` (engine.md A-4, A-4.3) covers e.g. Beta Review metadata
sync before the review-detail PATCH, missing or mismatched TestFlight grants,
and App Store submission/release preflights; after repair a normal `resume`
proceeds, without `run recover-beta-copy`.

A definitely failed archive can retry in the same run (engine.md A-5, A-5.1)
via `run resume` or `release --stage resume` with `--reviewed-archive-attempt`
set to the latest failure's attempt ID (stale or unrelated: `usage_error`),
under a current exact grant for this run and plan, normally the same one. Before
Xcode starts the adapter checks planned origin, commit and clean worktree;
drift closes the attempt as `aborted_before_write` without using an attempt,
except that a plan sealed to an SSH alias host whose origin differs is
`failed` (only a new plan rebinds it). After the third definite failure
(`step_failed`), dispatch needs a new run and grant; the sealed plan is
reusable if its inputs still match.

Export failures: engine.md A-5.2 and 8.5.

### 7.5 Machine state

Stable machine state is `{schemaVersion,runID,planHash,status,currentStepID,
nextAction,journalEventCount,evidence,latestEvidence,retryAfterSeconds,
recoverySuggestion}` with schema `pellar/2.0.0`. `evidence` holds only trusted
`step_succeeded` evidence; `latestEvidence` is the separate latest
observation/attempt domain, never overwrites it, and is cleared for a step by a
successful reseal.

Status values: `ready`, `waiting`, `failed`, `unknown`, `cancelled`,
`completed`. Next actions: `apply`, `wait`, `reconcile`, `require_user_action`,
`none`. Human summaries are not machine-stable.

`run start|status|reconcile|resume` and `release --stage status|reconcile|resume`
also return `agentTasks` (19.1).

## 8. Build, export and upload

### 8.1 Controlled process boundary

Core owns `CommandSpec`, `CommandRunning`, `CommandResult`; no
`swift-subprocess` type appears in Core, plans, evidence or journals, and only
`PellarExecution` imports it (pin: dependencies.md). The runner:

- never invokes a shell or `env`; production adapters use absolute
  executables; PATH is fixed to `/usr/bin:/bin`;
- takes an explicit environment-key allowlist and an absolute normalized
  working directory;
- drains stdout/stderr concurrently: bounded in-memory capture for short
  commands; archive/export stream redacted output to current-user-only
  per-attempt files, log size never failing the process. Evidence keeps each
  log's path, SHA-256, byte count and bounded tail;
- runs an isolated process group; timeout/cancellation requests graceful
  shutdown before forced termination;
- persists only executable basename, argv count and environment key names,
  never raw argv/environment, upload descriptors or signed URLs.

### 8.2 Archive, export, artifact validation

Archive and export pass `-allowProvisioningUpdates` (automatic signing may
create or update profiles, App IDs and certificates; manual signing may
download profiles), disclosed as `provisioningUpdates` in their entries and
TestFlight delivery previews.

`clean_build` checks planned origin, commit and clean tree before Xcode (7.4),
then archives, exports and validates. `prebuilt_adoption` is observe-only and
never spawns archive/export. Both produce evidence for xcarchive, IPA when
required, dSYMs, export-options plist, source commit, bundle/version/build and
`planHash`. If a local read cannot verify adoption or validation, the run is
`unknown`; restore the exact inputs (matching earlier seals) and reconcile.

- A clean archive gets a hash-bound `.pellar-provenance.json` (schema
  `pellar/1.0.0`) only after source verification and `xcodebuild` success;
  prebuilt adoption requires it (failed publication: engine.md A-5.1). Archive
  observation ignores any unverified IPA from a later export. Build mismatch
  recovery points to source settings only when the archive digest and provenance
  match the current plan and archive attempt. Otherwise it requests a check of
  the existing archive and its provenance.
- Export options must not enable `manageAppVersionAndBuildNumber`; the IPA's
  unique root `Payload/*.app/Info.plist` must match archive and plan identity.
  Inspect the build number of the main app and standard embedded app and
  extension containers (`PlugIns`, `Extensions`, `Watch`, `AppClips`, and macOS
  equivalents) in the archive and IPA against the sealed build.
  Export options and each `Info.plist` are read up to 1 MiB.
- Enumeration errors fail closed. Symlinks must resolve inside the artifact
  root, and their root-relative target enters the tree hash; dangling or
  escaping links fail.
- An archive retry (7.4) reruns build phases and signing updates; the
  crash-symbol gate (8.7) checks the final archive's debug IDs.
- No adapter edits project files. Clean archive passes
  `CURRENT_PROJECT_VERSION` = plan build on the `xcodebuild` command line and
  keeps package plugin validation; an untrusted plugin with no partial
  artifact yields a local failure naming the plugin and the repair (retry:
  7.4). Prebuilt adoption changes no build settings.

### 8.3 Build Upload API

Upload uses the ASC Build Upload API, only under authorization bound to
`planHash` and the journal-bound IPA SHA-256.

1. `POST /v1/buildUploads` for the exact app, marketing version, build and
   IOS platform;
2. `POST /v1/buildUploadFiles` reserves the IPA and returns operations;
3. each operation uses exactly the descriptor's HTTPS URL, method, headers,
   offset and length; operations must be unique, contiguous, positive and
   cover the whole IPA;
4. `PATCH /v1/buildUploadFiles/{id}` with only `uploaded=true`; the SHA-256
   stays in local evidence (`checksum_sha256`);
5. reconcile `buildUploads` state and its real build relationship.

The pre-signed transport gets no JWT token provider; signed URLs and header
values never enter evidence. Control requests use the 30-second default
timeout; data-plane operations a per-request timeout (default 30 minutes)
that must be finite and positive. Evidence records the real Build Upload and
file IDs, checksum, operation count/status, attempt ID and seam status; a
local attempt UUID is never used as an upload ID.

ASC exposes no remote binary SHA, so the postcondition
`build_upload_correlated_to_authorized_attempt` proves correlation, not byte
equality. It requires `build_upload_id` (a real resource ID),
`remote_identity_kind = "build_upload"` and `correlation_strength`
`exact_build_upload_id` or `explicit_authorized_adoption`.

The exact ID from the seam, kept in attempt evidence, is required. After an
ambiguous write with no ID, any same app+marketingVersion+build resource stays
`unknown` however late it appears. With no candidate visible, reconcile waits
only until the fixed deadline `apply_started + 5 minutes`, then is `unknown`
until the exact ID or exact-ID adoption. Duplicates, missing marketing
version/build/platform, identity/linkage disagreement and unknown states are
`unknown` with `require_user_action`.

Explicit adoption of an exact pre-existing Build Upload ID (grant bound to
plan hash and IPA SHA-256) reuses that identity without proving bytes, and
only with no unresolved attempt; an existing `apply_started` stays `unknown`
until reviewed recovery restores the exact ID. With recorded upload ID, file
ID, IPA digest and original grant, resume can finish the same file once ASC
returns that app-scoped reservation and matching `AWAITING_UPLOAD` file after
the consistency window (fresh PUT descriptors or commit of uploaded parts),
never reserving again.

Refusals follow engine.md A-4.4 (create; file reservation records
`reserve_definitively_rejected`). A 409 on create names the repair from
Apple's code: `ENTITY_ERROR.RELATIONSHIP…` refuses the plan's app (fix key
access or make a new plan); any other 409: list the app's Build Uploads for
that version/build, then adopt this release's exact ID and resume, or make a
new plan with a higher build. A repeated reservation refusal names a new plan
(higher build if Apple keeps the Build Upload).

Trusted upload evidence feeds later observations and processing, so reconcile
refetches the same Build Upload ID rather than treating it as a pre-existing
build. `PROCESSING` is eventually consistent. `COMPLETE` needs a real related
Build with known processing state: `VALID` succeeds, `FAILED`/`INVALID` fails,
missing or new states are unknown.

The replaceable fallback `/usr/bin/xcrun altool` (absolute, no shell) is
`live_verification_pending`; spawn/configuration/validation failures are
explicit `unknown` configuration evidence and never mark it operational.

### 8.4 Xcode export reservations

Xcode 26 may create an empty `AWAITING_UPLOAD` Build Upload even with
`destination=export`. The export adapter takes the ID from
`ContentDelivery.log` into a protected sidecar (schema `pellar/3.0.0`) bound
to the plan, export attempt UUID and IPA SHA-256, all carried through
artifact-validation evidence.

- The sidecar is named by plan hash. Before Xcode starts, each export
  atomically replaces it with a pending marker for the attempt; success
  atomically replaces that with an outcome bound to the IPA SHA-256 and the
  exact reservation ID or explicit no-reservation, so no attempt inherits an
  old reservation or IPA.
- Reads use one `O_NOFOLLOW` descriptor, checking file type, owner, private
  mode and size first.
- The upload template exposes the ID as `binding.adoptExistingBuildUploadID`
  for exact approval, but the sidecar is authoritative: `upload` re-reads it
  in the apply-authorizer and seals ID, export attempt and IPA SHA into
  `apply_started`. A missing, unreadable or mismatched binding stays
  recoverable with no intent recorded; later drift cannot reinterpret a
  durable attempt. Without a sidecar, adoption is the 8.3 path.
- Before reserving, the uploader refetches the ID and requires the same
  marketing version, build, `IOS` platform, `AWAITING_UPLOAD`, no linked
  build and (when reported) the same app, with no second
  `POST /v1/buildUploads`; any other reservation stays `unknown`.

`ContentDelivery.log`, if present, must hold exactly one distinct complete
`Received buildUploads ID:` value. Timestamp/level prefixes are allowed; the
trimmed value after the colon must be 1–128 ASCII letters/digits/hyphens.
Records must be complete, colon-delimited and LF/CRLF-terminated; repeated
identical IDs are fine. Empty/unrelated logs, malformed or unterminated
records and conflicting IDs are unknown; a valid prefix of a malformed token
is never an ID.

Xcode 27 local-only export may omit the log; absence alone seals nothing.
Explicit no-reservation requires: exit success, `EXPORT SUCCEEDED`, one
`destination=export` / `method=app-store-connect` options record with
`generateAppStoreInformation=false`, an ordered successful IPA pipeline with
the App Store information step explicitly skipped, empty software-service and
critical logs, and no reservation/upload indicators in the complete bounded
log set. Unreadable, missing, truncated, remote or conflicting evidence is
unknown.

### 8.5 `run recover-export`

`run recover-export` repairs only the outcome sidecar of the unresolved
successful export attempt; it calls neither ASC nor Xcode and writes no plan
or journal.

For a nonzero exit, normal `resume` can close an unresolved export when the
verified original stdout/stderr show Xcode rejected the exact planned archive
or export-options file as missing before distribution. It requires the
matching pending sidecar, an IPA proven absent at failure and at recovery, and
unchanged sealed archive, dSYM and export options; an empty ASC listing does
not prove no reservation. The fresh export reuses the sealed archive.

- After export succeeds, the adapter hashes the IPA and snapshots the
  distribution bundle; accepted and unknown results keep
  `xcode_export_artifact_sha256`, `xcode_export_distribution_manifest` and
  `xcode_export_distribution_sha256` when bytes read safely. The manifest
  (schemaVersion `pellar/1.0.0`) has planHash, exportAttemptID, the
  normalized directory, contentDeliveryPresent and sorted files with
  name/bytes/sha256; its digest is SHA-256 of the canonical manifest. It
  includes every top-level regular file, empty logs too, up to 64 files, 8 MiB
  each, 64 MiB total, all owned by the current user; symlinks, nested
  directories and unstable reads are rejected. Log contents are not
  journaled.
- Recovery needs an unresolved attempt with its pending marker, and validates
  the journal chain, recorded stdout/stderr hashes and lengths, export
  destination and sealed archive/dSYM/export-input hashes.
- The current manifest and digest must equal the original completion evidence
  first. The bundle path comes only from the verified stderr snapshot and the
  outcome from those bytes, so changed files, ContentDelivery or bundle cannot
  reinterpret the attempt. A completed sidecar must match the snapshot's
  reservation ID or absence; capture must match the original IPA bytes.
- Pending recovery requires the original IPA digest and rejects replaced
  bytes even with matching identity. Missing original distribution evidence
  rejects recovery (current logs cannot substitute). With a manifest but no
  IPA digest, only an existing completed sidecar proves unchanged output.
  Completed sidecars never override a journaled digest. A crash before
  completion evidence returns leaves nothing recoverable.
- Recovery never reruns export or picks a remote ID. It returns
  planHash/runID/exportAttemptID/artifactSHA256/buildUploadID and
  `nextAction=reconcile_with_original_tool`.

### 8.6 Capability status of the build path

Build-path capabilities report `implemented`, not `production_verified` (22.2).

### 8.7 Crash-symbol gate

Optional top-level plan field `crashSymbols`:

```json
"crashSymbols": {
  "provider": "sentry",
  "organization": "example-org",
  "project": "sample-ios",
  "regionURL": "https://us.sentry.io"
}
```

- Sealed by `release --stage prepare` from the registry descriptor; a
  `plan create` draft may carry it directly.
- Without `crashSymbols` there is no Sentry lookup. With it, receipt at the
  exact organization/project/region is required (Apple symbol delivery does
  not count), and archive passes `SENTRY_ORG`, `SENTRY_PROJECT`, `SENTRY_URL`
  build settings. No token is put in build arguments or logs.
- `organization` / `project` are lowercase slugs
  (`[a-z0-9][a-z0-9_-]{0,63}`); `regionURL` is the origin
  `https://sentry.io` or `https://*.sentry.io` (no path, query or userinfo).
  `PlanSchemaShape` rejects unknown nested keys. Not allowed with a promotion
  predecessor.
- At `validate_artifact`, after artifact validation, each archive
  `dSYMs/*.dSYM` goes through `xcrun dwarfdump --uuid`; every slice's
  lowercase debug UUID must be at the provider:
  `GET {regionURL}/api/0/projects/{org}/{project}/files/dsyms/?debug_id=`
  with an `org:ci` token.
- Token: Keychain generic password, service
  `com.pellar.<provider>.<organization>`, account `pellar`, registered with
  the secret vault before the request is built.
- Gated `validate_artifact` `requiredEvidence` adds `crash_symbols_provider`,
  `crash_symbols_project`, `crash_symbols_debug_ids`.
- Outcomes (only satisfied reaches `upload`):
  - all present → `satisfied`, recording provider, `org/project` and every
    UUID;
  - some missing → `waiting` (`eventually_consistent`,
    `retryAfterSeconds: 300`), naming the UUIDs and a
    `sentry-cli debug-files upload` command;
  - no dSYM, unreadable UUID, missing token, 401/403, other HTTP status,
    non-array response or network error → `unknown`, with recovery text by
    cause (`transport_error`: retry `reconcile`; `configuration_error`:
    restore the token; `authentication_error`/`authorization_error`: replace
    a token invalid or lacking `org:ci`; `remote_state_error`: provider
    problem; unreadable UUID: restore the archive). Non-200 errors carry
    `details.httpStatus`. These codes never become envelope error codes.
- Each `reconcile` rechecks IPA bytes and Sentry. For a step sealed
  `satisfied` (provider, `org/project`, UUIDs), any "cannot check" result
  returns the byte-identical sealed `satisfied` and appends nothing; only a
  definitive missing UUID (`waiting`) makes the engine record `step_unknown`
  ("previously satisfied … no longer definitive"). UUIDs are queried one by
  one; the first failed query stops the loop, but an earlier confirmed
  missing UUID wins. Cancellation (`CancellationError`,
  `URLError.cancelled`) bypasses the fallback as `CancellationError`
  (`run_cancelled`). IPA byte changes are still caught by checksum.
- Pellar never uploads symbols.

## 9. Release authorization

### 9.1 Authorization artifact

`--authorization` names one canonical JSON artifact, schema `pellar/3.1.0`
(the only accepted schema).

- Top-level keys exactly `schemaVersion`, `planHash`, `runID` (canonical
  lowercase UUID), `authorizations`. Validation requires `--journal`: its first
  event is `run_started` and every event matches the artifact's run ID and plan
  hash; apply rechecks this.
- Entry keys exactly `authorizationID`, `action`, `stepIDs`,
  `confirmationText`, `authorizedAt`, `expiresAt`, `binding`.
- Actions: `archive`, `export`, `upload`, `assign_beta_groups`,
  `sync_beta_review_metadata`, `submit_beta_review`,
  `submit_app_store_review_flow`, `request_app_store_release`,
  `cancel_blocking_review_submission`, the store metadata authoring set
  `create_app_store_version`, `bind_app_store_build`,
  `set_app_store_release_schedule`, `sync_app_store_localizations`,
  `sync_app_store_listing`, `sync_app_store_review_detail`,
  `set_export_compliance`, `sync_app_store_screenshots`, and
  `configure_phased_release`.
- Entries follow plan order; authorization IDs and step IDs are unique; times
  are valid and current; each action binds its exact canonical step set. Each
  internal/external assignment has its own single-step grant. The App Store
  submission action binds exactly create submission, add item and submit
  (11.2).
- `confirmationText`: the exact nonempty prompt displayed immediately before
  confirmation, at most 16 KiB. Its digest, recorded with durable apply intent,
  binds the intent to that text, not proof the prompt was shown or truthful.
- Binding keys are action-specific; any other key is `integrity_error`:
  - upload: exact journal IPA SHA-256 (plus `adoptExistingBuildUploadID` for
    reservation/adoption, 8.3–8.4);
  - TestFlight (assignment, Beta Review): exact plan hash, Build Upload ID,
    build ID and canonical target IDs;
  - Beta metadata sync: additionally
    `metadataSHA256 = SHA256(canonical testFlight intent)`;
  - App Store submission: exact readiness snapshot, policy hash, manual gates,
    pre-create baseline submission IDs/adoption choice, first-production
    acknowledgement when required (11.1), the journal-sealed terminal
    TestFlight step/build/evidence-hash reference embedded in the snapshot, and
    optional `readinessSealSHA256` (11.2);
  - manual release: exact version/upload/build/submission IDs, policy hash, and
    side-effect/no-automated-rollback acknowledgement;
  - `cancel_blocking_review_submission`: the exact submission ID;
  - store authoring: the narrowest set identifying the write. A localization
    grant may not name a locale absent from the sealed plan, and its
    `metadataSHA256` must equal the digest of the plan's own copy (binding the
    covered fields). If any listing entry names the app, the grant also binds
    `listingTargets` (the observed `app_info` ID and each existing
    `locale.<planned locale>` row ID) and `listingCreateLocales` (the sorted
    list of named locales to create, including an empty list for updates only).
    The authorization template leaves both null until the listing has been
    observed. A sealed listing step is omitted from the template, including
    when the first observation already matched the requested copy. Plans
    without names keep the existing binding.
    `set_export_compliance` carries the plan's declaration.
- Store-authoring grants naming an App Store version or build are rechecked at
  apply against the IDs sealed by preceding journal steps (full and promotion
  runs); artifact consistency alone is not authority.
- Lifetimes (engine.md G-2): ASC write grants have a seven-day original-window
  ceiling (`archive`/`export` excepted). Submission and manual-release grants
  have a positive lifetime ending at most 24 hours after `authorizedAt`.
- `integrity_error`: unknown schema/action/field, irrelevant nonnull binding
  fields, duplicate or noncanonical values, a changed artifact, future/expired
  authorization, secret material, JWT-like values, query-bearing HTTPS URLs.
  The file must be absolute/normalized, is opened with `O_NOFOLLOW`, and must be
  a regular current-user file, `0600` or stricter, at most 1 MiB. Programmatic
  construction passes the same checks; malformed JSON cannot process-trap.

### 9.2 Apply gate

The gate rechecks the exact binding immediately before apply. Expiry is
enforced through the first `apply_started`; after a multi-step App Store
submission flow durably consumes a grant, later steps may finish after expiry
only with the same authorization ID, entry digest, schema, action and step set.
`apply_started` records `authorization_id`, schema, action, step set, canonical
entry digest and confirmation-text digest. A dangling attempt is reusable only
with identical authorization identity/binding and persisted replay safety;
changed or missing authorization returns `require_user_action`. The public CLI
always installs the strict artifact gate and never invents an authorization ID
(library composition: engine.md G-1). A same-run local retry (7.4) passes the
gate for its new attempt.

### 9.3 `run authorization-template | authorization-validate`

- `run authorization-template`: local, deterministic, no ASC call or journal
  write, `acceptedAsAuthorization=false`, schema `pellar/3.1.0`. Reports exact
  step sets, values taken only from each action's predecessor evidence,
  `requiredReviewFields` (fields needing direct user confirmation), all planned
  `authorizations`, and from the journal projection `currentStepID` (nullable),
  `status`, `nextAction`, plus `testFlightDelivery` (9.4).
- `run authorization-validate`: the full strict file and semantic checks used by
  resume, no remote or apply call. Returns
  `{valid,schemaVersion,planHash,authorizationCount,actions,authorizations[]}`,
  each summary `{authorizationID,action,stepIDs,confirmationSHA256}`, never raw
  confirmation text.

Prefill: `set_export_compliance` templates carry the plan's
`usesNonExemptEncryption` (`null` when undeclared). `app_store_submission`
templates carry `finalStorefrontPreview` (11.1) and `readinessSealSHA256`
(11.2).

### 9.4 TestFlight delivery conversation scope

`testFlightDelivery` never permits `apply`. TestFlight-only plans with exact
target groups and only supported delivery actions return `available=true`,
`confirmationMode=one_confirmation_for_this_testflight_run`, `scope`,
`scopeSHA256`, `endCondition=planned_testflight_groups_available` and
instructions. The scope holds planHash, runID, app, release, sourceCommit, the
full non-secret TestFlight intent (including localized What to Test) and
ordered action names. Mixed App Store plans, absent targets or unsupported
actions return `available=false` with a reason.

One confirmation of that scope (stated expiry, default seven days) may back the
run's distinct exact step grants; no future build, App Store write or customer
release is in scope. A `require_user_action` caused only by a missing step grant
may be resolved from valid retained delivery consent; missing evidence cannot.
Per-step validation, evidence and replay protection are unchanged. A consent
record is never passed as `--authorization`. Procedure:
[consent reference](../Skills/pellar/references/consent.md) §3.

### 9.4.1 Exact existing-build selection

`release --project <id> --channel app-store --stage prepare --existing-build
<ASC-build-id>` reads that build, `/builds/{id}/app` and its
`preReleaseVersion`; owning App and Bundle ID, version, platform, build number,
upload date, explicit unexpired state, VALID processing and APP_STORE_ELIGIBLE
audience must agree. The identity is sealed in plan-only `remoteBuild`, which
cannot coexist with a predecessor or local crash-symbol validation claim.
Workspace `source`/`artifact` are not provenance: evidence records
source/artifact provenance `not_observed` and TestFlight provenance
`not_claimed`; no upload ID or IPA hash is invented. Plans require the
`remote_build_provenance_accepted` manual gate.

The read-only first step `adopt-remote-build` (`adopt_remote_build`)
revalidates the immutable ASC identity; only adoption and App Store steps exist.
Readiness and dispatch re-read the build by ID. In this mode only,
`testFlightTerminalEvidence` is a selection reference:
`sourceStepID=adopt-remote-build`, `buildID` the selected ID, `buildUploadID`
absent, `sealedEvidenceHash` binding the selection; it asserts no TF approval.

### 9.5 Runtime review credentials

`pellar plan setup-review-logins` validates the plan, displays App, plan hash,
account name and Keychain locator, asks for `save`, then reads one password
from a TTY with echo disabled (mechanism: `docs/dependencies.md`). No password
option, stdin or file input. It never changes the plan. Existing items are
skipped unread; `--replace` preserves access permissions. A new item trusts only
`/usr/bin/security`, disclosed before confirmation. Oversized values are refused
before storage; cancellation or failure keeps earlier saved items. Under
`--json`/`--non-interactive`, required input returns `interaction_required`
without writing that item. Success data: `planHash`, `stored` and `skipped`
service arrays, `complete:true`; it does not prove credential validity,
sign-in or release authorization.

Locators are Keychain-only typed services `com.pellar.review.<bundle-id>`,
account `pellar`. The value is strict JSON with exactly `name` and `password`,
at most 16 KiB; `name` must equal the plan-bound `demoAccountName`, so a swapped
item fails before any write. Values are registered with `SecretVault` before
adapter or network use. Runtime reads use `/usr/bin/security`
(`docs/dependencies.md`) through a private bounded pipe; remembering access
trusts `/usr/bin/security`, so any process of the user can then read the item
without a prompt. A lookup result (including denial) is reused only within one
CLI process; runtime reads change no Keychain item, permission or value.

Credentials are redacted at any length; short ones are never rejected as a
configuration fault. Values under eight characters are redacted only at token
boundaries, never inside a longer identifier, hash or key. A value containing
`[REDACTED]` is unparseable.

`submit-beta-review` resolves the locator during observation, after the grant
check and before durable intent; an unavailable or malformed locator returns
`unknown` with a resumable recovery path.

## 10. TestFlight

### 10.1 Beta-group discovery

`beta-groups list` uses the app-scoped endpoint, authoritative even when items
omit app relationships (any returned must agree). `beta-groups show` fails
unless the official relationship is exactly the expected app. Both are GET-only.
Each group:

```json
{
  "id": "group-id",
  "appId": "app-id",
  "appScopeEvidence": "request_path",
  "name": "Sample Internal",
  "isInternalGroup": true,
  "hasAccessToAllBuilds": true,
  "audience": "internal",
  "distribution": "automatic",
  "planEligibility": "eligible",
  "planBlocker": null
}
```

Reads also return `configuration` and `publicLink` (15.1).

- `appScopeEvidence`: `request_path` for list, `response_relationship` for show
  (relationship validated); they are not equivalent.
- `isInternalGroup`, `hasAccessToAllBuilds`: raw optional fields. `audience`
  is `internal|external` only when `isInternalGroup` is known; `distribution` is
  `automatic` for an internal group with access to all builds and `manual`
  for an internal group with explicit `hasAccessToAllBuilds=false` or an
  external group with false or absent access. Other shapes return `null`.
- Automatic internal and manual external groups return
  `planEligibility=eligible` with `planBlocker=null`. Manual internal groups
  return `planEligibility=unsupported` and
  `planBlocker=unsupported_internal_manual_assignment`. Ambiguous attributes
  return `unknown` with `planBlocker=ambiguous_official_group_attributes`.
  Only eligible groups enter release plans.

### 10.2 Distribution and Beta App Review semantics

- Observation starts from the journal's `build_upload_id` and
  `remote_build_id`, refetches that Build Upload, requires its build
  relationship to match and revalidates plan version/build. Expired/invalid
  builds fail; external groups and Beta Review also require
  `buildAudienceType=APP_STORE_ELIGIBLE`.
- Each planned group binds app, audience and distribution mode; reads validate
  `isInternalGroup`, `hasAccessToAllBuilds`, app relationship and unique build
  linkages. Internal automatic distribution observes build visibility without
  an assignment write. Manual external groups use
  `POST /v1/betaGroups/{id}/relationships/builds`, skipping present linkages.
  ASC has returned HTTP 422 for this POST on manual internal groups.
  Release delivery rejects that combination before dispatch. Its
  `assign_beta_groups` grant covers only the planned external IDs.
  Completion requires visibility in every planned group. Independent assignment
  via the build's group relationship requires a separate plan (16.4).
- After partial results, a bound proof permits finishing missing
  relationships; an uncorrelated Beta submission stays unresolved.
- Beta review states: `WAITING_FOR_REVIEW`/`IN_REVIEW` wait, `APPROVED`
  succeeds, `REJECTED`/expired fail, duplicate or new states are unknown.
  Approval gates external assignment at plan validation and in terminal
  evidence rules.
- ASC returns `submittedDate: null` on real submissions, including approved
  ones; `submitted_at` holds the reported date or the frozen marker
  `not_reported_by_asc` (not a date).
- Resources: contact, notes and demo account in `betaAppReviewDetails`;
  What-to-Test in `betaBuildLocalizations`; `POST /v1/betaAppReviewSubmissions`
  carries only the build relationship. Every existing `betaAppLocalization`
  needs a non-empty description before submit.
- Demo access: readable `demoAccountName` must equal
  `testFlight.reviewAccess.demoAccountName`; observation resolves no credential;
  the password is write-only, never compared or persisted. Demo access false:
  both login fields are PATCHed to JSON null and read back cleared. True: the
  plan holds only the locator (9.5).

### 10.3 Beta Review metadata and submission steps

Two independently authorized steps:

1. `sync-beta-review-metadata` / `sync_beta_review_metadata` writes contact,
   notes, demo-login fields and localized What-to-Test, reads every non-secret
   field back and seals `review_metadata_observation=nonsecret_fields_matched`.
2. `submit-beta-review` / `submit_beta_review` creates or observes the build's
   review submission; it never edits metadata.

Changing copy, plan or build invalidates the metadata grant (`metadataSHA256`,
9.1). Immediately before the POST, submission re-reads all planned non-secret
fields and the complete What-to-Test locale/text set; subset equality fails and
drift is terminal. If a build beta detail omits or nulls its build linkage, the
client reads the detail's official build relationship; only a matching `builds`
linkage establishes identity, and a present included linkage is never replaced.

An already `APPROVED` submission seals without grant, credential lookup or
POST; it does not imply group assignment. Metadata may still converge after
approval under its own grant. During `WAITING_FOR_REVIEW`/`IN_REVIEW`,
mismatched metadata waits and no PATCH is sent.

### 10.4 Promotion plans (post-upload)

A **promotion plan** is an immutable plan with one extra immutable field,
`predecessor`, and this taxonomy:

```
adopt-predecessor-build → [distribute-internal-testflight] → [sync-beta-review-metadata] → [submit-beta-review] → [distribute-testflight] → [App Store tail]
```

- `predecessor` is derived, never authored: `plan create` sets it only from a
  sealed predecessor plan + journal (`--predecessor-plan`/
  `--predecessor-journal`); a draft containing it fails as an unknown key; it is
  absent from other plans' canonical JSON.
- Binding `{planHash, runID, stepID, evidenceSHA256, buildUploadID, buildID,
  artifactSHA256}` plus optional `testFlightTerminal`: the predecessor's plan
  hash, run ID, the sealed step that proved the remote build, the SHA-256 of
  that step's `step_succeeded` evidence, and remote/local identities.
  `predecessor.planHash` must differ from the plan's own hash.
  The predecessor plan must be `pellar/1.0.0`, gets the strict shape/key/secret
  checks, and is read, never executed.
- `predecessor.testFlightTerminal` (optional) is the predecessor's sealed
  TestFlight terminal step, located from its journal at plan creation; App
  Store readiness reads it instead.
- A promotion must promote at least one TestFlight or App Store action. The App
  Store tail is the full-run composition (same step IDs, evidence, grants).
  Only adoption, TestFlight, Beta Review and App Store adapters are registered;
  no archive, export, validate-artifact, upload or build-processing step or
  adapter is reachable.

`adopt-predecessor-build` is observe-only. Postcondition
`predecessor_build_identity_verified` requires, in order: the sealed
predecessor documents reproduce the plan-bound identity and agree on
app/marketing version/build; the Build Upload still resolves to the build with
matching platform/version, `processingState = VALID`, not expired. Sealed
evidence (IDs, digests and frozen constants only): `predecessor_plan_hash`,
`predecessor_run_id`, `predecessor_step_id`, `predecessor_evidence_sha256`,
`build_upload_id`, `remote_build_id`, `artifact_sha256`,
`correlation_strength` (frozen `sealed_predecessor_build_upload_id`),
`remote_binary_equality` (frozen `not_provable_by_asc`; `artifact_sha256` is
never a verified remote checksum), `testflight_terminal_step_id`,
`testflight_terminal_evidence_sha256` (sentinel `none_sealed_by_predecessor`
without a terminal; a chained promotion refuses it as a step ID). This evidence
feeds the TestFlight tail as `wait-for-build-processing` does in a full run.

Failures: missing or wrong predecessor inputs, a non-reproducing digest or an
ASC identity mismatch are `unknown` + `require_user_action` (resumable); an
expired or `FAILED`/`INVALID` build is a terminal step failure. At the command
surface, absent or unreadable predecessor input is `configuration_error` (78);
an unsealed or unusable predecessor ledger is `integrity_error` (81).

### 10.5 `run recover-beta-copy`

Explicit reviewed recovery of an unresolved `sync-beta-review-metadata` intent
in the original run, using existing locale PATCHes only. Normal resume does the
same when the compound step and original grant are provable.

- Accepts only the same unexpired grant ID, action, binding digest,
  confirmation digest, schema and step set recorded by the attempt.
  `authorization_binding_sha256` covers the whole entry, including
  `authorizedAt`/`expiresAt`. The attempt must still be unresolved; earlier
  success or a deferred attempt cannot reopen it.
- Before each PATCH and before appending, the journal is reloaded and the same
  intent, grant and expiry rechecked; the append binds to that journal head
  (filesystem compare-and-swap). Nothing migrates to another run.
- Preconditions: build VALID and eligible with no active/rejected/unknown or
  duplicate review; app-level non-secret fields already match; any unobservable
  password write has definite acceptance evidence; Beta descriptions complete;
  each intended locale has exactly one existing non-empty ID (otherwise no
  writes).
- PATCHes only differing What to Test on those IDs; never creates
  localizations, updates review detail, reads Keychain, sends a password,
  submits or assigns. Full readback must converge.
- Appends `apply_accepted` on success or `step_unknown` otherwise.
- If the run was cancelled, resolved or deferred meanwhile, returns
  `interaction_required` with `recovery_state`, `recovery_evidence` (including
  `copy_patch_count`) and `recovery_message`, preserving the newer journal.
  Corruption, missing files or persistence failures keep their own error class
  with the same evidence.

### 10.6 `beta-review show | status`

- `beta-review show`: current app-level contact, notes and demo identity, each
  beta app localization's description presence, and with `--build` that build's
  What to Test. Only `demoAccountPasswordPresent` is reported.
- `beta-review status <buildId>` reads `betaAppReviewSubmissions` directly,
  independent of plan or metadata. `data`:
  `{ "buildId": string, "submissionId": string|null, "reviewState": string|null, "submittedDate": string|null, "isSubmitted": bool, "isTerminal": bool|null, "isApproved": bool|null }`.
  Empty readback: `reviewState` `NOT_SUBMITTED`, the three booleans `false`,
  submission fields null. This describes the current read and cannot settle an
  ambiguous submission in a journal. `WAITING_FOR_REVIEW`/`IN_REVIEW`: non-terminal, not
  approved; `REJECTED`: terminal, not approved; `APPROVED`: terminal, approved.
  Unknown/missing state keeps the raw value with null derived fields. A
  submission lacking a `builds` relationship to this build, a mismatch, or
  multiple submissions is `remote_state_error`.

### 10.7 `builds health`

Verifies the build's app, then GETs
`/v1/builds/{id}/metrics/betaBuildUsages` and the app's crash and screenshot
feedback with `filter[build]` (sparse fields exclude email/comment; only counts
and pagination are output).

- Output: `observedAt`, app/build identity, usage points and pagination,
  `usage.summary`, separate `testerSubmittedFeedback`, limitations,
  `releaseDecision: "not_assessed"`.
- Usage is requested without query parameters (the API rejects `limit` without
  grouping/filtering); unexpected usage pagination fails closed; `--limit`
  bounds feedback only; Apple's returned window is kept.
- A summary needs exactly one complete point with valid dates and nonnegative
  integer counters; missing values stay null, never zero; points are not summed.
  Crash events per 100 sessions requires complete counters and a positive
  denominator and is not a crash-free percentage.
- Feedback counts are build-wide and independent of usage; incomplete lists are
  lower bounds; an inaccessible endpoint is an error, not zero.

## 11. App Store submission and release

### 11.1 Readiness

`check-app-store-readiness` resolves exactly one AppStoreVersion by app,
marketing version and platform, then revalidates the Build Upload/build
relationship, APP_STORE_ELIGIBLE/VALID, release type, metadata, localized
screenshot/preview assets, `whatsNew`, review contact, export compliance and
phased release. `appVersionState` wins; `appStoreState` is used only when it is
absent.

For a proven parent version, an explicit `data: null` or HTTP 404 from the
phased-release related resource proves no configuration; missing data,
malformed resources, permission or transport errors do not. A present
configuration blocks a plan with phased release disabled.

Manual gates: agreements/tax/banking, content rights,
`final_storefront_preview`, `first_production_submission`,
`review_demo_credentials_configured`, resolved non-exempt encryption. If another
same-platform version is READY_FOR_DISTRIBUTION, READY_FOR_SALE,
REPLACED_WITH_NEW_VERSION, REMOVED_FROM_SALE or DEVELOPER_REMOVED_FROM_SALE,
`first_production_submission` is dropped from the sealed gates, evidence records
`first_production_submission=not_first` and `earlier_released_version`, and
`firstProductionSubmissionAcknowledged` is not used. Unproven: the gate stays.

The snapshot hash covers non-secret storefront content: selected localization
IDs and metadata; each screenshot/preview asset ID, delivery state and source
checksum; review contact/configuration (no credentials); build/export
compliance; release policy; phased state. It sorts by asset ID, ignoring display
order. Required media must be `COMPLETE`. App Clip readiness uses the dedicated
version relationship and binds its optional identity (absent fields omitted).

`storefront_manifest` (schema `pellar/1.0.0`) in readiness evidence lists per
locale the localizationID and copy fields, and per display type the setID,
count, asset IDs in Apple list order and file names. It is evidence, not a
binding. The `app_store_submission` template exposes it as
`finalStorefrontPreview` (`source`, `readinessSnapshotHash`, `manifest`,
`copyForward` when present).

Seals also carry `appSettingsHash` and `storefront_manifest.appSettings`
(`observed`: the AppInfo ID, listing locale IDs, names, subtitles, privacy
policy URLs, the age-rating declaration and ID, and complete
`territoryAgeRatings`); drift blocks submission (11.2). AppInfo lifecycle state
is not hashed. Legacy snapshots without the hash keep their bytes and do not
attest to these settings.

Age rating: missing/null required boolean and frequency answers are
`age_rating_unanswered.<field>`, invalid shapes or frequencies
`age_rating_invalid.<field>`; `socialMediaAgeRestricted` is required when
socialMedia is true; optional Kids/GRAC/URL/override fields are not. Empty or ambiguous territory/listing evidence is not ready. Ratings
come from the territory relationship, not the deprecated AppInfo field.
`apps age-rating` also returns `questionnaireIssues`, `territoryAgeRatings`,
`definitionsURL` and a public-API-only `verificationScope`. `portalOnlyChecks`
records regulated medical device status as `not_verified_by_public_api` with
source and owner action. Apple error observations keep only local code, HTTP
status and allowlisted ASC identifiers/pointers.

Settings inventory (`settings list | gaps | diff`; scope and maintenance:
`docs/api-coverage.md`). `list`/`gaps` declare no credential access,
`currentValues=not_read`, `applicability=not_evaluated`,
`releaseReadiness=not_evaluated`, report a cold-cache public ZIP fetch in
`networkRequests`, call no account API, and report `specificationPinned=false`
when read from a newer fully matching file. `settings diff` needs at least one
of `--spec`/`--help-html`; it reports `coverageReviewRequired` (always true
while `baselineSpecificationPinned=false`), `authorized=false` and provenance
`local_input_not_authenticated_as_Apple`; `--check` turns review-required drift
into `interaction_required` with the report in `error.details`. Inputs update
nothing; unsupported references and ambiguous help shapes fail explicitly.

Reseal (engine.md R-1): `run reconcile --reseal-readiness` appends a
`step_succeeded` with `superseded_readiness_evidence_sha256` only if no later
step has `apply_started` and `app_store_version_id`, `build_upload_id`,
`remote_build_id`, `platform`, `marketing_version` and the TestFlight terminal
step/evidence hash are unchanged.

### 11.2 Review submission

Sealed success evidence is not rewritten by expected forward version
transitions, but each pending write checks its own state precondition;
storefront or identity drift fails before the write. Three observe-first
writes:

1. `POST /v1/reviewSubmissions`;
2. `POST /v1/reviewSubmissionItems` for the exact AppStoreVersion;
3. `PATCH /v1/reviewSubmissions/{id}` with `submitted=true`.

All revalidate one `AppStoreSubmissionAuthorization` bound to
plan/version/platform/Build Upload/build plus the 9.1 binding. Terminal
TestFlight evidence comes from `distribute-internal-testflight` or
`submit-beta-review` (or `predecessor.testFlightTerminal`); missing or
mismatched evidence blocks readiness and grant minting
(`testflight_terminal_evidence_missing_or_mismatched`).

`readinessSealSHA256` is the SHA-256 of the current readiness `step_succeeded`
evidence (including `storefront_manifest` and the superseded digest). Bundle and
adapter require it to equal the current seal; omitting it is accepted only for
the run's first seal. With `storefront_manifest`, the adapter compares the live
manifest item by item, including order. Storefront, app-settings or binding
drift blocks the write; after a reseal, grants for the old seal fail and a new
grant comes from the new template.

A 201 ID is exact evidence and is passed to the item and submit writes. Without
it, create-timeout correlation accepts only one uniquely new ID relative to the
durable baseline; zero or several stay unknown. Item creation must read back
item and version as READY_FOR_REVIEW before submit. Success requires the
submission's state, not `submittedDate` (20.2).

A rejected submission holds its version in `UNRESOLVED_ISSUES` and new items get
409 (20.1); the run reuses it, so an adoptable submission is not a blocker.
`cancel-blocking-review-submission` (own step, own
`cancel_blocking_review_submission` grant) cancels one the operator will not
reuse; with nothing blocking it is a no-op sealing `none`. Only
`UNRESOLVED_ISSUES` blocks: `READY_FOR_REVIEW` is adopted and
`WAITING_FOR_REVIEW`/`IN_REVIEW` are with Apple. The cancel write is unverified
(20.4). A submission is never created before its item is guaranteed to attach
(20.3).

### 11.3 Review and release

ReviewSubmission, ReviewSubmissionItem, AppStoreVersion and phased-release
states are separate evidence domains. Rejections/issues fail; in-review states
wait. `DEVELOPER_REJECTED` ends the submission
flow (a rejected version is where resubmission starts, 20.2). If the plan
requires phased release, a missing/deleted/unknown resource cannot satisfy
final release.

Manual release applies only to PENDING_DEVELOPER_RELEASE and needs a separate
`AppStoreReleaseAuthorization` (9.1) bound to the COMPLETE submission and
ACCEPTED/APPROVED item. Write: `POST /v1/appStoreVersionReleaseRequests`; no
rollback is offered and Apple UI cancellation is not guaranteed. Success needs
the exact 201 request ID or, after a durable attempt, the version advancing to
a post-request state (no version relationship in the response, 20.5). Final
success requires READY_FOR_DISTRIBUTION.

## 12. Store metadata and screenshots

### 12.1 Store copy

The tool never composes store copy. Reader-facing copy (`whatsNew`,
`description`, `keywords`, `promotionalText`, support/marketing URLs) is bound
into the plan as `appStore.localizations`, shown verbatim, read back after the
write and rechecked before submission; drifted copy is never submitted.

- An unsatisfied `sync_app_store_localizations` records
  `localization_missing_locales` and `localization_differing_fields` (per
  locale).
- What an API-created version inherits is unknown (20.4): plans state full
  per-locale copy, and an inherited value observes as matching.
- `appStore.listing` (`locale`, `subtitle`, optional `name`) syncs via
  `sync_app_store_listing`; it is app-level but changes only through a
  version's review. ASC exposes a live and an editable app info and only the
  unique editable one is written. The step patches only differing fields and
  never writes an omitted name. A locale the app info lacks is created by POST
  when its entry states a name, which Apple requires. Without one, observation
  is `unknown` until the owner adds the locale, and a first dispatch closes
  as `abortedBeforeWrite` with nothing written. An unsatisfied observation
  records `listing_missing_locales`. Locales match case-insensitively, and a
  plan may not list two that differ only in case. Changes require a unique
  editable app info. For named listings, artifact validation and resume compare
  the confirmed targets and creates to the journal observation. Drift requires
  fresh consent. If the targets change or become unreadable between observation
  and first dispatch, the attempt closes as `abortedBeforeWrite`. A missing locale carries no recovery
  proof, and after a create has landed the target set differs from the first
  observation, so an ambiguous write in a step that creates stays `unknown`
  until the remote copy and known IDs match or a new plan is sealed.
  `listing_created_ids` maps planned locale codes to localization IDs
  returned by successful POSTs on the open attempt. A response lost before
  the ID was received adds no entry. Success evidence uses `listing_locales`.

### 12.2 Structural fields and version-scoped writes

Separate grants cover the bound build (`bind_app_store_build`), release
schedule (`set_app_store_release_schedule`), export compliance
(`set_export_compliance`) and production review detail
(`sync_app_store_review_detail`).

- `usesNonExemptEncryption` is never inferred; absent is an error, never
  `false`.
- `create_app_store_version` sends only version string, platform and app
  relationship (no `releaseType`); only `set_app_store_release_schedule` writes
  the schedule, when it differs.
- `version_record_origin` is `created` for the creating attempt (kept at seal),
  `adopted_existing` otherwise.
- After `create-app-store-version`, every version-scoped step must resolve to
  the sealed `app_store_version_id`; a replacement ID is an integrity stop,
  enforced by the journal across authoring evidence and readiness.
- Observation and read-back share one comparator per resource.
- Version-scoped writes are refused locally while ASC rejects edits (in review,
  pending release, on sale). A `sync_app_store_localizations` plan carrying only
  `promotionalText` in every locale is refused only for a replaced or withdrawn
  version; any other non-nil field restores the full gate, and `metadataSHA256`
  prevents widening after confirmation.
- Each step seals a `*_observation`. Only `bound_build_id` is anchored (it must
  equal the run's sealed build ID); `release_type_observation`,
  `localization_observation`, `export_compliance_observation` and
  `review_detail_observation` are adapter self-attestation, not proof of ASC
  state; the journal re-derives `planned_localization_hash` from the plan.

Phased release in a release plan: 17.2.

### 12.3 Screenshots in release plans (`appStore.screenshots`)

`appStore.screenshots` lists per locale and device class the exact files in
display order, each with its SHA-256. Action and step kind:
`sync_app_store_screenshots`.

- `screenshotDisplayType` is stated, never inferred (one pixel size can fit
  several slots).
- Replacement is delete-then-upload; the delete is irreversible.
- Success requires every planned asset to read back present, in order,
  `COMPLETE`, with the sent `sourceFileChecksum` (MD5, asserted not verified, so
  a wrong algorithm fails closed); the commit's 2xx is not acceptance (Apple
  reports problems in `assetDeliveryState`).
- Upload is reserve → PUT descriptors → commit, validated like
  `buildUploadFiles` (`AppleUploadOperations`): descriptors must be a complete,
  non-overlapping HTTPS cover of the file, any number of parts. An asset commit
  also carries `sourceFileChecksum`; a build file commit sends only
  `uploaded: true`. Several sets matching one display type: refused.
- Sources (regular, non-symlink) are sealed before discovery, limited to
  50 MiB/file and 512 MiB/batch; all targets are resolved and all files hashed
  before the first delete, and the same bytes feed SHA-256, MD5, PUT ranges and
  readback. Missing/drifted sources observe as `unknown` with nothing deleted.
  Any attempted-write failure is `unknown` with replay safety
  `observeOnlyAfterAmbiguousWrite`; an unresolved attempt with different replay
  safety also stops for review.
- Drafts reject unknown nested keys, duplicate targets, sets outside one to ten
  files, noncanonical paths/hashes and duplicate filenames/paths.
- Preview (video) upload is not implemented; there is no standalone
  screenshot apply command.
- A draft with `appStore.screenshots`, `appStore.localizations` or
  `appStore.listing` is rejected unless `metadataAuthoring` is `enabled` and
  `submission` is `submit`.
- The Asset Library lane (13) can place screenshots without
  `sync_app_store_screenshots`.

### 12.4 `assets screenshots prepare`

Local and non-mutating. Emits `screenshotSet` (draft fragment), `files`
(fileName/width/height/fileSize/format/sha256),
`dimensionsMatchSuppliedSizes=true`, `ascAcceptanceVerified=false`,
`nextAction`, `nextCommand`. One to ten single-image PNG/JPEG files with unique
normalized absolute paths and filenames, the stated size, standard orientation,
no alpha; at most 32 MiB/file and 64 MP/image; order preserved. Bad identifiers
or options: `usage_error`; bad source/image content: `configuration_error`.

## 13. Asset Library

The lane has its own plan, authorization and JSONL journal, all `pellar/1.0.0`
(journal `started` event `schema_version=pellar/1.0.0`). It needs no binary
fingerprint and grants no TestFlight, version review or release permission.

### 13.1 Reads and local preparation

- `images`/`videos`/`placements` are redacted: signed upload URLs, headers and
  download URLs never enter the envelope.
- `target-placements` saves a baseline only after a complete read of the group,
  keeping each image/video placementType's original members.
- `asset-library asset` returns identity, state, library membership and all
  placements.
- `prepare` hashes one bytes snapshot of a bounded regular file (videos via a
  private temporary copy). Without `--spec-id`, each file must match exactly one
  spec of the group (format/size/alpha); none or several is `usage_error`. An
  explicit spec gets full validation. Several sizes may share one target in
  input order, each file sealing its specID. The spec's
  `dimensions` ranges (min/max; equal = exact) are the only shape test;
  `aspectRatio` is ignored. `prepare` also adds existing assets and declares
  removals (13.3); `--output` saves `{files, target}`.

### 13.2 Plans

- `plan create` exclusively saves `{draft, planHash}`; the draft holds
  `schemaVersion, createdAt, appID, libraryID, reference, files, targets` and
  optional `assets`, `deletions`; planHash is the SHA-256 of the canonical
  draft. `targets=[]` means upload-only. Identical reused existing-asset
  identities from several `--prepared` files are kept once; the same ID with a
  different identity is `configuration_error`.
- A target's `order` holds every baseline placementID and unique fileIDs; each
  member is exactly one of `fileID`, `placementID`, `assetID`. A file may serve
  several targets. refData `maxCount` applies per group/type as baseline −
  remove + new files + existing-asset members.
- `assets`/`deletions` elements are sealed identities
  `{id, mediaType, fileName, fileSize, category, specID}`; absent keys are
  omitted, empty arrays rejected. Existing-asset-only targets and deletion-only
  plans are valid. An asset cannot be both placed and deleted; a deleted asset
  appears in no baseline or witness; every `assets` element is placed.
- Parent by `feature`: `APP_STORE_VERSIONS` → `appStoreVersionLocalization`,
  `CUSTOM_PRODUCT_PAGES` → `appCustomProductPageLocalization`,
  `PRODUCT_PAGE_OPTIMIZATIONS` →
  `appStoreVersionExperimentTreatmentLocalization`, `RETENTION_MESSAGING` →
  `retentionMessageVersion`; other features are rejected. create/order
  requests carry that relationship. Write targets need
  the parent in `PREPARE_FOR_SUBMISSION`, checked as: version localization →
  version; custom page localization → version (`PREPARE_FOR_SUBMISSION`) → page
  → app; treatment localization → treatment → v2 experiment
  (`PREPARE_FOR_SUBMISSION`) → app.
- Existing-asset placement is validated at seal time: display class/platform,
  placement type accepts the category, group specMappings contain the spec,
  spec compatible with the type. Such effects carry `assetID` (no `fileID`), need
  no upload, and completion's `asset_id` must equal it.
- `plan show` returns exact effects. `run start` without a grant only creates
  the journal. `plan authorization-template` serves only the next action
  awaiting authorization. `plan validate-authorization` checks exact
  plan/run/action/scope and the current grant.

### 13.3 Placement removal (`remove_asset_library_placements`)

Baseline placements are kept unless listed in the target's `remove`; no
wildcard, no clearing a group.

- Optional `remove: [placementID]` and `witnesses:
  [{localizationID, feature, placementGroup, placements}]`; absent keys omitted,
  empty arrays rejected. `remove` IDs are unique, in the baseline and not in
  `order`; every other baseline member is in `order`. A removal needs at least
  one witness, which is not the target localization and shares no placement ID
  with the target baseline.
- Only `APP_STORE_VERSIONS`: witness feature and placementGroup equal the
  target's, and each removed placement's assetID appears in the witness. Custom
  page or experiment removals are rejected.
- Version state: `appVersionState`, else `appStoreState`; both present must
  agree; both missing is unmet. Editable parent: `PREPARE_FOR_SUBMISSION`; live
  witness: `READY_FOR_DISTRIBUTION` (fallback `READY_FOR_SALE`).
- Effect order: uploads → removals → new placements → ordering. Only removal
  effects carry `placementID`.
- Before intent: parent still `PREPARE_FOR_SUBMISSION`; a complete group read
  equals the sealed baseline minus completed removals plus completed creations;
  the ID is present; each member's asset/media/type/group/parent matches; each
  witness localization has the target's locale on a live, different version of
  the same app; each witness group matches the seal exactly in
  id/assetID/mediaType/placementType order.
- Intent seals `target_id, placement_id, asset_id, localization_id,
  placement_group`; the journal rejects missing or redirected scope. Write:
  `DELETE /v1/appAssetLibraryPlacements/{id}`, never an asset DELETE.
- Completion: placement GET is exactly 404; a complete group read lacks the ID
  with the expected remainder; `GET /v1/appAssetLibraryImages|Videos/{assetID}`
  succeeds; witnesses unchanged. Evidence: `placement_absent=true`,
  `asset_present=true`, `witness_unchanged=true`. Otherwise `unknown`.
- `plan authorization-template --action remove_asset_library_placements`
  returns `confirmationFacts`: each removal (placementID, assetID, mediaType,
  placementType, localizationID, locale, feature, placementGroup); per target
  existing/removed/added/final counts and kept IDs; witnesses; pre-write and
  completion conditions; exclusions (no asset deletion, no unlisted removals,
  no review submission, no release).

### 13.4 Existing-asset deletion (`delete_asset_library_media`)

- Own action and grant, after all other effects.
- Before intent: re-read identity and membership and page completely through
  `GET /v1/appAssetLibraryImages|Videos/{id}/placements`; count must be 0.
  Intent seals identity, `placement_count=0`, `placement_pages`,
  `library_member=true`; the journal rejects missing or redirected scope.
- Write `DELETE /v1/appAssetLibraryImages|Videos/{id}`; complete only when the
  asset GET is exactly 404 (`asset_absent=true`), otherwise `unknown`.
  `confirmationFacts` list each identity, the conditions, and mark it
  irreversible.

### 13.5 Authorization

Actions: `upload_asset_library_media`, `remove_asset_library_placements`,
`create_asset_library_placements`, `order_asset_library_placements`,
`delete_asset_library_media`. Entry fields: `authorizationID, action,
scopeSHA256, confirmationText, authorizedAt, expiresAt`; the scope seals
planHash, app/library, reference digest and the action's complete effects
(removal: every placement). Maximum lifetime 7 days.

### 13.6 Execution

- Before each new effect: recheck app/library and the full dynamic reference.
  All bytes, targets, asset IDs, ordered IDs, localization/version/placement
  reads and parent/baseline/identity/limit preconditions complete before
  durable intent; a read failure or unmet precondition creates no intent and no
  unknown, and the run resumes after repair.
- Before the first write (including upload), each existing asset is re-read:
  identity matches, it is in the plan's library, state is COMPLETE,
  PREPARE_FOR_SUBMISSION, READY_FOR_REVIEW, WAITING_FOR_REVIEW, IN_REVIEW,
  ACCEPTED or APPROVED; otherwise no writes. Placement state `ACTIVE` counts as
  ready (20.6).
- After reads: reload the journal, confirm the head is unchanged, re-authorize
  the grant at the current time, then record intent; no remote read follows
  before the first POST. Before every write the journal is reloaded and checked
  for cancellation, next effect, expiry and the intent's original Entry SHA;
  an edited Entry (text, times, ID) cannot continue an intent.
- **Zero-write closure.** Execution may append `aborted_no_write` on the
  original intent head when the first gate rejected before dispatch or ASC
  refused the first and only request (any 4xx except 408; 429 is refused before
  processing). It carries `authorization_id` and `authorization_sha256`. Gate
  rejection: `reason=first_write_gate_rejected`, `write_attempt_count=0`,
  `first_write_dispatched=false`, `gate_error_code`. HTTP rejection:
  `reason=first_write_rejected`, count 1, dispatched true, `http_status`,
  `error_code`; a 429 adds `retry_not_before`, before which no new intent is
  written for that effect (the run answers `rate_limited` with
  `retryAfterSeconds`). A 429 whose deadline cannot be represented closes
  without one, and this run never writes that effect again: status is
  `rate_limited`, and `run status`, `product-review run`, and the
  `rate_limited` errors of `run` and of a new authorization template give
  `nextAction` `{kind:"blocked", action:"inspect_rate_limit", reason,
  command}`, where `command` is the exact `run cancel`; after cancelling,
  prepare a new plan. Core requires a matching active intent that is still
  the last event; progress, unknown, cancellation or a head change prevents
  closure, and a failed closing write keeps the intent. Other closed attempts
  report `awaiting_authorization` and `review_exact_next_action_and_authorize`;
  the same plan and run continue with a new grant ID and attempt UUID. A crash
  intent, 408, 5xx, lost response, or a refusal after an earlier successful
  write stays unknown until reconciled.
- `run resume` only observes an existing intent's scope until completion is
  confirmed. `run reconcile` is read-only toward ASC and may append
  observations. Upload completion needs the exact reservation ID and full
  `bytes_sent`; create-placement needs the exact new placement ID.
- Ordering records `target_id` and complete `ordered_placement_ids` in intent
  before the POST, from the sealed baseline and earlier completions only; the
  response ID is not a completion condition. Recovery verifies the recorded
  scope against plan and completions, then fully reads the group: count, unique
  IDs, order, each placement's asset/media/type/group/localization and usable
  state; otherwise unknown. A later listing never rewrites scope. An intent with
  no scope fields derives it deterministically from the sealed plan and
  completions; partial scope must be complete and equal.
- Reference drift blocks future writes, not observation. `run status` and
  `run cancel` are local. cancelled/finished are terminal and never overwritten.
  `run cancel` (also product-pages) is refused while the current effect has an
  open intent (in progress, unknown, or interrupted); reconcile first. Journal
  decoding rejects `cancelled` over an active intent.
- The journal is checked by eventHash/previousHash, ordering, exact
  run/plan/attempt/effect and strict completion evidence, via bounded
  no-follow reads, a locked CAS and durable replacement. Plan/reference/baseline
  files use exclusive publish; unknown intent keys, symlinks, changed bytes and
  concurrent heads fail closed.
- Statuses: `awaiting_authorization`, `rate_limited`, `unknown`,
  `ready_to_finish`, `complete` (or `complete_with_non_applicable_ordering`,
  below), `cancelled`. Output: planHash/runID/status/pendingEffect/
  completedEffects/nextAction, fixed `reviewApprovalVerified=false` and
  `storeVisibilityVerified=false`. Upload completion records
  `remote_binary_equality=not_available`.

### 13.7 Standalone asset review

`asset-library review-prepare` reads live version/library/asset evidence and
exclusively writes a sealed store-content plan; 1...20 distinct images/videos
(a tool bound). Each must be PREPARE_FOR_SUBMISSION, with sealed
filename/size/category/spec, in this app's library, with a complete
zero-placement proof. The review version must stay live on this app/platform;
first-version assets go through the version submission.

The `ProductPagePlan.Operation` has action `submit_asset_library_assets` and
exactly `libraryID`, `reviewVersionID`, `reviewAssets` (LibraryAsset shape,
13.2) and `platform` besides ID/action; no other operations may be mixed in.
These fields are omitted for other operations, preserving their bytes/hashes.

Runs via `product-pages plan/run` (shared journal, scope and grant mechanism):
create a fresh isolated review submission, add one item per asset, recheck the
live version and each zero-placement proof, verify the complete item set, then
send `submitted:true`. The final placement check does not require the asset to
still be PREPARE_FOR_SUBMISSION; checks and PATCH are not atomic. Open or
unproven submissions block the lane. Every write revalidates the original grant
and records its correlation before the next; missing submission/item IDs may
leave a draft unresolved.

The asset-item ID mapping is sealed in progress and completion and cannot
change or shrink. Completion requires the submission in WAITING_FOR_REVIEW,
IN_REVIEW, COMPLETING or COMPLETE with exactly the planned items.
`asset-library review-status` reads those resources; `allAssetsApproved`
requires COMPLETE and every asset APPROVED; `storefrontVisibility=not_verified`
always.

Direct replacement/Publish on a live version is not supported; the parent-state
gate applies.

### Independent creative slots and legacy ordering resolution

`orderingPolicy=independent_slots` may be sealed only for Header/Search creative
placement types whose exact feature/group reference allows one asset per type.
`order` then seals complete membership, one asset per type, with no cross-slot
sequence. Preparation chooses the policy from the full reference; it cannot skip
screenshot or preview ordering. `plan create` combines separately prepared Header
and Search slots of one page and baseline into one target; when both reuse
existing library assets it refuses them and asks for two plans. Such targets emit
no ordering effect and must pass complete membership, asset/parent identity,
processing and unchanged-reference reads before the run finishes. Without the policy, legacy
encodings, hashes and effect lists are kept, and undispatched legacy singleton
ordering is refused before intent.

Read-only `reconcile` may close an unresolved legacy singleton ordering intent
only after the same live proofs and only for its recorded ordered IDs, by
appending `ordering_not_applicable` to the hash chain (no plan or event edits,
no write). It is not a completion: `completedEffects` excludes it,
`orderingResolutions` reports it, `ordering_request_success_verified=false`,
`recovery_write_attempt_count=0`, terminal status
`complete_with_non_applicable_ordering`. Duplicate/extra/missing placements,
changed asset or parent identity, incomplete reads, noneditable parents, a
changed reference or reorderable types cannot use it. Other journal lanes reject
this event kind.

Material errors persist only allowlisted ASC diagnostic codes, numeric HTTP
status, resource kinds and known field pointers; reflected prose, titles,
resource IDs and secrets are never stored. Legacy journals cannot reconstruct
the original Apple error body.

## 14. Custom product pages and experiments

Their screenshots are written only through the Asset Library lane (13).

### 14.1 Reads

| Command | Read | Returns |
| --- | --- | --- |
| `custom-product-pages list` | `GET /v1/apps/{id}/appCustomProductPages` | name, url (sharing link), visible, pagination |
| `custom-product-pages show` | the page | every version (state, deepLink) and its localizations (locale, promotionalText) |
| `custom-product-pages localization` | one localization | placements (`feature=CUSTOM_PRODUCT_PAGES`), legacy screenshot sets (display only) |
| `custom-product-pages distribution` | exact app and locale, page required for actions | approved source IDs or page, sharing URL, keyword IDs, peer combinations and optional preview |
| `experiments list` | `GET /v1/apps/{id}/appStoreVersionExperimentsV2` | name, state, platform, trafficProportion, reviewRequired, startDate, endDate |
| `experiments show` | `/v2/appStoreVersionExperiments/{id}` | treatments and their localizations |
| `experiments localization` | one treatment localization | placements (`feature=PRODUCT_PAGE_OPTIMIZATIONS`), legacy screenshot sets |

Output is key-allowlist redacted; deprecated v1 `appStoreVersionExperiments`
is never called.

### 14.2 Plans

`product-pages plan …`/`run …` use their own plan/authorization (schema
`pellar/1.0.0`) and JSONL journal (started
`schema_version=pellar/product-pages/1.0.0`) with the Asset Library
hash-chained records (13.6).

Draft: `{schemaVersion, createdAt, appID, operations[]}`; planHash is its
canonical SHA-256. Each operation has a unique `id`, an `action` and only that
action's fields (unknown keys rejected). References are `{"id": "<ASC id>"}` or
`{"operation": "<earlier operation id>"}`; `create_custom_product_page` yields
the page and its first version.

| action | fields | write |
| --- | --- | --- |
| `create_custom_product_page` | name, localizations[{locale, promotionalText?}], deepLink? | one `POST /v1/appCustomProductPages` with the version and each localization inline in `included` |
| `create_custom_product_page_version` | page, deepLink? | `POST /v1/appCustomProductPageVersions` |
| `create_custom_product_page_localization` | version, locale, promotionalText? | `POST /v1/appCustomProductPageLocalizations` |
| `update_custom_product_page_localization` | localizationID, page, version, locale, promotionalText, baselinePromotionalText? | `PATCH /v1/appCustomProductPageLocalizations/{id}` |
| `add_custom_product_page_keywords` | distribution | POST exact appKeywords linkage array to the selected localization |
| `remove_custom_product_page_keywords` | distribution | DELETE only those linkages with the explicit data array |
| `set_custom_product_page_visibility` | distribution | PATCH only visible on the exact page |
| `submit_custom_product_page_version` | version, submissionID? | new reviewSubmission (or the adopted `submissionID` draft) → item (`appCustomProductPageVersion`, unless the draft holds it) → `submitted:true` |
| `create_product_page_experiment` | name, platform (only `IOS`), trafficProportion (1…100) | `POST /v2/appStoreVersionExperiments` |
| `create_product_page_experiment_treatment` | experiment, name, icon? | `POST /v1/appStoreVersionExperimentTreatments` (`appStoreVersionExperimentV2`); an icon selection seals its typed credential identity |
| `set_product_page_experiment_icon` | experiment, treatment, icon | `PATCH /v1/appStoreVersionExperimentTreatments/{id}` with exact `appIconName`; see 14.7 |
| `create_product_page_experiment_treatment_localization` | treatment, locale | `POST /v1/appStoreVersionExperimentTreatmentLocalizations` |
| `submit_product_page_experiment` | experiment, submissionID? | as the page-version submit, item `appStoreVersionExperimentV2` |
| `submit_asset_library_assets` | libraryID, reviewVersionID, reviewAssets, platform, submissionID? | isolated reviewSubmission (or the adopted empty `submissionID` draft) → exact image/video items → `submitted:true`; see 13.7 |
| `start_product_page_experiment` | experiment | `PATCH /v2/appStoreVersionExperiments/{id}` `started:true` |
| `stop_product_page_experiment` | experiment, stop | Irreversible `PATCH /v2/appStoreVersionExperiments/{id}` with `started:false`. Prepare separately with `experiments stop-prepare`. |

### 14.3 Authorization and preconditions

`custom-product-pages distribution --app ID --page ID --locale L` reads
one approved iOS page localization. `keywords.approved` intersects the
locale/platform app collection with the selected distributable version's
localization. Omit `--page` for a read-only `keywordSource` check without
a CPP. This returns the source version ID and marketing version, localization
ID and approved keyword IDs. When several iOS versions qualify, inspect
`error.details.sourceVersions`, confirm the intended version and supply
`--source-version-id ID` for inspection or keyword changes. A distributable
state alone cannot identify the currently displayed version: ASC can
report every historical iOS version as `READY_FOR_DISTRIBUTION`. Apple offers
only the latest approved version's keywords for a page. The sealed
source IDs and sorted `sourceCandidates` (when multiple) are rechecked before
dispatch. Visibility actions reject this selector.
`keywords.current` is the complete target relationship. IDs are opaque. The
preview seals, and the request sends, the exact bytes ASC returned. A
`--keyword` that differs only in Unicode normalization selects that ID.
The recheck before the write, readback and completion evidence compare the
snapshot byte for byte, so an ID or text that later returns in another
normalization counts as changed.
`availableToAdd` excludes conflicts for a single addition.
`singleAdditionConflicts` maps excluded IDs to conflicting page IDs.
`currentConflicts` lists other pages with this nonempty set. Multi-ID
additions check the complete resulting combination independently.
Only `--action add|remove` takes repeated `--keyword ID`. Reject duplicates,
redundant changes and a resulting nonempty combination already used on a
different approved page in that locale (Apple keeps each combination unique
to one page; how ASC enforces it is unverified, 20.4). Visibility applies across all
languages. `shareLinkEnabled` requires visibility and an HTTPS Apple sharing
URL for the selected app with one valid `ppid` UUID. A failed URL check leaves
`publicPageID` null and blocks showing the page or using it for an ad.
Inspection and hiding remain available even when ASC omits the URL. In
that case the page omits `url` and the distribution evidence records it
as null. A hide also completes when only the URL disappears on readback.
Any other URL keeps it unknown. `--action show` binds `publication` to the
full locale map with each localization ID, `promotionalText` (omitted when
ASC returns none) and its ordered-by-ID keyword set. The preview prints all
three for every locale. Recheck them before publication and on readback. An older show plan without
the map can be inspected or reconciled, but a new dispatch requires a fresh
preview and consent. `--action hide` needs no keyword reads.
`--term TEXT` (repeatable, up to 50, only without `--page` and `--action`)
classifies exact keyword entries without writing. `keywordSource.keywordField`
is the selected localization's field text (null when empty).
`newerSourceVersions` lists distributable iOS versions created after the
selected source, `unorderedSourceVersions` those whose order is unknown
because either creation date is missing or unreadable, and
`pendingVersions` every iOS version that is not distributable except
REPLACED_WITH_NEW_VERSION and INVALID_BINARY. Each has state and that locale's
field, null without the localization. Each `termEligibility` entry is
`bindable` when a returned approved ID equals the term, with `keywordID`
exactly as ASC returned it; `not_offered` when the source field has the exact
entry but no returned ID equals it; `newer_source` when a newer distributable
version's field has it; `unordered_source` when a version of unknown order has
it, which never claims that version is newer; `pending_version` when a pending
version's field has it; otherwise `absent`. The first status that applies wins,
and `newerSources`, `unorderedSources` and `pendingVersions` list every match. Entries split on `,` and `，` and match exactly;
`otherSpellings` lists entries equal only after case and width folding, which
never qualify, and `next` then asks to check that spelling instead of adding
an entry. Otherwise `next` names the step: inspect `--page` for peer
conflicts, rerun with the newer or approved version, or add the entry to
`appStore.localizations.<locale>.keywords` in a release plan. Pellar never
derives an ID from text or composes keyword copy. `sourceVersions` in the
selection error is ordered by the instant in `createdDate`, newest first.
Versions with a missing or unreadable date come last and ties follow the ID.
Each action seals one isolated
`distribution` operation with the ASC signer and exact baseline. The new
action names require a supporting reader. Existing plan and grant encoding
is unchanged. All three actions are customer-visible.

Immediately before intent, compare the full snapshot again and check the exact
write against the configured operation routes. A route that selects another
identity than the sealed signer stops there with `configuration_error` and
`details.operationID`, before any intent, so the run can still be corrected
or cancelled. Journal the exact
target before sending. Require matching signer, ownership, approved version,
locale, visibility and complete expected relationship on readback for
keyword writes. Changes to other pages or the keyword source after dispatch
cannot invalidate a verified target relationship. Inspect distribution again
for current conflicts. Completion records `distribution` including the identifiers,
URL, visibility, resulting keywords (null on visibility operations) and
`searchExposureVerified=false`. Reconcile a lost response on the original
run. No atomic compare-and-swap or storefront impression is implied.

- Each action is authorized separately with the Asset Library entry fields
  (13.5); the scope seals planHash, appID, the action's complete effects and
  operations; at most 7 days. A create grant never includes review submission.
  `authorization-template` derives `customerVisible` from operations in the
  selected action. Page and experiment submissions, start, stop and promotional
  text updates are customer-visible. Product review with an app version
  is customer-visible for all release policies (14.5). Product-only review
  and review screenshot uploads leave this flag false.
- Page, version and locale are resolved and sealed at `plan create`; `plan
  show` returns a per-operation `preview` with old and new copy. Before
  writing, the localization must still belong to that page/version with the
  same locale, otherwise zero writes.
- Preconditions are read before intent. Rejected: a same-name
  page/experiment/treatment, an existing same locale, an existing version in
  PREPARE_FOR_SUBMISSION, READY_FOR_REVIEW, WAITING_FOR_REVIEW or IN_REVIEW
  (named with ID and state), a parent of another app. Localization/treatment
  creation and submission need the parent in `PREPARE_FOR_SUBMISSION`. A
  promotional-text update needs the current value to equal the sealed baseline
  or the target.
- An unfinished reviewSubmission for the app/platform (READY_FOR_REVIEW,
  WAITING_FOR_REVIEW, IN_REVIEW, UNRESOLVED_ISSUES, CANCELING, COMPLETING)
  rejects a submit, naming `submissionID` and `state`; a READY_FOR_REVIEW one
  carries `draftRecovery` (`originRunID`) only if adoptable below. Store-page
  submits never join an unknown submission. All submission pages are read;
  exceeding the traversal bound fails closed. Before `submitted:true` the new
  submission's items are read completely and must be exactly the sealed item;
  an extra item blocks (recorded unknown). Completion readback requires the
  same set. ASC has no atomic check-and-submit; none is claimed.
- **Draft adoption.** A submit may seal `submissionID` (typically
  `draftRecovery.submissionID`) only if another managed run of the same submit
  (same action and target; for assets, same platform, library and asset set)
  recorded or sealed it in an `unknown` attempt with `submit_dispatched=false`.
  Refused, naming `referencingRunIDs`, if any other non-terminal managed run
  references it: an ambiguous submit (`submit_dispatched` true or missing), a
  different submit or target, an open intent without outcome (blocks until the
  owner clears the draft in App Store Connect), an `awaiting_authorization`
  attempt, a product-review or retention run. Runs at explicit
  `--plan/--journal` paths outside managed storage are not scanned (worst case:
  Apple refuses a duplicate item with 409). An unreadable managed run refuses
  adoption with its `unreadableRunDirectory`; blocking errors then carry
  `draftRecoveryUnavailable` (`reason`, `unreadableRunDirectory`) instead of
  `draftRecovery`. Before intent the draft must be this app/platform's
  READY_FOR_REVIEW submission without `submittedDate`, holding nothing or one
  item pointing only at the target (assets: nothing). Adoption needs a new
  grant and sends no submission POST. Pellar never cancels or empties a draft;
  ASC refuses `canceled` on an unsubmitted reviewSubmission (20.3).
- `start` requires `APPROVED` with no startDate or endDate.
  `experiments stop-prepare` reads an `APPROVED` experiment already running
  on the selected app. Its isolated plan binds an existing experiment ID,
  `stop.startDate`, `stop.identity` and optional `stop.projectID`.
  A stop requires the same signer and observed start date, no end date and
  its own confirmation. Preparation, plan display and authorization report
  `irreversible=true`, `liveVerified=false` and
  `remoteSemantics=requires_terminal_readback`. The preview discloses that
  Pellar has not verified this operation on live ASC and that a stopped test
  cannot restart. Both actions record
  `state_before` in intent.
- A plan creates at most one experiment, and none while the app has a
  `PREPARE_FOR_SUBMISSION` experiment (ASC's deterministic 409 STATE_ERROR must
  not land as unknown). At most 3 treatments per experiment: `plan create`
  rejects more, and before writing, remote plus not-yet-completed treatments
  over 3 are rejected.

### 14.4 Execution and completion

- Every write is re-gated; before a PATCH, progress names the target ID.
- Readback by exact ID: page (name, app, single version, every locale and
  promotional text; records `page_id`, `version_id`, `localization_ids`,
  `page_url`), version, localization, experiment (name, platform,
  trafficProportion, app), treatment (`appStoreVersionExperimentV2`), treatment
  localization. A submit needs WAITING_FOR_REVIEW/IN_REVIEW/COMPLETING/COMPLETE
  with the item pointing at the target; start needs a startDate and a
  still-running experiment. Stop checks the same app, ID, signer and
  startDate. Completion requires STOPPED or COMPLETED, or APPROVED with
  a recorded endDate. Any returned endDate must lie between the start
  and observation times. Use `product-pages run reconcile` to repeat only
  the observations after a lost reply.
  Anything not read back is `unknown`.
- **Zero-effect closure** follows 13.6 (`aborted_no_write`, then
  `awaiting_authorization` / `review_exact_next_action_and_authorize`, new
  grant ID, or `rate_limited` with its `run cancel` exit; statuses as 13.6
  without the ordering one), counting dispatched writes, with one addition:
  `reason` `pre_dispatch_failed` (count 0, `error_code`) for any read or local failure
  before the first write. Closure is accepted directly after the intent or
  after pre-dispatch progress (`known_submission`, `existing_draft_adopted`,
  `patch_dispatching`, `icon_patch_dispatching`). A 5xx, 408, transport
  failure or undecodable reply stays unknown.
- A definitive rejection of a later write stays `unknown` with
  `rejected_write` (`write_index`, `http_status`, `error_code`). If a submit
  recorded `submission_id` (assets: only while no `asset_item_ids`) and
  `submit_dispatched=false`, its error carries `draftRecovery`
  (`kind=adopt_review_draft`, `field=submissionID`, `originRunID`) only when
  managed storage proves an eligible origin; the original run stays unknown and
  cannot be cancelled.
- After `existing_draft_adopted` progress, a draft that already held the target
  is re-read and must still hold exactly that item before the PATCH; a failed
  re-read closes as `pre_dispatch_failed`.
- A task cancelled before the intent append leaves no intent. `finished`
  records `review_approval=not_verified` and `store_visibility=not_verified`.
  `run cancel` is refused over an open intent (13.6).
- Generic exact API plans keep schema-supported treatment create/update fields
  under their own grants; neither those grants nor icon selection authorize
  experiment stop or media promotion (14.6).

### 14.5 Independent and joint product-version review

`product-review inspect` discovers owned IAP, subscription and group parents
and version candidates. Supplying `--platform` also returns `appStoreVersions`
with exact build relationships, states and release policies.
`metadata-prepare` seals a generic API plan for a new
version or draft localization; other localization, pricing and availability
edits keep their exact API scope.

`product-review prepare` seals a `ProductPagePlan` of only product-review
effects (snapshot: app/platform, credential identity, policy, targets, group
version, prior approvals, localizations, review screenshot, price/availability).
Create submission, add each item and submit are separate intents under one
`submit_product_versions_for_review` scope. Independent submission requires
readable prior same-type approval and a published app. The first product of a
type requires joint review. A new subscription group must be selected with
at least one of its subscriptions. Promotional images are optional.

Joint review takes both `--app-store-version-id` and `--build-id`. The
snapshot binds `appVersion` and `facts.appStoreVersion` to the selected app,
platform, version, existing processed and unexpired App Store eligible build,
release policy, scheduled date when applicable, locales and a digest of
listing copy, media sets and their ordered screenshots and previews. App
information, copyright and App Review details are not sealed, and the
preview says so. The preview names the binary, any automatic release after approval and whether
automatic updates will roll out in stages. The plan seals the exact unstarted
phased release (ID and INACTIVE state) or its confirmed absence. Only explicit
null data or a typed NOT_FOUND response for that version proves absence.
Plans without this evidence remain readable but require new preparation and
consent before dispatch. The plan does not change build
bindings, policy or prices. A manual release needs separate authorization.

The app version enters the same draft before the explicitly selected
product and group versions. At most 200 items are allowed in total.
Each dispatch rechecks the sealed facts, draft ownership and exact items.
The storefront listing and media are read at preparation, before the
submission is created, before submit and once submitted. Adding an item
does not read them again.
A new version must be in `PREPARE_FOR_SUBMISSION` before addition and
`READY_FOR_REVIEW` once added. Submit observation verifies the submission,
the entire recorded item set, build binding, rollout and storefront digest.
Promotional text has a separate digest checked only before submission.
Owners can change it later without review.
Plans sealed without that digest keep their combined listing check.
Incomplete pages cannot prove the listing or the review item set. Only read-only reconciliation
of a COMPLETE submission for a distributed version accepts progression of
the same phased release to ACTIVE, PAUSED or COMPLETE. It still verifies
the original release ID and never authorizes another write.

`screenshot-prepare` seals one parent and one bounded regular PNG/JPEG file
(name, size, digests) under a separate `upload_product_review_screenshot`
grant (reservation, transfer, commit). Reservation ID and progress persist
before later effects; signed upload URLs are fetched only for that reservation
and never output; unprovable partial uploads stay blocked. Existing
screenshots are never replaced or deleted.

`product-review run`/`status` use the product-pages lane; the signer must match
the sealed snapshot and routes (no automatic key switch).

A same-platform submission that is not COMPLETE, or has an unobserved
platform/state, blocks: `blockingSubmission` (`id`, `platform`, `state`),
nextAction `resolve_blocking_review_submission`. A review screenshot is absent
on HTTP 404 or `"data": null`; a reply without `data` fails. Other review-item
relationships must be objects without data or with null/empty data.

Known-draft recovery accepts only a submission ID proven by the original run,
still editable and holding exactly the intended items with unchanged facts
and recorded item IDs, including IDs journaled before an interrupted
readback. It needs a new plan and grant. Status reports local
effects, submission state, item state, optional `appStoreVersion` and product
version approval separately.

### 14.6 Exact PPO treatment promotion

`ppo-promotions prepare` seals an API plan (16.3) with a typed `ppoPromotion`
context for one project, experiment, treatment and target version: app/platform,
policy, non-running lifecycle, no earlier promotion, credential identity and
the complete ordered before/after media per locale/group. Media is identified
by library asset ID or legacy checksum, never placement ID, and counts as
processed in the 13.6 asset states (so a PREPARE_FOR_SUBMISSION target can
promote media awaiting review). Unconfirmed inheritance/coverage rules block
preparation. Predispatch reads must match the seal; no dummy path ID or other
protected context authorizes this POST; a running experiment is rejected.
`ppo-promotions status` observes the original run; matching remote media does
not prove original-run attribution.

### 14.7 Exact PPO treatment icon selection

`experiments icon-prepare` seals a managed product-pages plan for
`set_product_page_experiment_icon`, binding app, experiment, treatment, icon
name, baseline name and typed credential identity; treatment creation can
carry the same selection. Draft state, ownership, baseline and signer are
rechecked before dispatch.

The published control version's build icons are optional evidence: a complete
nonempty readable list without the selected `ALTERNATE_EXPERIMENT` name blocks
the plan; missing, empty, partial or failed reads leave availability
`notValidated` (no local archive substitute). Cancellation (including
`urlErrorCode` -999) and authentication/authorization failures during that
probe stop before intent. Icon readback proves the treatment configuration
only, not the default binary icon or an experiment start.

## 15. Beta groups and beta descriptions

### 15.1 TestFlight group management lane

`beta-groups` has read-only `list/show` (10.1) plus `setup`, `prepare`,
`plan` and `run`.

- `setup` reads identity and the complete group list and returns `state`,
  `requiresUserDecision`, `existingGroups`, `selectedGroupIDs`,
  `unavailableRequestedIDs` and conditional `questions`; names, audience,
  automatic distribution and public access are never inferred. TestFlight
  `prepare` uses it (5.2).
- Plan/draft, grant and journal schema `pellar/1.0.0` (journal marker
  `pellar/beta-groups/1.0.0`), separate from release artifacts; release consent
  never authorizes group management.
- Plans are `{draft, planHash}`; draft keys `{schemaVersion, createdAt, appID,
  bundleID, action: create|update, groupID?, baseline?, attributes}`. Update
  requires the exact six-field baseline (`name`, `isInternalGroup`,
  `hasAccessToAllBuilds`, `publicLinkEnabled`, `publicLinkLimitEnabled`,
  `publicLinkLimit`; unknowns null). Create names the audience, refuses
  existing names and requires an explicit `hasAccessToAllBuilds` boolean for
  internal groups. True means automatic and false means manual. External
  groups always use manual assignment. PATCH
  cannot change audience or automatic access; public fields apply only to
  external groups, limits 1...10000. An open public group requires explicit
  `attributes.publicLinkLimitEnabled`; a numeric limit alone never enables the
  limit.
- Grant keys `{schemaVersion, planHash, runID, authorizationID,
  confirmationText, authorizedAt, expiresAt}`, bound to the exact
  app/group/configuration; a renewal cannot change an existing intent. Secrets
  and unknown intent keys are rejected. Journal:
  hash-chained, locked CAS. Public-link exposure and automatic access to future
  builds are shown before confirmation.
- Statuses: `awaiting_authorization`, `unknown`, `complete`, `cancelled`. One
  durable intent per POST/PATCH. Readback checks app/bundle and exact
  configuration; a lost creation ID stays unknown. An internal group's null
  automatic access stays unknown; for external groups null/false means manual
  distribution. Only a proven zero-dispatch final-gate rejection closes with
  `aborted_no_write` (new grant ID required). Cancellation over an open intent
  and forged/cross-plan completion are invalid.

### 15.2 App-level Beta App Description lane

`beta-descriptions prepare` reads exactly `{locale, description}` from a
bounded private JSON file and prepares a create/update draft from the complete
app localization list; an existing locale and its old description (including
null) bind an update to its localization ID. The lane is independent of
beta-group and release plans.

- Draft/plan/grant schema `pellar/1.0.0`; journal marker
  `pellar/beta-descriptions/1.0.0`. Draft keys `schemaVersion, createdAt,
  appID, bundleID, action, localizationID?, baseline?, attributes` (attributes:
  locale and nonempty description; baseline: locale and old nullable
  description). Grant keys as in 15.1 (at most seven days).
- Unknown fields, including unknown null keys, are rejected. Artifacts are
  bounded at 128 KiB, journal reads at 1 MiB, text at 64 KiB (a local limit,
  not Apple's).
- Preflight verifies identity, unique locale and unchanged baseline before
  intent. POST sends app/locale/description; PATCH only description. Create
  recovery requires the response-correlated ID; update uses the sealed ID.
  Completion requires exact ID/app/locale/text readback.

## 16. Official API catalog, reads and mutations

### 16.1 Catalog and specification

`api summary/scenarios/list` use the coverage ledger; `api show/schema` use the
pinned OpenAPI JSON or the fingerprint-verified parts of a newer one
([dependencies.md](dependencies.md#apple-specification-source)). Maintenance:
[api-coverage.md](api-coverage.md); usage:
[official API reference](../Skills/pellar/references/official-api.md).

- `nextOffset` is null at the end of a listing. `show --method --path` needs
  the exact official template and emits `officialOperation`,
  `pathParameters`, `referencedSchemas`, `coverage`. Unknown filters,
  method/path or schema are `usage_error`. `networkRequests` reports whether
  the schema was fetched; `credentialAccess` is false.
- `officialSpecification` (on `api` catalog commands, `api plan create`,
  `settings`): `mode` (`pinned`, `fingerprint_verified`, `not_loaded`),
  `origin` (`explicit_path`, `cache`, `download`), `sha256`, `pinnedSHA256`,
  `complete`, counts of `unavailableOperations`/`unavailableSchemas`. `api
  summary` never downloads (`not_cached`; `unavailable` with `message`). In
  `fingerprint_verified` mode an operation or schema whose fingerprint, or a
  reachable schema's, differs from the pin is `configuration_error`.
- Coverage schema `1.0.0` binds official bytes by SHA-256 and lists every
  official method/path once. Integration states `not_integrated`,
  `client_only`, `workflow_available`; verification states `not_recorded`,
  `synthetic` (fixture coverage only), `production_verified` (needs a scoped
  explicit operation record). Both are independent of release capabilities and
  formats. `sourceFilesSHA256` and `coverageSourceSHA256` bind the snapshot to
  source/test files.
- Verification stages (`native_workflow`, `request_construction`,
  `transport_execution`) are independent. Optional `universalEvidence` is
  expanded from a bundled byte-hashed registration manifest; claims inside a
  coverage snapshot are ignored. Queries never run tests.

### 16.2 `api validate` and `api read`

- `api validate` emits `operationID`, `method`, `isMutation`, `requestSHA256`,
  `specificationSHA256`, `compatibilityProfile`, `authorized=false`,
  `validation=passed`, without credentials or echoing input. Invalid input,
  unknown parameters and unsatisfied schemas fail before credential
  resolution. A schema keyword the validator does not support fails
  explicitly, never silently passes. Explicit nullable holds even beside a
  reference or enum; omitted and explicit JSON null differ. A GET that declares `limit`, or whose 200
  response uses Apple's paged links, also accepts `query.cursor` (from
  `links.next`): nonempty, at most 4,096 UTF-8 bytes, no control characters,
  sent verbatim after percent-encoding; elsewhere it is undeclared.
- `api read` runs official read operations only, writes one raw response to a
  new artifact and returns status/hash/size/schemaValidation. It emits no
  response values, follows no pagination, never retries, and omits reflected
  remote error text. A schema mismatch reports failure and keeps the artifact.
- Apple returns null for a field that has no value, often without declaring it
  nullable. In a response, a null optional field counts as absent. For an
  official to-one read, null `data` means no related resource. If nothing else
  mismatches, `schemaValidation` is `passed_with_compatibility` and
  `schemaCompatibility.omittedNullFields` lists every JSON Pointer. A null
  required field, wrong type or unknown enum value is still `failed`. The rule
  never applies to request bodies or business readback, and an absent answer
  never asserts a negative one. The artifact, hash and size describe the
  original response bytes.

### 16.3 Exact official mutations

- `api plan create` seals input, public credential identity,
  specification/profile hash, creation time and optional private runtime
  bindings, without loading a key or calling ASC. API plan schema
  `pellar/1.0.0` without a context, `pellar/1.1.0` with a policy context
  or `pellar/api-plan/1.2.0` with an exact resource readback descriptor.
  The readback binding covers kind, path, method, resource type and applicable
  parent and leaderboard IDs. Display guidance comes from the current route.
  A stored `guidance` value remains part of its original hash but does not
  participate in route comparison. New plans omit it. Readback and native
  policy contexts cannot coexist. Existing plans and
  journals retain their original format. The grant schema is
  `pellar/1.0.0`. `api plan show` previews the plan and protected route.
  `api run start` refuses protected native operations; `api run cancel` is legal
  only before intent.
- `api show` and `api list` expose `readback` where a generic resource
  comparison is available. `api plan create --parent-id` seals the original
  parent. Leaderboard set member localizations also need `--leaderboard-id`.
  Existing child membership is verified before dispatch where absence will
  be used as proof. Creation requires a typed 201 receipt. Changes compare
  supplied fields. Relationship replacements preserve order. A resource
  match alone cannot prove completion of a job, delivery, processing,
  customer visibility or attribution. Missing receipts, incomplete pages,
  write-only secrets and unverifiable nested content cannot establish a match.
  A publish request for an accessibility declaration requires PUBLISHED.
  Nomination actions require the corresponding DRAFT, SUBMITTED or ARCHIVED
  state and complete requested relationships. Capability updates compare
  selected settings independently of display names and unselected options.
  When the action has no unique observable state, such as requesting a clean
  Xcode Cloud build, the continuation calls for manual verification.
- `responseOnly` operations have no automatic business match. Save the
  private response using `api run apply --output`. Local `api run status
  --response` verifies the exact byte count and SHA-256 of a private file
  against a successful receipt and emits `responseVerified=true` on a
  match. `businessReadbackVerified` reports independent journal evidence.
  Apply and local receipt inspection validate the receipt under the null rule
  in 16.2.
  Review the operation-specific effects before any further action.
- When Apple chooses the start date for a standalone free trial, apply
  requires a new private `--output` path before dispatch. It compares the
  typed 201 receipt to the complete offer list. A pending observation
  includes that path only for a verified receipt. A missing date, missing
  terms or a conflicting price point requires manual reconciliation. For a
  delayed read, `api run observe --response` accepts that same private file,
  verifies its size and SHA-256 against the original journal and checks its
  schema before using the date. Only the receipt's offer ID, date and matching
  requested terms on the original subscription can verify this outcome.
  Explicit dates remain exact. A later GET alone cannot establish which
  start date Apple assigned. Observation makes no remote change.
- Product configuration uses `write_plan` and `exact_plan`. App Store Connect
  evaluates the signing key. The same grant, identity, intent and rejection
  rules apply to app price schedules, IAP schedules and availability, subscription prices, plan
  availability (including territory replacement), legacy subscription
  availability, creation of introductory offers, and inline subscription
  prices, introductory offers and promotional offers. They also apply to creating IAP
  and subscription offer code campaigns, custom codes and one-time batches
  and updating their active status. A metadata-only subscription
  update uses the ordinary resource comparison.
- `KeyAuthorizedChange` also routes team access, signing assets, identifiers,
  devices, app availability, ending preorders, subscription price removal,
  introductory offer changes, promotional and win-back offers and standalone
  product or group submissions through `write_plan` and `exact_plan`. Apple
  checks permission at dispatch. A 403 closes that attempt without changing
  identity. A rejected key-authorized write cannot be observed as a match.
  A recorded 409 `ENTITY_ERROR.RELATIONSHIP.UNSUPPORTED_TERRITORY` for
  subscription price creation directs the caller to check plan availability.
  The command makes no availability change and never replays the request.
  The preview warns that empty manual price or inline term lists may clear
  existing terms. Dedicated release and version review flows keep
  their own gates.
- `createdResourceID` in apply, status and observe identifies a typed 201
  receipt for an invitation, signing asset, device, identifier, capability,
  app availability, promotional offer or win-back offer. Invitations and
  signing resources need that ID to verify creation. Team reads compare the
  requested roles, flags and app access. Signing reads check attributes and
  applicable relationships. A certificate record cannot prove local signing.
  A direct resource deletion requires an explicit Apple `404 NOT_FOUND`
  on the same ID. A relationship removal compares against the complete list.
  Collection checks require a consistent total or a matching page link
  before absence or full membership can be verified. A supplied self link
  must identify the requested resource and cursor, even with a total.
  A declared next cursor must match the next link. Page links cannot add
  or change filters on the requested collection. Conflicting page
  evidence cannot prove an access removal.
  Matches describe state visible to that key without attributing the change.
  Standalone product submissions check for pending review of the target.
  They cannot establish joint submission with a binary or approval. Use
  product-version review (14.5) for a joint submission.
- Without a direct GET or sufficient parent context, `businessObservation`
  stays `unknown` and `nextAction` points to manual reconciliation. This
  applies when the parent is missing for capability updates and deletions,
  territory updates, ending
  preorders, direct subscription price deletion and introductory offer
  updates and deletions. Missing plan types on promotional and win-back offer
  creation and inline win-back prices also require independent verification.
  No new dispatch is authorized.
- After dispatch, `api run apply` checks product configuration with the
  original signing identity. `api run observe` repeats only the reads.
  `businessObservation.state=matched` requires the requested configuration
  on the exact product or plan. Checks compare the manual schedule and base
  territory, requested price points and dates, offer terms or complete
  territory set and any specified future-market policy. This does not prove
  customer visibility, automatic local prices, eligibility or attribution.
  A standalone subscription price is read back at its own price point.
  An explicit PATCH list must match the complete collection.
  Standalone and inline free trials without a requested price point match
  only when the returned relationship is absent or has explicit null data.
  Subscription availability and offer code collections require a consistent
  paging total or an official self link for each page, including empty pages.
  Subscription PATCH checks each supplied metadata field and the complete
  membership of each specified relationship, including retained IDs and
  explicit empty sets. Inline promotions compare offer terms and any
  linked promotional price IDs. Additional price tiers match by retained ID
  or by quantity and price point under the exact subscription price.
  Missing plan types, incomplete inline tier details, unresolved references
  and price preservation choices require manual verification. After a successful write,
  a failed read reports its own `businessObservation.httpStatus` and any
  `retryAfterSeconds`. Read access failures and throttling block immediate
  continuation, including after phased release changes and TestFlight build
  assignment. Partial evidence leaves observation `unknown`. Only a match
  after HTTP success closes readback. An unknown write stays unknown.
- Offer code creation exposes a validated 201 resource ID as
  `createdOfferResourceID` when available. A matching campaign requires the
  product, active terms, eligibility and full prices. Without a receipt,
  a unique name can verify configuration only. Custom codes and one-time
  batches require the returned ID under the requested campaign. A batch
  also requires an explicit environment for automatic verification.
  Matched observations report `resourceID`. For a new one-time batch,
  `businessObservation.valuesReadInput` is the separate `api read` input for
  a private CSV download. The journal contains no redeemable values.
- `api run apply` takes exactly one of `--authorization` (externally recorded
  direct consent) or `--confirm` (exact plan/run phrase on an interactive
  terminal; not under `--non-interactive`; persists a 15-minute grant beside
  the journal or at a new `--authorization-output`). Grants last at most seven
  days.
- Execution checks plan/run/window and issuer/key identity before runtime
  values and rechecks the window at dispatch. Runtime locators fill only named
  body placeholders (revalidated); secret bindings only sensitive body fields,
  never IDs/targets. Consent binds locators.
- Size bounds: plans 8 MiB; input/grant/bindings 4 MiB. Journal: canonical
  JSONL, locked byte-CAS hash chain. Offer code campaign, custom code and
  batch creates use marker `pellar/api-mutations/1.1.0`. Creates supporting
  `createdResourceID` use `pellar/api-mutations/1.2.0` for key-authorized
  changes and `pellar/api-mutations/1.3.0` for generic creation with a
  sealed readback. Readers reject
  unknown markers. All other operations keep `pellar/api-mutations/1.0.0`.
  Existing journals remain readable under their original rules.
  `started` → `intent` or `cancelled`; intent →
  `completed`, `http_rejected` or `unknown`, never claimed twice; after a crash
  it is unknown. After a recorded 2xx, a matching business readback appends
  a `finished` event bound to the same intent. Uninstall retains the run until
  that event exists, including while a customer review reply is pending publication.
  2xx yields `http_succeeded` (status/hash/size, plus optional
  `offer_resource_id` on a 1.1.0 HTTP 201 receipt or `created_resource_id`
  on a 1.2.0 HTTP 201 receipt). A
  definitive 4xx yields `http_rejected` with its status; the error keeps
  sanitized Apple codes and field pointers. 408, 429, 5xx and lost responses
  stay unknown. A response-file failure after 2xx never authorizes a resend.
- Protected release, enrollment, experiment lifecycle and material-deletion
  effects are never generic; if `api show` names a native route, use it.

### 16.4 Fixed protected preparation

`api plan prepare` reads the enabled project policy, app identity and bounded
complete resource witnesses and seals one fixed `protected_operation` context
(additive, plan schema `pellar/1.1.0`).

- Input/project/policy/parent/witnesses are hash-bound; runtime bindings and
  extra body fields cannot alter the action. `pellar/1.0.0` plans and the
  phased context keep their encoding.
- Each collection proof is bounded to 100 pages and 1,000 resources; later
  pages keep first-page error classification and `Retry-After`.
- Both `api run apply` entry points re-read the facts through a mandatory
  current-policy port before claiming intent; context booleans and raw grants
  never replace it.
- Fixed routes and exclusions: [official API
  reference](../Skills/pellar/references/official-api.md) and per-operation
  catalog limitations. Zero non-deprecated protected method/path gaps does not
  mean every state, field, cascade or lifecycle action is open.

First internal TestFlight enrollment accepts one team email and one internal
group. Preparation omits the request from the returned context. The private
plan preview includes the email. Network failures during email or username
lookup omit the query URL from diagnostics. A unique tester for the app and
email stops creation with
`existingTesterID`, `groupID`, `appID` and `alreadyEnrolled`. Reuse the ID
for a separately approved membership change only when needed. Internal
enrollment seals the chosen identities and group access. Apply rechecks
eligibility before intent. If that check fails without advancing the journal,
the caller may cancel or retry with a valid grant.

`businessObservation.state=matched` confirms current membership only.
`creationAttributionVerified` and `invitationDeliveryVerified` are false.
While membership verification is pending, an inconclusive read in `apply` or
`observe` returns `nextAction.kind=blocked`. Resolve the cause before using
the supplied `api run observe` command. After verification, an inconclusive
manual check reports `businessObservation.state=unknown` for that read.
The journal stays verified and `nextAction` remains null. After a lost
response, a match tells the caller to stop. The write stays `unknown` and
local `status` still offers observation. Never resend.

`builds_betaGroups_createToManyRelationship` prepares an existing eligible
build and exact manual groups of one audience under a registered project.
This independent operation supports manual internal or external groups
and requires its own consent. Apple decides whether to accept the assignment.
Preparation and apply verify app ownership, build eligibility, audience and
absence of each requested membership. Each check uses `GET /v1/builds` with
both `filter[id]` and `filter[betaGroups]`. Only an empty complete result
proves absence. Observation checks the same app, build, group audience and
manual mode and requires the exact build as the sole match for each group.
A match confirms membership of the build in those groups. It makes no claim
about tester notifications, download or installation.

### 16.5 Independent App Store draft creation

`app-store-versions prepare-draft` reads the registered app/bundle, enabled
policy and complete platform version history. An editable
`PREPARE_FOR_SUBMISSION` draft returns `disposition=existing` with its ID and no
plan; otherwise it seals `appStoreVersions_createInstance` (only
`versionString`, `platform`, app relationship) through `protected_operation`
and returns `disposition=prepared`.

Apply rechecks policy, ownership and version witnesses; a concurrent creation
stops before intent. `api run observe` matches app/version/platform and returns
ID/state without attributing creation to the POST. Existing public versions,
active conflicting versions, ambiguous IDs, incomplete reads, older versions
and unknown states are refused. Build selection and review continue in release
workflows.

## 17. Phased releases

### 17.1 Independent phased actions

`phased-releases prepare` seals an API draft (`pellar/1.1.0`) with a typed
phased `policyContext` for `appStoreVersionPhasedReleases`.

- Actions:

  | Action | Required observed state | Effect |
  | --- | --- | --- |
  | `configure_inactive` | Configurable update, phase confirmed absent | Create an explicit `INACTIVE` configuration. |
  | `cancel_unstarted` | Configurable update, phase `INACTIVE`, no start date and no positive progress/pause counters | Delete only the unstarted configuration. |
  | `pause` | Version `READY_FOR_DISTRIBUTION`, phase `ACTIVE` | Pause automatic rollout of the same public binary. |
  | `resume` | Version `READY_FOR_DISTRIBUTION`, phase `PAUSED` | Resume that rollout. |
  | `complete` | Version `READY_FOR_DISTRIBUTION`, phase `INACTIVE`, `ACTIVE` or `PAUSED` | Offer the same public binary to all users through automatic updates. |

  A [configurable update](https://developer.apple.com/help/app-store-connect/update-your-app/release-a-version-update-in-phases/)
  on iOS, macOS or tvOS must be in `PREPARE_FOR_SUBMISSION`, `WAITING_FOR_REVIEW`,
  `IN_REVIEW`, `WAITING_FOR_EXPORT_COMPLIANCE`, `PENDING_DEVELOPER_RELEASE`,
  `DEVELOPER_REJECTED`, `REJECTED` or `METADATA_REJECTED`.
  `INACTIVE → ACTIVE`, null, reset, restart and contradictory states stay closed.
  An inactive phase with a start date or nonzero counters fails before a
  no-op or deletion. An already reached state is observe-only.
- `api run observe` checks the same app, version, platform and build,
  the original phase ID for changes and the requested rollout state.
  Cancellation needs explicit null data or Apple `404 NOT_FOUND` on the
  verified version's phase. A match records observed state without
  attributing it to the request.
- Required: registry `releaseEnabled`, app/bundle/version/build identity
  (version reads include app linkage; links-only defaults do not conflict), a
  same-platform prior public witness and a fresh baseline.
- Execution uses the API lane (16.3) with a fixed phased validator (no
  permissive default, allow callback, null transition or extra payload); the
  policy port reloads registry data, so a plan boolean cannot open a hold.
  Initial public release stays in native release (11); no pause-budget units
  are guessed.

### 17.2 Phased release inside a release plan

`phasedRelease: require_configured` composes the `configure_phased_release`
step, which has **no mutation executor**: it observes a phased-release record
with a recognized state (including `INACTIVE`, the state of a prepared
version) and seals `CONFIGURED_BY_PLAN`, never the live rollout state; its
authorization action is unreachable. Ending a rollout early is not a plan step.
`releasePolicy` spells only manual and after-approval; there is no scheduled
release.

## 18. Reports and read-only App Store Connect data

### 18.1 Analytics Reports

`pellar reports` uses only GETs for online access to existing reports.
Request creation uses an exact API plan (16.3, lookup in
`guide --topic reports`) by a profile allowed to create requests.

`reports list --name` must be non-empty and single-valued, is kept verbatim and
never auto-suffixed. A result violating an explicit filter is
`remote_state_error`. Lists use the common bounded pagination object and fail
closed on duplicate IDs. `responseOrdinal` is valid only within its
response/cursor page.

`reports download`:

- walks one bounded complete request → report → instance chain, rejects
  duplicates and keeps only the API ordinal (no concatenation, CSV parsing,
  semantic order, "latest" selection or aggregation);
- segment `url` (signed, about five minutes) is never output, persisted or put
  in errors. The data plane is separate from ASC JWT transport: HTTPS
  throughout redirects, no bearer token or configured Authorization header. A
  401/403 refreshes the exact segment once, requiring unchanged ID,
  `sizeInBytes` and checksum;
- each segment is an untransformed `.raw` file, streamed into a
  same-directory `.partial`. `--resume-policy restart` discards a tool-owned
  partial; `range` sends `Range` only for a nonempty partial and accepts only
  HTTP 206 with exact `Content-Range` (otherwise fail, keep the partial).
  Full-size partials are verified before reuse. Atomic per-segment receipts
  avoid redownloads; a final file missing its receipt is verified (size, MD5,
  SHA-256, magic; unknown content headers `null`) and the receipt rebuilt;
- the output directory must be empty or carry a matching ownership sentinel
  (owner schema `pellar/1.0.0`); `--overwrite` never accepts another selection
  or foreign directory; manifest/segment/partial/receipt paths may not be
  symlinks. The manifest, written atomically once every file is final, binds
  schema version, all IDs, report name/category, granularity, processing date,
  API ordinal, byte count, Apple checksum labeled `MD5`, local checksum labeled
  `SHA-256`, download time, content type/encoding/magic, relative path and
  completion state. It includes `requestAccessType` when returned. For
  ONGOING DAILY downloads a complete listing with known granularities,
  processing dates for every DAILY instance and a matching selected entry
  also supplies `dailyInstances` (instance ID to processing date).
  Reruns verify every file; an unlisted non-dot file in
  `segments/` is an `integrity_error`.

**Offline acquisition comparison**. `reports acquisition` reads explicit
`reports download` manifests for one numeric app. It never probes credentials,
requests a report or calls Apple. It accepts Standard DAILY App Store Discovery
and Engagement and App Downloads (also App Store Downloads) only. It verifies
the owner, manifest, segment set, sizes, MD5 and SHA-256, and reads gzip UTF-8
TSV with a header per segment (32 MiB compressed and 64 MiB decoded per segment).
It checks every row's app, including rows outside the filters. Bad artifacts,
ambiguous revisions, mixed populations, invalid dates or counts in the raw
data, and changed saved inputs are `integrity_error`. Invalid window or option
combinations are `usage_error`.

- `scope` binds appID, exact territories and devices (empty arrays mean all),
  equal calendar days and inclusive end dates. Adjacent windows are the default.
  The exposure form excludes the named day between the two windows. No time
  zone conversion, automatic window shift or inferred exposure.
- `sources` records manifest paths and SHA-256, chain IDs, request access types, names, timestamps,
  segment and row counts, columns and event or download labels. Only the
  supplied inputs are known. For each family and event Date the latest
  processingDate **containing that date** replaces the whole day before
  filtering. Equal latest dates require identical headers and row multisets
  across segments. The lowest instance ID breaks equivalent ties.
- For legacy downloads, `--requests` accepts a successful same-app
  `reports requests list --json` envelope (up to 4 MiB). Match by request
  ID only. Duplicate request IDs or conflicting types fail verification.
  The comparison pins the path and SHA-256 in `requests`. A resume can add
  that evidence once and cannot replace it.
- `baseline` and `current` give start, end, completeDays and per-date
  `coverage`. Each family is `missing`, `provisional`, `complete` or `no_rows`, with
  instanceID, processingDate and earliestCompleteProcessingDate (event Date
  plus three days for discovery, two for downloads). A jointly complete date
  has daily observedCounts. When no supplied instance contains a mature
  date before filtering, `noRowsBasis` records the evidence for `no_rows`
  (null for other states). An actual date always takes precedence, even if
  provisional. A header alone or an unrelated correction cannot establish
  coverage.
  - `snapshot` covers an interior date in one ONE_TIME_SNAPSHOT between
    its first and last app rows, up to that batch's maturity cutoff.
  - `maturity_batch` uses a non-snapshot instance on the exact maturity
    date with an app row strictly between the event and processing dates.
  - `daily_inventory` uses one DAILY listing from an ONGOING batch
    for the same request, report and family. Retain earlier listings
    as new batches arrive and prefer the latest qualifying evidence.
    Two downloaded instances in that listing must each have an app row
    from their maturity cutoff through the day before processing. Coverage
    runs between those cutoffs. Any known undownloaded instance in that
    interval splits the range. The evidence ID identifies the listing.

  `no_rows` counts toward mature days and continuity, with unknown counts
  for that family. `latestCompleteEventDate` gives each family's
  maximum and the maximum intersection, which can have earlier holes.
  `latestContiguousEnd` is the last possible end at or before the requested
  end for two adjacent complete windows of the same length, otherwise null.
- `status=pending` when any requested day lacks either mature report. That
  window's metrics, breakdown values and all deltas are null. Otherwise
  `insufficient` means a primary total is unknown or a family has a
  `no_rows` date. `observed` requires all six primary totals and no such
  gaps. All three are successful comparisons, with
  no significance or attribution claim. `delta` subtracts baseline from current
  only for known counts. `byTerritory` and `bySource` keep the union of
  observed labels with each side and its delta, including one-sided groups.
- Metrics use Counts for impressions, product-page views (Page view on
  Product page) and first-time downloads, also split out for No page and
  Product page. They never sum Unique Counts. Cells expose rows, daysWithRows,
  unavailableRows, observedCounts and hasNoRowDates. When a family has a
  `no_rows` date in the window, its cells set `hasNoRowDates` and any
  observed sums are partial. Ratios using those cells and deltas affected
  on either side are null, including every territory and source.
  No matching rows or any explicit
  unavailable count yields null. Omitted rows stay unobserved. Event ratios
  divide views or first-time downloads by impressions only when both counts
  are known and the denominator is positive. They do not link users.
- `comparableDays` is null while pending. Otherwise `weekday_occurrence`
  pairs the first Monday in each window, the second Monday in each and
  so on for every weekday, before checking counts. `calendarPairs` can be
  less than `daysPerWindow`. For each primary metric under `metrics`,
  `pairs` keeps only dates with a known daily count on both sides, including
  explicit zeros. `coverage` is `matchedDays / daysPerWindow`. The paired
  sums `baseline`, `current` and their `delta` are null with zero matches.
  Each metric can use different days. Selection can favor active days.
  Do not derive cross-metric ratios, estimate missing counts or extrapolate
  the paired delta to the whole window.
- `--output` atomically saves the data object in a new private file (0600,
  up to 64 MiB). A conflicting or unwritable destination is a
  `configuration_error`. `artifacts.assessmentPath` and
  `continuations.compare` identify the file and exact resume argv.
  `--resume` verifies the app, schema and `inputSHA256` over scope and
  manifest pins and any request listing pin, then revalidates and recomputes from raw sources plus any
  new manifests. Saved metrics are never trusted as input. This local
  evidence confers no authority.

**Offline page acquisition**. `reports pages --app ID --manifest PATH...`
groups Detailed App Store Discovery and Engagement and App Downloads (also
App Store Downloads) by Page Type and Page Title. It accepts DAILY, WEEKLY
or MONTHLY instances, one granularity per run, and never calls Apple. It
verifies manifests and segments as above and requires `Page Title`; Standard
input is an `integrity_error` that names `reports acquisition`, which in turn
names `reports pages` for Detailed or non-daily input. Every row must match
the app and have an event Date on or before processingDate.

- `--page-title`, `--territory` and `--device` are exact repeatable filters
  applied after the date inventory. `observedPageTitles` lists every title in
  the inputs before filtering, so a custom page's name can be checked.
- For each family and event Date the instance with the latest processingDate
  containing that date replaces the whole date, so a correction can remove a
  page's last row. `periods` names the chosen instance and the `superseded`
  ones. Two instances with the same processingDate for one date are an
  `integrity_error`, even when a later revision replaces both. `missingFamilies` lists dates with rows from only one
  family. An instance without rows covers no known period, so it neither
  fills nor replaces a date; `emptyInstances` lists it.
  A DAILY family is `provisional` when processed less than three days
  (discovery) or two days (downloads) after the event Date; weekly and
  monthly instances are never provisional.
- Each `pages` entry has `pageType`, `pageTitle`, `attributable` (false for
  the types `No page` and `Notification`, and for a Page Title that is empty,
  `no page` or `null`), total `suppressedRows`, per-row `counts` and `suppressedRows` by
  date, family, Source Type and event or download label, and `observedTotals`
  of delivered Counts. `counts` is null when every row in the cell was
  suppressed, and such cells add nothing to the totals. Unique Counts are
  ignored. An absent row is unknown, never zero, and `status` is `no_rows`
  when no row matches.
- `--output` saves a new private file (0600) with `artifacts.reportPath`;
  `aso assess` rejects it as an acquisition comparison. No result attributes
  `No page` rows, subtracts from Standard totals or combines granularities.

`reports subscriptions catalog` returns, offline, Apple's documented
Subscription State / Event report descriptions, variants and granularities, not
account data.

### 18.2 Performance, availability, territories

- `apps performance` returns `appId` and a typed `overview` from
  `GET /v1/apps/{id}/performanceOverviews`
  (`application/vnd.apple.xcode-overview+json`, dedicated decoder), rejecting
  JSON:API false success and a wrong app; missing observations stay null.
- `territories list` returns ID/currency; `apps availability` returns
  availability, paginated territory rows, `contentStatuses` and a conservative
  `observedStatus`.
- `apps availability-preflight` classifies each territory as available,
  unavailable, blocked, pending, unreleased, preorder or unknown (missing =
  unknown); `allRequestedCurrentlyAvailable` requires confirmed current
  availability for every target. If targets
  include `CHN`, `portalOnlyChecks` lists `aiGeneratedOrSyntheticContent` and
  `securityAssessment` (territory `CHN`, status `not_verified_by_public_api`,
  official `source`, `action` for the Account Holder or Admin to complete on
  the App Store Connect website), otherwise `[]`; they stay unverified
  regardless of availability; no private endpoint is read.

### 18.3 `subscriptions inspect`

GET-only; `--territory` is the uppercase three-letter territory resource ID.
It reads subscription groups, subscriptions, territory-filtered
`introductoryOffers`, `planAvailabilities` with each plan's available-territory
relationship, territory-filtered `prices` and each price point, and checks
UPFRONT/MONTHLY availability and price schedules. `availableInTerritory`,
introductory-offer attributes, schedule dates, `customerPrice` and per-plan
`isEffectiveNow` reflect observed ASC state, never StoreKit or arithmetic. A
nil start date is Apple's baseline; a dated entry is effective only once its
date is no later than the current UTC date. Nullable `marketSettings` /
`multiSeatStatus` pass through raw (unknown enum values kept); seats and market
access are not inferred.

A subscription with no availability rows remains visible with an empty
`plans` array. The subscription's `unmatchedPrices` array retains territory
prices without a matching non-null plan type in the availability response.
These entries contain `id`, `planType`, `startDate`, `preserved`, `pricePointId`
and `customerPrice`. They establish no sale status or effective date.

### 18.4 Apps, builds and App Store versions

- `apps list`, `apps show <appId>` — items / `data.app`:
  `{ "id": string, "name": string|null, "bundleId": string|null, "sku": string|null, "primaryLocale": string|null }`.
- `builds list` (newest first, `-uploadedDate`), `builds show <buildId>` —
  items / `data.build`:
  `{ "id": string, "version": string|null, "processingState": string|null, "uploadedDate": string|null, "expired": bool|null, "minOsVersion": string|null }`
  (`uploadedDate` ISO 8601 verbatim).
- `builds status <buildId>` — `data`:
  `{ "id": string, "processingState": string|null, "isTerminal": bool|null, "isValid": bool|null }`.
  An unknown `processingState` yields `isTerminal`/`isValid` = `null`
  (**unknown — not done**). Known: `PROCESSING` (not terminal), `VALID`
  (terminal, valid), `FAILED`/`INVALID` (terminal, invalid).
- `app-store-versions list` reports each version record for the marketing
  version and **the exact build it points at**; store-copy version rows include
  `promotionalText`, `supportUrl`, `marketingUrl`, `appStoreVersionID`, and
  listing rows `appInfoID`, `appInfoState` and `appInfoRole` (as `aso listing`
  classifies app infos).
- `app-store-versions screenshots` reports sets, ordered files, dimensions,
  checksum, delivery state and `deliveryErrors` / `deliveryWarnings` (nullable
  code/description).

### 18.5 Feedback and reviews

GET-only, newest first.

- `feedback screenshots` (`sort=-createdDate`) and `feedback crashes` (crash
  logs not downloaded). Items: `{ "id": string, "attributes": object,
  "relationships": object }`, Apple's objects **passed through verbatim**;
  every key is optional. Observed keys include `createdDate`, `comment`,
  `email` (null unless shared), `appPlatform`, `deviceModel`, `osVersion`,
  `locale`, `timeZone`, `buildBundleId`, `appUptimeInMilliseconds`,
  `batteryPercentage`, `connectionType`, `screenshots[]` (`url`, `width`,
  `height`, `expirationDate`). Screenshot URLs are short-lived signed URLs,
  never downloaded or cached.
- `feedback reviews`: items `{ "id": string, "attributes": object }`,
  verbatim. Observed keys: `rating` (int), `title`, `body`,
  `reviewerNickname`, `createdDate`, `territory`.
- Review replies use the exact API operation from `guide --topic api` (16.3).

### 18.6 Store research

`aso setup` resumes the same offline profile setup as
`init --goal apple-ads` (§4.4). Its explicit `--prepare` requests key
generation only. Neither command generates an identifier text file.
`aso accounts` and `aso popularity` accept an exact `--profile` or the
only configured Ads profile. Multiple profiles require explicit selection.
A legacy `--ads-directory` is an exclusive alternative. ASC identities never
substitute for Ads profiles.

`aso observe` and `aso popularity` save one private observation per successful
call. Both return `market` (numeric string appID, uppercase two-letter country),
UTC `capturedAt`, `source`, `sample`, `status` (empty or observed),
`artifacts.observationPath` and `continuations.assess` argv. Empty responses
are observations with no results. Failed requests do not add observations.

- `itunes_search` returns ordered software results per term, an independent
  lookup for watched app IDs and the requested limit. `observedPositions`
  gives the target's one-based index per term or null. An unavailable lookup
  stays absent even if the app occurs in a search. Descriptions are limited
  to a lead and a digest. Screenshot evidence covers the count and digest
  of ordered public phone URLs when available. No image bytes are fetched.
- `aso accounts` returns Apple Ads account IDs, optional names and roles.
  Its `status` is `no_accounts`, `single_account` or `multiple_accounts`.
  Account discovery verifies OAuth and the account list only.
  `aso popularity` requires the explicit account in that identity's ACL.
  Its `apple_ads_search_term_popularity` sample includes accountID, query,
  rows, `atLimit` and `unreturnedTerms`. It reads one page from offset zero
  for one genre and UTC period. `--help` lists the accepted genre codes, and a
  refused query returns them in `details.genres`. When present, pagination must start at zero
  and report the requested limit or actual row count. A short page leaves
  unmatched terms unknown. Only returned term scores and genre ranks are
  evidence. App ID groups the history locally and is absent from the Ads
  query. Responses outside the requested scope fail with `remote_state_error`.

`aso listing` reads one App Store Connect version by exact
`--marketing-version` and platform, plus one app info, using GET requests
only. With several app infos it fails with `usage_error` and lists their IDs,
states and `role` (`live`, `editable`, `in_review`, `replaced` or `other`,
the same classification the listing step uses) in
`details.appInfos`; choose one with `--app-info`. No app info, or more or
fewer than one matching version, is a `remote_state_error`. A missing or
conflicting platform in the response also fails before saving. Locales differing
only in case are one locale and are refused as duplicates. Without `--locale` it
reads the languages Apple lists for the storefront, mapped to locale
shortcodes from Apple's API documentation (`localeSource`
`apple_storefront_languages`). A country outside that table needs explicit
`--locale` values (`requested`), matched to ASC locales without regard to
case. The `app_store_connect_listing` sample stores appInfo and version IDs
and states, requested locales, the locales with an app info row and with a
version row, and per-locale name, subtitle and keywords only. Locales without
any localization are absent from `copy`. The command reads the existing
history before saving and returns `keywordCoverage` computed with this capture.
A missing or empty history can receive its first observation. Failure to list
an existing directory is a `configuration_error` and prevents saving.

History files are new 0600 files named by SHA-256 of their contents under
`<history>/<appID>/<country>/<digest>.json`. Each stores its schemaVersion,
market, capturedAt and `evidence` with one key, `search`, `popularity` or
`listing`, holding the same sample the command returned as `sample` (without
the derived popularity fields). New files use `1.1.0`. Search and popularity
files in `1.0.0` nest the sample under `_0` and nothing else. A `1.1.0`
listing can also be read in that wrapped form. This remains a supported input
after release. The wrapper must contain a complete sample that passes the
same checks as a flat listing. Readers leave the original bytes intact.
Writers always save it flat.
Any other combination, an unknown kind or a second key under
`evidence` is an `integrity_error`. An identical capture can reuse the
same file. Keep this directory exclusively for these observations. The
digests detect changes to local evidence, without authenticating the author.

`aso assess` reads this history offline (8 MiB per file, 128 MiB total).
It checks private ownership, schema, digest and scope. Invalid evidence is an
`integrity_error`. Missing history, an unreadable key or a conflicting output
is a `configuration_error`. A supplied acquisition file must name the same app
and exactly one matching territory. It is recomputed from pinned manifests,
preserving pending and insufficient states.

- `sources` gives paths, captures and providers. `visibility` groups by exact
  term and requested limit. Each latest status is `observed`, `not_observed`
  or `empty`. Samples include returned counts and watched app positions.
  `positionDelta` is current minus previous position only if the app was
  watched and present in both consecutive samples at different times.
- `listings` reports the latest lookup by ID and comparable changes between
  captures. Unknown fields and missing lookups yield no inferred changes.
  `popularity` preserves each dated query. `acquisition` is null when omitted.
  `limitations` and `nextChecks` identify interpretation and follow-up needs.
  `continuations.assess` reopens the same sources with any new observations.
  Both `aso competition` and `aso assess` preserve the effective `--top` in this command.
  `acquisition.artifacts.comparisonPath` names the comparison file read and
  `acquisition.continuations.compare` is rebuilt from the verified app and
  actual input path. Extend it with additional manifests and save a new
  comparison before reassessing with that file.
  The optional `artifacts.assessmentPath` names a new private assessment file.
  No result implies a device rank, causal relationship or write authority.
- `keywordCoverage` uses the latest listing capture, whichever version it
  read. `status` is `observed`, `no_copy` when no selected locale had a
  localization with a name, subtitle or keywords (no uncovered terms are
  inferred), or `no_listing`. `listing` echoes the capture, its
  `missingLocales`, `missingAppInfoLocales` and `missingVersionLocales` (null
  for captures that did not record rows), `localesWithoutText`, and
  Apple's `documentedLocales` with sources, or null.
  `matching` describes case and width folding, including dotted uppercase
  `İ` to `i`. In scripts written
  with spaces a match cannot start or end inside a word, while Han, kana,
  Hangul, Thai, Lao, Khmer and Myanmar text matches anywhere. Keyword entries split on
  `,` and `，` and group without regard to case. `fieldUsage` gives each locale's text with characters, UTF-8 bytes
  and UTF-16 units next to Apple's documented limit and unit; no violation is
  inferred. `popularityPeriods` lists each genre and month or week with
  `captures`, `latestCapturedAt`, distinct `returnedTerms` count and
  `resolvesAbsence`. A term-filtered sample below its limit
  resolves absence only if it, or an earlier capture of the same genre and
  period, returned rows; `resolvesAbsence` is true when one such sample
  exists.
  `popularTerms` holds every returned term with the latest reading per period
  (`query` is `term_filter` or `discovery`) and its `placements`: per locale
  the `field` and `match` (`contained` in name or subtitle, `entry` or
  `within_entry` in keywords). A term of several spaced words with none of
  those in a locale is placed with `field` `across_fields` and `match`
  `all_words` when each word appears in that locale's name, subtitle or
  keyword entries. `customPageCandidateLocales` lists the locales with an
  `entry` placement: only whole keyword entries can be custom page keywords,
  and only once that version is approved. Confirm with
  `custom-product-pages distribution --term`.
  `popularNotInMetadata` lists those without any placement with
  `bestSearchPopularity1to100`, highest first; it is null when the returned
  rows carry no score, and those terms come last. Each
  `keywordTerms` entry has per-period `queries` statuses: `returned`;
  `not_returned` when a term-filtered sample that resolves absence omitted it,
  meaning Apple reported no popularity for it there, not that nobody searched;
  `unresolved` otherwise, for example a query before the period was published
  or at its limit. Its overall `status` is `returned`, `queried_not_returned`,
  `queried_unresolved` or `not_queried`. `keywordStatusCounts` counts entries
  by overall status, omitting zero counts. Returned rows use folded matching.
  Each group displays the first spelling found across selected locales.
  A filter counts as a query for the group if it exactly matches any spelling
  present in those locales. For example, if the listing contains `RUN` and
  `run`, either filter counts. An empty result for `Run` establishes nothing
  about either spelling. Discovery samples never prove absence.
  `duplicates` lists keyword entries and name or subtitle words that
  match at least twice by the same rule, with each occurrence's `match`
  (`contained` in name or subtitle, `entry` or `within_entry` in keywords). A
  word found only in names and subtitles of different locales is not
  reported. `nextChecks` flags an app info and version whose live states
  differ, reading the deprecated `appStoreState` when `state` is absent.
- `competition.status` is `observed` or `no_search_samples`.
  `competition` uses the latest search sample per term and the top `--top`
  results (default 10). Each result gives position, app ID, name, seller,
  ratingCount, averageRating, genre, `nameContainsTerm` by the same rule and
  `subtitleContainsTerm` null, because the Search API has no subtitle. Terms
  report limit, returned, shown, the target's position and `targetStatus`:
  `shown`, `returned_beyond_top` or `not_returned` within the sample. `overlap` lists
  apps shown for two or more terms, the target and watched apps, named as
  their most recent capture shows them.
  `aso competition` returns the same object offline with market and
  `continuations.assess`. No difficulty or volume is computed.

### 18.7 Apple Ads paid search

The `appleAds` capability uses the separate Ads profile or explicit legacy
Ads directory. `aso accounts` discovers the account. `ads inventory` returns
account ID, currency, timezone, roles, `hasWriteRole`, app ID, country and
placement. The unexpanded view includes app availability, storefront
eligibility, campaigns and default creatives. An expanded campaign includes
its ad groups, keywords and ads. This is current, nondeleted configuration.
The expanded inventory and all plan views include `defaultAdNotice`.
Apple can automatically supply a default ad from the App Store product
page even when the API returns no ad records. The dashboard can label
that default ad active under paused parents. Never infer a resource ID
or a lack of delivery risk from an empty `ads` array.

`ads inventory --creative ID` is a read-only alternative to `--campaign`.
It verifies the account, product page destination and app before looking up
[creative review records](https://developer.apple.com/documentation/apple-ads-platform-api/find-rejection-reasons)
by app ID. It returns `creative`, `matchingRejections` and `coverage`.
Only records linked to the selected creative with matching or unspecified
market, source and placement are included. The projection omits comments
and returns record IDs, country, placement, available language code and symbolic reason
codes, levels and types. Missing eligibility remains unknown even when
the creative is VALID. An empty list does not establish approval, diagnose
an ad validation error or resolve an uncertain write.

`status` is advertiser intent. `systemStatus`, limiting reasons and
`displayStatus` come from Apple. `hasWriteRole` is true when the selected
account's ACL contains an exact match for `Admin`, `API Account Manager`,
`API Campaign Manager` or `Limited Access: API Read & Write`. A recognized
role is required at both plan and apply time. It does not establish resource-level
write access, billing readiness or consent. Reads never change roles.

`ads inventory --page ID --locale L` reads the ASC page under the
independent `--asc-profile` or ASC defaults, then checks Ads visibility,
market eligibility, locale, copy and device asset IDs. It lists matching
reusable creatives. `--page` is the ASC resource ID. The UUID for
`destination.parameters.productPageId` comes from the verified app URL
and must match the Ads product page. Compare page UUIDs independently of
letter case. Preserve raw readback evidence and exact non-UUID fields.
Inventory and plan output include `storefrontLanguage` with the documented
locales, selection and `supported` (true, false or null for unknown).
Only true permits enabling that custom destination. The locale checks
materials and does not set language targeting or verify rendered screenshots.
Each eligible phone or tablet class needs localized assets. Preserve asset
order and original device keys, including `ipadPro`. For a custom creative,
check the explicit `targeting.deviceClass.include` of every affected group
using it against those eligible classes. Absent targeting uses the eligible
classes. A conflicting or unrecognized selection blocks the change.
Readback of a new creative or paused ad requires assets for every class
eligible at that time. If they no longer qualify, the run stays unknown with
`issue=page_unverified`. Reconciling completes it, without another create,
once the same page qualifies again. If the approved version or its Ads assets
changed in the meantime, the run stays unknown: inspect the recorded ID and
prepare later changes against the current page.
`deepLink` compares the in-app destination of the approved ASC version with
the one Ads returns for the page. Each side has a `state`: `configured`,
`none`, `product_page` (the page's own sharing URL) or `not_returned`, and its
`url`. `comparison` is `conflict` when both are `configured` with different
URLs or one is `configured` and the other `none`, `unverified` when a side is
`not_returned` or `configured` meets `product_page`, otherwise `match`. The
object is sealed in `customPage` and repeated at the top level of `ads plan`.
`deepLinkNotice` explains it and is never sealed. A conflict blocks
`enable` with `issue=deep_link_conflict`. An unverified comparison does not
block, so test where the ad opens on a device.

**Attribution.** `ads report --include-ads` adds `ads` rows keyed by ad
and group with the report-time creative ID, type, productPageId and metrics.
Missing metadata stays unknown. Historical destination changes can affect
the interpretation. `ads report` returns `source=apple_ads_attribution`,
`observedAt`, `timeRange` (1–90 inclusive ORTZ days), the selected single-market
campaign and separate spend-ordered `campaigns`, `keywords` and `searchterms`
arrays. The campaign report filters by `id`, while the keyword and search
term reports filter by `campaignId`. Campaign and keyword requests include
`EMPTY_METRICS` so Apple can return inactive entities. A returned row alone
does not establish delivery. The search term report only requests observed
terms. An empty result object without a rows key is valid only on an initial
page with offset, page size and total count all zero.
These are campaign-wide historical totals, even if targeting has
changed. A range longer than one day is requested with `DAILY`
granularity, which Apple limits to 90 days; Pellar keeps only each row's
`totalMetrics`, and a row without it fails the report. Rows identify the ad group, purchased keyword ID, text and match,
observed search term text and source where available. `totalMetrics` retains
reported counts and money including `localSpend`, `impressions`, `taps`,
`tapInstalls`, `viewInstalls` and `totalInstalls`. The `computed` fields
`perTap`, `perTapInstall`, `perTotalInstall` divide spend by the corresponding
count with decimal rounding to six places. Money uses decimal strings and
account currency. Missing rows, suppressed fields, null metrics and costs
without a positive denominator convey no measured value. No level is added
to another. Apple Ads attribution is independent of ASC search totals.

`ads weekly-terms` returns `source=apple_ads_low_volume`, UTC weeks selected
by Sunday within a 1–28 day range starting within 65 weeks, for the whole
app and country across campaigns. Its `rows` retain search term, week,
low-volume share and available metrics. Standard and weekly reports are
separate. Both support private, exclusive output. Query pagination must
prove a consistent offset and total count (maximum 50,000 rows per query).
An interrupted or inconsistent report produces no saved comparison.
An Apple Ads HTTP failure carries `httpStatus` and, when Apple names one,
its symbolic `appleErrorCode`. HTTP 429 is `rate_limited` with
`retryAfterSeconds` from `Retry-After`, else `RateLimit-Reset`. Pellar
neither waits nor retries. String sets such as status reasons are sorted,
because Apple returns them in varying order.

**Single effects.** `ads plan` seals one request from the validated
`change`, OAuth identity fingerprint, `context` snapshot, original `before`
fields, `createdAt` and required `authority` in `draft`. `planHash` is the
canonical SHA-256 of this draft. The plan and sibling `.jsonl` journal
are private, exclusive files. `ads status` loads both offline. Plan and
grant input errors retain `configuration_error` (78). Missing and unsafe
files report the affected input and recovery step separately from invalid
contents. Recovery requires the original plan and journal. `ads cancel`
closes only an undispatched local proposal as `cancelled`. It cannot pause
delivery or close an unknown write. Both previews
show proposed `after` configuration, UTC schedules, current serving evidence
when available, daily amounts and full unchanged month equivalents.
The monthly comparison uses 30.4 times average daily budget. Days can exceed
the average, edits can be prorated and shorter flights affect the limit.

- `create-campaign`, `create-group`, `create-keyword`, `create-creative` and
  `create-ad` require `create_inactive`. Serving objects start PAUSED.
  Without page selectors the reusable creative uses the default product page.
  With `--page` and `--locale`, create a CUSTOM_PRODUCT_PAGE creative or
  associate its verified ID via a PAUSED ad under two paused parents.
  The independent ASC signer and approved destination are sealed in
  `change.customPage`. Repeat the same ASC identity at apply and reconcile.
  Creative review and eligibility are separate from configuration readback. Campaigns use
  PAYG, TAPS, MANUAL_CPT, a single country and search results. New groups
  turn Search Match off. Campaigns and new groups need ordered bounded
  UTC timestamps with milliseconds. Keywords require EXACT or BROAD and
  an explicit bid. Text and match cannot be updated in place.
- `budget`, `group-bid` and `keyword-bid` change exactly one monetary setting.
  Positive decimal input has at most nine integer and two fractional digits
  without leading zeros. This is a local representation limit. Apple may
  impose additional limits. Increases and replacing an inherited keyword
  bid require `increase_spend`, decreases require `decrease_spend`.
- `enable` requires `enable_delivery` for each campaign, group, keyword or ad.
  `pause` requires `pause_delivery`. Neither action changes a bid or budget.

Management beyond pause requires an eligible app and, for existing
campaigns, a bounded manual CPT schedule with no shared orders, known group
bids and Search Match off. Active ads checked for a bid or budget edit
must reference this app's default page or the explicitly verified CPP.
Custom creatives require VALID status and explicit placement and country
eligibility before association or activation. Repeat page selectors for
activation or financial edits involving active custom creatives. Match
the target ad's own creative, or the enabled ad of the selected group for
group and keyword changes. For campaign activation a selected page must
match an enabled ad under an enabled group. Ads in paused groups neither
supply the selected page nor gate campaign activation on their review
status. The full tree, including paused groups, remains bound to the plan.
Inspect any default ads as well.
Enable checks placement eligibility and ad-level `systemStatusReasons`.
When a non-running ad has no reason in the listing, check the exact ad by
ID. Require RUNNING without blockers or NOT_RUNNING with PAUSED_BY_USER
alone. An unresolved, pending, rejected or incompatible ad blocks activation.
Pause remains available. A default ad may serve when a custom ad is on hold.
For activation, budget changes and bid changes, readback compares parent
and child IDs, associations, delivery settings and statuses against the
sealed tree with only the requested switch or amount applied. It also
compares each affected group's effective device classes (explicit targeting
within current eligibility, otherwise all eligible classes) with the sealed
ones. A difference keeps the run unknown with `issue=device_scope_changed`,
`adGroupID`, `authorizedDevices` and `observedDevices`.
A mismatch observed after
dispatch keeps the run unknown and exposes the recorded observation in
`lastEvent.evidence`. If a creative loses eligibility after activation,
retain the observed switch status, creative ID and available status codes
with `issue=creative_not_ready`. Check delivery immediately. Reconcile the
same run after the blocker clears. Never repeat the switch.
The event recorded with Apple's response already holds the observed status.
If a check fails after Apple returned the changed resource (a rate limit,
for example), the unknown event has `reason=readback_interrupted`, the
failure's fields and the observed status, budget and bid. An `observedStatus`
of ENABLED means the object may already deliver: check it immediately, then
reconcile.

While a run is unknown, `ads status`, `ads apply` and `ads reconcile` return
`lastObservedState`. It is null until an answer about the object after the
change was recorded. It holds `observedStatus` (absent for creatives),
`systemStatus`, `observedBudget`, `observedBid`, `observedBidStrategy` and
`observedAt`, the time of the answer they all come from. `lastEvent.occurredAt`
can be later. A field that answer omitted is null.
A failed `ads reconcile`, also during sign-in or for a wrong identity, keeps its
original code and details such as `retryAfterSeconds`, adds the same fields and
opens with the delivery warning for ENABLED. A failed `ads apply` does the same,
with code `interaction_required` once the change was sent. A refused
`ads cancel` adds the fields too. For a creation that could not be verified,
each of these failures instead has `issue`, `returnedID` and `observedStatus`. If
the journal cannot be written or read, the failing command still reports what it
knows.
- Readback can receive the object more than once, by ID and in listings of its
  campaign. The newest read by ID with a status of ENABLED or PAUSED counts, also
  if a later check or request fails. A listing that says ENABLED counts too. One
  that says PAUSED does not: rows have no order, can repeat an ID and may be
  older. So ENABLED and its warning stay until a later read by ID says PAUSED.
- A read by ID is an answer to a request for this object that confirms its ID and
  account and that it was not deleted. If Apple returns this object in answer to
  a request for another one, that counts like a listing.
- An answer without the account or deletion field, or without the ID of the
  requested object, counts only if it says ENABLED. It starts the warning and sets
  `latestReadIncomplete`.
- A listing that repeats an ID stops readback with `issue=duplicate_id`.
- Only one `ads apply` or `ads reconcile` at a time works on a run. Another one
  stops with `interaction_required` before it contacts Apple. `ads status` stays
  available. The claim ends with the process and covers one machine. It uses
  `<plan>.jsonl.resume.lock`, which must not be deleted during a command.
- An answer whose status is missing or is neither ENABLED nor PAUSED does not
  replace the last known one. The run stays unknown with `issue=incomplete_read`,
  also if other settings differ. `latestReadIncomplete` is then true until a read
  by ID has a status. Without any earlier status, `observedStatus` and
  `observedAt` are absent.
- An object whose own app, market, parent or product page no longer matches is
  recorded with `issue=target_changed`, even without a status. This includes
  Apple's response to an update.
- `lastIssue` is the code of the newest recorded difference other than
  `incomplete_read`, and absent if that difference has no code. Readback stops at
  the first difference. An interrupted read does not clear it, a change of status
  does.
- A failed journal write is checked and repeated once. If the ID of a creation
  still cannot be saved, `ads apply` fails with `reason=resource_id_not_saved` and
  returns it as `returnedID`. If the creation response has an unexpected parent,
  account or existing ID, it fails with `issue=unverified_creation` and
  `returnedID`, which `lastEvent` keeps. The same applies without `returnedID` if
  the response says ENABLED but has no ID. Check that object with the owner. The run
  stays unknown without `resourceID`, and `ads reconcile` never adopts it.
- Each readback is recorded with its time, except for an unchanged result in the
  same second. A result is unchanged only if its state, `reason`, `issue` and error
  are the same. Once a journal has 100 events, a result that differs only in
  `observedAt` or `retryAfterSeconds` is not recorded again. A command that fails
  after such a read still reports its time. Others show the recorded one.

**Consent and recovery.** Only `awaiting_authorization` offers an incomplete
`authorizationTemplate`. The private grant requires its own schema,
`planHash`, `runID`, UUID `authorizationID`, exact `authority`, direct
`confirmationText`, `authorizedAt` and exclusive `expiresAt` (RFC 3339,
at most 900 seconds). `ads apply` checks the selected identity, ACL and
fresh configuration, records the intent with the grant digest and checks
the grant again before dispatch. No remote compare-and-swap is assumed.
A pre-dispatch abort invalidates that grant. A changed baseline requires a
new plan. A dispatched or ambiguous write is never repeated. A failed
dispatch or failed readback may return `interaction_required` with
`status=unknown`. The unknown event keeps `httpStatus`, `appleErrorCode`
and `retryAfterSeconds` when Apple answered, even when Apple refused.
For platform errors, optional `appleErrorDetails` preserves symbolic
codes from the first eight details and recognized field names only.
Free-form messages and submitted values stay out of the journal.
Always inspect the journal after interruption.

`ads reconcile` reads by recorded resource ID only. A lost creation ID
stays unknown pending owner investigation. A returned ID alone cannot
complete a change. Only matching remote configuration after a separate
read produces `complete` and records the ID, app, configuration and observation
hashes, plus available status evidence. An OK envelope can still report
`unknown`. Completion establishes configuration, without proving delivery,
attribution or revenue. Prior ASO, ASC and release artifacts confer no
authority and remain unchanged.

### 18.8 Market intelligence and product discovery

`guide --topic market` links the [discovery workflow](../Skills/pellar/references/discovery.md).
`market scan` and `market research` make read-only requests. Public requests
have no credentials. Only `--ad-account` with explicit periods uses the
existing Ads identity and ACL. No owned app is required. Public search uses
software samples of 5–200 rows. Free charts request 100 per chart. Ads pages
contain up to 100 terms each. Review pages stop at the requested bound or
end of feed. Developer lookup requests up to 50 software entries. The live
transport rejects redirects and paces public reads. When a public read gets
HTTP 429 with a `Retry-After` of up to 60 seconds, the run saves its progress,
announces the pause on stderr, waits that long and tries the request once more.
A run waits up to ten minutes in all. A longer or missing delay, a second 429 for the same
request and any 429 from Apple Ads defer all outstanding work. Missing fields,
omitted feeds and incomplete pages remain unknown.

`market replay` imports an offline manifest (up to 500 files, 8 MiB each,
256 MiB total). Each capture writes a new private `pellar/market/1` snapshot
(up to 128 MiB) with country, recipe, source records, timestamps and failures.
Where Apple shows English by default and supports another local language, live
searches ask for local titles, except in English-speaking regions. The
language changes neither the results nor their order. A failed request that Apple
redirected names the target in `redirect`. A successful command means the file was saved. Inspect `status` (captured,
partial or empty), `failures` and `unavailable`. For partial live runs use
`--reuse` with identical settings and a new destination. Live runs also save
progress to `--output` after every ten successful requests and before each
rate limit pause. If the process
stops early that file remains, with a `checkpoint` failure whose reason is
`unfinished`. A file of a run that is still going looks the same. Pass it to `--reuse` to continue. `market cross` counts those
ten requests per country and saves every country each time. With `--reuse`, the
file of an unfinished run also holds the earlier answers it has not reached yet. A short run can still stop without a file. A missing or
unreadable snapshot or manifest, a snapshot that is not 0600 and an unsupported
snapshot schema are `configuration_error`. The message tells a missing snapshot from an unreadable one. A malformed snapshot is `integrity_error`.
Replay rejects a search file whose store links name another country. It keeps the first copy
of a review per app. A file with only known reviews fails as
`duplicate_reviews`. Weekly and monthly periods from one source need separate
snapshots. Later files of the other length fail as `mixed_period_lengths`
and `market report` rejects a mixed snapshot with `usage_error`. Public response
bodies are normalized. Reviewer identities and OAuth secrets are excluded.
Keep these files private, including account IDs, terms and raw review text.

`market report` reads snapshots offline. It emits `markets`, `pairedSupply`,
`criteria` and `limits`. Each market has source summaries, categories, terms,
top-five overlap by app ID and optional full `--evidence`. Category totals
count distinct sampled queries within a genre. A query with several demand
sources keeps one term row per source and counts once. Order by matches,
supply leads, evaluable rows, demand coverage, chart size and genre. The
denominators are selected samples. For a duplicate query use the latest
search and list the duplicate. For a chart sampled twice use the latest sample. Capture times compare as instants and capture
days in UTC. The newest period per source determines
current popularity. Conflicting scores suppress the full screen. Annual
range, peak weeks and median require 52 consecutive weeks. Four-week change
requires both endpoints. No interpolation. Across countries `--pair` aligns
user-selected queries for inspection with no pooled score.
`sameDayLimitAndAdequate` also requires the same `media` search filter.
Replayed `search` files carry no `media` filter, so a pair with a live scan
stays false.

`market cross` samples 1–5 storefronts without a term or an app ID. It reads up
to 100 free, paid and top-grossing positions per chart in each country. All
categories except `CATALOGS`, whose feeds are empty, are included by default. It then
looks every product up to `--top` up by ID in all of them, up to 100 IDs per
request. IDs missing from an answer are asked for once more. It writes one
market snapshot per country (`JP.json`) into `--output-directory`. The
storefronts share one request pace and one rate limit. `--reuse` takes the
directory of an earlier run with the same settings, keeps its answers and
sends the rest. Lookup records list the requested `ids` and drop screenshots,
device lists and long texts. Where Apple shows English by default and supports
another local language, a last pass (`localMatch`), again except in
English-speaking regions, asks for the title and
description of every returned product in that language. `localName` is the title
Apple returned then, when it differs. A country code
outside Apple's table is a `usage_error`. `market report` ignores these lookups and the paid
and top-grossing charts.

`market leads` lists products in one country that merit a closer look. It reads
up to 20 `cross` and `scan` snapshots of that country offline and draws no
conclusion. `leads` holds one group per kind with the number `matching` and up
to `--rows` products. `fast_start` is a recent release with votes, next to the
median votes of other new products in the same genre and searches. Its cautions
are `low_rating`, `not_charted_here` (only looked up because another country
charts it) and `older_app_id` (the ID precedes long-released products). `earning_low_rating`, `earning_stale` and `earning_not_localized`
need a place on a paid or top-grossing chart. They mark a low rating, no
recent update, and no local language declared or detected in the store text or a
text in the wrong Chinese script.
`local_listing_unchecked` warns that the local store text was not read.
`earning_steady` lists the others there with enough votes and none of these
weaknesses, with `languages_unknown` or `update_unknown` when one could not be checked. `seller_has_newer_app` warns that the developer may have moved on. With an
earlier `--baseline`, `recent_low_ratings` marks products whose new votes
average well below their earlier rating, and `rank_rise` those that climbed or
entered the same chart. A group without its evidence has `checked: false` and
names it in `missing`: `finished_snapshot` (every group of an unfinished run), `listings`, `paid_or_grossing_chart`, `language`,
`baseline`, `chart_in_baseline`, `longer_chart` (the earlier charts are shorter
than `--min-rise`), `listings_in_baseline` or `products_in_scope`
(all sampled products are games or outside `--genre`). With `--genre` only
evidence in that category counts. A product known only from searches belongs to
its store genres. Its zero is not a finding. A product can appear in several groups, named in `alsoIn`. Games are left out
unless `--games` or `--genre GAMES` is given. `because` carries the measured values and
`criteria` echoes every threshold and the order of each group. `coverage`
counts the charts, searches and listings behind the result, the listings that
reach `minRatings` and the charted products below the looked-up ranks.
`coverage.earning` counts the listings on paid and top-grossing charts, those with
`minRatings` votes and those rated below `maxRating`. `--compare` takes snapshots
of other countries. Each lead then shows its chart, rank, votes and rating there
in `elsewhere`, products charted in fewer of those countries come first, and
`compared` counts the charts both snapshots sampled.

`market gaps` reads those snapshots offline and compares every ordered pair.
`from` is where a product is charted and `to` is where a gap is sought.
`directions` hold `statuses`, `categories`, the number `matching` and up to
`--rows` products. A product's status is `returned`, `not_returned` (two
completed lookups without it), `unconfirmed` (one), `query_failed` or
`not_queried`. The last three are never gaps. Kinds are `not_returned`,
`no_local_language` (declared languages exclude the target's, insufficient
when the description there is already in one),
`listing_not_localized` (declared, but the description there is detected as
another language, and Apple gave no local text when asked for one, it matches the
one at home, or it is in the wrong Chinese script) and `low_local_rating` (a local
language is declared, ignored on too few votes when another kind matches).
Descriptions are compared on their first 600 characters. A returned product
without declared languages, or whose local store text was not read, is `unknown`
unless a kind matches. A product screens as `gap` when a kind matches and
its rating and votes at home meet the thresholds. With thinner evidence it is
`insufficient`, listed on `--include-insufficient`. Each product carries both
storefronts' metrics, chart positions, product and lookup links, capture
times, the matched conditions, cautions and weak local peers. Those share a
chart and store genres and are evidence only. `criteria`
echoes every threshold. `--app` shows full evidence for any charted product and
lists other IDs in `notCharted`.
Local languages are Apple's languages for the storefront and the most likely
one for the region, without English unless Apple supports no other. In
English-speaking regions, such as US, CA and SG, only English counts. Where
Apple shows English first, English counts as well unless at least half of 20 or
more charted products declare another local language. `languageSource` then is
`storefront_or_english` instead of `storefront`, and `localLanguageDeclared`
carries the counts. `--language` replaces the set (`option`). A country outside
Apple's table can have none (`unknown`). Categories order by gaps, evaluated products and
name. They count each product once per category. Statuses and kinds are
evidence for research, not proof of publication, usable localization or
demand.

A supply lead needs five results with known vote counts, at least three
sufficiently rated, no unclassified high-vote incumbent, at most one strong
app (4.2+ and 1,000+ votes) and at least two low-rated apps (positive rating
below 4, at least 50 votes). A candidate also needs relative demand of 55+
by default. `--rows` lists more results per query without changing a score.
`supply.games` counts confirmed games in the first five results. Genre IDs
take precedence (6014 for games). Without IDs, a primary name of `Games`
confirms a game. Other results without IDs count toward
`supply.gameGenreUnknown` because secondary genres are missing. A confirmed
game outside a games query adds the `games_in_top_five` caution.
`newcomers` counts all returned products released within 365 days and
`newcomersWithFewRatings` those of them known to be below `--min-ratings` votes.
Both are absent when no release date is known. In
`market leads`, `newcomers` are products released within `--new-days`.
The value must be positive and leave room for the additional 365 days used
to identify established products.
`--strong-ratings` replaces the 1,000 votes for small storefronts.
Filters are echoed. The broader sensitivity count uses 4+ and half those votes. Order by screen, supply lead, higher popularity, fewer strong
apps, more low-rated apps, then term, genre and source. Seller HHI sums
squared shares of the top five positions when every seller is known.
Recent launches are at most 180 days old. Stale versions are at least 730
days old. Growth flags require comparable older searches and at least five
points of popularity growth without an increase in strong apps. These are
screening heuristics. Chart rank, term rank and search API position have
different meanings and provide no install or revenue estimates.

## 19. Milestones (agentTasks) and release tags

### 19.1 `agentTasks`

`run start|status|reconcile|resume` and `release --stage status|reconcile|resume`
return `data.agentTasks` (empty when no milestone is reached). Every item has
all of these fields, `null` when unknown:

`kind` (`release_milestone`), `milestone` (`build_processed`, `testflight_distributed`,
`submitted_for_review`, `released`), `channel` (`app-store`|`testflight`),
`project`, `repository` (canonical `{host,path,endpoint?}`), `rules` (`{file, section}`,
repository-relative, from the descriptor's `sourcePolicy` and
`followUp.rulesSection`), `app` (`{id, bundleIdentifier}`), `marketingVersion`,
`build`, `sourceCommit`, `planHash`, `runID`, `promotion`
(`{predecessorPlanHash, predecessorRunID, sameBuild}`), `occurredAt` (when
Pellar recorded the proving event), `appleTimestamp`, `appleTimestampSource`,
`releaseAuthority`, `followUp` (`{permission: act|report_only, reason, tagPolicy, completionPolicy?}`),
`stepID`, `eventSequence`.

- Values come from the sealed plan and journal: `sourceCommit` is
  `artifact.sourceCommit` (= `source.commit`); `occurredAt`/`stepID`/
  `eventSequence` identify the proving journal event.
- `project`: for `run …`, bound only when exactly one registry project matches
  the plan's bundle ID (a missing or unreadable configured registry fails
  instead); `release` uses its bound project. No local path is output.
- `build_processed` (this run's `wait-for-build-processing` sealed a VALID
  build) and `testflight_distributed` (first sealed `distribute_testflight`)
  exist only when the tag policy declares their template; both have
  `appleTimestamp: null`, source `not_recorded`.
- `submitted_for_review`: `submit-app-store-review` sealed (only with a
  `submitted_date` and a submission not in UNRESOLVED_ISSUES); `appleTimestamp`
  is its `submittedDate` (`asc_review_submission_submitted_date`). When the
  owner submitted the run's draft in App Store Connect, the item and submit
  seals carry `review_submission_item_origin` and `review_submission_origin`
  (`outside_pellar` or `unattributed`). Recovery requires a submitted date at
  or after plan creation and submission authorization to the second, and the
  planned release type. Pending reviews require a `READY_FOR_REVIEW` item
  with both version and submission in `WAITING_FOR_REVIEW` or `IN_REVIEW`.
  For a first observation after approval
  on a manual plan, the recovered steps require `review_submission_state=COMPLETE`,
  a nonempty `submitted_date`, `review_submission_item_state=APPROVED` or
  `ACCEPTED`, `release_type=MANUAL` and `app_version_state=PENDING_DEVELOPER_RELEASE`.
  This evidence does not grant a release. The milestone's `followUp.reason` is
  `submitted_outside_pellar` when the submit seal says `outside_pellar`, or when
  the seal has no origin and, before it, the step has no `apply_accepted` and
  its last `apply_started` was closed by that attempt's `step_waiting` or never
  existed (Pellar's write never took effect). `unattributed` follows Pellar's
  own open attempt and is Pellar's. A later verified submission of the same
  item during review monitoring carries `review_resubmission_origin=outside_pellar`.
  The first waiting or successful observation of the latest verified
  `submitted_date` supplies the milestone's `eventSequence`, `occurredAt`
  and `appleTimestamp`. Equivalent timestamps denote one review even when
  their UTC offsets or fractional seconds are formatted differently.
  Polls and approval keep that event. A later submission starts a new
  milestone observation. The original submit seal remains unchanged.
- `released`: `monitor-app-store-release` sealed, or any event of this run
  observed its version in READY_FOR_DISTRIBUTION / READY_FOR_SALE (a manual
  release observed by reconcile suffices). `appleTimestamp` is null
  (`not_exposed_by_asc`); `occurredAt` is the observation time.
- `releaseAuthority`: `pellar_release_grant` (a release request proved by ID
  or a transition after dispatch), `pellar_automatic_after_approval` (automatic release after a
  submission Pellar sent) or `outside_pellar`, including an automatic release
  after a `submitted_outside_pellar` submission. An already released manual
  version observed without an open attempt seals `already_released` as
  `outside_pellar`, with null request ID, authorization ID and authorization
  time, and `release_side_effects_acknowledged=false`.
- The same run under the same policy always derives the same tasks; Pellar
  touches no git here. Caller handling:
  [completion](../Skills/pellar/references/completion.md).

Protocol rules:

1. Evolution is additive only; existing field semantics never change.
2. Callers that do not recognize a `kind`/`milestone` only report it and take no
   action.
3. The idempotency key is `(runID, milestone)`.
4. Pellar's release authorization never covers follow-up actions.
5. Report-only by default: a caller may act only when the project's `followUp`
   says `act` for that milestone, and still within its own harness permissions.
   `reason`: `project_policy`, `no_project_policy`, `project_unresolved`,
   `released_outside_pellar`, `submitted_outside_pellar`, `owner_approved`.
   Permission keys are `buildProcessed`, `testflightDistributed`,
   `submittedForReview`, `released`, `releasedOutsidePellar` and
   `submittedOutsidePellar`, each defaulting to `report_only`.
6. A release with `outside_pellar` authority is governed only by
   `followUp.releasedOutsidePellar`, and a submission the owner made in App
   Store Connect only by `followUp.submittedOutsidePellar`; both default to
   `report_only`.
7. The owner may take back one run's milestone made outside Pellar:
   `tags plan` and `completion plan` take repeatable `--owner-approved
   submitted_for_review|released`, which sets a reached milestone whose reason is
   `released_outside_pellar` or `submitted_outside_pellar` to `act` with reason
   `owner_approved`, and echo `ownerApproved`. Any other milestone is unchanged.
   Nothing is stored: pass it on every check until the item is `done`; a
   created tag stays `done` without it, and `run status` keeps the policy's
   permission. A report-only review candidate is not cited as `{rcTagName}`,
   and once the final tag is verified no candidate tag can follow, so ask
   about the review milestone before the release.

### 19.2 Tag policy declaration

Descriptor `tags`: `{remote="origin", baseBranch="main", releaseBranches=[],
timeZone="UTC", releaseNotesLocale?, adoptedAt?, buildProcessed?: {name,
message}, testflightDistributed?: {name, message}, submittedForReview?: {name,
message}, released?: {name, message}}`, at least one template. Default
declaration, presets and scheme detection/change: [tag-policy.md](tag-policy.md).

- Schemes: `release_candidate`, `final_only`, `prerelease_chain`,
  `every_build`, `custom`.
- `name` must use `{marketingVersion}`; counter templates
  (`testflightDistributed`, `submittedForReview`) exactly one `{n}`;
  `buildProcessed` `{build}` and no `{n}`; `released` no `{n}`. Characters:
  letters, digits, `._/+-`. No template may produce a name another template
  matches.
- `releaseBranches`: distinct names or patterns with at most one `*`, not
  `baseBranch`. `adoptedAt` maps milestone keys to the ISO 8601 time a scheme
  change added them; earlier observations are `not_declared`.
- Optional `previousNames` maps milestones to earlier preset spellings for
  recognizing existing tags; creation uses the active template.
- `message` is an array of lines. Placeholders: `tagName marketingVersion build
  n runID planHash predecessorPlanHash predecessorRunID date appleTimestamp
  occurredAt sourceCommit releaseNotes rcTagName if:promotion
  if:sameBuildAsPredecessor`. A line with a valueless placeholder is omitted; a
  true `{if:…}` renders empty. `{date}` is `appleTimestamp ?? occurredAt` in
  `timeZone`; `{releaseNotes}` is that locale's sealed `whatsNew`.
- Invalid templates are `configuration_error` at registry load. Omitted or null
  `tags` means the default declaration; an explicit one replaces it whole and
  never falls back when invalid. The default grants no action permission.
- `projects configure --section tags` answers:
  `tag_scheme=release_candidate|final_only|prerelease_chain|every_build`,
  `tag_prefix=v|none`, `tag_counter_separator=dot|none`,
  `release_branches=<pattern>[,…]|none`; saved only with `--write`. It returns
  `data.tagScheme`: `{scheme, source, milestones, releaseBranches, adoptedAt,
  detected: {scheme, prefix, counterSeparator, evidence[]}|null, recommended,
  suggestion, schemes[{id, summary}]}`. A save records `adoptedAt` only for
  added milestones and gives them the project's `released` permission.
  Detection reads local tag names via `for-each-ref` only.

### 19.3 `pellar tags plan`

Runs only `remote get-url`, `for-each-ref`, `cat-file -e`,
`rev-parse --verify`, `merge-base --is-ancestor`, `ls-remote`; never fetches,
tags or pushes.

- Response: `tagPolicySource` (`default`|`project`), `releaseBranches`,
  `tagScheme`, `tagSchemeSuggestion` (string or null), `ownerApproved` (19.1
  rule 7). Per reached milestone:
  `{milestone, status, tagName, target, message, matchedBy, remote, findings,
  commands, shellCommands}`; `target` is the sealed source commit;
  `shellCommands` are `commands` with POSIX single-quoted arguments. Callers run
  `shellCommands` verbatim or `commands` as argv without a shell, never
  re-quoted.
- Counter tags: one per run and milestone, numbered per version and template
  (N = highest + 1). An existing counter tag matches only by a standalone
  `run <UUID>` line for this run (case-insensitive; `matchedBy: run_id`), never
  by planHash alone. A new message missing this run's marker gets it appended.
  A template rendering another run's marker, or a tag declaring this and
  another run, is `blocked` (`conflicting_run_markers`); repeated same-UUID
  markers are fine. Build and final tags match by name (`matchedBy: name`).
  A final tag present locally and remotely as the same object at this commit
  completes the milestone (`final_tag_exists`); a remote-only final tag needs a
  fetch first.
- `status`:
  - `done` — local and remote are the same object at the right commit; no
    commands;
  - `ready` — `git tag --annotate --cleanup=whitespace --message <msg> <name> <commit>`
    and `git push <remote> refs/tags/<name>`;
  - `push_pending` — only the push;
  - `needs_fetch` — a remote same-name/same-pattern tag is missing locally,
    `refs/remotes/<remote>/<base>` is stale (`base_ref_stale`), a matching
    release branch differs from its tracking ref (`release_branch_stale`), or
    the commit is not local; only
    `git fetch --tags <remote> refs/heads/<base>:refs/remotes/<remote>/<base>`
    plus one `refs/heads/<pattern>:refs/remotes/<remote>/<pattern>` per glob
    and per exact release branch the remote lists, then recompute;
  - `blocked` — `conflicting_run_markers`, `tag_points_elsewhere`,
    `remote_tag_differs`, `commit_not_on_base`, `remote_unreachable`; no
    commands; tags are never moved, deleted or force-pushed;
  - `report_only` — `followUp` forbids action: name, message and diagnostics,
    no commands;
  - `not_declared` — no template, or `observed_before_scheme_adoption` (never
    for a milestone the previous scheme tagged); its GitHub Release item is
    `not_applicable`.
- New and push-pending tags need fresh refs and a local commit on the base or
  a matching release branch (`commit_not_on_base` names them).

### 19.4 Project completion policy and observation

Registry `completion` (optional):

```json
{
  "githubRelease": "disabled",
  "assets": []
}
```

`githubRelease`: `disabled`, `draft` or `publish` (final tag). Optional
`githubPrerelease` (same values, default and omitted when `disabled`) governs
counter-tag pre-releases, requires a counter template, and uses generated notes
and no assets. Optional `notesFile`: checkout-relative nonempty UTF-8 file,
otherwise generated notes. `assets`: exact checkout-relative files, no globs,
placeholders only `{marketingVersion}` and `{build}`, no traversal/symlink
escape. Invalid explicit policies are errors; nothing is inferred from
visibility.

`projects configure --section completion --goal testflight|app-store` answers:
`github_release=disabled|draft|publish`, `permission=act|report_only` (applied
to every declared tag milestone on `--write`), optional
`outside_pellar=act|report_only` (sets `releasedOutsidePellar` and
`submittedOutsidePellar`; omitted: saved values or `report_only`),
`notes_file=<relative>`, `github_prerelease=disabled|draft|publish`, and
repeatable `--asset` (replacing assets). A project without `tags` is also asked
`tag_scheme` (19.2). Other registry fields and the rules section are kept; the
locked registry refuses concurrent baseline changes. The saved policy and an
Apple release grant never authorize each other's effects. Release preparation
requires this one-time choice; the configure goal and existing run status do
not.

Milestone outputs include `followUp.completionPolicy` when configured and a
`completionCheck` argv for the exact plan/journal.

`completion plan` validates sealed history, unique project/bundle binding and
checkout remote, and returns `projectID`, `checkout`, `runID`, `planHash`,
`items`, `needsDecision`, `complete`, `remoteWrites:false`, `ownerApproved`,
`tagScheme`, `tagSchemeSuggestion`. Items: `kind`, `milestone`, `status`, `summary`,
`commands`, `shellCommands`, `needsDecision`; commands run in the returned
checkout under the `tags plan` execution rule (19.3), rechecking after each phase.

GitHub Release states: `not_applicable`, `needs_decision`, `waiting_for_tag`,
`unknown`, `blocked`, `report_only`, `ready`, `done`. Build milestones get no
release. A counter milestone gets a `github_release` item only with
`githubPrerelease` and a verified remote counter tag (a `--prerelease` draft,
published in publish mode; `blocked` if a full release claims that tag). Final
release work needs a verified remote final tag. Reads cover drafts, filtered
to the exact tag
([dependencies.md](dependencies.md#milestone-completion-tools)); failed reads
are `unknown`. Creation is a verified-tag draft; later checks sync notes,
upload missing assets without clobber, and publish only when every asset
matches name, uploaded state, size and SHA-256; draft mode stops at the draft.
Existing public releases are never repaired; mismatches, prereleases and
conflicting tags or visibility need a decision. Missing local material
blocks.

`ready` permits execution only with milestone permission `act` and harness
permission. A missing choice, conflict or permission sets `needsDecision`;
ready commands and unknown reads do not. `complete` covers configured
follow-ups only.

### 19.5 Archive build selection

`versions plan` reads the Xcode identity and ASC builds (at most 25 pages)
of the selected marketing-version train. It returns source and selected
versions and builds, `sourceUpdateRequired`, `marketingVersionChanged`,
`mismatchedTargets`, `buildVersionIssues` and `nextAction`. The archive build
is ASC max+1, or 1 for an empty train. Missing or invalid remote build values,
overflow and incomplete pagination block allocation. Preparation reads the
train again before sealing the build.

Source build numbers are informational. Archive supplies the sealed
`CURRENT_PROJECT_VERSION` to Xcode. Before sealing or resuming a pending
archive, the app and embedded targets must match the planned marketing version
in source, and any checked-in `Info.plist` declaring `CFBundleVersion` must
allow the archive build override. Preflight rejects fixed literals in ordinary
plists. With `INFOPLIST_PREPROCESS=YES`, Pellar checks the resulting build
number in the archive and exported IPA after Xcode expands the macros.
The prepare response reports `sourceVersion.matchesRelease`
as true only when the source marketing version and build both match the plan.
Marketing-version mismatches in embedded targets are reported in
`mismatchedTargets`; `Info.plist` build-version issues are reported in
`buildVersionIssues`. Repeated TestFlight delivery preserves the marketing
version. Promotion and remote-build selection reuse the selected build.
Workflow: [completion](../Skills/pellar/references/completion.md).

## 20. Observed App Store Connect semantics

The review-submission lifecycle is **not documented**. The writable attributes —

```
PATCH /v1/reviewSubmissions/{id}       platform, submitted, canceled
PATCH /v1/reviewSubmissionItems/{id}   resolved, removed
```

— have empty descriptions in Apple's reference and OpenAPI file, and there is
no published state machine. Entries below were observed on real releases; add
only observations with evidence, never inferences from the API shape.

### 20.1 Resubmitting after a rejection

A rejected submission stays `UNRESOLVED_ISSUES` with its item and the rejected
attempt's `submittedDate`. The version stays `REJECTED` and attached, so
`POST /v1/reviewSubmissionItems` for it answers **HTTP 409** even with a VALID
build.

Resubmission reuses the same submission and item:

| step | call | observed effect |
| --- | --- | --- |
| resolve the item | `PATCH /v1/reviewSubmissionItems/{id}` `{resolved: true}` | item `REJECTED` → `READY_FOR_REVIEW` |
| resubmit | `PATCH /v1/reviewSubmissions/{id}` `{submitted: true}` | submission `UNRESOLVED_ISSUES` → `WAITING_FOR_REVIEW`, new `submittedDate`, version `REJECTED` → `WAITING_FOR_REVIEW` |

Nothing is created or cancelled (the web UI's "Update Review").

### 20.2 Consequences the tool encodes

- A version rejection state (`REJECTED`, `METADATA_REJECTED`,
  `DEVELOPER_REJECTED`) starts a resubmission; `INVALID_BINARY` cannot be fixed
  with the same build (`preparableAppStoreVersionStates`).
- An item rejection state is the previous verdict on an item still in place;
  `removed` means gone (`submittableReviewItemStates`).
- **`submittedDate` alone never proves this run submitted**; the submission
  `state` is the signal.

### 20.3 An empty draft submission cannot be removed

`POST /v1/reviewSubmissions` succeeds alone, so a failed
`POST /v1/reviewSubmissionItems` right after leaves an empty submission that
**cannot be removed through the API**:

- there is no `DELETE /v1/reviewSubmissions/{id}` (only `GET` and `PATCH`);
- `PATCH {canceled: true}` on a never-submitted `READY_FOR_REVIEW` submission
  answers **409 `STATE_ERROR.ENTITY_STATE_INVALID`, "Resource is not in
  cancellable state"**.

Only the web UI clears a draft, so **never create a review submission before
its item is guaranteed to attach**.

### 20.4 Not established

Unverified; do not implement against them without observing first:

- whether `canceled: true` is accepted from `UNRESOLVED_ISSUES` (the
  `cancel-blocking-review-submission` step relying on it has **never been
  exercised against App Store Connect**);
- what `removed: true` does to an item versus `DELETE`;
- whether a submission can hold items for several versions, or of different
  kinds (App Store version with a custom product page version or experiment);
  store-page submits therefore never join an open submission;
- whether `POST /v1/appCustomProductPages` requires the inline version and
  localization creates. Sending them with `${local-id}` identifiers was
  accepted in the one case observed (one locale, no deep link): one
  POST created the page, its version and its localization. The new page had
  no placements and read `visible: true` with a `url` while its version was
  still PREPARE_FOR_SUBMISSION;
- what `{started: true}` does on an experiment still needing review, and
  whether `{started: false}` stops a running one. A stop requires independent
  completion evidence (14.4).
- the accepted `trafficProportion` range (spec: integer; the plan enforces
  1…100) and whether an experiment must be submitted before start;
- what `DELETE /v1/appAssetLibraryPlacements/{id}` does: whether a later GET
  is exactly 404 and the listing updates at once, whether it touches the shared
  asset or previous placements (witness checks would show it), and whether a
  group may be empty between removal and creation;
- the state of a placement created by `POST /v1/appAssetLibraryPlacements`
  on an App Store version or experiment (`ACTIVE` or a `PARENT_*` value). On
  a draft custom product page, observed creates read `ACTIVE` and screenshot
  groups listed them in creation order;
- whether a READY_FOR_SALE localization's placements reflect the live store
  page, and what legacy `appScreenshotSets` show after placement changes;
- whether `GET /v1/appAssetLibraryImages|Videos/{id}/placements` covers every
  parent (`delete_asset_library_media` relies on it reading zero), and whether
  Apple refuses deleting a placed asset;
- what `DELETE /v1/appAssetLibraryImages|Videos/{id}` returns and whether a
  later GET is exactly 404 immediately; anything else leaves the deletion
  `unknown`;
- for custom page distribution: the response to a conflicting keyword
  combination or a keyword outside the source (409 or 422), whether keyword
  writes are refused while a newer page version is in review, whether every
  approved page starts out visible, whether ASC still returns `url` for a hidden
  page (without it Pellar cannot show the page again, only App Store Connect
  can), whether hiding keeps the keyword links that showing then uses,
  whether `visible` is the same control as the Help's Disable Link and the
  Ads `HIDDEN` state, and whether Ads `productPageId` always equals the
  sharing URL's `ppid` (they matched in the one case observed; Pellar
  requires it). `appKeywords` IDs
  equal the keyword text in reads observed for one app, which `--term` relies
  on. In the one case observed, an approved page read `visible: true` with a
  `url` and added keywords matched their readback. Removal and visibility
  changes remain unobserved, and Pellar cannot read which page search shows;
- what Apple Ads returns as a page's `deepLink` when one is configured. In the
  one case observed, a page without one read null in ASC and an empty string
  in Ads. Apple's example shows the page's own sharing URL instead, which also
  reads as no in-app destination;
- whether Detailed report rows carry a custom page's name as Page Title
  (documented; only `Default product page` and `No page` observed) and
  whether search result impressions of a custom page ever leave `No page`;
- whether a version created by `POST /v1/appStoreVersions` inherits copy
  (description, keywords, URLs); screenshots and localizations do.

### 20.5 `appStoreVersionReleaseRequests` returns no version relationship

`POST /v1/appStoreVersionReleaseRequests` returns only `type`, `id` and
`links` (the specification gives `AppStoreVersionReleaseRequest` no
`relationships`). The `id` is the strongest correlation; the version's move to
`READY_FOR_DISTRIBUTION` is the confirmation. Such a response is never
treated as malformed.

### 20.6 Asset Library placements on a new version

Observed read-only on a new `PREPARE_FOR_SUBMISSION` version against the live
previous version, one locale:

- Version creation created its own placements (e.g. in
  `IPHONE_DYNAMIC_ISLAND_LARGE_PROFILE` and `WATCH_ULTRA_PROFILE`) with
  `createdDate` at creation and new placement IDs; groups empty before stayed
  empty.
- Each inherited placement points at the **same asset ID** as its predecessor,
  in the same order.
- All placements had `state: ACTIVE`, outside the pinned
  `AppAssetLibraryPlacementState` enum; the tool accepts `ACTIVE` as ready.
- A READY_FOR_SALE version's localization placements are readable through
  `/v1/appStoreVersionLocalizations/{id}/placements` (the witness read).

### 20.7 What the public API cannot reach

Rejection messages (Resolution Center text) are not in the API; only an Apple
ID **web session** with cookies and 2FA reaches them, which is out of scope.
The API shows only `REJECTED`.

## 21. Known limitations

- The value-taking option registry is maintained by hand and enforced by test
  (3.2).
- `--version` outside a value slot short-circuits without validating other
  arguments (3.1); `help <unknown-name>` returns root help with exit 0 (2).
- Exactly one envelope per invocation; no streaming progress (3.3).
- Preview (video) upload is not implemented (12.3).
- The screenshot checksum algorithm (MD5) is asserted, not verified (12.3).
- The irreversible stop's live effect remains unverified (20.4).
- The release-plan `configure_phased_release` action has no executor; there is no
  scheduled release and no rollback of a customer release (11.3, 17.2).
- `cancel-blocking-review-submission`'s cancel write is unexercised against App
  Store Connect (20.4).
- Rejection reasons are unreachable through the API (20.7).
- ASC has no atomic check-and-submit for store-page submissions (14.3).
- Analytics request creation requires request-creation access for the app and its own exact API plan; reports downloads return raw segments (18.1).
- Feedback commands are read-only; customer-review replies use an exact API plan (18.5).
- ASC exposes no remote binary digest: upload and promotion evidence prove
  correlation, never byte equality (8.3, 10.4).

## 22. Versioning, capabilities and verification

### 22.1 Pellar version

**Pellar version** = `contractVersion`, in every envelope; `version`'s
`data.version` reads the same constant. There is no separate tool version;
abilities are read from `data.capabilities`, never from a version number.

- Bumped only by a PR that changes machine behavior (CLI output or envelope,
  commands or flags, error codes, step or plan semantics): minor for additive
  changes, patch for fixes; docs-only, test-only and refactor PRs do not bump
  it. This document and the golden tests change in the same PR.
- 0.x until TestFlight release, App Store release and raw report retrieval have
  run in production without a forced breaking change; then 1.0.0. Before
  1.0.0, shape changes are reflected here first; after it, an unavoidable
  breaking change ships as a new opt-in surface.

**Format versions** are sealed into hashed files, so each moves only when its
file format changes, and that PR states whether older files stay readable or
executable. All new store observations use 1.1.0. Readers that support only
1.0.0 cannot open histories containing 1.1.0 files. A release plan whose
listing states a `name` is refused by binaries that predate it. Plans without
one keep their bytes and hashes.

**Compatibility depends on the evidence.** Read-only observations may use
the input forms listed in §18.6 when they preserve the complete sample.
Release plans, grants and journals must pass their schema and evidence checks
regardless of which build wrote them. A recovered review item must carry its
own `submitted_date` and `review_submission_state`. Missing proof fails
integrity validation. Pellar never infers it from a later step, rewrites
the journal or authorizes a replay from an incomplete record.

| Artifact | Schema |
| --- | --- |
| Release plan | `pellar/1.0.0` |
| Release authorization artifact | `pellar/3.1.0` |
| Release journal event | `pellar/1.0.0` |
| Release machine state | `pellar/2.0.0` |
| Storefront manifest, archive provenance sidecar, export distribution manifest, report download owner | `pellar/1.0.0` |
| Acquisition comparison | `pellar/acquisition/1.0.0` |
| Acquisition by product page | `pellar/page-acquisition/1.0.0` |
| Store observation (reads search and popularity `1.0.0`) | `pellar/store-observation/1.1.0` |
| Apple Ads plan / grant / journal start | `pellar/ads-plan/1.0.0` (default) or `pellar/ads-plan/1.1.0` (CPP) / `pellar/ads-grant/1.0.0` / `pellar/ads-journal/1.0.0` |
| Store assessment | `pellar/store-assessment/1.1.0` |
| Market snapshot | `pellar/market/1` |
| Export Build Upload reservation sidecar | `pellar/3.0.0` |
| Machine-local configuration, registry descriptor | `pellar/1.0.0` |
| Asset Library plan / authorization / journal start | `pellar/1.0.0` |
| Product pages plan / authorization; journal start | `pellar/1.0.0`; `pellar/product-pages/1.0.0` |
| Beta groups plan / grant; journal start | `pellar/1.0.0`; `pellar/beta-groups/1.0.0` |
| Beta descriptions plan / grant; journal start | `pellar/1.0.0`; `pellar/beta-descriptions/1.0.0` |
| API mutation plan (no context / with `policyContext`); grant; journal start | `pellar/1.0.0` / `pellar/1.1.0`; `pellar/1.0.0`; `pellar/api-mutations/1.0.0`, `pellar/api-mutations/1.1.0` or `pellar/api-mutations/1.2.0` per §16.3 |
| ASC credential profile (`ASC_CONFIG_PATH`), `commands` catalog, API coverage ledger | `1.0.0` |

### 22.2 Capabilities

`data.capabilities` is one map on `pellar`, covering release, advertising and
reporting capabilities: `apiCatalog`, `apiMutations`, `apiProtectedPreparation`,
`apiRead`, `apiValidation`, `testflight`, `appStore`, `assetLibrary`,
`betaDescriptions`, `betaGroupManagement`, `customProductPages`,
`productPageExperiments`, `productReview`, `retentionMessaging`,
`performance`, `phasedReleases`, `availability`, `subscriptionMarkets`,
`reports`, `acquisitionReports`, `storeResearch`, `marketDiscovery`, `appleAds`,
`subscriptionReportDiscovery`. All are currently `implemented`.

Status enum (contract-frozen): `planned` (no usable surface yet) →
`implemented` (surface and code complete, not yet verified against production)
→ `production_verified` (earned by a real production run). Historical
production verification of one capability never substitutes for live acceptance
of a new API. API catalog verification states (16.1) are independent of these
capabilities.

### 22.3 Verification policy

Verification is offline: dependency resolution, build, the full test suite,
golden/redaction checks and `swift run pellar-dev check` run before review or
merge, never with a real account, release secret or live App Store Connect
call. Keys, IPAs, archives, authorizations, plans, journals, evidence and
report output are never committed (`.gitignore` covers key files and
`release-output/`); fixtures are newly generated synthetic vectors.

`api run apply` for Analytics request creation and review replies also
returns `businessObservation`; after a lost response `api run observe` reads it
under the original identity: a unique matching
request for the app/access type, or an exact matching reply (keeping its
publication state), is `matched`; an incomplete or conflicting read is
`unknown`.

`init --answer route_<operationID>=<profile>` sets a global operation route;
with `--project`, `--answer project_route_<operationID>=<profile>` sets a
project route; `none` clears it.

Native release operations resolve method and path against the locked catalog.
A run records the public signing identities of its writes and readback routes
at dispatch; a changed signer blocks observing and redispatching that pending
step until restored (engine.md A-3). A route change for an unrelated step does
not rebind it.

### Retention message workflow

Authoring uses the API lane (16.3); images use Asset Library feature
`RETENTION_MESSAGING` with the retention version as `--parent-id` and
reference-proven singleton placement. Workflow:
[retention messages](../Skills/pellar/references/retention-messages.md).

`retention-messages review-prepare` creates a product-pages plan whose sole
action is `submit_retention_message_version`. The `retentionReview` snapshot
binds message/version identity, localized header/body, subscription mappings,
selected offer eligibility, territories/price points and image metadata;
execution re-reads them and rejects drift or unproven ownership. Only the
planned version may be submitted; unrelated review items block.

With `--existing-submission` and `--existing-item`, prepare may seal a
never-submitted READY_FOR_REVIEW draft holding only that version; a new grant
covers adoption and its submission PATCH, with no create POST. All pre-write
reads precede intent; after intent the item and sealed snapshot are rechecked,
and after `existing_draft_adopted` the draft must still hold only that version.
A failed read or a definitive 4xx on that write closes the attempt as in 14.4.
A new draft is checked for identity and emptiness before the item POST; a
draft without its item has no adoption path and stays unknown. `review-status`
reads the original IDs.

The locked `RetentionOfferPriceInlineCreate` exposes only type/id, so priced
offer creation is a schema gap. Never invent fields or silently omit an offer
the owner requested.
