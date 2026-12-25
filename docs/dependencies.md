# Pellar capabilities, dependencies and external inputs

This is a source inventory. It grants no release, credential, network or
git-write permission. The command surface comes from `bin/pellar version --json`
and `bin/pellar commands --json`; behavior and authorization are in
[contract.md](contract.md), [engine.md](engine.md) and
[`Skills/pellar/SKILL.md`](../Skills/pellar/SKILL.md).

## First-party license boundary

Pellar's first-party contributions use Apache-2.0 (root LICENSE and NOTICE).
Third-party packages keep their own licenses. Pellar does not redistribute
Apple's App Store Connect OpenAPI specification; the facts it derives from it
are listed in [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).

## Build dependencies

`Package.swift` requires Swift tools 6.2 and macOS 13 or later. `Package.resolved`
pins the complete graph; changing a pin requires updating this table and
checking the affected adapter.

| Package | Source | Resolved version | Use |
| --- | --- | --- | --- |
| swift-argument-parser | https://github.com/apple/swift-argument-parser.git | 1.8.2 | CLI parsing and help metadata adapted by CommandCatalog |
| swift-subprocess | https://github.com/swiftlang/swift-subprocess.git | 1.0.0 | Process execution, isolated in PellarExecution |
| swift-system | https://github.com/apple/swift-system | 1.8.0 | Transitive dependency of swift-subprocess |

Apple SDK modules: Foundation/URLSession, CryptoKit, Security, ImageIO,
AVFoundation, CoreFoundation, Darwin, zlib and UniformTypeIdentifiers. Tests use
Swift Testing. Xcode and its SDKs/toolchains are prerequisites for
archive/export/upload; the deployment floor does not establish support for every
Xcode.

### Xcode build paths

The registry needs no build-path entries. Defaults:

- DerivedData: `~/Library/Developer/Xcode/DerivedData/Pellar-<checkout-sha256>`,
  stable per canonical checkout path, so worktrees stay isolated.
- Cloned source packages: its `SourcePackages` subdirectory.
- Package cache: `~/Library/Caches/org.swift.swiftpm`, shared across worktrees.

Computing these paths creates no files and changes neither checkout nor
registry. Registry `xcode.buildOverrides` can override `derivedDataPath`,
`clonedSourcePackagesDirPath` and `packageCachePath` independently; omitted
fields get the defaults, and an explicit DerivedData path also sets the default
`SourcePackages` child. Overrides are normalized checkout-relative paths,
checked for traversal and symlink redirection before identity probing and
archiving; `packageCachePath` also accepts `~/Library/Caches/<relative-path>`
with the same checks. An optional pinned xcconfig is independent of path
defaults.

Concurrent workflows may share the package cache but need separate DerivedData
and cloned source-package directories (the latter holds mutable checkouts, not
a download cache). Pellar does not change another tool's build paths.

`pellar projects check-build-paths <id> --checkout <absolute-path> --json` is a
local preflight that identity probing and archive preparation also run before
dispatching Xcode. It reads the registry, verifies the checkout's Git origin and
inspects the current user's live Xcode argv/cwd through macOS process APIs. It
does not start Xcode, resolve packages, load credential files, access Keychain
or contact Apple; a dirty checkout is permitted. It reports the effective paths:

- A proven conflict is `configuration_error` with structured details (paths and
  PID, never whole process arguments or environment): overlapping active build
  roots, shared mutable package working directories, a package cache overlapping
  a working directory, or two commands using unresolved default DerivedData for
  the same Xcode container. Normal `DerivedData/SourcePackages` nesting within
  one workflow is allowed.
- Coverage is `unknown`, not `pass`, when a process snapshot, process owner or
  executable cannot be classified, a relative path is ambiguous, volume case
  sensitivity is unknown, or external default DerivedData is unresolved. Missing
  path components compare under the containing volume's case rules. Only
  confirmed process exits are ignored; a fallback kernel query excludes a
  process only when it positively identifies another user or a zombie. Mixed
  default/explicit paths can remain unverified.
