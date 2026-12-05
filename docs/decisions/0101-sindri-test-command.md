# 0101. `sindri test`: rules declare tests with a `TestInfo` provider

- Status: Accepted; test selection superseded by 0109
- Date: 2026-12-01

## Context

Tests were ordinary targets (`bun_test`, `zig_test`, `rust_test`, `smoke_test`), started with `sindri run`, and Sindri did not know which targets were tests ([#505](https://github.com/mimiskelda/hoddmimir/issues/505)). The issue asks for `sindri test [selectors]`: select the tests among the selected targets, build and run them, keep going after a failure ([0097](0097-sindri-keep-going.md)), end with one line per test (passed, failed, timed out, skipped, cached) and totals, exit non-zero on a failure, print a failed test's log, and keep `-- args` as an uncached re-run. BUILD files stay declarative, with no macros.

## Decision

- **The rule declares a test.** A rule result that carries a provider named `TestInfo` (no fields) is a test, as `ExecutableInfo` declares an executable. `bun_test`, `zig_test`, `rust_test` and `smoke_test` return it in every mode (cached action or run target). Check, lint, format and clippy rules do not: they are checks, and `sindri run` with `ci` tags already runs them.
- **Selection after analysis.** The usual selectors pick the roots. Sindri evaluates every root's rule, keeps the roots whose result carries `TestInfo`, and schedules only the actions of their cone (the tests and what they depend on, transitively). Without a test in the selection the command fails, unless `--allow-empty` is given.
- **Execution.** The scheduler runs with `--keep-going`. Then the runnable targets run in `sindri run`'s order (runnable dependencies first), with their output captured; only the tests receive `-- args`.
- **Outcomes**, per test, from its own actions and then its run step:
  - failed: an action it owns failed, or its run step exited non-zero;
  - timed out: either was killed at its timeout (the scheduler now records `timed_out` and `cached` action outcomes);
  - skipped: a target it depends on failed or was skipped, or a runnable dependency's run step failed;
  - passed, `(cached)` when every action it owns was an action cache hit and no `-- args` were given.
- **Output.** On stderr: each failed action's report (as `build -k` prints them, with `.sindri/logs/`), then each failed or timed-out run step's captured output, then each failed runnable dependency's. On stdout: one line per test in label order, then the totals. The exit code is 1 when any test did not pass. Passing tests print nothing else; replaying their cached output is #500's.
- **Seams.** `test_report.zig` is pure: per-target `BuildState` from the scheduler's outcomes, a `Result` per test, and the renderers. Retries (#506) can re-run a failed test and record its attempts in `Result`; a build event stream (#502) can emit the same `Result`s.

## Alternatives rejected

- **A naming convention** (targets named `test`, rules named `*_test`): rule and target names stay free, and a convention cannot tell a test from a check named like one.
- **A tag** (`tags "test"`): every BUILD file would have to repeat what the rule already knows, and a missing tag would silently drop a test.
- **Check, lint and format rules as tests:** they would turn `sindri test //...` into the whole `ci` suite, which `sindri run --tags ci` already is. A rule can opt in later by returning `TestInfo`.
- **Deciding from the rule name in Sindri** (a built-in list of test rules): Sindri has no rule knowledge of its own; every rule is Roc.
- **Building every selected target and reporting only the tests:** `sindri test //...` would also build and run every check. Analysis is cheap and memoized, so evaluating every root and scheduling only the tests' cone costs little.
- **Streaming every test's output as it runs:** interleaved output of many tests; failures only, at the end, keep the summary readable and deterministic, as 0097 chose for failures.

## Consequences

- Every selected target's rule is evaluated, including the externals it requests, even when it is not a test.
- A run step that only prints a cached log still runs (cheaply) and its output is discarded when it passes.
- The four rules' outputs change, so every target that depends on them misses the rule evaluation cache once; action keys do not change.
- A new test rule must return `TestInfo`, or `sindri test` skips its targets.
- Durations, structured per-case results (JUnit XML), sharding, coverage and retries are not covered.

## Links

- [#505](https://github.com/mimiskelda/hoddmimir/issues/505), #499, #500, #502, #506; decisions [0097](0097-sindri-keep-going.md), [0098](0098-cached-zig-test-actions.md).
- `apps/sindri/src/engine/test_report.zig`, `pipeline.zig` (`runTests`), `src/cli/main.zig`; `libs/roc/build-rules` (`TestInfo`).
- [`apps/sindri/README.md`, "Running tests"](../../apps/sindri/README.md#running-tests).
