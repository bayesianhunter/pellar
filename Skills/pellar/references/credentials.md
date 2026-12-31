# Credential custody and permission evidence

Steps and key-kind resolution are in `guide --topic credentials`. This file
covers custody, what to ask and what a probe proves.

The machine configuration at `~/.config/pellar/config.json` holds public key
kind and identifiers, private-key paths, profile labels and selection routes,
never key material. Never put credentials into a source repository, packaged
skill, build cache or journal.

Runtime keys live in `~/.appstoreconnect/private_keys` (`AuthKey_<KEYID>.p8` for
team keys, `ApiKey_<KEYID>.p8` for individual keys; directory 0700, files
0600). An explicitly configured external path stays supported; never migrate or
replace another tool's credentials to make names uniform.

The owner manages any archive or backup copy; `init` creates none. Keep the
archive copy, the runtime file and the configuration that references it
distinct. Key kind, key ID, team issuer, consumers and revocation location
belong in the owner's private index, never in documentation. Verify the copies
agree when the owner authorizes an import or rotation.

## Optional Apple Ads profiles

`pellar profiles list` shows both providers. Check the provider before
selecting a label. Add Apple Ads on its own at installation or later with
`pellar init --goal apple-ads`. Follow the [owner handoff](aso-data.md#apple-ads-setup)
and keep the ASC default and all project routes intact. No Ads setup is
needed for release, Analytics or public search. A profile rename or deletion
never moves or deletes a key. An Ads key cannot be used for ASC.

## Team and individual identities

Reuse the selected profile's identity. A team key has an issuer ID and key ID;
an individual key (owned by a user, unrelated to individual Developer Program
membership) has a key ID and no issuer. Never ask an individual-key owner for
an issuer, fabricate one, or treat a missing team issuer as an individual
identity. Never combine a team profile's fields with an individual key or switch
kinds to get past a failed check. A changed identity means a new
identity-bound plan and fresh consent, never a reused grant.

An individual key inherits its user's app access and role and excludes
Provisioning, Sales and Finance, and notaryTool. Don't broaden that into a claim
that all REST uploads are blocked, or promise individual-key support in another
uploader such as altool. A successful Analytics read does not establish
report-request creation or other write rights. A 401/403 is evidence about this
request and identity, not permission to search other profiles for an
administrator: report the denied operation and continue independent readable
work. ASC API key generation, download and revocation remain account actions
in ASC. If the owner explicitly requests a team role or app access change,
follow [key-authorized changes](official-api.md#key-authorized-changes) as a
separate operation. Never expand access as an automatic recovery action.

## First-time or additional key

Resolve existing profiles and local key paths before asking anything. Never ask
the owner to assemble credential JSON, copy technical IDs, run discovery
commands or disclose a key in chat. If an account fact cannot be discovered,
name the missing prerequisite; never invent an identity or replace another
tool's configuration.

`pellar init --goal <goal>` reuses the configured profile first; discovery
looks in standard locations and Downloads, and an explicit `--key` limits import
to that file and skips the search. The search can make macOS ask for access to
Downloads: `init` prints nothing and waits until the owner answers on screen, so
tell them first or pass `--key`. Show the proposed path change and get the owner's
choice. Keeping an external reference does not make a backup.

Only the `reports` goal probes Analytics for the exact app and identity. Other
goals read the configured app, or a basic app list when none is selected; none
scans other profiles for a more powerful identity or creates Analytics routes.
A denial is not authority to switch keys.

Name each profile by purpose and route projects and operations to it.
`pellar profiles list --json` shows local facts only: role and permission are
unverified. A profile called admin is not proof of Apple's role assignment.

## Correcting a rejected identity

A team profile's `issuerStatus` says whether Apple accepted its issuer with its
key: unverified, `verified` or `rejected`. After a 401, setup asks
`issuer_<KEYID>` again and shows the rejected issuer; ask the owner for the ID
shown in App Store Connect and pass it as the answer. A 401 for a verified
issuer or an individual key means the key was revoked or is wrong: follow the
  blocked reason, where the owner creates a new key and runs
`pellar init --key <path> --answer default_profile=<NEW_KEY_ID>`. If setup asks
where to keep the new key, follow the returned command with the owner's choice.
To change an
issuer outside setup, run `pellar profiles update <name> --issuer-id <uuid>`;
the next online read verifies it. Never edit the configuration by hand.

## Following setup actions

Read the one `setup` under `data` or `error.details`. `identity` keeps
configured, discovered and observed provenance; `checks` keeps pass, blocked and
unknown evidence; `notValidated` lists what remains unproven. A saved
configuration establishes neither readiness nor write rights.

- `answer`: present only the returned questions and append the owner's
  non-secret `--answer id=value` to the returned argv. Preserve existing
  selections and carried answers; never choose a policy for the owner.
- `act`: do the authorized integration work under the app's rules; the owner
  enters secrets directly in the named Keychain item. Reenter with the returned
  command only after the work is done and locally validated.
- `run`: execute the returned local or read command within current authority.
  A project-configuration `--write` saves only the reviewed changes in the
  requested scope.
- `blocked`: report the reason. A command, if present, is for after the
  condition changes. Unknown is unverified, not absence; don't switch identity
  or provider. Repeating identical input without progress is not recovery.

A null nextAction with complete status ends the requested setup scope. Neither
ready nor complete authorizes Apple writes, policy enablement, remote account
creation or a change to app telemetry.

## Read access and request creation are distinct

`pellar doctor --goal reports --app <id>` verifies the exact app and Analytics
reads; `setup.notValidated` keeps report-request creation and other writes
unverified. `pellar reports doctor` tests the report-request GET and reports it
separately from `analyticsReportRequests_createInstance` (Admin role, creation
unverified). Neither sends a POST probe.

When no report request exists, prepare its creation with the intended profile
or an exact operation route; read access is not enough. Show the owner the app,
request type and selected identity before obtaining the exact grant. After a
403, inspect the journal and authenticated readback, never switch keys or
replay the run. If the owner supplies a different credential, prepare a new
identity-bound plan for the same business scope with fresh consent.

Permission probes describe only what was observed for that app and identity.
Never infer creation, upload, submission or release rights from discovery, a
valid signature, a profile label or a configured route.
