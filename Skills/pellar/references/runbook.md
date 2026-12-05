# Runbook

Operational knowledge that the `guide` topics don't spell out. Check
`commands --path '<command>' --json` for current flags before running anything
shown here.

## 1. High-level release stages

`pellar release --project <id> --channel testflight|app-store --stage <stage>`
drives a registered app; `commands --path release --json` describes each stage.
After the exact preview and confirmation, drive archive, export, upload and the
selected distribution through observed completion. Never infer export
compliance. Before releasing, check the app's own CI, tests, manual validation,
locales, store metadata and groups; green CI doesn't prove signing, device
behavior or ASC readiness.

### Managed artifacts and continuation

Plans, journals, inputs, responses and reports live in Pellar's private managed
locations by default; explicit paths are an advanced option, not an owner task.

Use `artifacts list` to find validated records and `artifacts show` with the
exact lane and one selector: a full plan hash, an actual run ID, or the exact
plan and journal pair. Product review and icons use the product-pages lane;
PPO promotion uses api. Never mix selectors, abbreviate a hash, infer the latest
or guess a run ID. If several candidates still match the goal, app and evidence,
show their business identities and ask only which task to continue.

On reentry, carry the original profile, project and registry context into
`artifacts show`. If the original signer cannot be established, resolve that
before any network continuation; never substitute the current default account
or ask the owner to repair argv or files.

Follow the returned `nextAction` or read-only `continuations` within the
current scope; a returned write command is a route, not permission, and stored
grants are never searched for implicit authority. Managed files locate
evidence; they don't prove anything or create authority. Never replace an original journal, move another lane's record into it, or
fabricate an index or status to hide a failed read. Release journals also have
private backups (`release-records list`). Restore one only when the original is
absent, then reconcile the same history before resume; never silently choose an
older checkpoint or replace an existing run. Backups exclude IPA and archive
files, passwords and grants, and don't protect against disk loss. With no
original or verified backup, an exact existing-build submission is a new task
with fresh provenance disclosure and consent; it cannot rebuild upload history.
Other lanes do not inherit release backup semantics.

### Closing each workflow

Every workflow ends with a readback of the requested effect; a read-only goal
stops at its evidence and never gains write authority by continuing. Use an
official website handoff only for the precise unsupported or
account-owner step the workflow names, such as key creation, an account
agreement, ICP declaration or an unintegrated publication route. Give the exact
app, location, missing capability and what you will observe on return. Never
send supported preparation to the owner, silently substitute browser writes or
treat an owner-reported action as verified.

### TestFlight review for successive builds

Identify a build by marketing version and build number, and read
`beta-review status` for that exact build. Apple reviews only one build per
version at a time: before submitting a newer build, check whether a sibling is
waiting for or in review, report the build holding the slot and recheck once it
clears. Use the target build's actual state to choose **Submit Review** or
**Start Testing**. If a previously observed review disappears, report the
inconsistency and keep reconciling. After approval, verify the build reaches
the intended external groups before calling it available. Recovery of an
uncertain submission: `guide --topic recovery`.

