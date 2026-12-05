# 0012. Release publishing skips private node packages and recovers missed versions by dispatch

- Status: Accepted
- Date: 2026-11-28

## Context

Release PR #138 released `apps/category-game`, a `node` release-please package that is deployed rather than published, so it has no `npm_publish` target. `publish-npm.mjs` requires exactly one such target per released node package, so it failed before uploading anything, and none of the 15 publishable packages of that release reached GitHub Packages. Dispatching the release pipeline afterwards could not repair this: release-please reports no released paths once the release PR is tagged, so a dispatch only dry-runs every package.

## Decision

- A released node package with `"private": true` in its `package.json` is skipped with a log line. Every other node package still needs exactly one `npm_publish` target, so a publishable package whose target is missing by mistake fails the run.
- `pipeline-release.yaml` takes a `publish-missing` dispatch input. In that mode `publish-npm.mjs` takes every registered, non-private node package and fails unless its `package.json` version equals its `.release-please-manifest.json` version and the release tag `<component>-v<version>` exists. It lists the package's versions in GitHub Packages and publishes only the versions that are missing. Packages already published are skipped with a log line.

## Alternatives rejected

- Skipping any node package without an `npm_publish` target: a public package that lost its target by mistake would go unpublished silently.
- A dispatch input that overrides release-please's `paths_released`: a typo could upload an unintended package, and nothing checks the registry first.
- Re-tagging, re-running release-please, or publishing by hand: moving tags rewrites release history; re-running the old job runs the old script; a manual publish bypasses the workflow's privacy checks.

## Consequences

- `"private": true` now means "never published to npm" for release purposes; a package that should publish must not set it (`bun publish` refuses private packages anyway).
- The recovery mode is idempotent, so a partially failed publish can be completed by dispatching again.

## Links

- Issue #187; release PR #138; run 46223545979
- hoddmimir's `.github/actions/publish-release/publish-npm.mjs`
