# Security

Report vulnerabilities using the private form under **Report a vulnerability**
on the [Pellar Security Advisories page](https://github.com/bayesianhunter/pellar/security/advisories).
Share evidence and account details only through a private channel.

A useful report states the affected revision and command, the authorization
boundary you expected, a minimal synthetic reproduction, the impact and redacted
evidence. Never send `.p8` files, JWTs, passwords, signed upload URLs, Keychain
values, real grants or journals. Account compromise and key revocation are
handled by the account owner through Apple's account controls. This tool can't
revoke consent Apple has already acted on.

Exact grants, private-file checks, redaction and unknown-write reconciliation
are safety mechanisms. They don't claim complete isolation, and Pellar has not
had an independent security audit. When explicitly invoked with a valid scope,
the CLI can read configured secrets and perform powerful App Store Connect
operations. Version and catalog checks don't exercise those operations. Open
questions in the execution engine contract are listed in
[docs/engine.md](docs/engine.md#open-conflicts-and-ambiguities-in-the-contract-itself).

Grants are unsigned local JSON files. Pellar validates their binding to the
sealed plan, action and run. The agent records your approval in an agent-led
workflow. Supported terminal confirmation prompts take input directly from
the user. A process running as your user can also read your API key. The App Review demo-login items
Pellar saves trust `/usr/bin/security`, so such a process can read them
without a prompt, as it can a Sentry token item you allow `/usr/bin/security`
to read. See [Privacy](docs/privacy.md#keys-and-keychain).

See [Privacy](docs/privacy.md) for data in logs, command output and agent sessions.
