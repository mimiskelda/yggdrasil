# Sindri saves the output of failed `run` and `check` steps for the build event stream

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [2026-12-07-sindri-build-event-ci-annotations](2026-12-07-sindri-build-event-ci-annotations.md) (its consequence that a failed `check` or `run` step is annotated without its output), [2026-12-07-sindri-concurrent-check-run-steps](2026-12-07-sindri-concurrent-check-run-steps.md) (its rule that a check in a batch writes no log)

## Context

With `--build-event-file`, a failed action and a failed test carry a saved `log` that the `sindri-build-events` action shows the tail of. A failed run step of `sindri run` or `sindri check` had `log: null` in `run_step_finished`: a check in a concurrent batch had its output captured and printed under `From <label>:`, and every other run step had the terminal as its stdin, stdout and stderr, so nothing was saved and its CI annotation said only that the output is in the step log (hoddmimir issue 1105). The fix must not change what the user sees: `sindri run` of a long-running or interactive target still streams live, keeps the terminal, and does not buffer its output ([2026-12-07-sindri-bound-run-step-and-ci-report-memory](2026-12-07-sindri-bound-run-step-and-ci-report-memory.md)).

## Decision

- **Only with `--build-event-file`.** Without the flag nothing changes. The log exists for the stream's readers, as the last test attempt's log does ([2026-12-07-sindri-build-event-ci-annotations](2026-12-07-sindri-build-event-ci-annotations.md)).
- **A check in a batch** already has its output captured (in memory, spooled past 64 KiB). When it fails or times out, Sindri also writes that output (stdout, then stderr) to `.sindri/logs/<target>=run.log`, streamed from the spool, after printing it as before.
- **A run step with the terminal** (every `sindri run` step, a batch of one check, a check given `-- args`): when neither Sindri's stdout nor its stderr is a terminal, as in CI or under a redirect, the step's stdout and stderr become pipes that Sindri copies, as it reads them, to its own stdout and stderr and to `.sindri/logs/<target>=run.log`. stdin stays inherited. When stdout and stderr are the same file (`2>&1`), the step gets one pipe for both, so their order is kept exactly. Sindri copies through a fixed 16 KiB buffer, so memory does not grow with output. The log is kept when the step fails or times out and deleted when it succeeds.
- **With a terminal on stdout or stderr** the step keeps the terminal and `log` stays null: piping would take the terminal from the tool (colours, prompts, line editing, window size).
- `run_step_finished.log` keeps its meaning (the absolute path of the step's saved output, or null); it is now also set for these steps. No field changed meaning, so `v` stays 1. The reader already showed a non-test run step's `log`, so it needs no change.

## Alternatives rejected

- **Saving always, with or without the flag**: every failed `sindri run` and `sindri check` would write `.sindri/logs/` and, for a step with the terminal, lose it, for a reader that only exists with the stream.
- **A pseudo-terminal for steps that have the terminal**, so a tool would still see one: portable pty handling, window-size and signal forwarding, and a changed controlling terminal for interactive tools; a large change for the local case, where no annotation reads the log.
- **Capturing the output and printing it at the end**, as batched checks do: a long-running step would print nothing until it exits, and its output would no longer interleave with what it reads.
- **Two pipes even when stdout and stderr are the same file**: the copy could reorder lines the step wrote alternately to stdout and stderr, which the user sees in a `2>&1` log.
- **Writing a spool and copying it to the log only on failure**: the same disk writes plus a copy; a step that succeeds deletes its log instead.

## Consequences

- In CI, a failed check, lint or `sindri run` step is annotated with the tail of its output, like a failed action or test. This meets one of the two criteria [2026-12-07-sindri-build-event-ci-annotations](2026-12-07-sindri-build-event-ci-annotations.md) set for the schema to leave "experimental"; leaving it is the owner's call.
- With `--build-event-file` and no terminal, a run step's stdout and stderr are pipes instead of the files or pipes Sindri was given. Sindri waits until both are closed, so a step that leaves a background process holding them ends when that process closes them, as a test's run step does.
- A long-running step's whole output is written to disk while it runs, and deleted if it succeeds.

## Links

- hoddmimir issue 1105; [2026-12-07-sindri-build-event-stream](2026-12-07-sindri-build-event-stream.md), [2026-12-07-sindri-build-event-ci-annotations](2026-12-07-sindri-build-event-ci-annotations.md), [2026-12-07-sindri-concurrent-check-run-steps](2026-12-07-sindri-concurrent-check-run-steps.md), [2026-12-07-sindri-bound-run-step-and-ci-report-memory](2026-12-07-sindri-bound-run-step-and-ci-report-memory.md).
- `apps/sindri/src/engine/process_group.zig` (`Stdio.tee`), `apps/sindri/src/engine/pipeline.zig` (`runTargetStep`, `TeeLog`, `saveRunOutput`); `apps/sindri/docs/build-events.md`.
