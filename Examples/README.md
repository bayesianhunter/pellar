# Synthetic examples only

No example binds a real app or grants an Apple operation. The sample project
is release-disabled. local-config.json demonstrates schema only; replace its
absolute registry path outside Git and apply mode 0600 before use.

For an offline request shape, copy offline-webhook-request.json to a new private
file, apply mode 0600 and use `api validate`. `api plan create` with explicit
synthetic issuer/key identifiers and a nonexistent key path can seal a local
plan without reading a key. `api run start` creates only a local journal.
Do not call real `api run apply` for this example.

The minimal simulated execution/recovery fixture is
Tests/PellarExecutionTests/OfficialAPIMutationExecutionTests.swift:
`authorizationRecovery` first refuses an expired synthetic grant with zero
transport/runtime-value calls, renews synthetic consent on the same journal,
and dispatches once through MutationWire. A second dispatch is refused.
`unknownOutcomes` verifies a lost response/HTTP failure stays unknown and is
never redispatched. `preflight` checks wrong identity and expiry. The mock 2xx
response is deliberately not business-schema-valid; HTTP completion is not
reported as business success. All secrets and authorizations are test-only.

Run the fixture with `swift test --filter OfficialAPIMutationExecutionTests`.
These are existing injected engine seams, not a public --dry-run/apply bypass.

Pellar has one entry and one configuration namespace. The synthetic config uses one
`defaultProfile` (explicit operation routes in global or project `capabilityProfiles`;
`pellar init` records the selected routes), `~/.config/pellar/config.json` (mode 0600),
and caller-supplied `PELLAR_CONFIG` / `PELLAR_REGISTRY_DIR` when needed. The sample
key path names no supplied private key. Replace every issuer/key/path value.
