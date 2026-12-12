# Contributing

Contributions are licensed under Apache-2.0 (see LICENSE and NOTICE), as stated
in its Section 5, unless explicitly agreed otherwise. Submit only material you
have the right to contribute. No separate contributor agreement is required.

A pull request should say what problem it solves, what behavior changes and how
you verified it. Run `swift run pellar-dev check` and
`swift test --disable-automatic-resolution` from the repository root.

During development the first changelog entry can be marked `(unreleased)`.
Before Developer ID signing, commit the release date in that heading using
`## X.Y.Z (YYYY-MM-DD)`. Packaging checks the version against the built CLI
and requires a valid date. Local ad hoc builds can still use an undated entry.

Ground rules:

- Use synthetic identities, injected transports and temporary repositories.
  Never attach real keys, grants, journals, review contacts, signed URLs or
  account configuration.
- Tests and CI use synthetic accounts and injected App Store Connect transports.
  CI fetches Apple's public schema for schema-dependent tests while it matches
  the lock. If downloading, extracting or verifying the pinned schema fails,
  CI warns and runs the offline subset.
  You can use the pinned JSON to run the full suite locally as described in the
  [catalog guide](docs/api-coverage.md#maintaining-coverage-evidence).
- Changes to a schema, namespace or authorization rule need a stated decision in
  the pull request, not just an updated fixture.
- Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md),
  not in a public issue.
