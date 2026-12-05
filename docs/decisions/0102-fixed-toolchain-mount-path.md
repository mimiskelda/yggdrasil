# 0102. The Linux sandbox binds toolchains at a fixed path

- Status: Accepted
- Date: 2026-12-01

## Context

Rust actions unpack a prebuilt `zig cc` runtime ([0096](0096-prebuilt-zig-cc-runtime.md)), and Zig tests unpack a Zig cache seed ([0098](0098-cached-zig-test-actions.md)). Zig's own compilations (compiler_rt, ubsan_rt, the build runner) hit from any path, but 0096 found that its C compilations (the glibc stubs, crt files and libunwind) hash the absolute paths of the `zig` executable and its lib dir.

Under bubblewrap each toolchain was bound at `<exec root>/_toolchains/<name>`, and the exec root is new for every action (`.sindri/sandbox/exec-<pid>-<n>`). So on Linux those C parts could miss the archive and be rebuilt in every action (#495); measured, libunwind did. The fix had to keep actions hermetic and remotely cacheable ([0083](0083-rust-in-sindri.md), decision 6).

## Decision

- **Under bwrap, each toolchain is bound read-only at `/sindri/toolchains/<name>`**, inside the action's mount namespace. `SINDRI_TOOLCHAIN_<NAME>` and the `PATH` entries point there. The path is the same in every action and on every Linux machine, so `zig` and its lib dir have one absolute path.
- **`<exec root>/_toolchains/<name>` stays,** as a symlink to `/sindri/toolchains/<name>`. Rules and tools that use exec-root-relative paths keep working, and outputs still may not live below `_toolchains`.
- **The action key does not change.** It covers the toolchain digests, not where they are mounted, as before. Instead the two rules whose outputs embed the path, `zig_cc_runtime` and `zig_cache`, put `SINDRI_ZIG_CACHE_EPOCH` in their actions' env (`Rust.zig_cache_epoch`). Bumping it rebuilds the archives (and so re-runs the Rust actions and Zig tests that unpack them) once; it was introduced at `1`, so archives built at per-action paths are not reused.
- **Elsewhere nothing changes:**
  - macOS (no sandbox) and Linux without bwrap: `_toolchains/<name>` is a symlink to the installed tree `.sindri/toolchains/<digest>`, and the variables point at `<exec root>/_toolchains/<name>`. `zig` resolves itself through the symlink to the installed tree, which is the same for every action in one checkout, so the archives already hit there (0096, Consequences).
  - `sindri run` targets run in the workspace with absolute paths into `.sindri/toolchains/`, as before.
  - Remote execution grafts the toolchains into the input root at `_toolchains/<name>`, and `PATH` stays exec-root-relative. REAPI has no mounts, so the worker's exec root decides the path, and the C parts rebuild there.

### Measurements

Linux arm64: Ubuntu 24.04 in a privileged container (bubblewrap 0.9.0, 4 cores) in a colima VM on the darwin arm64 host (host load average 8 to 10). Each checkout built its own Sindri. Times are the action's `run_ms` from `--trace`, executed (its action-cache entry deleted), two runs each, interleaved. A probe in the Rust prelude and in the Zig action script (both removed) listed the files the action wrote to its global Zig cache that the unpacked archives did not contain.

| Action | Before | After |
| --- | --- | --- |
| `//libs/rust/binary-fixture:test` (host) | 2.37 / 2.30 s | 2.00 / 1.97 s |
| `//libs/rust/cross-fixture:cross-fixture` (host, steady state) | 0.58 s | 0.59 s |
| `//libs/rust/cross-fixture:cross-fixture-linux-x64` | 0.61 / 0.57 s | 0.55 / 0.53 s |
| `//libs/rust/cross-fixture:cross-fixture-linux-arm64` | 0.55 / 0.51 s | 0.51 / 0.51 s |
| `//libs/zig/kdl:test` | 5.62 / 5.53 s | 5.52 / 5.64 s |
| `//libs/zig/curl:test` | 21.1 / 20.6 s | 21.0 / 20.6 s |

- **Rust, before:** `binary-fixture:test` built libunwind (`libunwind.a` and its objects, about 11 cache entries). The cross-fixture actions built only their crate's own C file. The glibc stubs, crt files, `libc_nonshared.a`, compiler_rt and ubsan_rt already hit the archive on Linux, unlike 0096's darwin experiment of moving the Zig install.
- **Rust, after:** no action built any runtime library; `binary-fixture:test` wrote nothing to its Zig cache.
- **Zig tests ([0098](0098-cached-zig-test-actions.md)):** no change. The seed hits fully in the global cache in both (0 new files for `curl:test`, 1 for `kdl:test`). About 15 of `curl:test`'s 21 s is curl, mbedtls and nghttp2 compiling into the package's own `.zig-cache`, which 0098 does not seed; the zig path plays no part in that (#513).
- The CI `checks` job (linux-x64, bwrap) rebuilt the runtime and seed and ran every Rust action and Zig test with the new layout.

## Alternatives rejected

- **Keep the per-action mount and accept the rebuild:** about 0.35 s of libunwind in every Linux Rust action that links it, and a Zig cache layout that depends on a random path.
- **A fixed path on the host,** outside the sandbox (for example a symlink in `/tmp`), for macOS and Linux without bwrap as well: shared host state, which 0096 already rejected. Those hosts already hit within a checkout.
- **Bind the whole exec root at a fixed path:** outputs would then also embed one path (debug info, `--remap-path-prefix` would be unnecessary), but every rule and test that uses `$PWD` would see a new layout, and macOS cannot follow. It is a larger change than #495 needs.
- **Put the mount root in the action key:** it would invalidate every action that requests a toolchain, on every OS, for a path only two archives depend on. The epoch variable invalidates just those archives and what unpacks them.
- **A fixed absolute path for remote execution** (a toolchain env var with an absolute path on the worker): the client cannot know or create a path on the worker. A Sindri-run worker could bind the same path later.

## Consequences

- On Linux with bwrap, a Rust action unpacks a runtime built at the same `zig` path and builds no runtime library. Zig tests are unchanged: their remaining cost is the package-local cache (#513).
- The first build after this change rebuilds `//:zig-cc-runtime` and `//libs/zig/curl:zig-cache`, and so every Rust action and Zig test re-runs once, on every OS. Other actions keep their keys and cache entries.
- Absolute toolchain paths in Linux action outputs are now the same on every machine, which makes those outputs less machine-specific. A later change to the mount path must bump `SINDRI_ZIG_CACHE_EPOCH`.
- An action that compares `$SINDRI_TOOLCHAIN_<NAME>` with `$PWD/_toolchains/<name>` no longer sees them equal under bwrap; nothing in the repository does.

## Links

- #495, #484; decisions [0096](0096-prebuilt-zig-cc-runtime.md), [0098](0098-cached-zig-test-actions.md), [0083](0083-rust-in-sindri.md).
- `apps/sindri/src/engine/executor.zig`, `apps/sindri/src/engine/toolchains.zig` (`sandbox_mount_root`), `libs/roc/build-rules/platform/Rust.roc` (`zig_cache_epoch`).
