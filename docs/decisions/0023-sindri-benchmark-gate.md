# 0023. Sindri benchmark gate: base against head on one runner, with a label as the owner's sign-off

- Status: Accepted
- Date: 2026-11-28

## Context

Sindri changes should not make builds slower or use more memory without anyone noticing. The benchmark target from #150 measures one binary. Shared CI runners are too noisy for stored wall-clock numbers to be compared with each other. The owner also decided that some regressions are acceptable when they pay for a feature, but only he decides that (#149).

## Decision

- **Same runner, interleaved.** A pull request job benchmarks the base and the head on the same Linux x64 runner. The two sides alternate in rounds (base then head, then head then base). The head binary is the one the `checks` job already built, uploaded as an artifact. The base binary is the base's per-hash prebuilt release, and the base is compiled only when that release does not exist.
- **Two signals.** The deterministic counters are compared exactly: any growth is a regression. Wall time and peak RSS are compared on the median, with a relative threshold of 20% measured against the runner's noise (#151). Hit counters and target counts are reported but not gated, because a lost hit already shows up as a miss.
- **Sign-off is a label.** On a regression, the gate check fails until the `perf-regression-accepted` label is on the PR. Adding or removing the label re-runs only the gate job, which reads the labels live. A push removes the label. Agents never add it.
- **The gate is a separate job from the benchmark.** A sign-off then re-runs a check that takes seconds instead of the benchmark.

## Alternatives rejected

- Storing main's numbers and comparing against them: rejected by the owner, because shared runners are too noisy (#149).
- Blocking every regression outright: rejected by the owner, because regressions are acceptable when they pay for a feature (#149).
- Adding `labeled`/`unlabeled` to the pull request workflow's triggers: those runs would cancel the running checks (the workflow has `cancel-in-progress`). They would also replace the checks with skipped ones, which count as passing.
- Re-running the benchmark job when the label changes: it takes minutes, and a new noisy measurement could disagree with the one the owner signed off.
- Using the base's harness for the base: when a pull request changes the harness, the two sides would measure different things. The head's harness runs both sides, and each side uses its own binary, rules and launcher.

## Consequences

- The repository has no branch protection, so the gate cannot be a required check. It blocks merges because agents merge only when every check passes.
- A label added while the gate job is already running may not be seen. Removing and re-adding the label re-runs the gate.
- The benchmark adds several minutes to pull requests that change Sindri. Other pull requests only pay for the diff job and the upload of the `checks` job's binary.

## Links

- #149 (project and owner's decisions), #150 / PR #164 (benchmark target), #151 (this gate).
- `apps/sindri/README.md`, "Benchmark gate"; `apps/sindri/bench/compare.ts`; `.github/workflows/on-pull-request.yaml`; `.github/workflows/on-pull-request-perf-label.yaml`.
