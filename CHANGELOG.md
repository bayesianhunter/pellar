# Changelog

Pellar has one version number, reported as `version` and as `contractVersion`
in every JSON envelope. See [docs/contract.md](docs/contract.md) §22 for the
versioning rules.

## 0.67.0 (2026-12-13)

- Compare acquisition reports offline by date, territory and source. Reuse
  verified downloads and resume a private assessment when more data arrives.
  Identify consecutive gaps from historical snapshots or verified daily
  listings. Compare matching weekdays with known counts on both sides and
  show how many days support each change.
- Sample public store search results and compare watched listings over time.
  Optionally query Apple Ads for relative term popularity with a separate
  read-only identity. Review the evidence together offline with `aso assess`.
- Add Apple Ads at first use or later with `init --goal apple-ads`.
  Manage both providers through `profiles`, import the owner's copied block
  with one explicit clipboard read and verify access with `doctor`. Reuse
  existing keys and retain legacy credential files during cleanup. Check
  permissions before asking for a key action and skip automatic import
  when the legacy private key is absent, including under a linked config directory.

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
