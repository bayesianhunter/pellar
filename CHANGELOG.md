# Changelog

Pellar has one version number, reported as `version` and as `contractVersion`
in every JSON envelope. See [docs/contract.md](docs/contract.md) §22 for the
versioning rules.

## 0.66.1 (2026-12-12)

- Assign new archive build numbers from the App Store Connect version train.
  The app and its extensions can keep their checked-in build settings.

## 0.66.0 (2026-12-05)

First public release of Pellar.

- Archive and export Xcode projects, distribute builds to TestFlight, and
  manage App Store releases.
- Use App Store Connect from the terminal with JSON output and a bundled agent
  skill.
- Preview release changes before approval and resume interrupted workflows from
  verified checkpoints.
