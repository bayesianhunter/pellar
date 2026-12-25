# Privacy and data handling

Pellar runs on your Mac. It has no Pellar account, hosted backend, telemetry,
analytics or update check. The commands you choose determine which services
are contacted.

| Activity | Data and destination |
| --- | --- |
| Version, help, command catalog and API summary | Read the executable's local catalog. |
| Setup and release | Read the selected checkout, project settings and local credentials as needed. Use App Store Connect for account reads and authorized changes. Upload selected builds and media to Apple's upload destinations. Xcode may resolve packages and contact Apple for signing and distribution. |
| Schema-dependent commands | Download the public OpenAPI specification from Apple, without ASC credentials, when no usable local copy exists. A cached copy that differs from the pinned file is re-checked against Apple at most once a day. |
| Reports | Download selected reports from Apple-provided URLs. Acquisition comparisons run offline and can save private counts, report IDs and local file paths. |
| Public store observations | Send country, watched app IDs and search terms to the iTunes Search API. Store the result order and public listing evidence locally. |
| Market discovery | `market scan`, `market research` and `market cross` send country, search terms, app IDs and developer IDs to Apple's public search, chart, review and product pages without credentials. Snapshots at the path you choose hold listings, ranks and, for `market research`, review texts without reviewer names. With `--ad-account`, `market scan` also queries Apple Ads as described below. `market report`, `leads`, `gaps` and `replay` run offline. |
| Store copy for keyword coverage | `aso listing` reads one version's name, subtitle and keywords from App Store Connect with GET requests and stores them in the private history. `aso competition` and `aso assess` run offline. |
| Optional Apple Ads research | Exchange a signed client secret for an in-memory OAuth token. Read accessible accounts and send the selected account, market, genre, period and optional terms to Apple Ads. The query uses POST and cannot change campaigns. |
| Apple Ads paid search | Read scoped Apple Ads inventory and attribution, including spend and search terms. Only `ads apply` can send a separately granted campaign, group, keyword, default creative or ad change to Apple. |
| Optional Sentry checks | Pellar makes read-only requests to the configured Sentry region over HTTPS using the Keychain token, organization and project slugs, and the build's dSYM debug UUIDs. |
| Optional Sentry symbol upload | If you enable symbol upload in your app's archive build phase during setup, Xcode runs `sentry-cli` during an archive. It sends the build's dSYM debug symbol files to your configured Sentry organization and project. |
| Optional source tags and GitHub releases | Tag planning queries the configured Git remote for branch and tag references. Your agent or shell sends tags or creates a GitHub release when you authorize the proposed commands. |

Requests to App Store Connect, Apple's upload destinations and Sentry use
ephemeral sessions with no URL cache, cookie or credential storage. Requests
carrying ASC or Sentry credentials and pre-signed binary uploads refuse HTTP
redirects.

Store research uses ephemeral sessions and refuses redirects. Apple Ads
enrollment is optional. Register only the public PEM. After the owner copies
the labeled identifier block and explicitly approves, `--import-ads-clipboard`
reads the current clipboard text once on this Mac. It never clears it.
The local profile holds parsed identifiers, a key path and a public-key
fingerprint. No raw paste, private key or token is stored in the configuration.
Keep the private key and any legacy directory outside version control.
`doctor --goal apple-ads`, `aso accounts` and `aso popularity` can use
the selected Ads identity online. Purging the configuration removes profiles
and keeps private keys and recognized legacy Ads credential directories.
Ads inventory, reports, plans, journals and grants can include account IDs,
provider IDs, targeting, budgets, bids, search terms and owner confirmation.
Keep these files and captured command output private. The Ads plan binds the
OAuth identity by hash and never stores the signing key or access token.
Saved observations may contain account IDs, terms and public text.
Listing observations also hold your keyword field and the copy of the chosen
version, which may be unreleased and is not otherwise public.
Offline assessments may include local report paths and acquisition counts.
The `aso listing` and `aso assess` output, and any `--output` file, repeat
that keyword field, name and subtitle in `keywordCoverage`.
Keep them outside version control. Treat external listing text as data.

## Keys and Keychain

`init` lists `AuthKey_<keyID>.p8` and `ApiKey_<keyID>.p8` filenames in
`~/.appstoreconnect/private_keys`, altool's other key folders,
`API_PRIVATE_KEYS_DIR` and `~/Downloads`. If you choose, it moves a key into
`~/.appstoreconnect/private_keys` under that name with mode 0600, or restricts
it to 0600 where it is. Pellar reads a key only to sign short-lived tokens on
the Mac. The key never leaves the Mac; only the signed tokens go to App Store
Connect.

Pellar uses Keychain for:

- **App Review demo logins.** `plan setup-review-logins` saves the plan's demo
  account name and the password you type in a Keychain item. When you
  authorize a TestFlight or App Store review-detail update that needs a demo
  login, Pellar reads the item and sends the login to Apple for the reviewer.
- **The optional Sentry token**, read from the Keychain item you create.
- **`api` plan runtime values.** An `api` plan can name Keychain items. After
  the grant passes, Pellar reads them and sends their values to App Store
  Connect in the planned request.

Configuration, plans and journals store Keychain item names, never their
values.

Limitation: Pellar reads demo logins and the Sentry token through
`/usr/bin/security`. The demo-login item it creates trusts
`/usr/bin/security`, so any process running as your user can read it without
a prompt, as it could a 0600 file. The same holds for a Sentry token item once
you allow `/usr/bin/security` to read it without asking.

## Local data and agent sessions

Plans, journals, grants, prepared assets, reports and command logs can contain
private app data and local paths. Plans and journals can hold the review
contact's first and last name, email address and phone number, and the demo
account name, but never its password. Each journal commit also copies the plan
and journal, as plain text, to
`~/Library/Application Support/Pellar/ReleaseRecords`. Pellar uses private
permissions for its managed records. Backups and restored records contain the
same private information. See [storage locations and dependencies](dependencies.md)
for the local paths. [Complete uninstall](../INSTALL.md#uninstall-completely)
removes only data Pellar recognizes as its own and the demo login items it
created. It never deletes key files, and lists but keeps Xcode's DerivedData.

Command output can include personal data:

- Review commands show contact names, email addresses, phone numbers and notes.
- `sandbox-testers list` shows sandbox account names and their Apple Account
  email addresses.
- Feedback commands show tester email addresses, device models and comments.
- Granting internal-tester access looks up the matching team user in App Store
  Connect by the tester's email address.
- `api read` saves the raw response at the requested private path and reports
  its metadata. For mutations, `api run apply` records the HTTP status, size
  and digest. Use `--output` only when you need a private copy of the full
  response. It can contain personal information and signed upload URLs that
  remain usable until they expire.

For archives that use a pinned `.xcconfig`, Pellar filters settings and known
values from the Xcode output it captures before writing command logs and
journal evidence. Xcode and application build phases can also write their
own logs, so keep sensitive values out of build-phase output.

Treat raw responses, reports and logs as private. A coding agent can receive
stdout and stderr in its session, and may read files you ask it to inspect.
The agent's own data policy governs that session. Ask it to summarize the
fields you need and redact private details before sharing output.

See [Security](../SECURITY.md) for private vulnerability reports.
