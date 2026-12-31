# API catalog maintenance

How the offline App Store Connect catalog and its coverage evidence are stored
and regenerated. Agents *using* the `api` lane read
[Skills/pellar/references/official-api.md](../Skills/pellar/references/official-api.md).
Runtime loading of Apple's specification is in
[dependencies.md](dependencies.md#apple-specification-source).

## Storage

The byte-preserved JSON in `Sources/PellarCore/Resources/OfficialAPI` is the
source/evidence snapshot. `swift run pellar-dev catalog` generates
`Sources/PellarCore/Generated/EmbeddedOfficialAPI.swift`, which carries the
resources losslessly compressed as Swift constants, so the executable needs no
resource bundle. `--check` verifies the snapshot, path index and generated
Swift bytes without writing or downloading.

The loader uses the SDK's zlib with a 2 MiB encoded and 16 MiB decoded limit
per file, rejects incomplete or trailing streams, and passes the exact decoded
bytes through the specification/hash checks. No plan, grant, journal or
evidence hash depends on this storage format.

## Request-schema guard

The pinned request-schema scan finds the release/submission resource payloads
only at their direct create endpoints, with no other inline or reverse mutation
carrying them. Review-item creation and review-submission PATCH stay
independently protected. Recursive checks cover every mutation body, including
referenced and inline schemas. A future official alias must receive the same
guard before execution can be enabled. This is a schema-level check, not live
verification of Apple backend side effects.

## Maintaining coverage evidence

- Official source: <https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip>,
  downloaded on demand or supplied as a local file; the repository and
  executable carry only the operation index and lock.
- Snapshot SHA-256: `ba2ab338aa3ecb68948aefa5514d56d22df933422b9d8b5b25f17569e0d3e259`.
- Workflow mapping, evidence and per-operation protected limitations:
  `Vendor/pellar-api-coverage-policy.json`.
- Universal (request-construction/transport-execution) evidence:
  `Vendor/pellar-api-universal-verification-policy.json`, embedded with its exact
  bytes. The generator checks its pinned source/test hashes; the loader verifies
  its hash and expands its records per operation. `coverage.json` holds no copy.
- Generated route references, source/test hashes and counts:
  `Resources/OfficialAPI/coverage.json` in the Core target.
- Fingerprints of the pinned bytes (per operation, per schema, the `openapi`
  value and a `document` fingerprint of everything except `info`):
  `Vendor/apple-openapi-fingerprints.json`, regenerated with the catalog,
  registered in the coverage source hashes and embedded for runtime
  verification. `AppleUpstream.fingerprints` and Core's
  `OfficialAPIFingerprints` must render identically; both suites pin the same
  hash.

```sh
swift run pellar-dev catalog --spec-path /absolute/path/to/official.json
swift run pellar-dev catalog --check
swift run pellar-dev catalog --check --spec-path /absolute/path/to/official.json
swift run pellar-dev catalog --download
```

The plain check verifies source fingerprints and packaged metadata without a
schema; exact regeneration needs the pinned input. Schema-dependent tests run
with `PELLAR_OPENAPI_SPEC_PATH` set to the locked JSON; tests never fetch it.

The scheduled Apple upstream workflow compares the official specification, help
page and release feed. It reports change counts in the Actions run summary.
The release-note comparison uses the digest in
`Vendor/apple-upstream-release.sha256`. Update that digest after reviewing a
new announcement.

An OpenAPI snapshot change can open one draft PR with regenerated catalog
files after validation. Help and release-note changes appear in the summary.
The workflow keeps downloaded files and detailed inspection reports in runner
temporary storage.

Rules the generator enforces:

- Policy collections must have their declared object-array or string-array
  shape; omitted optional collections are allowed, malformed ones fail before
  any file is written.
- New official resources need scenario classification. Record exact
  `operationIDs` only after confirming the fixture exercises those method/path
  pairs (an app-scoped list and a global filtered list are separate
  operations). Evidence without `operationIDs` documents the workflow only; an
  endpoint reference alone stays `client_only`.
- The source scanner shares the literal route boundary of
  `ASCClientSurfaceTests`; declared dynamic Asset Library routes expand to
  image/video branches only. Other dynamic routes need exact `operationSources`
  mappings to an existing source function. Unmapped dynamic calls, unknown
  literal routes and unmatched official routes stay visible and are never
  counted as coverage.
- A workflow operation needs a literal or declared source reference; an
  unreferenced declaration is rejected before generation.
- Guided workflows may declare `operationIDs` alongside typed-client
  selectors; their source references point to the reused universal read/apply
  implementation. Each evidence claim stays scoped to its operation and stage.

Tests bind the snapshot to current source/test hashes and resolve every
advertised command path.

Register production evidence only for operations a real live run actually
established, with reference, exact scope, observedAt and toolRevision. Group
configuration is not build availability, and submission is not approval or
release. Keep private app/run artifacts, credentials and signed URLs out of the
catalog.

## Unified settings inventory and change review

`settings list` combines the resource attributes and relationships of every
schema and mutation body in the pinned OpenAPI document with the property rows
of `Vendor/apple-settings-help.json`, a normalized, hashed snapshot of Apple's
required-properties help page (bundled as `settings-help.json`, bound to the
vendor file by catalog regeneration and `--check`). Row digests keep
accessibility markers such as Required, and a whole-main-content digest over
the HTML bytes makes footnote and attribute changes require review. Account
agreement, banking and tax checks are marked manual with official help links.
Root composition branches keep independent sources; their ancestry never
inherits native-check coverage.

Each row has its source, schema fingerprint, candidate read operations, exact
discovered writes, coverage, next action and related-field mappings. Candidate
reads follow the primary resource type of successful response schemas; ID-only
linkage and error-only responses don't prove a field read, and every candidate
needs exact response/ownership checks before use. Territory rating values and
linkage are native readiness-bound fields. Coverage states:

| State | Meaning |
| --- | --- |
| `readiness_bound_owner_review` | Known setting in the native readiness seal |
| `schema_only_business_rules_unreviewed` | Other API fields |
| `manual_mapping_required` | Unmapped help or account property |
| `mapping_target_missing` | Mapping target removed |

None proves live access, content truth or per-app applicability; `settings
gaps` lists the implementation and manual gaps.

`settings diff --spec <public-candidate.json> --help-html <public-help.html>`
compares either or both candidate sources without installing them, using
credentials or authorizing anything. It reports added, removed and changed
settings, schemas and operations, plus whole-help changes; reference
dependencies and request restrictions are part of setting fingerprints, and new
source shapes never inherit native coverage. `--check` returns
`interaction_required` with the report when review is needed. These digests
are canonical JSON digests, distinct from raw OpenAPI byte hashes. A supplied
file is not authenticated as Apple's.

The inventory covers the pinned OpenAPI fields, the tracked property page and
the named account checks, not unpublished Apple controls or every privacy or
regulatory subquestion. It reads no live app values and writes nothing.
