# Source versions and milestone completion

## Repository identity and provider scope

Read the actual checkout's configured origin addresses and compare their
canonical host/path/endpoint identity with the registry and sealed source.
Do not ask a new user to pick a Git host or type owner/repo when Git already
provides it. Multiple addresses may normalize to one identity; conflicting
identities are a blocker requiring an explicit origin correction, not a reason
to choose the first address. Never rewrite an origin without authorization.

GitLab and other supported HTTPS/SSH repository identities can use the ASC,
archive and Git-tag workflows. A GitHub Release is a separate named provider:
only a canonical github.com repository at the default endpoint with a valid
owner/repo target qualifies. A private GitLab host, GitHub-like hostname,
nondefault endpoint or nested path is not a GitHub API target. If GitHub Release
policy is enabled for an ineligible origin, report the precise policy/provider
conflict; do not silently disable policy or publish to a guessed repository.
A disabled GitHub Release policy leaves permitted Git-tag completion available.

## Source versions before a new archive

For a release goal, preview `projects configure --project <id> --section
completion --goal testflight` (or `--goal app-store`) once. If no policy
exists, present the returned questions as concrete choices (GitHub Release
disabled, draft or publish, follow-up permission and, without `tags`, the tag
scheme) and save the answers with `--write`. Keep the exact project and
registry selection and never choose a permission for the owner. Reuse the
policy on later releases without asking again; changing it needs an explicit
decision.

Run `versions plan --project <id> --checkout /abs/app` before preparing a new
archive. Pellar selects one above the highest build in that ASC marketing-version
train, starting at 1 for an empty train. Archive applies the sealed number to
the app and its extensions. Leave source build numbers alone, as long as each
target produces the planned `CFBundleVersion`. This includes Xcode-generated
plists, build-setting references, and preprocessed plists whose macros expand
to the planned build. For `source_update_required`, align marketing
versions across shipped targets or wire `CFBundleVersion` to
`$(CURRENT_PROJECT_VERSION)` and commit before preparing. If another upload
takes the selected number, prepare a fresh plan against the updated train.

Keep the source marketing version for repeated TestFlight builds. Choose a new
marketing version only from explicit owner intent or an established project
rule. Use `versions plan --marketing-version <version>` to plan that change.
A promotion or selected existing ASC build reuses its exact build; do not bump
or claim that a selected remote build's local provenance was verified.
Report the actual uploaded marketing version and build number.

## Release tag scheme

The scheme decides which release events get a tag; `projects configure
--section tags` and [tag-policy.md](../../../docs/tag-policy.md) define the
choices. Present the `tag_scheme` question with its recommendation (the
convention the repository already follows) and each scheme's difference, in
the owner's language. Never pick a scheme for the owner.

Apply the saved scheme on every release without mentioning it; explaining,
changing it and the one-time `tagSchemeSuggestion` follow `guide --topic
milestones`. Save whatever the owner decides so a suggestion is never raised
again.

## After a milestone

When a milestone is reached, run the returned `completionCheck` automatically
as part of the current release task, following `guide --topic milestones` and
the saved project and harness permissions. Pellar plans the follow-up; the
calling agent executes permitted writes, which release grants never cover.
Execute returned commands, check again, and continue until verified completion
or an actionable blocker. A GitHub Release is created as a draft first; only
the saved publish policy allows the public step, and a draft policy ends
successfully at a verified draft. After a lost response, re-read; never repeat
a creation blindly.

Ask only for a missing policy, a real conflict, or authority the saved policy
does not cover. Do not ask again for already configured choices or ordinary
permitted commands. Unknown reads are unverified, not proof of absence; diagnose
access/tool failures. Respect an explicit report-only choice without repeatedly
requesting broader permission. When the owner approves one run's report-only
milestone they made in App Store Connect, pass `--owner-approved <milestone>`
to `completion plan` and `tags plan` for that run on every check until it is
done; it never changes the saved policy. Ask about the review milestone before
the release: no candidate tag follows a verified final tag. Report app-store success and pending completion
separately; summarize quietly when all configured checks are done.
