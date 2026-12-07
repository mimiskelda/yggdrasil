# 0230. A replayed action-output stream holds the stderr lock for the whole block

- Status: Accepted
- Date: 2026-12-07

## Context

Sindri's workers share one unbuffered stderr writer, `progress.LockedWriter`, which takes the process's stderr lock (`Io.lockStderr`) for each write. An action's output of up to 64 KiB is written as one block, so it arrives whole. Larger output is replayed from its CAS blob in 16 KiB chunks (`scheduler.writeActionOutputStreams`, `Stream.forEachChunk`), and each chunk took the lock on its own. The scheduler's `state.mutex` kept other actions' output out of the gap between two chunks, but executor and remote-cache warnings (`SandboxExecutor.warnFallbackOnce`, `CachingExecutor.warn`) write without it, so a warning could land between two chunks, even in the middle of a line (hoddmimir issue 713).

## Decision

`writeActionOutputStreams` takes the stderr lock once, before the block's header, and keeps it until the last stream's final newline. The lock is reentrant per thread, so the `LockedWriter` writes inside the block take it again without blocking. The stream is still read in bounded 16 KiB chunks, so memory use does not grow with the output's size.

No new lock order arises. The block was already written while holding `state.mutex`, and every write of it already took the stderr lock, so the order `state.mutex`, then stderr already existed. Nothing that holds the stderr lock waits for `state.mutex`: warnings, the external-hash-mismatch message and `std.Progress`'s redraw thread take only the stderr lock.

## Alternatives rejected

- Making warnings take `state.mutex`: the executors do not know the scheduler, and code outside the scheduler that writes to stderr would still be unordered with the block.
- Reading the whole stream into memory and writing it in one write: memory would grow with the output, which the chunked replay exists to avoid.

## Consequences

A warning raised while a large block is replayed waits until the block ends, and the progress tree's redraw pauses for the same time; replay is bounded by disk read speed. Output written to a writer other than stderr also holds the stderr lock while it is replayed; Sindri passes only stderr as the action-output writer.

## Links

- hoddmimir issue 713
- `apps/sindri/src/engine/scheduler.zig`, `writeActionOutputStreams`
