# Branch runs use their own remote cache instance with a read fallback

- Status: Accepted
- Date: 2026-12-08
- Supersedes: [0084](0084-draupnir-cache-in-ci.md) (the `ci-pr` token writing the instance `yggdrasil` that main's runs read)

## Context

Under 0084 branch runs used the instance `yggdrasil` with the `ci-pr` token, the same instance main, the release PR and releases read. Draupnir now has a second instance, `yggdrasil-branch`. The `ci-pr` token writes only that instance, and its read misses fall back to `yggdrasil` (hoddmimir's Draupnir decision record on branch instances with a read fallback).

## Decision

- `reusable-ci.yaml` takes a `remote-instance-name` input, default `yggdrasil`, and passes it to `setup-sindri`.
- `on-pull-request.yaml`'s `checks` job passes `yggdrasil` for `main` and the release-please branch, which keep the `ci-main` token, and `yggdrasil-branch` for every other branch, with the `ci-pr` token.
- `on-push-main.yaml`, the release pipeline, and the macOS and Linux arm64 jobs stay on `yggdrasil`. The benchmark does not use the remote cache.

## Alternatives rejected

- Keeping branch writes on `yggdrasil` (0084): a branch's entries reach main's runs and releases, which then trust results a branch wrote.
- Branch runs reading only (0084's rejected option): a branch would redo its own work on every push and rebase.

## Consequences

- A branch reuses its own results across pushes and rebases, and main's through the fallback, without its entries reaching main or releases.
- After a merge, main's `checks` job runs the merged actions again into `yggdrasil` instead of hitting the branch's uploads.
- Until Draupnir serves `yggdrasil-branch` to the `ci-pr` token, branch runs get no cache hits.

## Links

- `.github/workflows/reusable-ci.yaml`, `.github/workflows/on-pull-request.yaml`, [`CONTRIBUTING.md`, "Remote cache"](../../CONTRIBUTING.md#remote-cache).
