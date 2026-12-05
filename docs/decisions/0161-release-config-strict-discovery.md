# 0161. Release config discovery is strict: every project root is registered and nothing is dropped silently

- Status: Accepted
- Date: 2026-12-04

## Context

`scripts/release-config-generator.ts` generates `release-please-config.json` from the tree. These rules were recorded only in its comments, which [0160](0160-no-code-comments.md) removes. `CONTRIBUTING.md`, "Private packages and releases", describes the command and `bootstrap-sha`.

## Decision

- Under `apps/**`, every directory that holds a marker (`package.json` or `release-please.json`) is a project root, including one nested below another project's marker. Scanning continues below a marker. Every direct child of `apps/` must hold at least one marker somewhere in its tree.
- Under `libs/<lang>/<name>` and `infra/<provider>/<name>`, every `<name>` directory is a project by convention, exactly two levels down. One without a marker fails the run. A marker nested deeper is not registered.
- Hidden directories, `node_modules` and `dist` are never project roots.
- A path registered in the existing config must still be a discovered project, or the run fails. Removing a registration is a deliberate edit.
- Existing per-package options, components and release types win over derived ones. Other top-level options are kept.
- A Node component is the package name without its scope, so `regent-cli` stays distinct from `regent`.
- Every crate at a project root sets `publish = false` itself. A `rust` package also needs a literal `name` and `version` in its manifest: release-please's Rust strategy and its `cargo-workspace` plugin read and rewrite them, and a workspace-inherited `version` breaks them.
- The config is rendered with keys in insertion order, a two-space indent and a trailing newline. No config key is integer-like, so JavaScript's ordering of such keys does not apply.
- The drift check prints its own unified diff, a longest-common-subsequence line diff. Its cost is quadratic, which is acceptable because the inputs are small config files.

## Alternatives rejected

- Rationale not recorded for any alternative; the comments stated only the rules.

## Consequences

- An unmarked library or app directory stops the generator instead of going unreleased.
- A project that is removed needs its registration removed by hand, after its release history is checked.

## Links

- `scripts/release-config-generator.ts`, `scripts/release-config.test.ts`
- `CONTRIBUTING.md`, "Private packages and releases"
