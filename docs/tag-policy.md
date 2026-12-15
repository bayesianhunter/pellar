# Release tag schemes

A project's tag policy answers four questions:

| Dimension | Policy field | Choices |
| --- | --- | --- |
| Which release events are tagged | one template per milestone | `buildProcessed`, `testflightDistributed`, `submittedForReview`, `released` |
| How tags are named | template `name` | Semantic Versioning pre-release names by default; any safe name using the milestone's placeholders |
| Which commits may be tagged | `baseBranch`, `releaseBranches` | the base branch, plus release/hotfix branch patterns |
| Whether a GitHub Release follows | completion `githubRelease`, `githubPrerelease` | disabled, draft or publish, for final and pre-release tags separately |

The set of tagged events is the project's scheme. Pellar offers the four
schemes common in mobile release practice and classifies any other combination
as `custom`:

| Scheme | Build processed | First TestFlight distribution | App Store submission | On sale |
| --- | --- | --- | --- | --- |
| `release_candidate` (default) | — | — | `v1.2.3-rc.N` | `v1.2.3` |
| `final_only` | — | — | — | `v1.2.3` |
| `prerelease_chain` | — | `v1.2.3-beta.N` | `v1.2.3-rc.N` | `v1.2.3` |
| `every_build` | `builds/1.2.3/<build>` | — | `v1.2.3-rc.N` | `v1.2.3` |

Pre-release names sort as Semantic Versioning orders them:
`1.2.3-beta.11 < 1.2.3-rc.1 < 1.2.3`. Build tags live under `builds/` so
`v*` listings show only releases.

## Declarations

A registered project that omits `tags` (or sets it to null) uses the
`release_candidate` declaration below. A valid project `tags` object replaces
it in full; there is no per-milestone merge. Invalid explicit policy is an
error, never a reason to silently fall back. Unresolved projects do not acquire
a policy or permission by guessing their identity.

`release_candidate`, the default:

```json
{
  "remote": "origin",
  "baseBranch": "main",
  "timeZone": "UTC",
  "submittedForReview": {
    "name": "v{marketingVersion}-rc.{n}",
    "message": [
      "{tagName}", "", "Release candidate {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  },
  "released": {
    "name": "v{marketingVersion}",
    "message": [
      "{tagName}", "", "Released {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  }
}
```

`final_only`:

```json
{
  "remote": "origin",
  "baseBranch": "main",
  "timeZone": "UTC",
  "released": {
    "name": "v{marketingVersion}",
    "message": [
      "{tagName}", "", "Released {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  }
}
```

`prerelease_chain`:

```json
{
  "remote": "origin",
  "baseBranch": "main",
  "timeZone": "UTC",
  "testflightDistributed": {
    "name": "v{marketingVersion}-beta.{n}",
    "message": [
      "{tagName}", "", "TestFlight {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  },
  "submittedForReview": {
    "name": "v{marketingVersion}-rc.{n}",
    "message": [
      "{tagName}", "", "Release candidate {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  },
  "released": {
    "name": "v{marketingVersion}",
    "message": [
      "{tagName}", "", "Released {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  }
}
```

`every_build`:

```json
{
  "remote": "origin",
  "baseBranch": "main",
  "timeZone": "UTC",
  "buildProcessed": {
    "name": "builds/{marketingVersion}/{build}",
    "message": [
      "{tagName}", "", "Build {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  },
  "submittedForReview": {
    "name": "v{marketingVersion}-rc.{n}",
    "message": [
      "{tagName}", "", "Release candidate {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  },
  "released": {
    "name": "v{marketingVersion}",
    "message": [
      "{tagName}", "", "Released {marketingVersion} ({build})",
      "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"
    ]
  }
}
```

A preset follows the repository's existing spelling: the version prefix may be
`v` or none, and the counter separator `.` (`rc.1`) or none (`rc1`).

## Choosing, keeping and changing a scheme

- The scheme is a project decision made once. The completion setup of a new
  release project asks `tag_scheme` together with its GitHub Release and
  permission choices. Every later release applies the saved scheme without
  asking.
- The question recommends the scheme the repository already follows. Pellar
  reads local tag names only, ignores tags it cannot classify and judges by the
  newest shipped versions (those with a final tag), so a convention abandoned
  in older versions does not decide. A repository without release tags gets
  `release_candidate`. The detected prefix and counter separator are kept.
