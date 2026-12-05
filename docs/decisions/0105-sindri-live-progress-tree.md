# 0105. Sindri draws a live progress tree with `std.Progress`, fed by one stream of scheduler events

- Status: Accepted
- Date: 2026-12-01

## Context

Sindri printed nothing while it worked: no phase, no count of finished actions, no sign of what was running ([#517](https://github.com/mimiskelda/hoddmimir/issues/517)). The issue asks for a live tree on the terminal built on Zig's `std.Progress` ([the design](https://andrewkelley.me/post/zig-new-cli-progress-bar-explained.html)), and for the design to cover the layout, one writer for everything else Sindri prints, when the tree is off, one source of action events that the build event stream ([#502](https://github.com/mimiskelda/hoddmimir/issues/502)) can also consume, and the cost on the scheduler's hot path. It is planned in three slices: Sindri's own tree (this record's implementation), child subtrees through `ZIG_PROGRESS`, and REAPI stages under remote execution.

`std.Progress` in the pinned Zig 0.17.1 shapes the design:

- Node updates are lock-free atomics on a static table of 127 nodes, safe from any thread; one task draws the tree every refresh period, only when stderr is a terminal (and `TERM` is not `dumb`).
- It renders each line itself as `[completed/total] name` with its own tree glyphs. Names (120 bytes) and counts are the only inputs: there is no elapsed time and no rendering hook.
- Writers coordinate through `Io.lockStderr`, which clears the tree before the caller writes; the drawing task skips a frame while someone else holds the lock.
- It starts once per process and cannot be restarted.
- It is what `zig build` and `zig cc` speak over `ZIG_PROGRESS`, so a parent built on it can graft their trees (slice 2).

## Decision

### The tree

```text
[412/1500] sindri build: 38 cached, 1 failed
└─ execute
   ├─ //libs/zig/curl:test#0 12s
   ├─ //apps/sindri:sindri#0 3s
   └─ //libs/ts/foo:check#0 attempt 2/3 1s
```

- **The root** is `sindri <command>` with the action counts: `[completed/total]` (completed includes cached, failed and skipped actions) and, after a colon, only the non-zero counts among `cached`, `flaky` (an action that passed after a failed try) and `failed`, so the line stays short. Slice 3 adds its remote counts the same way.
- **One child per phase**, replaced as the build moves on: `load` (selection and graph loading), `analysis` (`[n]` targets evaluated), `execute`, and for `sindri test` a `test` phase (`[k/n]` run steps). `sync` shows a `sync` phase, `query` a `load` phase; both stop the tree before printing their result. Fast commands draw nothing: `std.Progress` waits 200 ms before the first frame.
- **Under `execute`, one line per busy worker**: the action (`//pkg:target#<n>`), `attempt <n>/<of>` on a retry ([0103](0103-sindri-flaky-test-attempts.md)), and the elapsed time from one second on (`12s`, `1m05s`, `2h03m`). Lines beyond 64 workers are counted on the root but not drawn; a terminal has fewer rows anyway, and `std.Progress` cuts the tree at the window height.
- Elapsed time is part of the node name: a Sindri ticker task renames the running nodes every 100 ms (the refresh period it also gives `std.Progress`).

### One source of events

`engine/events.zig` defines the scheduler's events: `begin` (the number of actions), `started` (action index, worker slot, label), `retrying` (the next attempt and the attempt count), and `finished` (outcome `succeeded`, `cached`, `failed`, `timed_out` or `skipped`, the slot, the attempt). The scheduler emits each exactly once per action to an optional `Listener`; a run that stops at its first failure (no `--keep-going`) ends without events for the actions it never started. The progress tree is the first consumer; the build event stream will be a second listener on the same calls, or a fan-out of both, and records these events per action. The slot (0 to `-j`−1) tells a consumer which line an action occupies without a map. Phases are not scheduler events: the pipeline sets them on the tree directly, and #502 can add its own phase events at the same call sites.

`--trace` keeps its spans: they are recorded at the end of each span, with their own timing, and are a different consumer shape. Moving them onto the listener is possible later and not needed here.

### The cost

- A listener is called on the scheduler's threads, sometimes under its lock, and must not block, write to a terminal or take a lock. The tree's listener only stores atomics into a fixed table: per slot a sequence lock (odd while written) around the label (copied as 64-bit words), the attempt and a run counter; plus the counts. Nothing allocates.
- Only the ticker and the main thread touch `std.Progress`; only `std.Progress`'s task draws. Workers never write the terminal for the tree.
- Without the tree the scheduler does what it did, plus one slot pop and push per action under the lock it already holds, and a null check per event.
- Nothing is started when stderr is not a terminal (or `std.Progress` declines it), under `--ci`, `--no-progress` or `SINDRI_NO_PROGRESS`: no `std.Progress` task, no ticker, no listener, and Sindri's writers stay the plain ones. The benchmark runs Sindri with stderr captured, so the gate measures that path.

### One writer

Everything Sindri writes to the terminal while the tree is shown takes `Io`'s stderr lock, which clears the tree first; `std.Progress` draws it again below the text on its next frame:

- The CLI's stdout and stderr writers become `progress.LockedWriter`s: each drain takes the lock. Main-thread messages flush at line ends, so a frame never starts in the middle of a line. stdout goes through the same lock because it shares the terminal: text written there under a live tree would land on the tree's lines.
- Worker threads share one `LockedWriter` with no buffer for action output ([0100](0100-sindri-action-output-replay.md)) and executor warnings, and write each block with one call. The scheduler formats an action's output block outside its lock and writes it whole under it, as before.
- Failure reports ([0097](0097-sindri-keep-going.md)), the `sindri test` summary ([0101](0101-sindri-test-command.md)) and flaky attempts ([0103](0103-sindri-flaky-test-attempts.md)) are printed after the build; the pipeline stops the tree when it returns, so they print with no tree at all, as do the `built` lines.
- A hash mismatch while fetching an external writes under the lock too. `std.debug.print` and `std.log` already take it.
- On SIGINT, SIGTERM or SIGHUP the interrupt handler clears the tree (`ESC[J`, async-signal-safe) before the process dies.

### When it is off

- stderr is not a terminal, or `TERM=dumb` (`std.Progress` declines): logs stay plain.
- `--ci` (CI logs are files), `--no-progress` on any command, or `SINDRI_NO_PROGRESS` set to anything but empty or `0`, for a permanent opt-out.
- `sindri run` targets own the terminal: the tree stops after the build, before the first run target starts. `sindri test` keeps it through its run steps, whose output is captured.

### Slice 2: child subtrees (`ZIG_PROGRESS`)

Planned, not built here. Local actions that run `zig build` or `zig cc` get a progress pipe and appear as subtrees of their action line.

- The pipe is a file descriptor and an environment variable, `ZIG_PROGRESS=<fd>`, that the sandbox adds outside the action: it is not in the action's environment, so it enters neither the action key nor the cached result, and a cached action shows no subtree.
- It must cross the bwrap sandbox: the sandboxed child inherits the descriptor (bwrap passes inherited descriptors through; the slice confirms it on Linux), and the variable is set with `--setenv`. The macOS temp-dir sandbox passes both directly.
- The scheduler's executors spawn children themselves, so the action's node is handed to the executor, which creates the pipe the way `std.process` does for `progress_node` and calls `Node.setIpcFile`. The action line's node then has to be created by the worker, not the ticker; that is a lock-free `Node.start`, still no terminal write.
- Off under remote execution: a remote action's process is on another machine.
- Bun, Cargo and other tools do not speak the protocol and keep showing name and elapsed time.
- The wire format is internal to the pinned Zig version, so this is best-effort, guarded by a test against the pinned toolchain that runs a child `zig` with a pipe and checks the grafted node names.

### Slice 3: remote execution stages

Planned, not built here. Under `--remote-executor` slice 1 already shows each remote action as running with its elapsed time. Slice 3 shows its REAPI stage (cache check, queued, executing) and, where the server reports it, the worker: `//libs/zig/curl:test  executing 12s (worker-7)`; the root counts then split into queued and executing remotely (shown only when non-zero, like the others) and cached.

- The stages come from the `Execute` stream's `Operation`s, read as they arrive instead of collecting the stream and looking for the final `done` one (`remote/executor.zig`); `ExecuteOperationMetadata` (stage, partial execution metadata with the worker) needs decoding in the codec.
- They arrive as a new event, `stage` (index, slot, stage, worker), from the worker blocked on the stream: the same listener contract, so the tree stores atomics and the build event stream records the stages per action.
- A large remote build has more actions in flight than terminal rows, and most are queued, so the tree groups by stage rather than by node: one line per stage with its count, and the executing actions under it.
- Nothing inside a remote action is visible: the `ZIG_PROGRESS` pipe is local. `--remote-cache` alone runs actions locally, so slices 1 and 2 cover it.

## Alternatives rejected

- **A flat tree** (no phase nodes; the root reads `[412/1500] execute: 38 cached` with the actions under it): the phase before execution (a long analysis or an external download) would not show at all.
- **Counts on the `execute` node under a bare `sindri build` root**: one more line for the same information.
- **`--progress=auto|off` and `SINDRI_PROGRESS=auto|off`**: it promises an `on` mode that `std.Progress` cannot give on a non-terminal, and a plain per-action log for CI belongs to the build event stream (#502).
- **A flag without a variable**: a user who never wants the tree would repeat the flag on every command.
- **Sindri's own renderer** on `std.Progress`'s design (own node table, update thread and drawing): elapsed time could sit in its own column, but it would duplicate the drawing, the terminal handling and the stderr lock protocol, and could not graft `zig` children in slice 2 without reimplementing the IPC. Elapsed time in the name costs one rename per line per tick.
- **Workers creating and ending the `std.Progress` nodes themselves**: lock-free too, but the elapsed-time rename would race with a node being ended and reused by another action. A single ticker that owns every node has no such race; the cost is up to 100 ms of delay before a line appears, and actions shorter than that (most cache hits) never get one.
- **Printing each action's output in its own line under the tree, or streaming it live**: [0100](0100-sindri-action-output-replay.md) already rejected interleaved live output; blocks printed above the tree keep its decision.
- **Keeping the tree during `sindri run` targets**: they inherit the terminal and may draw on it themselves; holding the stderr lock for their lifetime would hide the tree anyway and block Sindri's own writes.

## Consequences

- The scheduler has an event stream with a stable contract that #502 consumes without touching the scheduler again; `Outcome` moved to `events.zig`.
- On a terminal, `build`, `run`, `test` and `sync` show the tree from 200 ms on. Every flush of Sindri's writers then takes the stderr lock; it is uncontended except against a frame being drawn.
- Lines appear up to 100 ms late and elapsed time is accurate to that tick.
- A frame drawn between two writes of a main-thread message longer than its 64 KiB buffer, or of a worker block the terminal accepted only in part, can erase a partial line; messages are flushed whole, so neither normally happens.
- A nested build (`sync` building a resolver) shows only the `sync` phase.

## Links

- [#517](https://github.com/mimiskelda/hoddmimir/issues/517), #502; decisions [0097](0097-sindri-keep-going.md), [0100](0100-sindri-action-output-replay.md), [0101](0101-sindri-test-command.md), [0103](0103-sindri-flaky-test-attempts.md).
- `apps/sindri/src/engine/events.zig`, `progress.zig`, `scheduler.zig`, `pipeline.zig`, `process_group.zig`; `src/cli/main.zig`.
- [`apps/sindri/README.md`, "Progress"](../../apps/sindri/README.md#progress).