Source: [Apple's external TestFlight workflow](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/).

## 2. Crash-symbol gate

Onboarding follows `guide --topic setup`. Gate mechanics are in
[contract §8.7](../../../docs/contract.md).

Every release keeps the archive and its matching dSYMs. Apple symbol delivery
and a provider's symbol delivery are independent. A project with
`crashSymbols` saved (for example Sentry `<org>/<project>`) is gated before
upload: every debug UUID in the archive must already be at the provider. Saved
as `null`, Pellar reads no Sentry token and requires no upload. With no saved
choice, prepare and resume block until `projects configure` records one. Never
infer a provider from an SDK or configure one implicitly. With Sentry, confirm
the exact organization, project and region alongside the release scope; the
app's integration must honor the plan-bound `SENTRY_ORG`, `SENTRY_PROJECT` and
`SENTRY_URL` build settings rather than machine-local defaults.

- **waiting, with missing UUIDs:** the build phase didn't upload them. Run the
  `sentry-cli debug-files upload …` command from the recovery suggestion, then
  reconcile the same run. Don't regenerate the plan.
- **unknown:** the Keychain item is missing or rejected (401/403), the provider
  is unreachable, or the archive has no readable dSYM. Fix the named cause and
  reconcile.
- A later timeout doesn't undo a sealed conclusion; only a confirmed missing
  symbol does.

Never remove the gate or upload around it. If the archive's own symbol upload
fails, use [consent §3](consent.md#3-testflight-delivery-one-review-one-run) to
decide what can be reused and what must run again.

The Sentry organization token (`org:ci` scope) is set up once per machine and
organization. Have the user create or update a password item in Keychain Access
themselves: item name `com.pellar.sentry.<org>`, account `pellar`, the token in
the password field. Keychain Access is at
`/System/Library/CoreServices/Applications/Keychain Access.app`; the Passwords
app can't create these items. The token must never appear in chat, process
arguments or files; never construct a shell command containing it.

Pellar reads these items through Apple's `/usr/bin/security`. The first read
of an item can prompt for the macOS **login** keychain password (normally the
Mac's login password, not a Pellar password). Before the owner chooses, tell
them: "Always Allow" trusts `/usr/bin/security` for that item, so any process
running as the user can read it afterwards without a prompt; "Allow" asks again
next time. Pellar never grants access, unlocks the Keychain or changes an
item's access list.

## 3. Review demo login

Pellar doesn't ask whether review needs a sign-in. `prepare` copies "sign-in
required" and the user name from the app's review information in App Store
Connect into the plan. For each login a step will send, `reviewLogins` says
whether it is `present` and, if missing, gives a `create_keychain_item` action.
Only the password comes from Keychain.

The owner runs the returned `setupCommand` (`pellar plan setup-review-logins
--plan <sealed-plan-path>`) in their own interactive terminal. It shows the app,
plan hash, account and Keychain destination, reads the password with echo off
after the owner types `save`, and stores the JSON. Existing items are skipped
unless `--replace` is confirmed in the terminal. New items trust
`/usr/bin/security` (see §2). This local write authorizes no release and
verifies no sign-in. Never collect the password in chat, tool calls, argv,
stdin or files.

The item is service `com.pellar.review.<bundle-id>`, account `pellar`; its
value is strict JSON with exactly `name` and `password`, and `name` must equal
the plan's `demoAccountName`. Use a real, stable, seeded demo account. As a
manual fallback, have the user create or update that password item in Keychain
Access themselves and type this shape directly into the password field,
replacing the placeholders there, never in chat or a command:

```json
{"name":"<demo-account-name>","password":"<demo-password>"}
```

Escape quotes and backslashes per JSON. Never build or store the value with a
shell, Python or `security` command: arguments expose it to other processes even
when terminal input is hidden.

A missing or malformed item, or one naming another account, stops the run
before writing (`unknown`, resumable). Very short passwords are redacted
wherever they appear as a whole token, which can mangle output; avoid them.

## 4. Duo mixed-size screenshots

Start with `guide --topic asset-library`. Ordinary Duo screenshots use
`APP_STORE_VERSIONS`, `APP_SCREENSHOT`, `IPHONE_DUO_PROFILE`, `IPHONE_DUO`,
`IPHONE_APP_STORE` and `APP_SCREENSHOTS_AND_PREVIEWS`. Take dimensions and
limits from a fresh `asset-library reference` snapshot, never from memory.

```sh
pellar asset-library prepare \
  --reference /abs/private/run/apple-reference.json \
  --placement-type APP_SCREENSHOT --placement-group IPHONE_DUO_PROFILE \
  --display-class IPHONE_DUO --platform IPHONE_APP_STORE \
  --file /abs/material/outer.png --file /abs/material/inner.png \
  --locale en-US --localization-id LOCALIZATION_ID \
  --baseline /abs/private/run/baseline.json \
  --output /abs/private/run/prepared.json --json --non-interactive
```

Outer/inner and portrait/landscape files keep input order in one target.
Existing baseline members are kept and count toward the limit. Pass the result
to `asset-library plan create --prepared`. Preparing is local and authorizes
nothing.

## 5. TestFlight build health as evidence

```sh
pellar builds list --app APP_ID --json
pellar builds health --app APP_ID --build BUILD_ID --json --non-interactive
```

Check `usage.summary.coverage`, Apple's `window`, install, session and crash
counts and each feedback source's completeness. Zero crashes with zero sessions
is not stability, and a clean sample is not a release recommendation.
`observedAt` is the query time, not Apple's refresh time. Don't mix
tester-submitted crash reports with usage crash counts. Raise `--limit` for a
partial feedback source; if it stays partial, report the gap. The command
always says `releaseDecision: not_assessed`: release criteria belong to the
owner.

## 6. Registered Xcode build overrides

A registry entry may declare `xcode.buildOverrides.derivedDataPath` and
`configurationFile` (`path`, `sha256`). Paths are checkout-relative and can't
escape through symlinks. The xcconfig must be self-contained, owned by the
operator, with no group or other access. Pin only its SHA-256 in the reviewed
registry and never commit DSNs or tokens. The archive re-checks the content
right before running; changed content fails closed. Registry policy changes are
reviewed and merged before any execution.

## 7. Apple errors and owner handoffs

When an Apple check or operation fails, name the stage and report the HTTP
status and safe error codes Pellar exposes. Explain the known meaning and its
limits, or say the meaning is unknown. Never dump raw error bodies, submitted
values or credentials. A failed read is not a rejected write, and an uncertain
write needs original-run reconciliation, not an assumed rejection or a retry.

Give the next action the workflow supports, under its consent rules. For a
website-only requirement, give the exact app and App Store Connect location,
the capability gap and the next action, and follow that workflow's handoff
rules. Don't guess a repair from the code alone or retry the blocked write while
the owner handles its prerequisite.

When the owner asks to continue, observe the current state and recover with the
original plan, journal and matching authority. Preserve existing review drafts;
changed effects need new consent. Website actions are owner-reported unless
independently observable. Earlier acceptance or a related readable status does
not prove the failure is resolved; report the actual result.
