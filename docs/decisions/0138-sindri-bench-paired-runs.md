# 0138. Sindri benchmark gate: base and head alternate run by run, and the wall time compares paired runs

- Status: Accepted
- Date: 2026-12-02

## Context

On 2026-12-02 the gate failed four pull requests on wall-time changes that their code could not explain (#641 twice, #654, and #642, which may be real), and a base-against-base control moved `affected-query` by −24.1% (#689). This is the second round of false alarms after [0071](0071-sindri-bench-wall-time-noise.md).

The 49 retained gate runs of 2026-11-29 to 2026-12-02 (392 result files) show the cause. The workflow ran the harness once per side per round (B1 H1 H2 B2 B3 H3 H4 B4), and each harness run takes about a minute and covers every scenario. On a noisy runner a whole harness run is 20–60% faster or slower than the next one, across all scenarios at once. For the same binary, one round's 10th percentile differed from another round's of the same side by up to 2.3×. Quiet runners stayed within 2%. So a scenario's base and head were measured a minute apart, at different machine speeds. In the 9 runs with the same binary on both sides, the pooled 10th percentile differed by up to 45.7% (`cold-query`), 28.5% (`launcher-startup`) and 24.1% (`affected-query`). More runs per round do not help, because the noise moves whole rounds. Pairing base and head rounds helped little (up to 25.2%), because a round of each side is still a minute long.

Splitting each result file's runs into alternating halves shows what run-by-run interleaving gives on the same runners: base and head runs that sit next to each other see the same machine speed. Over all 49 runs, the median of the paired ratios moved by at most 2.8% (`cold-query`), 3.2% (`cold-query-provides`), 2.3% (`affected-query`), 3.3% (`launcher-startup`), 8.2% (`warm-test-select`), 5.8% (`warm-noop-build`), 7.5% (`rebuild-one-source`) and 3.1% (`rule-change-analysis`). That is root mean square 1–4%, against the 20% threshold. The first measured run of a millisecond scenario was 14% slower than the rest (median, `cold-query`).

## Decision

This supersedes 0071's wall-time statistic (the pooled 10th percentile). The identical-inputs rule, `wallInputs`, the thresholds (20%, 5 ms floor, 10% peak RSS), the run counts and the sign-off are unchanged.

- **One harness run measures both sides, alternating run by run.** `main.ts --base-root <checkout> --base-out <file>` gives each side its own fixture copy, binary, rules, launcher and mise tools. For every scenario it alternates base and head (base, head, then head, base, ...). Both result files carry the same `pair` id. The workflow runs `BENCH_ROUNDS` such rounds. The workflow change was made in this pull request with the platform project's approval (#696).
- **Paired rounds compare run by run.** The wall-time change is the median, over all runs, of head's time divided by the time of the base run next to it. The floor applies to the median paired difference in ms.
- **Unpaired rounds need every round to agree.** Results from a harness without `--base-root` (a branch that predates it) compare the pooled 10th percentile as before. A change counts only when each round's own head-against-base change crosses the threshold in the same direction. Replayed over the 49 runs, this passes all six wall-time failures and keeps the three counter regressions.
- **Millisecond scenarios get one untimed run per side** before they are measured.
- **The fixture's files get a fixed old mtime (2000-01-01) before they are committed.** The first paired runs on the runner kept every scenario within 4.5% except `affected-query`, where one side's fixture was about 20% faster than the other's for all 30 runs of a round (−15.1% and −21.0% for one binary). Its only phase is `select`, which runs `git diff` against the fixture's commit. Linux distributions build git without nanosecond timestamps, so files written in the same second as the index stay racily clean, and `git diff` re-reads them every time. In an Ubuntu 24.04 container (git 2.43), `git diff` on a fresh 3,000-file repository took 5.0–11.4 ms depending on the instance, and 2.8 ms every time with old mtimes. Apple's git does not show it. Packing the objects first changed nothing.
- **`compare-main.ts` checks that the sides match.** It fails when base and head ran a different number of rounds, fixture, or number of runs (audit #668, finding 1.27).

## Alternatives rejected

- **A base-against-base control in the same job, gating on head's move relative to the control's spread.** It doubles the job time. Its spread would measure the same minute-scale round noise that pairing removes, so the gate would still have to tolerate ±25–45%.
- **Gating the millisecond scenarios on counters and CPU time or instruction counts, with wall time advisory.** CPU time is not recorded today, so it cannot be calibrated from data. It misses regressions that show only in wall time (lock waits, lost parallelism, I/O). Hardware counters are usually unavailable in runner VMs. Paired wall time already brings the noise to 2–3% for these scenarios.
- **Per-scenario thresholds from the measured noise floor.** Unpaired, the floor is 25–46%, too high to catch the regressions the gate exists for. Paired, every scenario is under 9%, so one 20% threshold fits all.
- **Normalising each round by a speed factor common to all scenarios.** It would hide a regression that slows every scenario, such as a slower process start.

## Consequences

- On the runner, with every part of this change: two same-binary runs (one with wall time gated) stayed within 2.5% on every scenario while whole rounds moved by up to 33%. A build slowed by 8 ms per invocation failed on `cold-query` (+54.0%), `cold-query-provides` (+57.0%), `affected-query` (+28.7%) and `warm-test-select` (+57.9%), with every round past the threshold. The pooled 10th percentile had put an earlier run of the same slowed build at only +12.8% on `affected-query`, below the threshold.
- The job's time is unchanged: the same rounds and runs, plus one untimed run per side of each millisecond scenario.
- In unpaired mode the gate is less sensitive: a real regression near the threshold can pass when one round's noise masks it. Only branches whose harness predates `--base-root` use that mode.
- Both sides' fixtures are on disk at once, about twice the fixture's size.

## Links

- #689 (this change), #696 (the workflow step), #641, #642, #654 (the failures), #668 (audit finding 1.27); 0023, 0071, 0118.
- `apps/sindri/README.md`, "Benchmark gate"; `apps/sindri/bench/main.ts`; `apps/sindri/bench/compare.ts`; `.github/workflows/reusable-sindri-bench.yaml`.
