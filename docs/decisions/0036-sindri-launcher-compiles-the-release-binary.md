# 0036. The Sindri launcher compiles with the release flags, so a native build compiles Sindri once

- Status: Accepted
- Date: 2026-11-29

## Context

A native build of Sindri (`native-build.mjs --project sindri`) first runs `./sindri`. While Sindri's sources have no prebuilt binary, as in every per-hash build on main, the launcher compiles Sindri. That Sindri then runs `//apps/sindri:native`, which compiles it again (#231).

The two compiles used different flags. The launcher built for the host system (`-Dcpu=baseline`, no `-Dtarget`). `:native` passes the release target (`x86_64-linux-gnu.2.31`, `aarch64-linux-gnu.2.31`, `aarch64-macos.15.0`). So each produced its own Zig unit (about 40 s on darwin, more on the 4-vCPU Linux runners) and its own set of C objects. The sticky disk of [0022](0022-sindri-zig-c-cache-sticky-disk.md) keeps only the C objects.

`zig_compile` runs `zig build` in the real checkout with the job's `ZIG_*` cache directories. When it passes the same options as an earlier `zig build` there, Zig's build cache returns the earlier binary.

## Decision

The launcher compiles with `:native`'s flags, in `zig_compile`'s argument order: `-Doptimize=ReleaseFast --prefix <dir> -Dwasmtime-link=static -Dcpu=baseline -Dtarget=<release target>`. The target is the one `apps/sindri/BUILD.kdl` selects for the platform. Platforms without a release target, and Linux hosts without glibc, get no `-Dtarget`, as before.

The launcher's binary is then the release binary, and `:native` in the same job is a cache hit. `scripts/sindri-launcher.test.ts` compares the launcher's flags with `BUILD.kdl`'s for every platform, with stub `uname` and `getconf`.

## Alternatives rejected

- Bootstrapping the native build with the previous main's prebuilt Sindri, so only `:native` compiles: an older Sindri has to understand the branch's build rules and `BUILD.kdl`. A change to the Roc rule host or a rule attribute would fail the build, or need a fallback compile that brings back the second build.
- Reading the flags from `BUILD.kdl` in the launcher: it is a POSIX shell script, and parsing the KDL `select` there is fragile. The test catches drift instead.
- Copying the launcher's binary into `dist/sindri` instead of running `:native`: it skips the rule that defines the release build, and the smoke tests would test a binary that no target built.

## Consequences

- Compiled launcher binaries need glibc 2.31 or later on Linux and macOS 15.0 or later on darwin, like the release binaries.
- A change to `:native`'s flags must be made in the launcher too; the launcher test fails until it is. `BUILD.kdl` is in the source hash, so such a change also rebuilds every launcher binary.
- The cache hit needs both compiles to share Zig's cache directories and checkout path. In CI they do; a job that sets different `ZIG_*` directories between the two compiles builds twice, which costs time only.

## Links

- #231, #226; decisions [0004](0004-sindri-prebuilt-binaries.md), [0022](0022-sindri-zig-c-cache-sticky-disk.md)
- `sindri` (`release_target`), `apps/sindri/BUILD.kdl`, `scripts/sindri-launcher.test.ts`
