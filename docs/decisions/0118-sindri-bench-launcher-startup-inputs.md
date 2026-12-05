# 0118. Sindri benchmark gate: `launcher-startup` wall time is gated on the launcher's own inputs

- Status: Accepted
- Date: 2026-12-02

## Context

The benchmark gate skips the wall-time comparison when base and head measured identical inputs ([0071](0071-sindri-bench-wall-time-noise.md)), but any difference (the binary, the launcher's source hash, the build rules) gates every scenario's wall time. `launcher-startup` times `./sindri --help`: the launcher script hashes Sindri's sources, finds the cached binary and execs it, and the binary prints its usage. Branches that change Sindri but not the launcher kept failing the gate on that scenario alone (#552): run 46534999868 passed and then failed on the same commit (36.4 → 47.4 ms), and runs 46917662391 (35.5 → 52.5 ms, PR #558) and 46942558058 (39.0 → 53.6 ms, PR #578) failed while the launcher was identical on both sides.

Measurements, from the result files of the 71 gate runs whose artifacts were still kept on 2026-12-02 (`sindri-bench-*`):

- **Identical launcher, 30 runs per round.** 54 runs where every round of both sides had the same `sindri` and `mise.toml`. The 10th-percentile difference was 6.2% (median absolute), 16.1% (90th percentile) and up to +47.7% / +16.9 ms; 3 of the 54 (5.6%) cleared the 20% threshold and the 5 ms floor. Within one run, the 10th percentile of single rounds differed by a median of 42% and up to 209% between the fastest and slowest round: the noise is a runner state that lasts a whole round, not the scatter of single runs.
- **5 runs per round** (before #376, 15 runs): 8.1% median absolute, 23.1% at the 90th percentile, up to +30.2% / +16.4 ms, 3 of 15 over the gate. Six times the runs per round did not shrink the largest difference.
- **The binary's share.** Locally (darwin-arm64), `./sindri --help` takes 184 ms, `./sindri --launcher-hash` (the hashing alone, no exec) 141 ms and the binary's `--help` 5 ms. The binary is a few percent of the scenario.

## Decision

A scenario may name the measured inputs its wall time depends on (`wallInputs` in `bench/scenarios.ts`). Its wall time is gated only when one of those differs between any two rounds of base and head (`wallGatedScenarios` in `bench/compare.ts`); every other scenario keeps 0071's rule (the binary and every recorded input). `launcher-startup` names the launcher script (`sindri`) and `mise.toml` (the pins it reads and the tools it runs). An input a round does not record still counts as different, so the wall time is gated whenever the launcher is in doubt. The PR comment names a scenario whose wall time was not compared for this reason. Thresholds, the floor, the runs per round and the other scenarios are unchanged.

This removes the false positive by construction: with the same launcher on both sides, the launcher's work is identical and its time difference is runner noise. A changed launcher is still gated on the same thresholds: a launcher slowed by a `sleep 0.06` failed the gate locally (136.3 → 202.3 ms, +48.4%), and `compare.test.ts` covers both cases.

## Alternatives rejected

- **A per-scenario floor sized from identical-launcher runs**: the observed noise reaches +16.9 ms (+47.7%), so the floor would have to be about 17 ms, half the scenario's time on the runner. A launcher regression of up to 50% would pass, and the next noisier day would still need a larger floor.
- **More runs per round for scenarios under 100 ms**: going from 5 to 30 runs per round left the largest difference where it was (+16.4 ms before, +16.9 ms after) because the noise moves whole rounds. More runs would cost runner time without removing it; more rounds would cost the same for every scenario.
- **Gating on the launcher's source hash or the binary as well**: either changes on nearly every branch the benchmark runs for, which is the case that produced the false alarms. The binary's process start is gated by `cold-query` and `cold-query-provides`, which start the same binary and do more work.

## Consequences

- A branch that changes the binary but not the launcher can no longer fail on `launcher-startup` wall time; a slower binary start shows in the `cold-query` scenarios instead.
- The launcher's time also grows with the size of the sources it hashes (`apps/sindri`, its `libs/zig` dependencies). That growth is not gated: a single branch would have to add about a fifth of those sources to clear the threshold, and its contribution cannot be told from the noise above.
- A branch that changes only a comment in `./sindri` is gated on `launcher-startup` and can still hit the noise; that is the price of gating every launcher change.

## Links

- #552, #376, PR #558, PR #578; [0071](0071-sindri-bench-wall-time-noise.md), [0023](0023-sindri-benchmark-gate.md)
- `apps/sindri/bench/scenarios.ts`, `apps/sindri/bench/compare.ts`, `apps/sindri/README.md` ("Benchmark gate")
