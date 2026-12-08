# CI annotations from Sindri's build event stream; the schema stays experimental

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [2026-12-07-sindri-build-event-stream](2026-12-07-sindri-build-event-stream.md) (its rule that the schema is experimental until a first consumer exists)

## Context

[2026-12-07-sindri-build-event-stream](2026-12-07-sindri-build-event-stream.md) made `--build-event-file` write an NDJSON record of a command and left the schema experimental "until a first consumer exists". Its first consumer, filed as hoddmimir issue 1101, turns the stream into CI annotations: failed and timed-out actions with their exit code or signal and the tail of their log, failed, timed-out and flaky tests, and a missing `invocation_finished` (a crash or a cancelled job). It must be reusable by a consumer repository, depend only on documented fields, and keep GitHub out of `apps/sindri`. Once it worked, the issue asked whether the schema leaves "experimental".

## Decision

- The reader is a composite action, `.github/actions/sindri-build-events`, beside `setup-sindri`: a TypeScript script on Bun with a functional core (parse a stream, dropping an incomplete last line; fold its events into failures; render workflow commands and a job summary) and a thin shell that reads files and log tails. It takes one file or a directory of `*.ndjson` files and runs with `if: always()`, so it reports a failed or cancelled job too. Its tests run over recorded streams: the engine's golden streams, a truncated one, a flaky test, a timeout and a signal, a load error and an unknown version.
- One annotation per failure: an action, a test (a test whose own action failed is reported once, as the test, with that action's log), or a failed run step that is not a test's (`check`, `run`). Each carries the tail of its log (30 lines, 4000 characters, colour codes stripped) and points at the target's line in its `BUILD.kdl` when the workspace is under the checkout. A failed command with no failed action, test or run step (a load error) gets one error with its `error` name. GitHub shows ten annotations of a kind per step, so the tenth points at the job summary, which has a row per command and every failure with its log tail.
- The action reads only schema version 1. On another version it fails the step with an error naming both versions, so a consumer repository pinned to an older action notices instead of misreading the stream.
- yggdrasil's CI writes one event file per Sindri command (`sync`, `test`, `check`, `run` in the checks job; the Linux arm64 and macOS toolchain jobs on `main`) under `$RUNNER_TEMP/sindri-events`. The files are not uploaded: the annotations and the summary carry what they are for, and the trace artifact stays as it is.
- Two engine changes. Without `-k`, an action that failed while the first failure was being reported (concurrent actions under `-j`) kept no log, so its `action_finished.log` was null; the proof run on this branch showed two of three failed clippy actions without output. Every failed action that ran now saves its log, as the first one does; only the first is still printed. Second: with `--build-event-file`, the last failed attempt of a test's run step always saves its output to `.sindri/logs/` (`<target>=run.attempt-<n>.log`) and reports it in `run_step_finished.log` and `test_result.log`. Before, an output small enough to print in the summary was not saved, so `log` was null and the annotation of the commonest failure, a failing test, had no output. No field changed meaning in either (`log` is still the saved output, or null), so `v` stays 1. Without the flag the second changes nothing.
- The schema stays experimental (the owner's call, through the orchestrator). It has one consumer, which lives in this repository and changes with the engine in the same pull request, and the owner accepts hard breaks at this stage. It becomes stable when a consumer outside this repository reads it, or when failed `check` and `run` steps get a log (hoddmimir issue 1105), whichever the owner picks then. Stable will mean: only additive changes within a version, and the action reads the old and the new version for at least one release after `v` is raised.

## Alternatives rejected

- Stabilising v1 now: a compatibility promise buys nothing while the only consumer ships with the engine, and the check and run log gap may need a schema change. Owner's decision.
- Annotating from `invocation_finished.error` or the step's exit status alone: says that something failed, not what; the per-action and per-test events are the reason the stream exists.
- A GitHub annotation writer inside Sindri (`--github-annotations`): puts GitHub knowledge in the engine, which writes a generic stream ([2026-12-07-sindri-build-event-stream](2026-12-07-sindri-build-event-stream.md)).
- Saving the last test attempt's output always, with or without the flag: changes `.sindri/logs/` for every `sindri test`, for a reader that only exists when the stream does.
- Uploading the event files as an artifact: they repeat what the annotations and the summary already show, and the task asked to keep artifact use negligible.
- Writing the action in `.mjs` like the older actions: the repository's scripts are TypeScript on Bun, and the type check covers it.

## Consequences

- A failure in CI shows up as an annotation on the pull request's checks, with the failing target's `BUILD.kdl` line and the end of its log, and in the job summary, instead of only in the step log.
- A failed `check` or `run` step is annotated without its output until hoddmimir issue 1105 gives it a log.
- A schema change that raises `v` must update the action in the same change, or CI fails on the new version.

## Links

- hoddmimir issues 1049, 1101 and 1105; [2026-12-07-sindri-build-event-stream](2026-12-07-sindri-build-event-stream.md).
- `.github/actions/sindri-build-events/`, `.github/workflows/reusable-ci.yaml`; `apps/sindri/docs/build-events.md`; `apps/sindri/src/engine/pipeline.zig`, `scheduler.zig`.
