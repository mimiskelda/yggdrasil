# 0224. `npm_publish` takes the package names to privacy-check from the workspace's npm policy

- Status: Accepted
- Date: 2026-12-06

## Context

Besides the repository, `npm_publish` checks that every package in the policy's scope is private, before and after an upload or once per release ([0220](0220-npm-privacy-guard-once-per-release.md)). It found those packages by reading `$SINDRI_WORKSPACE_ROOT/release-please-config.json` when the file existed and passing it to `scripts/npm-publish.ts` as `--release-config`, which listed every `node` package of the config in the scope. That is a hidden dependency on a release-please convention, and the file is not a declared input of the target. The workspace's npm policy module (`//:npm-package-policy`) is already declared, and the consumer supplies workspace policy ([0148](0148-sindri-rules-from-a-pinned-archive.md)). From hoddmimir issue 1042.

## Decision

- The policy module exports `packageNames`: a string array, or a function (sync or async) returning one. `npm-publish.ts` checks those names together with `--name` and any `--check-name`; each must be in the policy's scope.
- `npm_publish.roc` no longer reads `release-please-config.json`, and the script no longer accepts `--release-config`.
- `packageNames` is required by `npm_publish` only. A policy without it fails the publish before any lookup or upload, with a message naming the export and the removed `release-please-config.json` read, so an old policy meeting the new rules says what to change. `npm_package`'s validation still needs only `scope` and `registry`.
- A name outside the scope fails the publish instead of being skipped: the policy chose it, so a mismatch is the policy's error.
- This is a breaking change to the rules; the rules README states the migration.

## Alternatives rejected

- Keep reading `release-please-config.json`, but declare it as an input: the rule would still encode a release-please convention the consumer may not follow.
- A rule attribute or separate file listing the names: a second piece of policy beside the module the target already names, and a list that cannot be derived from the workspace without a generator.
- Make `packageNames` optional and check only `--name` without it: an old policy would silently narrow the privacy check to one package.
- Filter out-of-scope names as the release config reader did: a policy that lists a wrong name would go unnoticed.

## Consequences

- A consuming workspace exports `packageNames` before it moves its rules pin past this release; deriving them from its own `release-please-config.json` stays possible inside the policy. hoddmimir tracks this as a follow-up to hoddmimir issue 1049.
- The policy module may now run code when a publish imports it. It already could; it runs from a temporary directory, so it resolves paths from its own location.

## Links

- hoddmimir issue 1042
- `libs/roc/build-rules/npm_publish.roc`, `libs/roc/build-rules/scripts/npm-publish.ts`, `libs/roc/build-rules/scripts/npm-package-checks.ts`
