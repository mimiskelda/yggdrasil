# 0157. Sindri benchmark: a pull request reuses its last passed result when the benchmark's inputs are unchanged

- Status: Accepted
- Date: 2026-12-03

## Context

The `sindri-bench` job of the dispatched pull request checks used 19% of all CI runner-minutes in the 52 hours measured in #718: 70 runs of 5.2 minutes on 4 vCPUs. 31% of them benchmarked a branch that had already been benchmarked, usually a re-dispatch after a review fix to tests or docs. The plan step also counted a README-only change under `apps/sindri` as a Sindri change, so docs-only pull request #771 was benchmarked. The owner chose to skip a repeat benchmark (option 1 of #720). The Sindri project set the conditions in the same issue.

## Decision

- **Reuse only a pass, with the same key, on the same pull request.** Before it benchmarks a pull request, the workflow reads the pull request's `<!-- sindri-bench -->` comment. If the last run recorded there passed the gate without a regression (a sign-off does not count) and its key equals the head's, the benchmark job is skipped. The comment then says which run was reused. `Sindri performance gate` passes, and the sign-off label is left alone.
- **The key** is a sha256 over:
  - the launcher's source hash;
  - the blob ids of the files `.github/actions/sindri-bench-reuse/inputs.pathspec` selects: the launcher, `apps/sindri` (with the harness, `apps/sindri/bench`), `libs/zig` and `libs/roc/build-rules`, without Markdown, tests, `release-please.json`, Sindri's test data and its local REAPI set-up;
  - `mise.toml`, `WORKSPACE.kdl` and `reusable-sindri-bench.yaml`;
  - every `BENCH_*`, `WALL_*` and `RSS_*` value, including the runner label.
  A rebase onto a `main` that changed any of these changes the key, so the branch is benchmarked again.
- **The comment holds the state.** A full run appends its key, its result and its run to the comment as a hidden line. No other storage is used.
- **The plan step uses the same file list.** `on-pull-request.yaml` benchmarks a branch only when it changes a file `inputs.pathspec` selects. A docs-only or test-only change is not benchmarked.
- The main backstop (`on-schedule-main.yaml`) has no pull request, so it always benchmarks.

## Alternatives rejected

- Fewer rounds once the paired comparison is below the noise floor (option 2), and a separate benchmark dispatch before the merge (option 3): not chosen by the owner (#720).
- Keying on whole directory trees: an edit to a rule's test or a README would change the key, and those re-dispatches are the ones this decision is meant to skip.
- Computing the key under `apps/sindri/bench`: the Sindri project offered it, but the reuse is workflow logic. It lives with the workflow's other action scripts.

## Consequences

- A reused run costs one 2-vCPU job of under a minute instead of about 5 minutes on 4 vCPUs.
- Every gate run now starts a reuse job, which costs about half a minute on 2 vCPUs even when nothing can be reused.
- A runner that got noisier since the reused run cannot fail the reused result. That run already passed the same inputs, so this is accepted.
- A key input that this file list misses would make a stale result look current. `inputs.pathspec` is the one list for the plan step and the key.

## Links

- #720 (the owner's decision and the Sindri conditions), #718 (the measurement), PR #771.
- [0023](0023-sindri-benchmark-gate.md), [0086](0086-local-checks-gate-merges.md), [0138](0138-sindri-bench-paired-runs.md).
- `.github/workflows/reusable-sindri-bench.yaml`, `.github/actions/sindri-bench-reuse/`.
