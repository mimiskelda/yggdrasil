# 0142. Sindri prefetches a run's compiled rules from the remote cache concurrently

- Status: Accepted
- Date: 2026-12-03

## Context

[Decision 0141](0141-sindri-compiled-rules-in-the-remote-cache.md) put compiled rule Wasm in the remote cache. Analysis asked for each rule as it reached it, so a cold local store paid one `GetActionResult` plus one blob read per rule, one after another. In CI against Draupnir, that came to about 0.5 s per rule: `rule_compile_ms` 920 + 7 368 + 7 560 = 15.8 s per checks job (run 47165350889, 34 rules) (#738). 0141 had rejected prefetching as unmeasured. This measurement is the need it asked for.

## Decision

- Before analysis, with a remote cache, the pipeline collects the distinct rules used by the targets it will evaluate and their dependencies (`usedRulePaths`). It resolves them to paths the same way analysis does. `RuleEngine.prefetchRemote` computes each rule's compile key, skips the rules the local index already has, and looks the rest up through the same `RemoteRules.fetchFn` (`CachingExecutor.fetchOutput`). Up to 16 lookups run at once on `Io.Group.concurrent` tasks. The calling thread runs one as well, so a run still makes progress if no task can be spawned.
- Results are applied on the calling thread. A hit is validated as Wasm, indexed and recorded for `compileRule`. A miss, or an entry that is not valid Wasm, is recorded too, so `compileRule` compiles it without asking again. A rule whose source cannot be read is skipped, and analysis reports it as before.
- The prefetch time counts toward `rule_compile_ms` and appears as a `rule_prefetch` trace span.
- Policy and trust are unchanged from 0141. Every lookup goes through `CachingExecutor`, whose state is atomic: a failure warns once and counts as a miss, three failures in a row turn the cache off, and a rate limit pauses it. `CacheClient` and `LocalCas` were already called from the scheduler's concurrent workers. Each concurrent request takes its own handle from the libcurl pool ([0140](0140-sindri-curl-handle-pool.md)), which hands out and parks handles atomically. Draupnir rate-limits only `FindMissingBlobs` per token, and a lookup never calls it.
- Without a remote cache nothing changes: no prefetch, no extra reads. Selection and `--affected` are untouched.

### Measurements

CI, Linux x64, `checks / checks` against Draupnir with a warm remote and an empty runner store (run 47172886245):

| Run | `rule_compile_ms` per step | Total | Remote hits | `roc build`s |
| --- | --- | --- | --- | --- |
| Before (47165350889) | 920 + 7 368 + 7 560 | 15.8 s | 34 | 0 |
| After (47172886245) | 438 + 628 + 498 | **1.56 s** | 34 | 0 |

Locally, `build //...` on darwin arm64 (ReleaseFast) used Draupnir on Miniflare through the read-only token. The action cache was warm, and `<store>/cache/{rules,modules,eval}` and the rules' Wasm blobs had been deleted. Runs alternated between the two binaries, with load average 5 to 13. `rule_compile_ms` went from 232, 223 and 257 to 116, 133 and 147, with 43 remote hits and no `roc build` in every run. Local round trips are short, so the gain shows mainly in CI.

## Alternatives rejected

- **One round of `GetActionResult`s, then one `BatchReadBlobs` for every Wasm** (#738's other option): it saves at most one round trip over concurrent per-rule `fetchOutput` calls, and it needs a second fetch path in `CachingExecutor` with its own failure handling. The concurrent version already reaches the 1-2 s goal.
- **Prefetching every rule under `rules_dir`:** a run would fetch rules it never evaluates. The rules of the selected closure are known after loading.
- **Also compiling the misses concurrently (#522):** a separate change with its own diagnostics and CPU bound. It is left to #522. `prefetchRemote` records which rules missed, which is where a concurrent compile would start.

## Consequences

- A warm-remote, cold-local CI checks job spends about 1.5 s on rules instead of about 16 s.
- A selected rule that analysis never reaches, for example because an earlier target fails, is still fetched.
- Two rules whose Wasm is identical can download the blob twice when both are fetched at the same time (41 downloads instead of 40 locally).
- With a broken cache, up to 16 lookups may fail at once before the third consecutive failure turns it off. They still produce one warning.

## Links

- #738, #521, #522; decisions [0141](0141-sindri-compiled-rules-in-the-remote-cache.md), [0140](0140-sindri-curl-handle-pool.md).
- `apps/sindri/src/roc_host/rule_cache.zig` (`prefetchRemote`), `apps/sindri/src/engine/pipeline.zig` (`usedRulePaths`).
