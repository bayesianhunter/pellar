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

[Command contract](docs/contract.md) · [Security](SECURITY.md) · [Apache-2.0](LICENSE) · [Notices](NOTICE)
