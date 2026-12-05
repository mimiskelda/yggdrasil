# 0098. Zig tests are cached actions seeded by a Zig cache archive, with the pinned Wasmtime

- Status: Accepted
- Date: 2026-12-01

## Context

#442 (from #198's measurements, [0084](0084-draupnir-cache-in-ci.md)): CI's `checks` job had about 25 cacheable actions, and Draupnir cut their execute phase from about 40 s to about 4 s. Most of the job's roughly 4 minutes went to run targets that always execute, the largest group being the ten `zig_test` targets. A run target is not an action, so the remote cache could never serve it.

The issue asked for a cached, sandboxed `zig_test` over its declared sources, like `bun_test` with `paths` / `package_name`, with `-- <args>` kept as an uncached re-run. It left three questions open:

- tests that need the network or a live REAPI server;
- the Zig cache directory inside the sandbox, without making the key depend on the machine;
- the sandbox and toolchain tests that must still really run on macOS.

What the survey found:

- An action sees only its declared inputs and no host variable. Linux actions run under bwrap with no network (loopback works); macOS has no sandbox yet.
- `zig_test` read things it did not declare:
  - libs/zig/kdl's `build.zig`, `build.zig.zon` and `src/testdata`, and Sindri's `build.zig` and `build.zig.zon`;
  - the host's Wasmtime C API (`/opt/homebrew/opt/wasmtime` or `/usr/local`; brew had 51.0.0 against the 50.0.2 pin in `apps/sindri/wasmtime.version`);
  - curl's three `.url` tarballs, fetched over the network;
  - `roc` from the host `PATH`, without which Brokkr's pipeline tests skip.
- With a fresh Zig cache, even libs/zig/kdl's tests took 51 s instead of 4.5 s. Zig spends that time compiling the build runner, compiler_rt and the standard library's ZIR.
- A warm global cache copied to another path still hits, for other packages too: sync-typescript took 11 s from a kdl-warmed cache.
- Reusing the *local* cache (`ZIG_LOCAL_CACHE_DIR`) that way fails with "configuration failed: FileNotFound" when the same package is built from another directory.

## Decision

- **`zig_test` is a cached action by default** (`platform/Zig.roc`):
  - The action runs `zig build --fetch`, then `zig build test --summary all`, in the package directory of the exec root, over `srcs` and the deps' files.
  - It has a fresh `HOME` and a fresh global Zig cache in the exec root, `TMPDIR=/tmp`, and `PATH` = the toolchains plus `/usr/bin:/bin`.
  - Its run step prints the cached log. `-- <args>` re-runs the tests in the workspace, uncached, with `SINDRI_*` and `ZIG_*`.
  - `hermetic #false` keeps the old run target. No repository target needs it.
- **A Zig cache seed, `zig_cache`.**
  - `//libs/zig/curl:zig-cache` runs curl's tests in a cached action and writes its global Zig cache, xz-compressed, as `libs/zig/curl/zig-cache.tar.xz` (30 MB on darwin arm64). Every `zig_test` depends on it and unpacks it first. The seed holds the build runner's and compiler_rt's objects, the standard library's ZIR and the tarballs curl's `build.zig.zon` pins.
  - The seed is an ordinary input. The actions stay hermetic and their keys contain no path, but a rebuilt seed (a new `zig` pin or a curl change) re-runs every Zig test.
  - The local cache stays the package's own `.zig-cache` and is never archived.
- **Network only for the seed.** The owner chose `requires-network` over an offline Zig package store, for now (follow-up #497). The seed is the only action that fetches, so it alone sets `requires_network #true`. `//libs/zig/curl:test` and `//apps/sindri:test` then build offline from the seed's tarballs. This narrows the owner's choice, which named those two tests.
- **Gated tests never read as cached passes.**
  - Sindri's live remote cache test (`SINDRI_TEST_REMOTE_CACHE`) and remote execution test (`SINDRI_REMOTE_EXECUTOR`) now `return error.SkipZigTest` when their variable is unset. The action never sees the variable, so a cached log shows them as `skip`.
  - They run with `SINDRI_TEST_REMOTE_CACHE=… ./sindri run //apps/sindri:test -- -Dtest-filter=gated` (likewise `SINDRI_REMOTE_EXECUTOR`), uncached, in the workspace.
- **Pinned Wasmtime.**
  - `toolchain "wasmtime"` in WORKSPACE.kdl holds the C API release of `apps/sindri/wasmtime.version` for the four platforms. Sindri's and Brokkr's tests link it with `toolchain_options "wasmtime-prefix=wasmtime"`, which passes `-Dwasmtime-prefix=$SINDRI_TOOLCHAIN_WASMTIME`.
  - `wasmtime.version` stays, because the launcher's source hash, CI's installer (`setup-sindri`), the Zig C-cache key and the static Wasmtime of the release builds read it. `scripts/toolchain-pins.test.ts` (`//:test-scripts`) fails when the toolchain's version or any of its URLs names another release.
- **Inputs completed.** `//libs/zig/kdl:package` adds kdl's `build.zig` and `build.zig.zon` (for Sindri's path dependency), and kdl's test lists its `src/testdata`. Sindri's test lists its own `build.zig` and `build.zig.zon`. Brokkr's test requests the `roc` toolchain, so its pipeline tests run.
- **macOS-only tests** keep running for real. The remote key includes the host OS, so a Linux result never serves macOS. The macOS toolchain job passes `-- -Dtest-filter=…`, which always runs uncached in the workspace.

