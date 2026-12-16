# Build event stream

`--build-event-file=<path>` makes Sindri write a machine-readable, ordered record of a command while it runs: one JSON object per line ([NDJSON](https://github.com/ndjson/ndjson-spec)), in `<path>` (created or truncated, relative to the current directory). `build`, `run`, `check`, `test` and `sync` take the flag and write the events below; `query` takes it and writes only `invocation_started` and `invocation_finished`. The design is [decision 2026-12-07-sindri-build-event-stream](../../../docs/decisions/2026-12-07-sindri-build-event-stream.md).

**The stream is experimental**: events and fields may still change between releases. Every change that removes or renames a field or event, or changes what a field means, raises the schema version `v`; a new event or field does not, so a consumer ignores what it does not know. Its first consumer is the [`sindri-build-events`](../../../.github/actions/sindri-build-events/action.yml) action, which turns the files into CI annotations and a job summary and fails on a version it does not read; when the schema leaves experimental is [decision 2026-12-07-sindri-build-event-ci-annotations](../../../docs/decisions/2026-12-07-sindri-build-event-ci-annotations.md).

```sh
./sindri test //libs/... --build-event-file=events.ndjson
jq -c 'select(.event == "action_finished" and .outcome == "failed") | {target, exit_code, log}' events.ndjson
```

## Guarantees

- `seq` numbers the events of one file 0, 1, 2, … without gaps, in the order they were written. `invocation_started` is first, `invocation_finished` last.
- An action's `action_started` comes before its `action_retrying` and `action_finished`, and an action finishes before any action depending on it starts. A run step starts after every action of its target's closure has finished and every run step it depends on has ended, and its events interleave with those of the actions and run steps running beside it (with `-j` 1 too, since a step can start while unrelated actions are still queued): key on `action` and `target`.
- Events are written while the command runs, flushed in batches by a background task, so `tail -f` shows them promptly.
- A command that crashes, is killed or is interrupted leaves complete lines and at most one incomplete last line, which a consumer drops; `invocation_finished` is then missing.

## Types

A type is `string`, `integer`, `boolean`, `string[]` (a list of strings), `string?[]` (a list of strings and nulls), `enum(a, b)` (a string, one of those values), or the name of an object type below. A trailing `?` means the value may be `null`. Every field is always present.

## Common fields

Every event has these fields first.

| Field | Type | Meaning |
| --- | --- | --- |
| `v` | `integer` | Schema version, `1`. |
| `seq` | `integer` | Position of the event in the file, from 0. |
| `time_ms` | `integer` | Milliseconds since the invocation started (monotonic clock). |
| `event` | `string` | The event's name, one of the headings below. |

## Events

### `invocation_started`

First event of every file.

| Field | Type | Meaning |
| --- | --- | --- |
| `command` | `enum(query, build, run, check, test, sync)` | The command. |
| `args` | `string[]` | The arguments after the program name, as given. |
| `cwd` | `string?` | The absolute current directory. |
| `workspace` | `string?` | The absolute workspace root, or null when none is found. |
| `start_unix_ms` | `integer` | Wall-clock start, milliseconds since the Unix epoch. |
| `sindri` | `sindri` | The running Sindri. |

### `targets_selected`

The targets a build starts from, once loading is done. `sync` writes it for the sync plugin modules it builds.

| Field | Type | Meaning |
| --- | --- | --- |
| `targets` | `string[]` | Canonical labels. |

### `actions_planned`

Once per scheduler run that has actions, before its first action starts.

| Field | Type | Meaning |
| --- | --- | --- |
| `count` | `integer` | Actions scheduled, including those that will be skipped. |

### `action_started`

An action is handed to a worker.

| Field | Type | Meaning |
| --- | --- | --- |
| `action` | `string` | The action, `//pkg:target#<n>`. |
| `target` | `string` | Its target's label. |

### `action_retrying`

An attempt of an action with several attempts (flaky tests) failed, and another follows.

| Field | Type | Meaning |
| --- | --- | --- |
| `action` | `string` | The action. |
| `target` | `string` | Its target's label. |
| `attempt` | `integer` | The attempt that failed, from 1. |
| `attempts` | `integer` | The attempts allowed. |
| `log` | `string?` | Absolute path of that attempt's log, or null when none was written. |

### `action_finished`

An action that started has ended.

| Field | Type | Meaning |
| --- | --- | --- |
| `action` | `string` | The action. |
| `target` | `string` | Its target's label. |
| `outcome` | `enum(succeeded, cached, failed, timed_out)` | How it ended. |
| `attempt` | `integer` | The attempt it ended on, from 1. |
| `cache` | `enum(local, remote)?` | The action cache that served a `cached` outcome; null otherwise. |
| `executed` | `enum(local, remote)?` | Where the action ran (`remote` under `--remote-executor`); null for a cache hit or when it never ran. |
| `duration_ms` | `integer` | Wall time from start to end, cache lookup included. |
| `exit_code` | `integer?` | The process's exit status; null when it was killed by a signal, timed out or never ran. |
| `signal` | `integer?` | The signal that killed it, or null. |
| `stdout` | `blob?` | The captured stdout of a `succeeded` or `cached` action in the content-addressed store; null for a failed action, whose output is in `log`. |
| `stderr` | `blob?` | The captured stderr, likewise. |
| `log` | `string?` | Absolute path of the failure log in `.sindri/logs/` of an action that ran and failed or timed out (also one that failed after the command's first failure), or null. |

### `action_skipped`

An action will not run.

| Field | Type | Meaning |
| --- | --- | --- |
| `action` | `string` | The action. |
| `target` | `string` | Its target's label. |
| `reason` | `enum(dependency_failed, incompatible)` | Why: an action it depends on failed, or it cannot run on the execution platform. |

### `run_step_started`

A run step (`sindri run`, `check`, or a test's run step under `sindri test`) starts.

| Field | Type | Meaning |
| --- | --- | --- |
| `target` | `string` | The target. |
| `attempt` | `integer` | The attempt, from 1. |

### `run_step_finished`

The run step has ended.

| Field | Type | Meaning |
| --- | --- | --- |
| `target` | `string` | The target. |
| `attempt` | `integer` | The attempt, from 1. |
| `exit_code` | `integer?` | Its exit status (negative: killed by that signal); null when it timed out. |
| `timed_out` | `boolean` | Whether it was killed for exceeding its timeout. |
| `duration_ms` | `integer` | Wall time. |
| `log` | `string?` | Absolute path of the log Sindri saved its output to, or null: set for every failed attempt of a test's run step under `sindri test`, and for a failed or timed-out run step under `sindri run` and `sindri check` (`.sindri/logs/<target>=run.log`), except one that had a terminal as its stdout or stderr. |

### `run_step_skipped`

A run step will not run.

| Field | Type | Meaning |
| --- | --- | --- |
| `target` | `string` | The target. |
| `reason` | `enum(dependency_failed, incompatible, cached)` | Why: a target it depends on failed, it cannot run on the target platform, or (`sindri test`) its run spec does nothing without arguments and every action of its target was a cache hit, so the test passes from the cache. |

### `test_result`

`sindri test`: a test's status is final.

| Field | Type | Meaning |
| --- | --- | --- |
| `target` | `string` | The test. |
| `status` | `enum(passed, flaky, failed, timed_out, skipped, incompatible)` | Its status, as in the summary. |
| `cached` | `boolean` | Whether every action came from a cache and no run step ran again. |
| `exit_code` | `integer?` | Exit status of the failing run step, or null. |
| `log` | `string?` | Absolute path of the saved output of its failed last run step, or null when the run step did not run or passed. |
| `attempt_logs` | `string?[]` | Logs of the failed attempts before the last, in order. |

### `sync_result`

`sindri sync` has planned its edits.

| Field | Type | Meaning |
| --- | --- | --- |
| `files` | `integer` | `BUILD.kdl` files that change (or, with `--check`, are out of date). |
| `changes` | `integer` | Edits in them (dependencies, sources, globs and new targets). |
| `check` | `boolean` | Whether `--check` was given (nothing is written). |

### `invocation_finished`

Last event of a command that finished.

| Field | Type | Meaning |
| --- | --- | --- |
| `exit_code` | `integer` | Sindri's exit status. |
| `error` | `string?` | The error's name when the command failed with one (`BuildFailed`, `ActionFailed`, …), or null. |
| `duration_ms` | `integer` | Wall time of the command. |
| `actions` | `counts` | Actions counted from the events above. |

## Object types

### `blob`

| Field | Type | Meaning |
| --- | --- | --- |
| `hash` | `string` | SHA-256, 64 lowercase hex digits. |
| `size` | `integer` | Size in bytes. |

### `counts`

| Field | Type | Meaning |
| --- | --- | --- |
| `total` | `integer` | `action_finished` and `action_skipped` events. |
| `cached` | `integer` | Finished `cached`. |
| `executed` | `integer` | Finished `succeeded`, `failed` or `timed_out`. |
| `failed` | `integer` | Finished `failed` or `timed_out`. |
| `skipped` | `integer` | Skipped because a dependency failed. |
| `incompatible` | `integer` | Skipped as incompatible. |

### `sindri`

| Field | Type | Meaning |
| --- | --- | --- |
| `executable_sha256` | `string?` | SHA-256 of the running executable, as in `prebuilt.json` and the release `.sha256` files, or null when it cannot be read. |

## Relation to the profile and the trace

`SINDRI_PROFILE` and `SINDRI_PROFILE_JSON` ([Profiling](../README.md#profiling)) summarize a command in deterministic counters and phase times, once at its end, for the benchmark. `--trace` ([Tracing](../README.md#tracing)) writes Chrome trace spans for a person in Perfetto, once at the end. The build event stream is the record of what happened, written as it happens, for programs; it carries outcomes, exit codes and logs, which neither has.

## Golden streams

`src/engine/build_events_e2e_test.zig` builds a small fixture (a cache miss, a failing action and its skipped dependent, a cache hit, passing and failing tests with a retried action and run step, a skipped run step, and `sindri run -k` with a failing run step and its log, and a skipped one) and compares the streams, with times and the workspace path normalized, to `src/engine/testdata/build_events/*.ndjson`. `docs/build-events.test.ts` (`//apps/sindri:build-events-test`) checks those streams against the tables in this file: every event and field documented, every documented field present with its type, `seq` without gaps, `invocation_started` first and `invocation_finished` last, and every documented event but `sync_result` present in some stream. A change to the events updates the code, the golden streams and this file together.
