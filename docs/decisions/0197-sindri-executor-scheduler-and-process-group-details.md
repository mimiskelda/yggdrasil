# 0197. Sindri executor, scheduler and process group details

- Status: Accepted
- Date: 2026-12-04

## Context

Decision 0160 removes code comments. Several comments in `apps/sindri/src/engine/` (`executor.zig`, `scheduler.zig`, `process_group.zig`) recorded choices that the code cannot show and that no decision record or README held. `apps/sindri/README.md` and decisions 0030, 0097, 0100, 0102, 0103, 0105, 0110, 0111, 0112, 0134, 0135 and 0159 already hold the rest: the sandbox path, the host environment never inherited, `--unshare-net` and its fallback, timeouts and process groups, the toolchain mount and `PATH`, output symlinks, `requires-network`, the `ZIG_PROGRESS` hand-off, retries bypassing caches, the cache order, lazy toolchain installs, `--keep-going`, incompatible actions, action output replay, spooled streams and execution platforms.

## Decision

### Executor

- **When an input is copied, not linked.** An input is hard-linked from its CAS blob only when it is materialized read-only and is not executable. CAS blobs are stored without the executable bit, so an executable input is copied: setting `+x` on the link would change the shared blob inode. A failed link (another filesystem) also falls back to a copy.
- **Replacing a file in `sindri-out/`.** Another process may be reading the destination (a test reading `sindri-out/`, or a second Sindri run in the same workspace). It must see the old file or the new one, never a missing or half-written one, so the new file is written beside it and renamed over it. The temporary name is also removed after the rename, because renaming a hard link over another link to the same blob succeeds without removing the source.
- **Sandbox cleanup.** Read-only files inside a sandbox need no chmod before they are deleted: unlinking needs only a writable parent, and every directory Sindri created is writable; `deleteTreeForce` restores the write bit on read-only subdirectories.
- **The fallback warning is printed once per executor**, not once per action, when `bwrap` is unavailable.

### Scheduler

- **Deterministic order.** The initial ready queue is seeded in action index order and popped first-in first-out, so actions start in the same waves on every run. The free worker slots are a stack popped from its end, so the lowest free slot is reused first.
- **Output blocks.** A successful action's output block is formatted outside the lock and written whole under it. A stream large enough to be an open blob is instead copied from the blob under the lock, in bounded chunks, so memory stays bounded and blocks still never interleave.
- **A quiet action reads nothing.** An empty stdout or stderr digest is never read from `LocalCas`, so a warm build of actions that print nothing reads no blobs for output. A stream up to the inline limit is read into memory; a larger one stays an open blob.
- **Releasing a slot is uncancelable**, so a canceled group still frees the slot and wakes the dispatcher.
- **Incompatible actions touch no cache.** Actions skipped by `--skip-incompatible`, and their dependents, end `incompatible` before any action starts, so none is looked up in or written to a cache.

### Process group

- **Signals go to an unreaped child only.** A reaped pid may already belong to another process or lead another action's group. The child is waited for with `waitid(WEXITED | WNOWAIT)`, which leaves it a zombie until `Child.wait` reaps it, so its pid and group cannot be reused while the watchdog may still signal them. That wait is not a cancelation point; the watchdog bounds it.
- **Streams are read together.** All captured streams are polled at once, so a child blocked writing one pipe never deadlocks against a read of the other.
- **The interrupt handler is async-signal-safe** (atomic loads and `kill` only). After killing the live groups it lets the signal terminate Sindri as it would have without the handler.

## Alternatives rejected

- Hard-linking executable inputs and setting `+x` on the link: changes the shared CAS blob.
- Writing a `sindri-out/` file in place: a concurrent reader could see it missing or half-written.
- Reaping the child with a plain `wait` before signalling its group: the pid could be reused.
- Rationale not recorded for the others.

## Consequences

- Executable inputs cost a copy.
- Action start order and slot numbers in the progress tree are stable between runs.
- The `waitid` flags are declared by hand because the pinned Zig standard library lacks them on macOS (#981).

## Links

- #894, #882; decisions [0030](0030-sindri-action-timeouts.md), [0100](0100-sindri-action-output-replay.md), [0112](0112-sindri-shared-local-store.md), [0134](0134-sindri-spool-action-streams.md), [0159](0159-sindri-execution-platforms.md), [0160](0160-no-code-comments.md).
- `apps/sindri/src/engine/executor.zig`, `scheduler.zig`, `process_group.zig`.