- `projects configure --section tags` previews the effective scheme, its
  source, the detected convention and the differences between schemes.
  `--answer tag_scheme=<scheme> --write` changes it; optional
  `--answer tag_prefix=v|none` and `--answer tag_counter_separator=dot|none`
  select the prefix and counter spelling for all preset templates in the scheme.
  `--answer release_branches=<pattern>[,<pattern>]|none` replaces the release
  branches without changing the scheme.
- A first choice for a project without a saved tag or completion policy uses
  detection. For an existing project, changing the scheme alone keeps shared templates
  and uses their convention for new ones. A naming choice changes the
  preset spellings and preserves existing template messages and custom names.
  Earlier preset spellings are kept in `previousNames` for recognizing
  existing tags. New tags use the selected spelling.
  `adoptedAt` records, per milestone, when a change added it; earlier observations of that milestone are `not_declared`
  with `observed_before_scheme_adoption`, so a change never back-fills earlier
  runs. Milestones the previous scheme already tagged keep working for runs
  before the change, and choosing a scheme that adds nothing records nothing.
  Newly tagged milestones inherit the project's existing `released` follow-up
  permission in the same save, so a change never starts per-release prompts.
- Pellar suggests a change only with evidence: a project still on the unchosen
  default whose recent tags follow another scheme or spelling gets one
  `tagSchemeSuggestion` in `tags plan`, `completion plan` and the tags preview.
  The suggested command includes both naming answers.
  Saving any choice, including the default, ends the suggestion. A commit
  outside the declared branches reports `commit_not_on_base` naming every
  allowed branch; that is the evidence for adding a release branch pattern.

## Meaning and authority

- Tags are annotated and target the run's sealed source commit, never the
  current HEAD. Tags are proposed only after the event is observed:
  - `build_processed`: this run's build-processing step sealed a VALID build.
    Runs that reuse an existing build do not tag it again.
  - `testflight_distributed`: this run's first sealed TestFlight distribution
    (internal or external) made the build visible to its planned groups.
    Upload or processing alone is not a distribution.
  - `submitted_for_review`: the App Store review submission sealed.
  - `released`: this run's App Store version was observed on sale.
- `Observed` is the Pellar journal event time, not an invented Apple time. The
  default does not select a release-notes language. Projects may declare a
  locale, time zone, remote/base and message templates explicitly.
- Counter tags (`testflightDistributed`, `submittedForReview`) are numbered per
  version and template, at most one per run and milestone, and recognized only
  by this run's marker; an already verified final tag at this commit prevents
  another. Matching and conflict rules are in [contract.md](contract.md) §19.3 (`pellar tags plan`).
- A policy computes tags; it does not authorize writes. `followUp` permissions
  still apply: without a project grant the behavior is `report_only`, including
  no fetch commands. A release made on the ASC website follows
  `releasedOutsidePellar`, and a review submitted there follows
  `submittedOutsidePellar` (both default `report_only`), until the owner
  takes that run's milestone back with `--owner-approved`. A report-only
  review candidate is never cited as `{rcTagName}`. Harness restrictions apply
  even when a project permits `act`.

## Branches

- The target must be on the current remote base, or on a current remote branch
  matching `releaseBranches`, before proposing creation/push. A pattern holds at
  most one `*`, which matches any characters as in a git refspec.
- Remote-only tags, a stale base or a stale matching release branch require
  fetch and recalculation; the fetch covers the base, every glob pattern and
  each exact release branch the remote still lists.
  Unreachable remote, moved objects or conflicting tag targets stop with
  findings. Never move, delete or force-push a release tag to resolve a
  conflict automatically.
- A hotfix commit that later merges into the base becomes taggable from the
  base; a cherry-picked hotfix needs its branch declared.

## GitHub Releases

- `githubRelease` governs the final tag's release, with optional declared notes
  and assets. `githubPrerelease` governs GitHub pre-releases for counter tags,
  which carry generated notes and no declared assets. Build tags never get a
  GitHub Release.
- Each starts as a draft from a remote-verified tag; publish mode then publishes
  it. Existing public releases are never repaired automatically.

## Operator contract

`pellar tags plan --plan <sealed-plan> --journal <journal> --checkout <app>`
resolves the project by bundle ID (or an explicit, verified selection), runs
read-only Git only and returns statuses and commands for the caller, as
specified in [contract.md](contract.md) §19.3 (`pellar tags plan`). A milestone an explicit policy
omits stays `not_declared`; the default is not filled in.

The executable authority is `ReleaseTagPolicy.preset` and
`ReleaseTagPolicy.defaultPolicy`; tag planning behavior is in
`ReleaseTagPlanner` and [contract.md](contract.md). `DefaultTagPolicyTests`
checks these declarations against the compiled presets and checks override and
permission boundaries.
