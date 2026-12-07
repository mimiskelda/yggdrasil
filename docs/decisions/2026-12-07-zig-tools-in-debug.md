# Zig actions build Zig's own tools in Debug

- Status: Accepted
- Date: 2026-12-07

## Context

Hoddmimir issue 1068, from [0237](0237-sindri-branch-checks-in-parallel-with-compile-caches.md): in CI the `//apps/sindri:test` action spent about 2 minutes building Zig's build runner and its translate-c tool before it compiled a test. The action unpacks the `//libs/zig/curl:zig-cache` seed ([0098](0098-cached-zig-test-actions.md)), and the seed holds both tools, but only for the CPU model of the machine that built it. The seed comes from the remote cache, and CI's Linux runners have several CPU models.

Zig 0.17.1 builds both tools on demand in `jitCmd` (`src/main.zig`), from `lib/compiler/Maker.zig` (ReleaseSafe) and `lib/compiler/translate-c/main.zig` (ReleaseFast), for the host target resolved from an empty query, so for the native CPU. No flag sets their CPU. `ZIG_DEBUG_CMD`, when set, builds them in Debug. `zig build --debug-target` changes only the configurer (the package's `build.zig`), which is per package anyway.

Measured 2026-12-07 on darwin arm64 (8 cores) and in Linux aarch64 containers on the same Mac. "Other CPU" is the seed with its compiled outputs (`o/`, `h/`) removed and its ZIR and package tarballs kept, which is what a seed from another CPU model gives:

| | Release (before) | Debug (`ZIG_DEBUG_CMD=1`) |
|---|---|---|
| build runner from a warm ZIR cache, darwin | 38 s | 10 s |
| build runner from a warm ZIR cache, Linux | 44 to 46 s | 13 s |
| translate-c tool, compiled and run on curl.h, Linux | 43 to 50 s | 10 s |
| translate-c of `wasmtime.h`, tool already built, darwin | 0.1 s | 2.7 s |
| translate-c of `wasmtime.h`, tool already built, Linux | 0.13 s | 0.4 s |
| `zig build` (install step) in `apps/sindri`, seed from another CPU, darwin | 108 s | 42 s |
| the same, seed from the same CPU, darwin | 22 s | 33 s |
| `./sindri test //apps/sindri:test //libs/zig/kdl:test`, empty store, darwin | 325 s | 246 s |
| in that run, `//libs/zig/curl:zig-cache` / `//apps/sindri:test` | 178 s / 111 s | 103 s / 118 s |

The translated Zig source is byte-identical from both builds of the tool, on both platforms.

## Decision

- Every hermetic action of `zig_test`, `zig_cache` and `zig_install` (`Zig.target`) sets `ZIG_DEBUG_CMD=1` (`Zig.debug_tools` in `platform/Zig.roc`). It is in the action key, so every Zig action and the seed rebuild once.
- The seed keeps its role and its contents, now with Debug tools: a test action on the seed's CPU model reuses them, and one on another model rebuilds them in about 25 s instead of about 90 s.
- The `hermetic #false` run targets, the `--` re-runs and `zig_compile` run in the workspace with the host's Zig cache and environment, and are unchanged.

## Alternatives rejected

- **Tools built for a baseline CPU in a CPU-independent seed** (what the issue hoped for): Zig 0.17 has no option for it.
- **A seed per CPU model:** a pure rule cannot see the CPU model ([0159](0159-sindri-execution-platforms.md): rules never see host facts), so it needs a Sindri engine change to put the model in the seed's key. It would also put the model into every Zig test's key through the seed's digest, so a test result would be reused only on the same CPU model, where today one result serves every Linux runner.
- **A persistent tool cache outside the action key:** a hidden input and a sandbox change, rejected in [0098](0098-cached-zig-test-actions.md).
- **Translating the C headers in their own CPU-independent actions** (`wasmtime.h`, `curl.h`) and passing the Zig source to `build.zig`: it removes translate-c from the test actions, but it changes Sindri's and curl's `build.zig` (and so the launcher's source hash and the release build), and the build runner would still be rebuilt per CPU model. It remains possible on top of this change.
- **Accepting the cost:** the issue's third option. Debug costs a few seconds per action on a matching CPU and saves about a minute per Zig action on any other.

## Consequences

- On a machine that built its own seed (one without a remote cache), `//apps/sindri:test` is about 7 s slower on darwin, because the Debug translate-c runs for 2 to 4 s per header. Building the seed itself is about 75 s faster.
- A CI job on a CPU model other than the seed's pays about 25 s for the tools in each Zig action instead of about 90 s. The CI numbers on `ubuntu-24.04` are in the pull request.
- `ZIG_DEBUG_CMD` is a Zig development variable, read only by `jitCmd`. A Zig upgrade must check that it still means this; if it goes away, the actions return to Release tools with no failure.
- The seed is still not byte-reproducible ([0098](0098-cached-zig-test-actions.md)); machines of one platform share it through the remote cache.

## Links

- Hoddmimir issue 1068; decisions [0098](0098-cached-zig-test-actions.md), [0237](0237-sindri-branch-checks-in-parallel-with-compile-caches.md).
- `libs/roc/build-rules/platform/Zig.roc`, [`libs/roc/build-rules/README.md`, "Zig tests"](../../libs/roc/build-rules/README.md#zig-tests).
