# 0073. Sindri benchmark gate: no wall-time comparison for identical inputs, the 10th percentile, more runs of the millisecond scenarios

- Status: Accepted
- Date: 2026-11-30

## Context

The wall-time rule of the benchmark gate ([0023](0023-sindri-benchmark-gate.md)) compared medians over 4 rounds of 5 runs. It was calibrated at ±9.1% noise, but the runner became noisier. In one day the gate failed on `launcher-startup` for two pull requests that changed no Sindri source (#349, +20.9%, passed on a re-run; #370, +36.2%, signed off as noise). The same base commit measured `cold-query` at 14.3 ms in one run and 23.0 ms in another (#370, #372). The owner chose three changes and ruled out anything further unless false alarms continue (#376).

## Decision

This supersedes 0023's wall-time comparison ("compared on the median"). The counter and peak-RSS rules, the thresholds, the 5 ms floor and the sign-off are unchanged.

- **Identical inputs are not compared on wall time.** The harness records, for each side, the sha256 of the Sindri binary and digests of everything else its tree supplies: the launcher script, the launcher's source hash, `libs/roc/build-rules` (tracked and untracked files), `mise.toml` and `WORKSPACE.kdl`. When every round of both sides agrees on all of them, a wall-time difference can only be noise, so the wall-time rows are shown as not gated. An input that a round does not record counts as different, so anything in doubt is measured. Counters and peak RSS are still gated: they are deterministic or nearly so (peak RSS ±1.2%), so they cannot false-alarm on noise, and a difference with identical inputs would be a real finding.
- **Wall time compares the 10th percentile.** A busy runner only makes runs slower, so the fastest runs are the most stable estimate. In the 10 earlier gate runs whose two sides had the same binary, the largest base-against-head wall-time difference over all scenarios was 30.3% on the median, 12.5% on the 10th percentile and 11.4% on the minimum (root mean square 3–11% on the median, 3–6% on the 10th percentile and minimum). The 10th percentile was chosen over the minimum because it does not rest on one lucky run. The comment still shows the median and median absolute deviation.
- **The millisecond scenarios run 30 times per round** (`BENCH_QUICK_RUNS`, scenarios marked `quick`) instead of 5. `launcher-startup` and `cold-query` take tens of milliseconds, so 240 more runs per side cost seconds, and their 10th percentile then rests on 120 samples per side. In three base-against-base runs on the runner with these changes, the 10th percentile stayed within 6.7% for both, and within 12.2% for the other scenarios; the median differed by up to 19.4%.

## Alternatives rejected

- A confirmation re-run before failing, a higher 5 ms floor, a different `WALL_THRESHOLD`, gating on CPU time or instruction counts: out of scope by the owner's decision, to be reconsidered only if false alarms continue (#376).
- Skipping the whole benchmark when the inputs are identical: the runs are cheap, they keep counters and peak RSS checked, and they record the runner's noise on every such pull request.
- Deciding identity from the changed paths (as the job's trigger does): a change to a README or `BUILD.kdl` under `apps/sindri` would still be compared; the digests of what each side actually runs decide it exactly.

## Consequences

- A pull request that changes only files the harness does not run (docs, tests, the harness itself) cannot fail the gate on wall time.
- A regression that slows only some runs, leaving the fastest tenth as fast, is not caught on wall time.
- New inputs that the harness starts to read from a side's tree must be added to its recorded inputs, or identity is decided without them.

## Links

- #376 (this change), #349, #370, #372 (the false alarms); 0023 and #151 (the gate and its first calibration).
- `apps/sindri/README.md`, "Benchmark gate"; `apps/sindri/bench/compare.ts`; `apps/sindri/bench/main.ts`; `.github/workflows/on-pull-request.yaml`.
