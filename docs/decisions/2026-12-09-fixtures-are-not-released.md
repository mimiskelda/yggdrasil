# Test fixtures are not released

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [0161](0161-release-config-strict-discovery.md) (for `*-fixture` directories only: its rules that every `libs/<lang>/<name>` and `infra/<provider>/<name>` directory is a project that must hold a marker, that every directory under `apps/**` holding a marker is a project root, and that every direct child of `apps/` must hold a marker)

## Context

Under [0161](0161-release-config-strict-discovery.md) every `libs/<lang>/<name>` directory is a project and must hold a release marker, so each test fixture (`libs/rust/*-fixture`, `libs/go/*-fixture`) carried a `release-please.json` with the `simple` release type, and release-please cut versions, changelogs and tags for them. The owner does not expect fixtures to be released: they exist to test build rules and Sindri plugins, not to be used, and their releases only added noise to release PRs.

## Decision

- A directory whose name ends in `-fixture` is a test fixture. It is never a release-please component and needs no marker, under `libs/**`, `infra/**` and `apps/**` alike.
- The generator (`scripts/release-config-generator.ts`) fails when a fixture holds a `release-please.json`, so a fixture cannot be registered by mistake. A `package.json` in a fixture is not a release marker there (a Bun fixture needs one). Below an `apps/**` fixture nothing is scanned.
- A fixture crate still needs `publish = false` in its own `[package]`; its `version` stays `0.0.0`.
- The fixtures' `release-please.json` and `CHANGELOG.md` files and their `release-please-config.json` entries are removed. The four Rust fixtures' entries are removed from `.release-please-manifest.json` by hand: release-please only sets the versions of the paths it releases and never drops an entry, so a removed component's version would stay there for good. Their existing tags and GitHub releases are kept.

## Alternatives rejected

- An explicit opt-out key in `release-please.json` (for example `"release": false`): a fixture author would have to know to add it, and a fixture without it would still be released. The name is already the convention every fixture follows.
- Keeping fixtures registered but never bumping them: release-please bumps any component a `feat` or `fix` commit touches.

## Consequences

- The release PR no longer carries fixture versions or changelogs.
- Renaming a fixture to drop the `-fixture` suffix makes it a project again, which then needs a marker.
- No fixture tested releasing itself; `cross-fixture`'s `:release-asset` stages an asset with `release_asset` and does not depend on a release-please release.

## Links

- `scripts/release-config-generator.ts`, `scripts/release-config.test.ts`
- `CONTRIBUTING.md`, "Releases", "Rust crates" and "Go"
