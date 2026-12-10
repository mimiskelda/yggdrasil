# Sindri's pure planning and keying code lives in its own files

- Status: Accepted
- Date: 2026-12-09

## Context

An automated review of `apps/sindri` (tracker issue HM-212) found pure planning and keying code in the same files as the I/O that uses it: `engine/toolchains.zig` (the `Platform` type and toolchain digests beside installs, downloads and `PATH` probing), `engine/plugin_store.zig` (the store protocol codec and plan checks beside HTTP fetches, archive extraction and Wasmtime), `engine/scheduler.zig` (the action graph and lock table beside the thread pool, the CAS and log files), `rule_host/rule_cache.zig` (cache keys beside `zig version`, `zig build-exe` and disk caches) and `engine/pipeline.zig`. Modules that needed only a value type imported the whole I/O shell: `execution_platform.zig` and `remote/caching_executor.zig` imported `toolchains.zig` for `Platform`, and `keep_going.zig` and `test_report.zig` imported `scheduler.zig` for `ScheduledAction`. The import cycles the review blamed on this were already gone after [2026-12-09-sindri-source-layers](2026-12-09-sindri-source-layers.md).

## Decision

Pure cores move into their own files beside their I/O shell, as `sync.zig`/`sync_runner.zig` and `affected.zig`/`selection.zig` already do. Code was moved, not rewritten:

- `engine/toolchain_key.zig`: `Platform`, the mount and store names, and the toolchain, plugin store, lock file and `rule_scripts` digests.
- `engine/schedule_graph.zig`: `ScheduledAction`, `FailedAttempt`, the action graph, the lock table, the ready queue and the pure ready selection `takeReady`.
- `engine/plugin_store_protocol.zig`: the store protocol's limits, request and reply types, `parseReply`, `checkPlan`, `isSafePath` and `parseIntegrity`; it now owns the protocol version, the archive `Pin` and the extraction marker name, which `plugin.zig`, `package_store.zig` and `externals.zig` take from it.
- `rule_host/rule_keys.zig`: the rule compile, eval and module cache keys and the remote rule key; `queryZigVersion` moved to `rule_host/zig_version.zig`.

Each shell re-exports what it moved, so its importers did not change; importers that need only the pure part import it directly. A pure core imports only `std` and pure modules of its layer or below, never an I/O shell.

## Alternatives rejected

- Moving `Mount`, `applyEnv` and the remote launcher out of `toolchains.zig`: `Mount` holds a `*Set` to compute its tree digest on demand, so splitting it changes the interface that `remote/` implements; tracker issue HM-265 owns the `remote`/`engine` split.
- Splitting `pipeline.zig` here: tracker issue HM-214 splits it into phases.

## Consequences

- The pure cores test without an `Io`, a store or a thread pool.
- Re-exports keep one name for each moved declaration in its old place; new code imports the pure file.

## Links

- Tracker issues HM-212 (this change), HM-214 and HM-265.
- [2026-12-09-sindri-source-layers](2026-12-09-sindri-source-layers.md).
