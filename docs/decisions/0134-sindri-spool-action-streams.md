# 0134. Sindri spools captured action streams to disk past 64 KiB

- Status: Accepted
- Date: 2026-12-02

## Context

`process_group.run` read an action's stdout and stderr into memory until the action exited, so a noisy action made Sindri hold all of its output, once per parallel action. The replay of [0100](0100-sindri-action-output-replay.md) and the failure report then read each stream whole again, from the CAS or the recorded failure. [0126](0126-typed-command-construction.md) drops the Bun, Rust and Zig rules' log files, so test runners' full output now reaches Sindri's captured streams, and needs bounded memory first.

## Decision

- **Memory first, spool past 64 KiB.** `process_group.runCaptured` reads both pipes with one `Io.Batch` and keeps up to 64 KiB of each stream in memory. Past that, the stream continues in a spool file written in 64 KiB pieces and hashed as it is written. The common, small case does exactly what it did before: no file, no extra pass; its measured cost is the same as before, within noise (median spawn-to-exit for an action writing a line to each stream: 4.13 ms before, 4.09 ms after, 400 interleaved runs each, ReleaseFast, on a loaded macOS host).
- **Unlinked spool files.** A spool file is created in `.sindri/cas/tmp/` and unlinked at once; Sindri keeps only the descriptor. It disappears when the descriptor is closed or Sindri exits however it exits (success, failure, timeout, Ctrl-C, SIGKILL), so there is no cleanup path to get wrong. The child never sees it (close-on-exec).
- **Into the CAS by copy.** On success the executor copies a spooled stream into the CAS with the digest computed while spooling (`LocalCas.putOpenFile`), skipping the copy when the blob exists. An unlinked file cannot be renamed into place, so this costs one extra write of large streams only. A failed action's streams go to its report and never to the CAS, where nothing would reference them.
- **Readers stream.** A failed action's `ActionFailure` holds a spooled stream as its open file. The printed report reads the last `max_bytes + 1` bytes of each stream (`tail` of that window equals `tail` of the whole stream), and the `.sindri/logs/` file is written by streaming the stream through an indenter that renders exactly what the in-memory renderer did. The replay reads a stream of up to 64 KiB into memory and writes the block whole, as before; a larger stream is copied from its CAS blob in chunks while the output lock is held.
- **No cap.** Full output is kept and nothing is truncated or dropped; only the printed failure report shows a tail, as before. The memory bound is per stream (about 64 KiB plus read slack; 216 KB peak for two 40 MiB streams in the test). Disk use grows with the output, as memory did before.
- **Ordering is unchanged.** stdout and stderr come through separate pipes, so their interleaving within an action was never kept and still is not: a block shows all of stdout, then all of stderr. Parallel actions never interleave within a block.

## Alternatives rejected

- Spool every stream to a file: every action would pay a file create and unlink, on the hot path, for output that is almost always a few bytes.
- Name the spool file in `cas/tmp` and rename it into `blobs/` (no copy): a Sindri killed mid-action leaves the file behind, and something must sweep it.
- A temporary directory outside the store: may sit on another file system, and the store's tmp directory already exists and is Sindri's.
- Replay a large stream outside the output lock: parallel actions' blocks would interleave, which 0100 rules out. Holding the lock delays only other actions' output and bookkeeping while a rare, large stream prints.
- Cap captured output: a large failing test run must stay fully available, and a cap is an owner decision nobody asked for.

## Consequences

- An action may print any amount of output with bounded memory, which the rule migrations of 0126 rely on.
- `--ci` still builds the untruncated failure report in memory, because it is printed through the `Diagnostic`; that happens once per failed action, after it ran, not per running action.
- `sindri test` run steps and other run targets that capture output (`RunOptions.capture_output`) still keep it in memory through `process_group.run`; they are not actions and do not go to the CAS.
- Remote execution and the remote cache are unchanged: streams still go to and come from the CAS as blobs.

## Links

- Issue #639; decisions [0100](0100-sindri-action-output-replay.md), [0126](0126-typed-command-construction.md).
- `apps/sindri/src/engine/process_group.zig` (`runCaptured`), `apps/sindri/src/engine/captured_stream.zig`, `apps/sindri/src/engine/failure_report.zig`, `apps/sindri/src/engine/scheduler.zig` (`Streams`), `apps/sindri/src/cas/local_cas.zig` (`putOpenFile`).
- `apps/sindri/README.md`, "Action output" and "Failed actions".
