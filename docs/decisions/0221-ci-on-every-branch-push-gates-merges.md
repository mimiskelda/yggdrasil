# 0221. CI runs on every branch push and its required check gates merges

- Status: Accepted
- Date: 2026-12-05

## Context

[0086](0086-local-checks-gate-merges.md) moved the checks to local runs (`bun scripts/validate.ts`) and ran pull request CI only on request, a release `verify` on release commits and a daily backstop on main, to save Blacksmith cost in hoddmimir. This repository is public and runs on GitHub's free hosted runners ([0218](0218-ci-on-github-hosted-runners.md)), so that saving no longer applies here, while the cost of 0086 remains: self-reported checks, no Linux coverage before a merge, and a benchmark and macOS job that run only when someone remembers to ask. The owner decided on 2026-12-05 that CI runs by itself and gates merges.

## Decision

Decided by the owner, 2026-12-05:

- **Trigger.** `on-pull-request.yaml` runs on `push` to every branch except `main`, and keeps `workflow_dispatch`. No workflow triggers on `pull_request` or `pull_request_target`: a fork's code must never run with this repository's secrets. A push checks what the branch affects against its merge base with `origin/main`. Superseded runs on a branch are cancelled; runs on `main` never are.
- **Merge gate.** Green CI is the gate: the job `Required checks` is a required status check on protected `main`. A worker rebases on `origin/main`, pushes, opens the pull request, waits for the check and squash-merges. `scripts/validate.ts` and its lock stay as an optional local pre-flight; its table is no longer part of the merge rule.
- **Path-filtered jobs run by themselves.** The Sindri benchmark and its performance gate run when the branch changes `.github/actions/sindri-bench-reuse/inputs.pathspec`; the macOS toolchain job (now `reusable-macos-toolchains.yaml`, called from `on-pull-request.yaml`) when it changes what its tests run (below).
- **Main.** Every push to `main` runs every check (`on-push-main.yaml`, `checks`) beside the release pipeline, with `save-cache: true`. The daily backstop `on-schedule-main.yaml` is deleted.

Worked out for this change:

- **One summarising required check.** A skipped required check counts as passed, and the path-filtered jobs skip on most pull requests, so neither they nor the checks job is required. `Required checks` needs every other job, runs with `always()` (so a cancelled run reports failure, not a skip) and passes only when the plan and the checks passed and the benchmark (through its gate) and the macOS job passed or were not needed.
- **The macOS job's paths.** Hoddmimir's path list from before 0086 (the executor, toolchains, externals, archive, scheduler and pipeline engine files, the remote executor, the workspace loader, the action cache, the phase 4 and 5 end-to-end tests, `apps/sindri/build.zig`, `WORKSPACE.kdl` and the workflow), plus the files that have since gained tests its filters select (`-Dtest-filter=toolchain`, `-Dtest-filter=Sandbox`: `cas/store_dir.zig`, `engine/affected.zig`, `engine/ir.zig`), `engine/process_group.zig` (the sandbox's process groups) and `build.zig.zon`. The list is in the plan job of `on-pull-request.yaml`.
- **The release PR.** release-please pushes `release-please--branches--main` with `GITHUB_TOKEN`, and `sindri-record` pushes its `prebuilt.json` commit there with the same token; such pushes start no workflow, so the release PR would never get the required check. The release pipeline's `release-pr-checks` job, after `sindri-record`, dispatches `on-pull-request.yaml` on that branch with `affected=false` (every check, no benchmark, no macOS job) unless a run that was not cancelled already exists for its head. That branch keeps the `ci-main` Draupnir token. `affected=false` drops the path-filtered jobs only there, so a dispatch on any other branch cannot replace a benchmarked run with one that skips the gate.
- **The sync resolver cache** is saved by the push-to-main checks, the only runs on `main` now.
- **No benchmark on main.** Every branch that changes what the benchmark covers is gated against its merge base before it merges, and the required check holds the merge until the gate passes or the owner signs off. The backstop's comparison of main with its last run added two things: it reported again a regression the owner had already accepted, and it caught sub-threshold regressions that add up across merges or regressions from merging two branches benchmarked against older bases. The first is noise; the second is accepted, and the owner can dispatch `on-pull-request.yaml` on a branch to compare it with main at any time.
- **The sign-off.** `perf-regression-accepted` stays the owner's sign-off, applied only by him. A run started before its pull request was opened looks the branch's open pull request up again when the benchmark job starts (to remove an earlier sign-off and post the comment) and in the gate. After adding the label the owner re-runs the failed jobs of that run (`gh run rerun <run-id> --failed`), which re-runs the gate and `Required checks`. A new benchmark run removes an earlier label.
- **`verify` stays.** Publishing for a release (the prebuilt Sindri copy and the rules archive) waits for every check on the release commit itself. The push-to-main checks run in a sibling job of `on-push-main.yaml` that the release pipeline cannot wait on, and the release PR's required check may have run against an older `main` (protection does not require branches to be up to date), so dropping `verify` would let a release publish before anything checked the commit it ships. On a release commit the checks run twice, the second mostly from the Draupnir cache the release PR's run filled.
- **Draupnir tokens.** The token wiring is unchanged: `DRAUPNIR_TOKEN_CI_MAIN` for `main` and the release-please branch, `DRAUPNIR_TOKEN_CI_PR` for other branches ([0084](0084-draupnir-cache-in-ci.md)).

## Alternatives rejected

- **`pull_request` or `pull_request_target` triggers** (owner): in a public repository they run a fork's code, the second with the base repository's secrets. Pushes to this repository's own branches cover every pull request the owner-only repository has.
- **Keeping the daily backstop** (owner): every push to `main` now runs every check, so it would only repeat them, and its benchmark comparison is covered above.
- **Deleting `scripts/validate.ts`** (owner): it stays useful as a pre-flight that finds a failure before a push, and its lock still keeps parallel worktrees from timing each other out.
- **Requiring the checks job, the benchmark gate and the macOS job themselves:** a path-filtered job that skips reports a passing check, and a required check that never reports blocks the merge; one summarising job avoids both.
- **Dropping `verify`:** see above.

## Consequences

- Every pull request is checked on Linux before it merges, and the benchmark and macOS job run without anyone asking. This supersedes 0086 for this repository, and with it its supersession of the automatic triggers of [0023](0023-sindri-benchmark-gate.md) and of the push-to-main checks of [0084](0084-draupnir-cache-in-ci.md).
- A worker no longer asks before CI runs; it still asks before dispatching the release pipeline with `rebuild-sindri=true`.
- The checks run on every push, so a branch pushed often runs them often; superseded runs are cancelled.
- Native builds are still checked locally on darwin, never in pull request CI.
- The required status check is set on `main` with the owner's approval; no other protection setting changes.

## Links

- [0086](0086-local-checks-gate-merges.md), [0218](0218-ci-on-github-hosted-runners.md), [0084](0084-draupnir-cache-in-ci.md), [0023](0023-sindri-benchmark-gate.md), [0157](0157-sindri-bench-reuse-passed-result.md).
- `.github/workflows/on-pull-request.yaml`, `on-push-main.yaml`, `pipeline-release.yaml`, `reusable-macos-toolchains.yaml`, `reusable-sindri-bench.yaml`; `docs/standing-rules.md`; `CONTRIBUTING.md` (Validation).
