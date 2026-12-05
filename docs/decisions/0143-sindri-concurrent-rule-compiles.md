# 0143. Sindri compiles a run's missing rules concurrently before analysis

- Status: Accepted
- Date: 2026-12-03

## Context

With a cold rule cache, analysis compiled each Roc rule the first time a target reached it: `roc build --target=wasm32` (about 1–3 s per rule, single-threaded), then, at the rule's first evaluation, a Cranelift compile of its Wasm (about 50 ms). One after another, they made up nearly all of `analysis_ms`: 27.2 s of 27.8 s for 20 rules in CI (#522), and 94.6 s of 97.4 s for the repository's 44 rules on an 8-core Mac. [0141](0141-sindri-compiled-rules-in-the-remote-cache.md) and [0142](0142-sindri-prefetch-compiled-rules.md) take rules from the remote cache, so the cost remains when rules change or the remote is cold, in fresh worktrees, on every edit under `rules_dir`, and wherever there is no remote cache.

## Decision

- Before analysis, on every build (with or without a remote cache), the pipeline takes the run's rules (`usedRulePaths`), lets `prefetchRemote` take the remote's, then calls `RuleEngine.compileRules`. It runs `roc build` for every rule that neither the process nor the local cache has, and a Cranelift compile for every used rule whose module is neither loaded nor in `<store>/cache/modules`. Up to `--jobs` (default: the CPU count) run at once on `Io.Group.concurrent` tasks plus the calling thread, the same pattern as the prefetch.
- Both stages are safe to run in parallel. `roc build` gets its own temporary output (`LocalCas.nextTempName`) and only reads the rules and the platform host object, which the `./sindri` launcher builds atomically before Sindri starts. roc's own cache (`~/.cache/roc`) is already shared by concurrent Sindri processes; 16 rules built 8 at a time against one empty roc cache gave byte-identical Wasm to a serial build. Wasmtime's engine compiles modules on any thread. `LocalCas.putBytes` was already called from the scheduler's workers.
- Workers only read the engine. Results are applied on the calling thread in input order, as a serial compile would apply them: the compile index entry, the remote upload under 0141's policy (`storeFn`, unchanged), `compiled`, the module and its serialized copy, and the counters. Counters and cache keys are those of the serial path.
- A `roc` failure is recorded with its diagnostic; `compileRule` reports exactly that diagnostic, for that rule, when analysis reaches it, so a failing rule fails the build as before. Any other failure is left for `compileRule` to meet again. Rules the run selects but analysis never reaches (an earlier target fails) are compiled anyway.
- Cranelift time of a run's rules now counts in `rule_compile_ms` instead of `rule_eval_ms`. A `rule_compile_all` trace span covers the step.

### Measurements

Local, darwin arm64, 8 cores, `build //...` of this repository (44 rules, 41 modules) with `<store>/cache/{rules,eval,modules}` deleted before each run, actions cached and no remote cache, base and head alternating. Other sessions loaded the machine (load average 8 to 59), so single runs vary widely.

| Run | `analysis_ms` | `rule_compile_ms` | `rule_eval_ms` |
| --- | --- | --- | --- |
| Base | 97 384 · 133 868 · 112 596 · 194 577 | 94 650 · 131 012 · 109 762 · 191 151 | 2 354 · 2 740 · 2 713 · 3 385 |
| Head | 38 819 · 32 710 · 61 555 · 49 521 | 38 524 · 32 555 · 61 431 · 49 408 | 95 · 51 · 86 · 74 |
| Head, `-j 1` | 164 704 | 164 536 | 70 |

Counters were identical in every run (44 compile misses, 41 module compiles, 260–261 evaluation misses), and the rules index after `-j 1` was byte-identical to the one after 8 jobs.

## Alternatives rejected

- **Compiling as analysis reaches each rule, on a background pool:** analysis needs each rule's Wasm before it can go on, so it would mostly wait anyway; the run's rules are known after loading.
- **Replaying a failure by compiling the rule again in `compileRule`:** costs another `roc build` on every failing edit of a rule; the recorded diagnostic is the same text.
- **Uploading from the workers:** the uploads are few and small, and the calling thread keeps 0141's policy path unchanged.

## Consequences

- A cold rule cache costs about the slowest `roc build` times rules ÷ cores instead of their sum; on 4 vCPU CI runners that is the issue's 20–30 s per cold job.
- A cold-local, warm-remote CI job also gains: its rules' Cranelift compiles (about 50 ms each) now run in parallel.
- A warm build reads each used rule's module index entry once more (one small file per rule).
- With `--jobs`, rule compiles respect the same limit as actions.

## Links

- #522, #738; decisions [0141](0141-sindri-compiled-rules-in-the-remote-cache.md), [0142](0142-sindri-prefetch-compiled-rules.md).
- `apps/sindri/src/roc_host/rule_cache.zig` (`compileRules`), `apps/sindri/src/engine/pipeline.zig`.
