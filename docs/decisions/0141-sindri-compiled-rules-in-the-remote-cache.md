# 0141. Sindri shares compiled rule Wasm through the remote cache; native modules stay local

- Status: Accepted
- Date: 2026-12-03

## Context

Every CI checks job compiled every Roc build rule it used from scratch: 9.8 to 48.6 s of `rule_compile_ms` per job (#521), and a build-rules change once ran the "Affected checks" step into its 15-minute timeout. CI runners start with an empty store, so the rule caches of [decision 0112](0112-sindri-shared-local-store.md) (`<store>/cache/{rules,modules,eval}`) are always cold there. The rule compile key (the rule's source, every file under `rules_dir` and `roc version`) changes only when the rules or the roc pin change, which most runs do not.

#521 offered two fixes: restore and save `.sindri/cache/{rules,modules}` with a disk or `actions/cache`, or keep compiled rules in Draupnir. The owner chose Draupnir: it also serves a pull request whose branch changes the rules, once one of its jobs compiled them, and it needs no workflow change (workflows are platform's).

A rule has two compiled forms: the Wasm `roc build --target=wasm32` writes (portable), and the native code Cranelift makes from it (host-specific). Locally, on darwin arm64 with all rule caches cold, `build //...` spent 92 s in `roc build` for 43 rules, and 2.1 s in the Cranelift compiles of 40 modules and 240 evaluations together.

## Decision

- **What is stored:** the rule Wasm only. On a local compile-cache miss, with `--remote-cache`, Sindri asks the remote action cache before running `roc build`. A rule compiled locally is uploaded when uploads are on.
- **Key:** the remote action digest is the SHA-256 of `sindri-rule-wasm\0v1\0<compile key hex>`. Its domain differs from an action's key blob (`sindri-remote-cache-key\0...`), so the two never collide. It has no host os or arch: the Wasm is the same rule on every host. The entry is an `ActionResult` with exit code 0 and one output, `rule.wasm`.
- **Policy:** lookups and uploads go through the `CachingExecutor` (`fetchOutput`, `storeOutput`), so they share its rules: a failure warns once and is a miss, three failures in a row turn the cache off, a rate limit pauses it, `PERMISSION_DENIED` turns uploads off, and `--no-remote-cache-upload` or a missing token means read only. Who may write is unchanged from [decision 0084](0084-draupnir-cache-in-ci.md): `ci-main` and `ci-pr` write, fork pull requests get no token, and release and native builds use no remote cache. A read-only client still gets every rule.
- **Native code stays local.** Each process compiles a fetched Wasm with Cranelift, or loads it from `<store>/cache/modules/`, as before.

### Trust

A fetched entry is executed, so what can a poisoned one do?

- **The Wasm:** its blob is checked against the digest the entry names before it enters `LocalCas`, so a corrupt transfer is a miss. A blob that Wasmtime does not validate as a module is a miss too: the rule is compiled locally, and the entry is never indexed. A writer can still map a key to Wasm of its choosing. That Wasm runs in Wasmtime with one import (`sindri.rule_error`) and no I/O. Its power is the rule output: the actions and run steps it declares, which run sandboxed, or unsandboxed for run targets. Anyone holding a write token can already do the same with a poisoned action result, such as a test binary that a `zig_test` run executes. The rule entry gives a writer nothing beyond what 0084 already trusts it with. Release binaries never read the cache.
- **Native code would add risk.** `wasmtime_module_deserialize` trusts its input completely: Wasmtime does not validate serialized modules, so bad bytes are native code in the Sindri process, outside the Wasm sandbox. That process holds the remote cache token and the unfiltered environment, which actions never see. Cranelift's output also depends on the host CPU features Wasmtime detects at run time, so a shared key would need the feature set, and CI runners vary. For about 2 s of the cold cost, neither risk is worth it.

### Measurements

`build //...` on darwin arm64 (ReleaseFast), with the action cache warm and `<store>/cache/{rules,modules,eval}` deleted before each run. The remote cache was Draupnir on Miniflare (`//apps/draupnir:dev`), read through its read-only token. In the last rows the rules' Wasm blobs were also deleted from the local CAS, as on an empty CI runner. Load average 3 to 12.

| Run | `rule_compile_ms` | `roc build`s | Remote hits | `rule_eval_ms` |
| --- | --- | --- | --- | --- |
| Before, cold | 92 120, 96 168 | 43 | | 2 127, 2 386 |
| After, no remote cache, cold | 84 281 | 43 | 0 | 1 915 |
| After, cold remote (fills it) | 88 059 | 43 | 0 | 2 026 |
| After, warm remote, Wasm blobs local | 187, 94, 78 | 0 | 43 | 2 101, 2 049, 1 939 |
| After, warm remote, empty CAS (40 downloads) | 181, 144, 145 | 0 | 43 | 1 857, 1 915, 1 891 |

With the rules warm, the modules and the memo cold, `rule_eval_ms` was 2 264. With only the memo cold (modules loaded), it was 93. So Cranelift costs about 2.2 s for 40 modules. Against Draupnir from CI, each remote hit costs two round trips instead of the local ones measured here.

## Alternatives rejected

- **Restore `.sindri/cache/{rules,modules}` with a sticky disk or `actions/cache`** (#521's first option): the owner chose the Sindri side. A disk keyed by the rules would also miss on every branch that changes the rules, and the workflows belong to platform.
- **Also share the serialized native module:** saves at most the Cranelift share of the 2.1 s measured, and makes a cache writer's bytes native code in Sindri (above).
- **Key by host os and arch, like actions:** Wasm is portable. CI runs on one platform, and developers use another instance name, so the os and arch would split nothing in practice. Leaving them out keeps the key to what determines the Wasm.
- **Fetch every rule concurrently before analysis:** analysis asks for rules one at a time, as it reaches them. Prefetching needs the rule list before evaluation and a second code path. It was not measured as needed: a lookup is two round trips per distinct rule (see Consequences).
- **Share the evaluation memo too:** not part of #521's cost (rule evaluation is about 2 s cold). It would need a remote index of every rule input. Not pursued.

## Consequences

- With a warm remote cache, a cold local store runs no `roc build`. Each distinct rule costs a `GetActionResult` and a blob read, once per store. Rules then hit the local index.
- A rules change compiles each changed rule once per remote cache, in whichever job reaches it first; later jobs and pushes fetch it.
- An injected `RuleCompiler` (tests) keys with an empty roc version, so its entries never match a real `roc build`.
- The profile gains `rule_compile_remote_hits` (`compile_remote_hits=` on the `sindri-profile:` line).
- With `--remote-cache`, the sandbox executor and the caching executor are created before analysis rather than after it.

## Links

- #521, #515; decisions [0084](0084-draupnir-cache-in-ci.md), [0112](0112-sindri-shared-local-store.md), [0037](0037-sindri-remote-cache-client.md).
- `apps/sindri/src/roc_host/rule_cache.zig` (`RemoteRules`, `remoteRuleKey`), `apps/sindri/src/remote/caching_executor.zig` (`fetchOutput`, `storeOutput`), `apps/sindri/src/engine/pipeline.zig` (`remoteRules`).
