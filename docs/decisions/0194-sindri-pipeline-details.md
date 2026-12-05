# 0194. Sindri pipeline details: run step environment, action indices of targets without actions, ownership order, best-effort caches

- Status: Accepted
- Date: 2026-12-04

## Context

The code comments of `apps/sindri/src/engine/pipeline.zig` recorded several choices that neither `apps/sindri/README.md` nor an earlier record ([0097](0097-sindri-keep-going.md), [0101](0101-sindri-test-command.md), [0109](0109-sindri-rule-declared-providers.md), [0114](0114-sindri-built-in-behaviours.md), [0141](0141-sindri-compiled-rules-in-the-remote-cache.md), [0159](0159-sindri-execution-platforms.md)) states. Decision [0160](0160-no-code-comments.md) removes code comments, so they are written down here.

## Decision

1. **Run step environment** (`runOne`). A run step gets `SINDRI_CACHE_DIR` set to this process's store, because a Sindri it starts may not see `CI` or `HOME` and would otherwise pick another store. Its requested toolchains run in place from `<store>/toolchains/<digest>`, ahead of any passed-through host `PATH`. A bare `argv[0]` of the entrypoint is resolved on the child's `PATH`, because std's spawn would search Sindri's own.
2. **Targets without actions** (`evalTarget`). A target without actions can still hand its deps' outputs on (a filegroup, an alias), so its action indices are the union of its deps' (`unionIndices`), and what depends on it waits for whatever its deps wait for. When one list already holds the whole union it is returned as is, so chains of targets without actions, and diamonds over them, share one slice.
3. **Toolchains at analysis.** Unknown toolchains, or ones not pinned for the execution platform, fail at analysis, before anything runs. An action that cannot run on the execution platform, or a run step that cannot run on the host, resolves none; it is reported as incompatible after analysis instead. The incompatible check is skipped, allocating nothing, when the build executes on the target platform and, for run steps, the target platform is the host.
4. **Remote cache executor before analysis.** The remote cache serves compiled rules during analysis as well as actions afterwards, so its executor exists before analysis. The sandbox it wraps is created only once analysis succeeds; until then nothing calls it.
5. **Ownership order.** Everything a result returns is allocated before the build's arena is copied into it, since allocations after the copy would not be tracked by the returned arena and would leak. A target's rule output is stored in `rule_outputs` last, since once the map owns it a later failure would free it twice.
6. **Run-blocked prediction.** Before `sindri run` runs anything, the steps that an incompatible build or run step blocks are computed with their own memo: `runTarget`'s memo records run outcomes, which a prediction must not precede.
7. **Best-effort caches.** Persisting the rule evaluation memo and saving the source stat cache ignore failures: they only make later runs cheaper.
8. **Missing rule message.** When `<rules_dir>/<rule>.roc` does not exist and `rules_dir` starts with `..`, the error shows the resolved absolute path, since a path of `../..` alone is hard to place; otherwise it shows the path as written under `rules_dir` (relative to the workspace root, or absolute when `rules_dir` is).

## Alternatives rejected

- None recorded.

## Consequences

- A Sindri started by a run step shares the parent's store even without `HOME` or `CI`.
- Changing the order of the ownership steps can leak or double-free memory.

## Links

- Issue #887 (comment removal in `apps/sindri/src/engine/pipeline.zig`), epic #882.
- `apps/sindri/src/engine/pipeline.zig`.
