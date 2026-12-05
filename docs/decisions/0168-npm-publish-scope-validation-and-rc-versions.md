# 0168. npm publish scope validation, ordering, and RC version rules

- Status: Accepted
- Date: 2026-12-04

## Context

`.github/actions/publish-release/publish-npm.mjs` publishes released and candidate packages to GitHub Packages, and `rc-versions.ts` computes candidate versions. [0012](0012-npm-publish-skips-and-recovery.md) records the `"private": true` skip and the `--publish-missing` recovery. The rules below were held in comments until [0160](0160-no-code-comments.md) removed them.

## Decision

- **Fail closed on scopes.** Every released path is validated against `release-please-config.json` before filtering to node packages: a path is accepted only when it is structurally a safe app or library path and release-please registers it as a node package with a publisher. An untrusted path, a missing registration or an unsupported release type fails the run. Non-node packages (Zig, Roc) are released by release-please without npm publishing.
- **One target per scope, in its own package.** Publish targets are resolved with one `sindri query --kind npm_publish //<scope>:all ...`. Every scope must own exactly one `npm_publish` target in its own package, and no selected label may fall outside the requested scopes, so a nested project or a wrong archive is never published.
- **Dependency order.** Scopes are ordered by `sindri query --output=graph`: a scope whose publish target transitively depends on a target in another published scope comes after it. Ties keep input order; a cycle fails the run.
- **Tests before the first upload.** One `sindri run --kind bun_test` over every library and infra scope runs before any publish; nothing is uploaded until every scope resolved, ordering succeeded and those tests passed.
- **Dry runs on dispatch.** On a manual dispatch, scopes outside the actual release set are exercised as dry-run publishes, so the privacy checks still run for every archive.
- **RC versions follow release-please.** `rc-versions.ts` uses `main`'s release-please baseline and conventional-commit policy. A package never released (no manifest entry, or a stored `0.0.0`, which release-please treats as "no latest release") takes a `Release-As` commit or the configured initial version (default `1.0.0`) directly, not a bump from an invented baseline; no baseline tag is required and the branch's whole history counts.
- **Registry lookup.** Published versions are read from the GitHub Packages org API under the scoped name (slash encoded) first, then the unscoped name some org listings record. GitHub Packages answers 404 for a package never published; 404 under every name form means no versions, and any other failure aborts the run.

## Alternatives rejected

- Rationale not recorded beyond "rather than risk a wrong upload" for failing closed.

## Consequences

- A package added to the workspace but not registered with release-please cannot be published by mistake.

## Links

- `.github/actions/publish-release/publish-npm.mjs`, `.github/actions/publish-release/rc-versions.ts`
- [0012](0012-npm-publish-skips-and-recovery.md), `CONTRIBUTING.md` (release candidates), issue #868
