# 0097. Sindri `--keep-going`: report at the end, skip run targets by their target cone

- Status: Accepted
- Date: 2026-12-01

## Context

Sindri's scheduler stopped at the first failed action and reported only that one, so one failing check hid every other failure ([#499](https://github.com/mimiskelda/hoddmimir/issues/499)). `sindri run` likewise stopped at the first non-zero exit. The issue asks for `-k`/`--keep-going` on `build` and `run`, with a report per failure, a summary, a non-zero exit, and no change without the flag.

## Decision

- With the flag, a failed or timed-out action marks every action that depends on it, transitively, as skipped; everything else still runs. Without it the scheduler is unchanged.
- Each failure's report (and its `.sindri/logs/` file) is kept and printed after the build, in action order, each as its own `error:` block, followed by one `--keep-going:` summary of failed and skipped actions and their targets (and, for `run`, failed and skipped run targets). It goes through the existing `Diagnostic`, so the CLI prints it as it prints any failure.
- `sindri build -k` still materializes the outputs of the roots that built, then fails.
- `sindri run -k` skips a run target when an action of it or of any target it depends on (transitively) failed or was skipped, or when a runnable target it depends on failed or was skipped. Every other target runs, in the usual order. The exit code is the first non-zero run exit, else 1.

## Alternatives rejected

- Printing each failure as it happens (as Bazel does): earlier feedback on long builds, but the scheduler has no output stream of its own (failures go through the `Diagnostic`), workers would interleave with the sandbox warnings, and the order would depend on timing. The reports at the end are deterministic and testable.
- Running a run target whenever its `run_spec` inputs were built: more targets would run, but a target whose own check action failed would still run, which contradicts "run targets whose build succeeded".
- Treating only `ActionFailed` as a failure and aborting on other per-action errors (a toolchain or remote error): they are failures of that action too, and stopping would hide the other failures again. Errors outside an action (out of memory while scheduling) still abort.

## Consequences

- Failures show only once the whole build has finished; a long build with an early failure prints nothing about it until the end.
- `ScheduleReport` carries a per-action outcome, and `ScheduleStats` failed and skipped counts.

## Links

- [#499](https://github.com/mimiskelda/hoddmimir/issues/499)
- `apps/sindri/src/engine/scheduler.zig`, `keep_going.zig`, `pipeline.zig`
- `apps/sindri/README.md`, "Composition, roots and outputs"