- It is an observation before dispatch, not a scheduler or lock: commands can
  start after the snapshot, and build scripts are not parsed.

## External services and commands

| Dependency | Use and boundary | Source authority |
| --- | --- | --- |
| App Store Connect (`https://api.appstoreconnect.apple.com`) | ASC reads and authorized writes; ES256 JWT from a local key | Apple's ASC documentation and published OpenAPI; `Vendor/README.md` records the pinned path index and checksum. `ASCClientSurfaceTests` checks method/path existence, not field semantics. |
| [iTunes Search API](https://performance-partners.apple.com/search-api) | Public software search and lookup at `https://itunes.apple.com`, for `aso observe`, `market scan`, `market research` and `market cross` | Fixed HTTPS endpoints, country, terms, app IDs and sample limit |
| App Store charts, reviews and product pages | Public RSS feeds at `https://itunes.apple.com/<country>/rss/` and pages at `https://apps.apple.com`, only for `market scan`, `market research` and `market cross` | No credentials, no redirects. The feed must name the requested URL and a page the requested app and country. Both formats are undocumented and can change. |
| [App Store localizations](https://developer.apple.com/help/app-store-connect/reference/app-information/app-store-localizations) and [locale shortcodes](https://developer.apple.com/documentation/appstoreconnectapi/managing-metadata-in-your-app-by-using-locale-shortcodes) | Built-in storefront language table for `aso listing`; no network request | `StorefrontLanguages` copies Apple's 175 storefront rows and shortcode names. Refresh by hand from both pages and rerun `StoreKeywordCoverageTests`. |
| Apple Ads profiles | Optional `init --goal apple-ads` and `doctor --goal apple-ads` | CryptoKit generates a P-256 PEM at `~/.appstoreconnect/private_keys/AppleAds_<name>.pem`. Only explicit `--import-ads-clipboard` reads local plain text once via AppKit NSPasteboard. |
| [Apple Ads OAuth](https://developer.apple.com/documentation/apple-ads-platform-api/implementing-oauth-for-the-apple-ads-platform-api) | Exchange a short-lived ES256 client secret at `https://appleid.apple.com/auth/oauth2/token` | An Apple Ads profile references the owner-private P-256 PEM. Legacy `~/.config/pellar/apple-ads` or explicit `--ads-directory` contains `private-key.pem`, optional matching `public-key.pem` and the original labeled `identifiers.txt`. |
| [Apple Ads paid search](https://developer.apple.com/documentation/apple-ads-platform-api/journey-app-store-ads) | `https://api.ads.apple.com/v1/` with `X-AP-Context` for ad accounts, apps, eligibility, campaigns, ad groups, keywords, creatives, ads, [reports](https://developer.apple.com/documentation/apple-ads-platform-api/apps-reports-endpoints) and [weekly low-volume terms](https://developer.apple.com/documentation/apple-ads-platform-api/query-app-low-volume-search-term-data) | [Account roles](https://developer.apple.com/documentation/apple-ads-platform-api/useracl), [daily budget rules](https://ads.apple.com/app-store/help/bids-and-budget/0016-manage-budgets) and one independent grant per write |
| [Apple Ads Platform API](https://developer.apple.com/documentation/apple-ads-platform-api/query-app-search-term-popularity-data) | `https://api.ads.apple.com/v1/acls` and `/v1/insights/apps/search-term-popularity/query` | Explicit OAuth identity and an accessible account for the read-only query |
| Apple upload/download URLs returned by ASC | Bounded media/build uploads and analytics segment downloads | ASC responses and the sealed operation |
| Sentry | Optional read of project debug files for onboarding checks and release crash-symbol verification | Registry `crashSymbols` organization/project/regionURL; `SentrySetupProbe` / `SentryCrashSymbolLookup` |
| `SENTRY_ORG`, `SENTRY_PROJECT`, `SENTRY_URL` | Non-secret Xcode build settings from the sealed crash-symbol destination; omitted for the base release flow | Project registry and sealed release plan |
| `/usr/bin/security` | Read exact Sentry and review-login Keychain locators (`-g`, exact quoted or hex form); bounded private diagnostics pipe, discarded stdout, no shell, no credential logging, no Keychain writes | macOS Keychain access policy; `KeychainSecretReader` |
| `git`, `/usr/bin/git` | Inspect checkout, provenance and tag facts. Tag planning emits commands; it never fetches, tags or pushes. | Installed Git; app origin and registry binding |
| `xcodebuild`, `/usr/bin/xcodebuild` | Xcode identity probe, archive, export; authorized export may upload | Selected Xcode / `DEVELOPER_DIR` |
| `xcrun`, `/usr/bin/xcrun` | `altool` upload/validation and `dwarfdump` UUID verification | Selected Xcode tools |
| `/usr/bin/unzip` | Inspect/extract IPA evidence in a temporary directory | macOS |
| `plutil` | Allowed PATH tool name in CommandSpec; no production call site | macOS |
| `/bin/bash`, `swift`, `dirname` | `bin/pellar` resolves the package, builds it with SwiftPM and runs the built binary | Shell builtins handle `cd`/`pwd` |

`CommandSpec` rejects shells and unlisted PATH executable names. Child
processes receive an explicit environment, not the ambient one. Tests use
injected runners and transports; Git fixture tests may mutate temporary
repositories and local bare remotes.

### Maintainer tooling

`swift run pellar-dev` (`Tools/PellarDevelopment`) is never linked into or
shipped with `pellar`. It uses system Foundation/CryptoKit/zlib, `/usr/bin/swift`,
`/usr/bin/strip`, `/usr/bin/codesign` (ad-hoc only), `/usr/bin/lipo`,
`/usr/bin/git` and `/usr/bin/tar`. Catalog `--download` uses `/usr/bin/curl`
with the locked HTTPS URL and bounded input; offline checks never use it.
`/usr/bin/sandbox-exec` and `/bin/cat` enforce and check the offline runtime
boundary.

The Homebrew test fixture uses Python 3 (`/usr/bin/python3`). The installed
product is a single `pellar` executable. The three upstream license texts
and the Swift Runtime Library Exception supplement ship in the archive.

## Environment, configuration and secrets

| Input | Meaning |
| --- | --- |
| `ASC_KEY_KIND`, `ASC_ISSUER_ID`, `ASC_KEY_ID`, `ASC_PRIVATE_KEY_PATH` | Typed credential selection and per-field overrides; issuer applies only to team keys |
| `ASC_CONFIG_PATH` | Explicit strict ASC credential profile; replaces the entire local profile |
| `API_PRIVATE_KEYS_DIR` | altool's extra key directory; `init` lists `.p8` names there |
| `APP_STORE_CONNECT_API_KEY_KEY_ID`, `APP_STORE_CONNECT_API_KEY_ISSUER_ID`, `APP_STORE_CONNECT_API_KEY_KEY_FILEPATH` | Read by `init` only to find and pair a key |
| `PELLAR_OPENAPI_SPEC_PATH` | Absolute local Apple JSON for schema-dependent commands: the pinned bytes, or a newer file verified by fingerprints |
| `PELLAR_CONFIG` | Machine-local configuration path |
| `PELLAR_REGISTRY_DIR` | Optional caller-owned registry directory; no launcher default |
| `PELLAR_CHECKOUTS_ROOT` | Optional checkout-parent fallback |
| `PELLAR_RECORDS_DIRECTORY` | Release-record root (see below) |
| `HOME` | Local configuration and key discovery root |
| `CFFIXED_USER_HOME` | Absolute normalized Foundation home, sent only to native Xcode to match its child `HOME`, so SwiftPM auxiliary caches share the isolation root |
| `CI`, `DEVELOPER_DIR`, `LANG`, `LC_ALL`, `TMPDIR` | CommandSpec's other permitted child environment keys |
| `PATH` | Runner sets `/usr/bin:/bin` |

Machine configuration defaults to `~/.config/pellar/config.json`
(`.config/pellar/config.json` under HOME). `init` discovers profile metadata and
key filenames under `~/.appstoreconnect` (`.appstoreconnect`), altool's other key
directories and `~/Downloads`. The standard key directory, where `init` moves a
key when asked, is `~/.appstoreconnect/private_keys` (`.appstoreconnect/private_keys`), with
`AuthKey_<keyID>.p8` for team keys and `ApiKey_<keyID>.p8` for individual keys.
Resolution order and file permissions are in [contract.md](contract.md) §4.

`init` discovery reads filenames and public metadata; enabled probes read the
selected key to sign GET requests, without Keychain values. `doctor` signs its
probe with the selected key and only checks that Keychain locators exist
(Security `SecItemCopyMatching` without returning data). Execution reads review
demo credentials and the optional Sentry token through
`/usr/bin/security find-generic-password -g` (account `pellar`, service
locators from the plan/registry). `api` plan runtime values are read in process
with `SecItemCopyMatching`, from the Keychain items the plan names, only after
the grant passes. Configuration stores locators, never secret values.

`plan setup-review-logins` reads with the macOS `readpassphrase` API (required
TTY, echo off; never stdin or a subprocess argument) and writes through
Security.framework (`SecItemCopyMatching` to find an existing item, then
`SecItemAdd` or `SecKeychainItemModifyAttributesAndData`). New classic Keychain
items use `SecAccessCreate` with `/usr/bin/security` as the only trusted
reader, so any process running as the user can read them through it without a
prompt; replacement preserves the existing access list.

## Registry and Pellar-specific names

| Location | Coupling | Boundary |
| --- | --- | --- |
| App registry | No implicit organization overlay for app identities, release holds or provider routing | Supply an explicit registry or machine-local registryDirectories |
| `Sources/PellarExecution/BuildArtifactEvidence.swift` | `.pellar-provenance.json` archive sidecar and `pellar-ipa-` temporary directory prefix | Only these names; no fallback |
| `Sources/PellarCore/OpsContext.swift` | Default toolName `pellar` | Executable runners set their own context |
| `Sources/PellarExecution/AssetLibraryExecution.swift` | ASC referenceName starts with `Pellar` and contains plan/file identity | No alternative prefix |
| CLI registry origin parser | Canonical host, namespace/repository path, optional non-default transport/port | HTTPS (username dropped; token-like rejected), SSH and scp-like origins; no SSH-config or DNS alias inference; SSH aliases rejected. GitHub Release also requires explicit policy and a github.com target. |

## Drift checks

`DependencyInventoryTests` checks resolved package pins, CommandSpec's tool and
environment allowlists, literal executable call sites, environment-name
literals and static configuration/discovery paths in Sources and the launcher;
each must appear here. Computed names, runtime URLs and new integration
mechanisms still need review.

## Apple specification source

The coverage index, verification policy, help inventory and specification lock
ship with the binary. Discovery and typed ASC workflows never open or fetch the
full schema.

Schema-dependent commands use `PELLAR_OPENAPI_SPEC_PATH` when set, otherwise the
cache. On a miss they download the public ZIP from the lock's fixed Apple URL,
without credentials, in chunks, refusing redirects, non-200 responses and
archives over 32 MiB.

Bytes matching the lock's SHA-256 and version load whole (`pinned`). Apple
replaces the file in place, so other bytes that parse as OpenAPI 3 load as
`fingerprint_verified`: the binary embeds per-operation and per-schema SHA-256
fingerprints of the pinned file (`Vendor/apple-openapi-fingerprints.json`), its
`openapi` value, and a fingerprint of everything else except `info`. A file with
a different `openapi` value is refused. Otherwise only unchanged parts are used:

- An operation depends on its own fingerprint (path, method, definition,
  path-level parameters and document servers) and every schema transitively
  reachable through `#/components/schemas/`. Any other reference kind or a
  duplicated operation ID makes it unavailable. Requests go only to the fixed
  App Store Connect host.
- `api schema --name` depends on that schema and its reachable schemas; name
  listings include only verified schemas.
- `settings list/gaps/diff` need `complete`: every pinned operation and schema
  unchanged, none added, the rest of the document (apart from `info`) unchanged.

Refusals are `configuration_error` naming the operation or schema, the file and
the pinned SHA-256 to supply through `PELLAR_OPENAPI_SPEC_PATH`. Plans keep the
pinned SHA-256 as their specification identity, so a later release with a newer
pin cannot re-prepare them. `api run status`, `api run cancel` (before intent)
and artifact listing never download; without a usable file they still check
plan hash, identity and pinned specification hash. Start, apply, observe and
outcome recording need the operation itself.

The cache `$HOME/Library/Caches/Pellar/OfficialAPI` is private. Pinned bytes are
`<pinnedSHA256>.json`; a newer download atomically replaces one checksummed
`<pinnedSHA256>.compatible-cache` file per lock (the older pointer-based format
stays readable). A cached newer file is re-checked against Apple at most daily;
a failed re-check keeps it. Every read re-hashes. A truncated, mismatched,
symlinked or loosely permitted cache file is ignored and replaced by an atomic
publish of a fresh verified download. An unusable HOME or unwritable cache is
`configuration_error` naming the path. An updated lock requires maintainer
review; see [API coverage](api-coverage.md).

## Durable release records

`PELLAR_RECORDS_DIRECTORY` overrides the private per-user root, otherwise
`HOME` + `/Library/Application Support/Pellar/ReleaseRecords`. Prepare without
`--output-directory` creates `outputs/<project>/<uuid>`. Each CLI journal commit
copies the plan and full journal to `runs/<runID>` and publishes an immutable
checkpoint `backups/<runID>/<sequence>-<head>` before the append returns to an
engine that may dispatch its next action. Only plan/journal evidence and
identity/checksum metadata are copied, never artifacts, grants or credentials;
copies are local.

The root (and an explicit `release-records restore --output-directory`) is
resolved once at command start: redundant slashes are removed and symlinks
owned by the current user or root are followed. After that any symlink component
is refused. The root must be owned by the current user and not writable by
others; every ancestor must be owned by the current user or root and sticky if
others can write it. This is checked before a primary journal write and before a
restore. Created directories are 0700 and files 0600.

## Local upstream checks

`pellar-dev upstream` reads the fixed specification URL, the required-properties
Help URL recorded in the help snapshot and
`https://developer.apple.com/news/releases/rss/releases.rss` through `curl`,
with no Apple account access. See [API coverage](api-coverage.md).

## Milestone completion tools

`completion plan` reads GitHub Releases through `gh api --hostname github.com`
(GET, paginated, each page filtered to the exact final tag). Output and
single-line limits are 8 MiB, enough for a 1 MiB notes file after JSON escaping.
It resolves `gh` at `/opt/homebrew/bin/gh` or `/usr/local/bin/gh`, then the
allowed `gh` name, and authenticates with the CLI's own configuration under the
explicit child `HOME`; ambient token variables and other hosts are not
inherited. GitHub failures stay unknown, never an empty release list.

The caller runs returned `gh release` commands under its own permissions;
Pellar never publishes, edits or uploads a release. Commands bind
`--repo github.com/owner/repo`, and creation requires `--verify-tag`. Notes and
assets are regular files inside the app checkout; asset hashes are compared with
GitHub's `sha256:` digest before publication, and a missing digest neither
authorizes an overwrite nor proves equality.
