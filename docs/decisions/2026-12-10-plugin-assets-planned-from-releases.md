# Plan plugin module publishing from the releases that lack it

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [0222](0222-pinned-sync-resolver-modules.md) (when the publishing job runs, and its timeout as sized then)

## Context

Release PR #123 merged as eacfb76. Run 48673350776 created `plugin-go-v1.0.0`, `plugin-rust-v4.0.0`, `plugin-terraform-v4.0.0` and `plugin-typescript-v4.0.0`, but `plugins-publish` hit its 20-minute timeout in "Build the plugin modules twice from fresh stores": the first build took 10m43s and the second was 9m20s in when the job was cancelled. The four releases were left without `plugin-<name>.wasm` and its `.sha256`, and nothing failed the pipeline for it beyond that one job.

The job ran only when release-please had created plugin releases in the same run, so no later run could publish the modules; only re-running that job could, at the same timeout.

Each build took twice as long as the work it was asked for. Since PR #175, Sindri builds every `plugin ... wasm="//label"` module before a build unless every requested target is one of those labels. `//libs/zig/plugin-terraform:wasm` has no `plugin` node, so each build first built `//libs/zig/curl:zig-cache` (about 3m10s) and the three label plugins, and then the requested build ran `zig-cache` and all four `:wasm` genrules again ("5 actions: 5 executed"): `--ci` skips local action-cache lookups (`skip_local_action_cache`, `apps/sindri/src/engine/pipeline.zig`), so the second phase cannot reuse what the first wrote. That is left to a follow-up issue; this record does not change Sindri.

## Decision

- A `plugins-plan` job runs on every release pipeline run. `plugins.mjs plan` takes each `libs/zig/plugin-<name>` package at its manifest version, resolves its tag's commit and lists the releases that lack `plugin-<name>.wasm` or its `.sha256`, grouped by tag commit.
- `plugins-publish` runs once per group (a matrix) when the plan is not empty and `verify` did not fail or get cancelled. It checks out the tag's commit, not the run's commit, builds the group's `:wasm` targets twice from fresh stores and runs that commit's own `plugins.mjs publish`, which checks that the tag points at the checkout, leaves a release with the same module alone and refuses one with a different module. Its timeout is 45 minutes: about 21 minutes of builds at today's duration, with room for the build to grow.
- A `plugins-check` job runs after it on every run and fails while any plugin release at its manifest version lacks its module, so a missing asset fails the pipeline instead of passing silently.
- A release that lacks its module is therefore published by the next run of the release pipeline: the next push to `main`, or a dispatch of `pipeline-release.yaml` on `main`.

## Alternatives rejected

- **A `workflow_dispatch` input naming the releases to publish:** it needs someone to notice and dispatch, while planning from the releases, as `sindri-plan` and `rules-plan` do, repairs itself on the next push and keeps one path for new and old releases.
- **Building at the run's commit:** a later `main` may build a different module than the released source; the tag's commit is what the release names.
- **Publishing from a laptop:** the published module must be the one CI built twice and found byte-identical.
- **Only raising the timeout:** a later cancellation would again leave releases that no run revisits.
- **Changing Sindri's label-plugin pre-build here:** it is a Sindri design question (the follow-up issue), and the timeout fits the current duration.

## Consequences

- Every release pipeline run makes a few GitHub API calls in `plugins-plan` and `plugins-check`; a run with nothing to publish builds nothing.
- Only a plugin's current manifest version is planned; an older release without its module stays that way.
- A release whose `verify` failed is not published in that run, but a later run whose `verify` is skipped (no new releases) publishes it; the release exists either way, and the fix is a new release.
- Publishing runs the release commit's own `.github/actions/plugins/plugins.mjs publish`, so that command keeps its options.

## Links

- Run 48673350776, release PR #123, PR #175.
- `.github/actions/plugins/plugins.mjs`, `.github/workflows/pipeline-release.yaml`, [0222](0222-pinned-sync-resolver-modules.md).
