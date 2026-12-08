# Sindri writes a build event stream as newline-delimited JSON

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0105](0105-sindri-live-progress-tree.md) (the rule that an action listener takes no lock)

## Context

Sindri reports through stderr, `SINDRI_PROFILE` and `--trace`. None of them is a machine-readable, ordered record of a build as it happens: which targets were selected, which actions started and finished (cache hit or executed, local or remote, duration, exit status, logs), which run steps and tests ran, and how the command ended (hoddmimir issue 502). CI annotations, dashboards and a later UI need one. [0105](0105-sindri-live-progress-tree.md) gave the scheduler one source of action events (`engine/events.zig`) and left the stream to be a second consumer of it. The owner decided the format, the sinks and the stability; this record holds those decisions and the design that follows from them.

## Decision

`--build-event-file=<path>` (or `--build-event-file <path>`) on `query`, `build`, `run`, `check`, `test` and `sync` creates or truncates `<path>`, relative to the current directory, and writes one JSON object per line, in order, while the command runs. `build`, `run`, `check`, `test` and `sync` write the events below; `query` writes only the start and end of the invocation. A file that cannot be created fails the command with exit status 1 before it does anything.

### Events

Every event carries:

- `v`: the schema version, `1`. A change that removes or renames a field or event, or changes a field's meaning, raises it; a new event or a new field does not.
- `seq`: the event's position, 0 for the first and one more for each next event.
- `time_ms`: milliseconds since the invocation started, on the monotonic clock.
- `event`: the event's name, one of:

| Event | When | Fields |
| --- | --- | --- |
| `invocation_started` | first | `command`, `args` (the arguments after the program name), `cwd`, `workspace` (absolute root, or null when none is found), `start_unix_ms`, `sindri` (`executable_sha256`) |
| `targets_selected` | once per build of targets, after loading | `targets` (canonical labels) |
| `actions_planned` | once per scheduler run | `count` |
| `action_started` | an action is handed to a worker | `action` (`//pkg:target#n`), `target` |
| `action_retrying` | an attempt failed and another follows | `action`, `target`, `attempt` (the failed one), `attempts`, `log` |
| `action_finished` | an action ends | `action`, `target`, `outcome` (`succeeded`, `cached`, `failed`, `timed_out`), `attempt`, `cache` (`local`, `remote` or null), `executed` (`local`, `remote` or null), `duration_ms`, `exit_code`, `signal`, `stdout`, `stderr` (`{hash, size}` of a successful or cached action's stream in the CAS, or null), `log` |
| `action_skipped` | an action will not run | `action`, `target`, `reason` (`dependency_failed`, `incompatible`) |
| `run_step_started` | a run step (`run`, `check`, `test`) starts | `target`, `attempt` |
| `run_step_finished` | it ends | `target`, `attempt`, `exit_code`, `timed_out`, `duration_ms`, `log` |
| `run_step_skipped` | it will not run | `target`, `reason` |
| `test_result` | a test's status is final (`sindri test`) | `target`, `status` (`passed`, `flaky`, `failed`, `timed_out`, `skipped`, `incompatible`), `cached`, `exit_code`, `log`, `attempt_logs` |
| `sync_result` | `sync` has planned its edits | `files`, `changes`, `check` |
| `invocation_finished` | last | `exit_code`, `error` (the error's name, or null), `duration_ms`, `actions` (`total`, `cached`, `executed`, `failed`, `skipped`, `incompatible`, counted from the events above) |

`log` is the absolute path of the log Sindri wrote for the failure (`.sindri/logs/`, [2026-12-07-sindri-injective-log-file-names](2026-12-07-sindri-injective-log-file-names.md)), or null. `stdout` and `stderr` are the digests of a successful or cached action's captured streams, so a consumer with the store can fetch them; a failed action's streams are not stored in the CAS, so they are null and its output is in `log`. The field tables, their types and which may be null are in `apps/sindri/docs/build-events.md`; a test checks golden streams of a small build against it.

The Sindri version is the SHA-256 of the running executable. Prebuilt binaries are built once per source hash and later copied unchanged into a release ([0004](0004-sindri-prebuilt-binaries.md)), so a binary cannot know the release version it will be published as; the digest names it exactly and matches `prebuilt.json` and the release `.sha256` sidecars.

### Ordering and flushing

- Events are totally ordered by `seq` in one file. `invocation_started` is first; `invocation_finished`, when present, is last. An action's `action_started` comes before its `action_retrying` and `action_finished`, and an action finishes before any action that depends on it starts.
- Emitting encodes the event into an in-memory buffer under the stream's own mutex and wakes a writer task; the task writes the buffered lines to the file and flushes after each batch. A consumer tailing the file sees an event as soon as the writer task runs, without waiting for the command to end.
- Lines are written whole, in order. A crashed, killed or interrupted command (SIGINT, SIGTERM, SIGHUP re-raise the signal, as before) leaves a valid prefix: complete lines, at most one incomplete last line (a consumer drops a last line without a newline), and no `invocation_finished`. Its absence is how a consumer knows the command did not finish.

### Cost

- The scheduler's listener ([0105](0105-sindri-live-progress-tree.md)) gains the fields the stream needs (action index, label and timing on `finished`, cache source, exit status, stream digests, log path). The stream's listener formats one line into memory and signals the writer task; it never writes the file, so a worker never waits for the disk. This relaxes 0105's "no lock" for this one listener: its mutex guards a buffer append, the writer task holds it only to swap buffers, and it is never held across I/O.
- With both the progress tree and the stream on, the scheduler calls a fan-out of the two listeners; with one, that one; with neither, `null`, as before. Without the flag nothing is opened, no task starts, and every other call site is a null check. The scheduler takes an action's start time when tracing or when a listener is set.
- An action's log path and stream digests come from data the scheduler already holds; nothing is hashed or read for the stream.

### Sinks

The stream's encoder and queue write to an `Io.Writer`. The file is the only sink. Another sink (an upload) would be another writer, or a second consumer of the same encoded lines, without changing the events.

### Stability

The stream is experimental until a first consumer exists: events and fields may change between releases, but every change to a field's meaning raises `v`. The first consumer, CI annotations from the event file, is filed as follow-up work under hoddmimir issue 1049.

### What `SINDRI_PROFILE`, `--trace` and the stream are for

- `SINDRI_PROFILE` and `SINDRI_PROFILE_JSON` summarize a command in deterministic counters and phase times, for the benchmark and regression checks. One record per command, at its end.
- `--trace` writes Chrome trace spans for a person looking at where the time went, in Perfetto. Written once, when the command ends; not a contract.
- The build event stream is the ordered record of what happened, written as it happens, for programs: CI annotations, dashboards, a UI. It repeats neither the profile's counters nor the trace's spans per phase and thread; it carries outcomes, logs and exit codes, which neither has.

## Alternatives rejected

- Bazel's Build Event Protocol, so that existing BES viewers work: its events are shaped around Bazel's concepts (configurations, named sets of files, target-completion and test-summary events keyed the Bazel way), which Sindri would have to fake, and it would put something Bazel-specific in the engine. Owner's decision.
- Protobuf under `proto/`: a consumer needs generated code to read a single line; NDJSON reads with `jq` and every language's JSON parser. Owner's decision.
- A gRPC or HTTP upload sink now: no consumer needs one yet; the writer takes an `Io.Writer` so one can be added. Owner's decision.
- Writing each event to the file from the thread that emits it: a worker, sometimes holding the scheduler's lock, would wait for the disk.
- A lock-free queue of fixed-size records formatted by the writer task: no lock on the emitting thread, but the labels and paths an event carries would have to be copied into owned memory anyway, and the scheduler already serializes `started` and `finished` under its lock.
- Writing the stream from the trace (`--trace` spans) or the profile: both are written at the end, and neither knows outcomes or logs.
- Embedding the release version in the binary: one binary per source hash becomes the release's asset without a rebuild, so it cannot know its version.
- Writing `test_result` events only after all run steps: a consumer would see results late; each is written when its status is final.

## Consequences

- `--build-event-file` works on every command but `pin` and `cache`; `query` writes only the invocation events.
- `events.ActionEvent.finished` carries more fields; the progress tree ignores them.
- The schema doc and the golden streams change with every new field; the golden test fails until they agree.
- Phase events (`load`, `analysis`, `execute`) and REAPI stage events are not in the stream; they can be added as new events without raising `v`.
- With `-j` above 1, events of concurrent actions interleave; consumers key on `action` and `target`, not on position.

## Links

- hoddmimir issues 502 and 1049; decisions [0105](0105-sindri-live-progress-tree.md), [0004](0004-sindri-prebuilt-binaries.md), [2026-12-07-sindri-injective-log-file-names](2026-12-07-sindri-injective-log-file-names.md).
- `apps/sindri/src/engine/build_events.zig`, `events.zig`, `scheduler.zig`, `pipeline.zig`; `apps/sindri/src/cli/main.zig`.
- `apps/sindri/docs/build-events.md`; `apps/sindri/README.md`, "Build events".
