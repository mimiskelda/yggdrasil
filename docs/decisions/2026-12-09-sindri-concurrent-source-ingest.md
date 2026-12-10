# Sindri ingests a build's sources concurrently before analysis; the Wasm host stays per call

- Status: Accepted
- Date: 2026-12-09

## Context

An automated review of Sindri (tracker issue HM-207) reported three costs in analysis: every target's sources are stat-checked, hashed and stored one after another inside the depth-first `evalTarget` walk (`apps/sindri/src/engine/pipeline.zig`); `WasmHost.callEntry` creates a store and a linker, defines the imports and instantiates the module on every rule evaluation and plugin round; and `pipeline`, `selection`, `sync_runner`, `pin` and each plugin store fill create their own `wasm_engine_t`. It suggested ingesting the sources in parallel before analysis, caching a `wasmtime_instance_pre_t` per module, and sharing one `WasmHost` per invocation.

Each was measured on an Apple Silicon Mac with the benchmark fixture (`apps/sindri/bench`, 3,000 targets, 1,500 source files, seed 1); the machine was shared with other builds, so the numbers spread widely.

- **Sources.** `ingest_srcs` took 26 to 50 ms on a warm build (every source in the stat cache), 70 to 230 ms with the stat cache deleted but the blobs in the store, and 430 to 850 ms on a fresh store (`SINDRI_CACHE_DIR` empty, as on a fresh CI runner), out of 2.5 to 5.7 s of analysis. The files are small; the time is the system calls per file (stat, open, read, and on a fresh store writing and renaming the blob), not SHA-256. This repository has about 2,900 files and 8 MB of sources.
- **Pre-linking.** [`2026-12-07-sindri-wasm-prelink-and-memo-hit-decoding`](2026-12-07-sindri-wasm-prelink-and-memo-hit-decoding.md) measured it for the Roc rules and rejected it. Measured again with a compiled Zig rule (`libs/zig/build-rules`) and the Wasmtime library Sindri links: store, linker and instantiation took 21.1 to 21.9 µs per call, against 20.2 to 20.8 µs with an instance pre-linked once, about 1 µs per call or 3 ms over the fixture's 3,000 evaluations (`rule-change-analysis` takes 1.3 s, `rule_eval` 390 ms).
- **Engines.** `wasm_engine_new` took 0.7 ms the first time in a process and 4 to 30 µs after that. A command creates at most a few engines, and they load different modules (rules, affected plugins, sync plugins, store plugins), so sharing one would not save a module load either.

## Decision

- **Ingest every analyzed source concurrently first.** Before the first target is analyzed, the pipeline collects the sources of every target reachable from the roots and `SourceCache.prefetchWithin` ingests the distinct ones on up to `--jobs` (default: the CPU count) workers. A worker does what `ingestWithin` did before it touched the cache: the containment checks (the set of directories already checked is shared under a mutex), the stat, the stat-cache check and, when that cannot vouch for the file, `LocalCas.putFile`, which was already safe to call concurrently. The results are then recorded in the stat cache and the run's memo one by one, in the same code `ingestWithin` uses, so the cache file, the counters and the digests are those of a serial run. A source that fails in a worker (missing, outside the workspace, unreadable) is not recorded; the target's own `ingestWithin` meets the failure again and reports it with the target's name, as before.
- Measured against its merge base on the same machine (8 CPUs), the two binaries alternating run by run: `ingest_srcs` fell from 40 to 19 ms on `warm-noop-build` (wall time −7.9%, 7 runs), from 36 to 18 ms on `rebuild-one-source` and from 43 to 20 ms on `rule-change-analysis`, with identical counters; on a fresh store it fell from 210–280 ms to 75–96 ms (3 runs each).
- **Keep the Wasm host as it is.** Neither pre-linked modules nor a shared engine.

## Alternatives rejected

- **Parallel rule evaluation.** `rule_eval` is a larger cost than ingestion on a cold run, but evaluation order feeds providers from deps to dependents and the rule engine and its memo are single-threaded; it is a larger change than this finding asked for.
- **Pre-linking or sharing engines.** About 1 µs per evaluation and well under a millisecond per command, against a cache keyed by module that must follow every module deletion, and a host whose lifetime crosses commands that load different modules.

## Consequences

- `ingest_srcs` now includes the concurrent pass, which also appears in `--trace` as the `ingest_srcs_all` phase span.
- A source of a target that a failing earlier target stops the run before reaching is still hashed into the store; nothing else changes.

## Links

- Tracker issue HM-207 (section 1.8 of the review)
- [`2026-12-07-sindri-wasm-prelink-and-memo-hit-decoding`](2026-12-07-sindri-wasm-prelink-and-memo-hit-decoding.md)
- `apps/sindri/README.md`, "Profiling", "Tracing" and "Benchmarks"
