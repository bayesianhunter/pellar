# Pellar — App Store Connect CLI for agents

Pellar is an open-source macOS CLI for Xcode archive and export, TestFlight
uploads, App Store releases, and App Store Connect API workflows. Coding
agents such as Codex and Claude Code use its shell commands and JSON output.

Pellar checks release writes against your approved plan and reports what Apple confirms.

[简体中文](README.zh-Hans.md) · [Installation](INSTALL.md) · [Agent skill](Skills/pellar/SKILL.md)

https://github.com/user-attachments/assets/361eee68-c419-4420-b154-d063e85b83c8

## Agent quickstart

Use Pellar 0.66.0 or later. The prebuilt package targets Apple silicon with
macOS 13+. See [Installation](INSTALL.md#run-from-source) to run from source.
App builds need Xcode.

```sh
command -v pellar >/dev/null || brew install bayesianhunter/tap/pellar
pellar version --json
pellar skill --json
pellar guide --topic setup --json
```

Read the installed skill at `data.path`. Identify the app's exact Git checkout
and reuse its ID from `pellar projects list --json`. For a new project, use the
setup guide and follow `setup.nextAction`. Keep API keys local.

With `PROJECT_ID` and `APP_CHECKOUT` set to that project's ID and absolute checkout
path, run TestFlight preflight. Use `--channel app-store` for App Store preflight.

```sh
pellar release --project "$PROJECT_ID" --checkout "$APP_CHECKOUT" \
  --channel testflight --stage preflight --json --non-interactive
```

For preflight requests, stop after reporting the checks and next actions. For
release requests, follow the skill's approval and recovery rules.

Use `pellar guide --json` for workflow topics, `pellar commands --path release --json`
for release flags, and `pellar api summary --json` for App Store Connect API coverage.

## Find a product opportunity

Ask “Which small tools earn money although their users are unhappy?”, “Which
apps are proven in one country and missing in another?” or simply “I have no idea
yet. What is worth a closer look?” Tell the agent which users you can reach or
languages you can support. It should explain the market choice and show what
speaks for and against each lead. You decide which ones to take apart.

Public charts, searches and competitor research need no login. Start with
`pellar guide --topic market --json` and the [discovery workflow](Skills/pellar/references/discovery.md).
Search demand stays unknown unless you have saved popularity data or agree to
read-only research with your Apple Ads account. Cross-market comparisons support
up to five storefronts per run.

## Try App Store optimization with your agent

Ask “Where did first downloads change last month? Compare with the previous
period and suggest one change we can measure.” For a public starting point,
ask “Which apps appear for these three searches in the US store?”

These workflows require a build with the 0.68.0 ASO commands. Have the agent
check `pellar guide --topic aso --json` and use the [first-use guide](Skills/pellar/references/aso-data.md#first-use).

- Public search samples need no credentials. Positions describe the sampled response.
- Download reviews reuse App Store Connect Analytics reports and flag missing days.
- Compare an exact version's name, subtitle and keywords with saved popularity.
  The agent lists uncovered, unqueried and duplicated terms, plus public facts
  about the top results for each sampled search. No difficulty score.
- Add optional Apple Ads access at first use or later. Ask “Set up read-only
  keyword popularity for me.” The agent runs `pellar init --goal apple-ads`.
  An admin designates an API user. That user registers the public key,
  copies Apple's full labeled block on this Mac and confirms one clipboard
  read. Pellar saves the profile and the agent verifies access. No manual
  credential file, campaign creation or change to release access is needed.

Repeat the review after a listing change. Keep keyword signals separate from
download attribution.

## Custom product pages

Ask “For US English searches about quick capture, reuse our screenshots,
lead with the widget and show me the page before review.” Pellar can prepare
a localized page, follow review and check the sharing link. Choose search
keywords, a paused Apple Ads variation or both. See the [page workflow](Skills/pellar/references/custom-pages.md).

## Apple Ads paid search

Ask “Which purchased keywords spent the most last week, and what did people
actually search for?” Use `pellar guide --topic ads` for
[paid search](Skills/pellar/references/ads.md). Use read-only access for
reports. To manage a single-storefront search results campaign, select a
separate authorized profile. Review each proposed effect. New campaigns
start paused. Every activation and spending increase needs fresh approval.

[Command contract](docs/contract.md) · [Security](SECURITY.md) · [Apache-2.0](LICENSE) · [Notices](NOTICE)
