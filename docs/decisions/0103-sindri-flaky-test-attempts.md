# 0103. Sindri retries flaky tests: an attempt count per test, outside every action key

- Status: Accepted
- Date: 2026-12-01

## Context

Under `sindri test` ([0101](0101-sindri-test-command.md)) a test that fails once fails the run, and a retry is a manual re-run ([#506](https://github.com/mimiskelda/hoddmimir/issues/506)). The issue asks for an attempt count per test, set like the timeout ([0030](0030-sindri-action-timeouts.md)): a target child owned by Sindri, a WORKSPACE.kdl default per rule, default 1, and a `sindri test --flaky-attempts=<n>` override. A test that passes after a failed attempt is reported as flaky with the failed attempts' logs kept, and exits 0; only a passing attempt is cached; a timeout is a failed attempt; and under `--remote-executor` a retry must not be served the failed result. BUILD files stay declarative.

## Decision

- **Configuration.** `flaky_attempts <n>` (1 to 100) is a target child, like `timeout`: Sindri's own, never passed to the rule. The count is the `--flaky-attempts` flag, else the target's child, else the `rule` entry in WORKSPACE.kdl's `flaky_attempts <default> { rule "<rule>" <n> }` block, else its default, else 1.
- **Only the selected tests.** The count applies to the actions and the run step of each test `sindri test` selects. Their dependencies, and every target under `build` and `run`, run once: a retry is a test's concern, and retrying a library's compile would hide a real failure.
- **The scheduler retries an action.** `ScheduledAction.attempts` bounds how often the scheduler runs an action whose execution failed or timed out (`error.ActionFailed` with a recorded failure). Other errors (a toolchain, an RPC) are not retried. Each failed try's full report is written to `.sindri/logs/<action>.attempt-<n>.log`; the last failure's report names its own attempt log. The scheduler reports, per action, its failed tries (number, timed out, log path).
- **A retry bypasses every cache.** It skips the local action cache, the executor's cache check (the remote cache), and sets REAPI `ExecuteRequest.skip_cache_lookup`, so a worker that cached the failure cannot serve it again. Failures are never cached (0030), so the passing attempt is the only one written to a cache.
- **The run step is retried by `runTests`.** A test's failed or timed-out run step runs again up to the count; each failed try's output goes to `.sindri/logs/<test>_run.attempt-<n>.log`. Runnable dependencies run once.
- **Not in any action key, local or remote.** Unlike the timeout, whose remote digest includes `Action.timeout` ([0056](0056-sindri-remote-action-timeout.md)) because the worker must enforce it, the attempt count is the client's: the worker runs one attempt per `Execute` call and needs nothing from it. Changing it re-runs nothing locally or remotely.
- **FLAKY.** A test whose actions or run step passed after a failed try has status `flaky`: it counts as passing (exit 0), is never `(cached)`, shows as `FLAKY (<n> failed attempts)` with a `<n> flaky` total, and gets a `warning:` on stderr listing its failed attempts' logs. `test_report.Result.failed_attempts` keeps every failed try (the action or run step, its number, timed out, log path), the shape the build event stream (#502) can emit.

## Alternatives rejected

- **Counting the attempt in the action key or `Action` proto** (a platform property): every retry would be a new cache key and a passing retry's result would not be found by the next run's first attempt.
- **Retrying the whole test (rebuilding its cone) instead of the failed action or run step:** most of a test's cone is deterministic compilation; re-running it costs time and a failure there is not flakiness.
- **Retrying under `build` and `run` too:** it would mask failures in ordinary builds; the issue scopes retries to tests.
- **Retrying every scheduler error:** infrastructure errors are not a test's flakiness, and retrying them would hide them in a FLAKY line.
- **A rule attribute (set in Roc) or a macro wrapping test rules:** the count would reach the rule and its action key, and BUILD files stay free of macros.
- **Keeping only the last failure's log:** a flaky test's earlier failure is exactly what needs investigating.

## Consequences

- A test that always fails costs up to `n` runs before it is reported; the default of 1 keeps today's behaviour.
- A remote retry always executes on a worker, even when its result would be cached by then.
- Old attempt logs are overwritten by the next run's same attempt, like the other `.sindri/logs/` files.

## Links

- [#506](https://github.com/mimiskelda/hoddmimir/issues/506), #502, #505; decisions [0030](0030-sindri-action-timeouts.md), [0056](0056-sindri-remote-action-timeout.md), [0097](0097-sindri-keep-going.md), [0101](0101-sindri-test-command.md).
- `apps/sindri/src/engine/scheduler.zig` (`executeAttempts`), `test_report.zig`, `pipeline.zig` (`runTests`), `src/loader/attempts.zig`, `src/remote/executor.zig`.
- [`apps/sindri/README.md`, "Flaky tests"](../../apps/sindri/README.md#flaky-tests).