### Measurements

Darwin arm64 (8 cores), local action cache only. "Before" is origin/main's run targets, run one after another as `sindri run` does them:

| Run | Zig tests |
| --- | --- |
| Before, fresh checkout (empty `.zig-cache`, warm `~/.cache/zig`; a CI runner's situation) | 332 s |
| Before, the same checkout again (Zig's own cache skips unchanged test runs) | 12 s |
| After, unseeded misses (fresh Zig cache in every action; parallel, under load) | 282 s execute |
| After, the seed alone (`//libs/zig/curl:zig-cache`) | 99 s |
| After, all ten as seeded misses (parallel) | 95 s execute |
| After, unchanged (12 action-cache hits) | 3 ms execute, 1 s wall |
| After, `libs/zig/sync-typescript/src/root.zig` edited | 7 s, 1 action executed |
| After, the edit reverted | 1 s, hits |

In CI, a re-run, main's `checks` job after a merge and the release-PR run get the ten tests as Draupnir hits instead of re-running them. A first pull request run executes its affected Zig tests against the seed, which is itself a remote hit unless the `zig` pin or curl changed.

## Alternatives rejected

- **A fresh Zig cache per action, without a seed:** about 50 s of cold compile in every executed Zig action, more than the 4 to 20 s most suites need warm.
- **A persistent shared Zig cache outside the action key** (a writable mount like CI's sticky disk, [0022](0022-sindri-zig-c-cache-sticky-disk.md)): no seed rebuilds, but it needs a Sindri sandbox change and makes the cache a hidden input. [0096](0096-prebuilt-zig-cc-runtime.md) rejected it for the Rust actions on the same grounds and chose an archived Zig cache as an action input, as here.
- **Archiving the local cache in the seed too:** it breaks the same package built from another exec root ("configuration failed: FileNotFound").
- **`requires-network` on `//apps/sindri:test` and `//libs/zig/curl:test`** (the owner's first choice): it gives a network to the actions that run the tests. The seed needs it only to fetch the hash-pinned tarballs.
- **An offline Zig package store now:** a Sindri engine change (#497).
- **Keeping the host's Wasmtime:** the key would not cover it, and a Mac's brew Wasmtime (51.0.0) differs from CI's pinned 50.0.2.
- **Replacing `wasmtime.version` with the toolchain:** that touches the launcher's hash, the CI actions and the release builds, so it is out of scope. A drift check keeps the two copies equal instead.
- **Compressing the seed with gzip:** 75 MB for an earlier, larger seed against 44 MB with xz, close to Draupnir's 95 MB upload limit. A seed too large to upload would give every CI job its own seed, and so its own Zig test keys. xz costs about 50 s, paid once per seed build.

## Consequences

- A test that reads a new file fails in the action until the file is declared, on Linux certainly (macOS has no sandbox). A test gated on a variable must report `skip` when the variable is unset.
- Seed bytes are not reproducible. Machines that build their own seed get different Zig test keys, which is harmless locally. In CI the seed comes from Draupnir, so the keys agree. A concurrent rebuild can replace the seed once, and the next runs then miss once.
- On macOS, libs/zig/curl's build reads the host SDK (`xcrun`), which no key covers, like the `/usr/bin` tools actions call. The remote key separates operating systems, not SDK versions.
- `-- <args>` re-runs only after the full action has passed, as for the cached Bun rules: Sindri builds a target's actions before its run step, and a rule cannot see the trailing arguments.
- The Linux behaviour (nested bwrap in Sindri's sandbox tests, the seed's fetch, `xz` in the action) is checked by the dispatched Linux checks, not on a Mac.
- CI's `setup-sindri` still installs the host's Wasmtime when a check compiles Sindri or Brokkr, for the launcher and `zig_compile`. The Zig tests no longer use it or the Zig C-cache disk.

## Links

- #442, #198, #345, #484, #497; decisions [0096](0096-prebuilt-zig-cc-runtime.md), [0021](0021-bun-offline-package-store.md), [0022](0022-sindri-zig-c-cache-sticky-disk.md), [0084](0084-draupnir-cache-in-ci.md).
- `libs/roc/build-rules/platform/Zig.roc`, `zig_test.roc`, `zig_cache.roc`, `zig.test.mjs`; [`libs/roc/build-rules/README.md`, "Zig tests"](../../libs/roc/build-rules/README.md#zig-tests).
