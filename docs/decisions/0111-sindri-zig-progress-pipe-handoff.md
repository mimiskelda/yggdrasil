# 0111. A local action's `ZIG_PROGRESS` pipe is handed to the ticker, which relays its packets and stays the only owner of the tree's nodes

- Status: Accepted
- Date: 2026-12-01

## Context

Slice 2 of the live progress tree ([0105](0105-sindri-live-progress-tree.md), "Slice 2", [#531](https://github.com/mimiskelda/hoddmimir/issues/531)) grafts the trees of `zig build` and `zig cc` under their action's line through `ZIG_PROGRESS`. 0105 planned it as: the worker creates the action's `std.Progress` node itself (a lock-free `Node.start`), hands it to the executor, and the executor spawns the child with that node the way `std.process` does for `progress_node`. It noted that the ticker, which renames each line every 100 ms for its elapsed time, would then rename nodes it no longer owns, and that the ownership needed reworking.

In the pinned Zig 0.17.1 a node's IPC link is just a pipe's read end stored on the node (`Node.setIpcFile`), which `std.Progress` reads every frame and closes when the node ends. The node does not need to exist when the child starts: a child waits 200 ms before its first report, and the pipe holds what it writes until then.

Trying it on a terminal showed three things:

- `std.Progress` mounts a child's root in place of the node. On a frame without a new packet it shows the node as it was on the previous frame, name included, so a line whose child never reports (Bun, Cargo) or has stopped reporting keeps the name it had when the pipe was attached: its elapsed time freezes.
- The `zig build` driver of 0.17.1 reports while it compiles the build runner, then starts the runner without `ZIG_PROGRESS` (the runner draws on a terminal itself, or nothing). With the runner cached, as in Sindri's seeded `zig_test` actions, `zig build` sends nothing; on a cold cache its last packet (`LLVM Emit Object`) would stay on the line while the tests run.
- `zig cc` (under Cargo, and the `zig-cc-runtime` action) and the other compiler commands report until they exit.

## Decision

- The ticker keeps owning every node (start, rename, end), as in slice 1. Workers still never call `std.Progress`.
- The local executor (`SandboxExecutor`) makes the pipe itself when the tree is drawn: close-on-exec and non-blocking like `std.process`'s, with the Linux pipe size `std.process` sets. The child inherits the write end (`process_group.run`'s `inherit_fd`), and Sindri closes its copy once the child started.
- `std.process.spawn` removes `ZIG_PROGRESS` from the environment it is given unless it made the pipe itself, so the variable is set past it, never in the action's environment: bwrap sets it inside the sandbox (`--setenv ZIG_PROGRESS <fd>`; bwrap passes inherited descriptors through), and the macOS temp-dir sandbox and Linux without bwrap start the action through `/usr/bin/env ZIG_PROGRESS=<fd>`.
- The read end goes to the ticker through the action's slot: one 64-bit atomic holds the slot's run counter and the descriptor (`progress.ChildPipe`). The worker `offer`s it before the spawn; the ticker `take`s it with a compare-and-swap only for the run its line shows. When the process has exited the worker `reclaim`s it with a compare-and-swap; if the ticker has not taken it (the action ended before its line was drawn), the worker closes it. Exactly one side wins each descriptor, and none waits for the other.
- The ticker relays rather than attaching the child's pipe: each tick it reads what the child sent (one non-blocking `read`), keeps the last complete packet, clears its root's name and writes it to a second pipe whose read end is the line node's IPC file, made at the child's first packet. A packet goes out every tick, so `std.Progress` mounts one on every frame and the line's name, with its elapsed time, stays current; the child's root counts show before it (`[4] //:zig-cc-runtime#0 27s`). After 500 ms without a packet it sends a root-only packet, which drops the subtree. A line whose child never reports gets no relay and is renamed as in slice 1. Framing follows `std.Progress`'s packet layout; a count out of range, or a full buffer without a complete packet, drops what was read.
- The pipe is made for every local action while the tree is drawn, whatever its tool: Bun and Cargo never write to it and keep showing name and elapsed time. The remote executor ignores it; `--remote-cache` actions run locally and get it.
- A test against the toolchain's `zig` (on `PATH` in the cached `//apps/sindri:test` action) parses its packets in the layout `std.Progress` serializes and checks that a child node sits directly under an unnamed root, which is what the line keeps its own name with. A second test runs an action through `SandboxExecutor` (bwrap on Linux) and reads what it wrote to the pipe.

## Alternatives rejected

- **Attaching the child's pipe to the line node directly** (`setIpcFile` on the taken descriptor): the elapsed time freezes for every action whose child does not report, and a stale subtree stays after `zig build`'s driver stops reporting.
- **Attaching it to an unnamed child node under the line**: the line keeps its name, but every action gets an empty `└─` line, and the stale subtree stays.
- **Mirroring the child's nodes as Sindri's own `std.Progress` nodes**: it would match nodes between packets and start, rename and end them, which is what `std.Progress`'s IPC graft already does from a relayed packet.
- **The worker starts the line's node and hands it to the executor** (0105's plan): the ticker's rename of an ended node would land on whatever action reused its index, and a fix needs either a lock between worker and ticker or the worker ending nodes only when the ticker agrees, which is the hand-off above with more states.
- **Spawning through `std.process`'s `progress_node`**: it needs the node at spawn time, so the same ownership problem.
- **Creating the pipe only for `zig` actions**: an action's tool is not known from its command line (a shell script or `zig build` wrapper), and a pipe costs two descriptors next to a process spawn.
- **Adding `ZIG_PROGRESS` to the spawn environment**: `std.process.spawn` drops it. Spawning without `std.process` to keep it would duplicate the fork/`posix_spawn` code for one variable; `env` costs one `exec` per action, only while the tree is drawn.

## Consequences

- No new lock or terminal write on a worker: one pipe, a `fcntl` on Linux, two atomic operations and, outside bwrap, an `env` exec per locally executed action, and only while the tree is drawn. The ticker does one `read` per running local action and tick, and a `write` per reporting one; its packet buffers (2 × 16 KiB per line) are static. Without the tree (stderr not a terminal, `--ci`, `--no-progress`, `SINDRI_NO_PROGRESS`) nothing changes but a null check.
- The variable is not in the action's environment, so neither the action key nor the cached result changes; a cache hit shows no subtree. Tools that read `ZIG_PROGRESS` behave as under `zig build`; the Zig test runner's and compiler's output does not depend on it.
- A subtree appears from the first tick after the child's first report (about 200 to 300 ms in) and goes 500 ms after its last.
- `zig build` actions (`zig_test`, `zig_compile`) show a subtree only while `zig build` compiles its build runner, which their seeded caches usually hold already; their steps would need the driver to pass `ZIG_PROGRESS` to the runner. `zig cc` under Cargo and in `zig-cc-runtime` shows its tree. Several `zig cc` processes writing at once share the pipe; the line shows whichever packet came last, and a packet split between two writers loses the framing until the next one is dropped.
- The wire format is `std.Progress`'s and may change with any Zig version; the toolchain test fails on such a change when the pin moves.

## Links

- [#531](https://github.com/mimiskelda/hoddmimir/issues/531), [#517](https://github.com/mimiskelda/hoddmimir/issues/517); decisions [0100](0100-sindri-action-output-replay.md), [0102](0102-fixed-toolchain-mount-path.md), [0105](0105-sindri-live-progress-tree.md).
- `apps/sindri/src/engine/progress.zig`, `executor.zig`, `process_group.zig`, `scheduler.zig`.
- [`apps/sindri/README.md`, "Progress"](../../apps/sindri/README.md#progress).
