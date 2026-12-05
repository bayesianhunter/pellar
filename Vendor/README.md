# Vendored App Store Connect API surface

`asc-openapi-paths.txt` is every `METHOD path` pair in Apple's published App
Store Connect OpenAPI specification, one per line, sorted.

## Why this exists

Whether an App Store Connect endpoint exists has an authoritative, free answer:
Apple's published specification. This file plus `ASCClientSurfaceTests` turns
"we call an endpoint Apple does not define" into a test failure instead of a
production discovery. Check this index rather than this repo's own client
before deciding an endpoint does or does not exist.

## What it cannot tell you

**Semantics.** Apple's specification carries no descriptions for the attributes
that matter — the review-submission lifecycle fields are all empty — and no
state machine. Behaviour learned by driving real releases belongs in
[`docs/contract.md`](../docs/contract.md) under *Observed App Store Connect semantics*, one observation with
its evidence at a time. Do not infer a flow from a field's existence.

## Source and provenance

| Field | Value |
| --- | --- |
| Source | `https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip` |
| Spec `openapi` | 3.0.1 |
| Spec `info.version` | 4.6.1 |
| Full-spec SHA-256 | `ba2ab338aa3ecb68948aefa5514d56d22df933422b9d8b5b25f17569e0d3e259` |
| Synced | 2026-11-19 |

Pellar keeps the operation index and coverage snapshot locally. The full
specification is obtained separately from Apple when exact field and schema
queries need it. See [official-api.md](../Skills/pellar/references/official-api.md)
for the lookup and cache behavior.

## Updating

```sh
swift run pellar-dev catalog --download
swift run pellar-dev catalog --check
```

Download accepts only the exact version and SHA-256 in `apple-openapi-lock.json`.
All validation completes before generated files are written. A different official
version requires a deliberate lock update first. The same Swift tool generates
`asc-openapi-paths.txt`, `apple-openapi-fingerprints.json`, the coverage snapshot
and embedded runtime resources.

Then update the table above and run the tests. A path this tool calls that
disappears from the index is a real signal, not a stale file: Apple removed or
renamed it.

Note: the published specification can lag the live API, so a *missing* path is
worth checking by hand before deleting working code. A path the tool calls that
was never in the spec is the case this guards against.
