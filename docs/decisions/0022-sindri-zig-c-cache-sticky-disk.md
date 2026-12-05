# 0022. Sindri CI keeps Zig's C-dependency caches on a Blacksmith sticky disk written once per key

- Status: Superseded by 0218
- Date: 2026-11-28

## Context

Since [0011](0011-sindri-libcurl-from-source.md), every CI compile of Sindri builds libcurl, nghttp2 and Mbed TLS from source. It also runs translate-c on `wasmtime.h` and builds libunwind, the glibc stubs and compiler_rt. Nothing persisted Zig's caches between runs (#226). Measured on darwin arm64 with the release flags:

- A cold build took 109 s; a warm-cache build after a Zig source change took 39 s.
- The Zig unit (all of Sindri's Zig source, one compilation) is the 39 s that always remains.
- Through `native-build.mjs` (the launcher's compile, then `//apps/sindri:native`) a job took 217 s cold and 85 s warm.
- A Linux x86_64 cross-build took 118 s cold and 46 s warm.

The owner asked for Blacksmith's drop-in cache, under a key that changes only when the C objects would, written once per key.

`zig_compile` is a run target, not a hermetic action. It runs `zig build` in the real checkout. Its environment passes `HOME`, `XDG_CACHE_HOME` and `ZIG_*` through. So `ZIG_GLOBAL_CACHE_DIR` and `ZIG_LOCAL_CACHE_DIR` already choose where its caches live, and no rule or sandbox changes.

Zig 0.17.1's build cache misses when an input file's inode or mtime differs from its manifest, even with identical contents. A two-file project reproduces it:

1. `zig build`: the library compiles.
2. `zig build` again: cached.
3. `touch a.c`, or `cp -p a.c a2 && mv a2 a.c`: the step compiles again.

In `std/Build/Cache.zig`, `checkInputPath` rehashes the changed file and compares it with the in-memory input's digest, which was never computed. `checkDiscoveredPath` compares with the previous digest instead.

The fetched package sources (`apps/sindri/zig-pkg`) are inputs of every C library step. A tar-based cache restore always recreates them with new inodes. Emulating CI with fixed paths, a tar save and restore, and a fresh checkout recompiled every C library.

## Decision

The jobs that compile Sindri mount a Blacksmith sticky disk (`useblacksmith/stickydisk@v1`) at `$RUNNER_TEMP/zig-c-cache`, through `.github/actions/zig-c-cache`. A sticky disk is an ext4 clone, so files keep their inodes and mtimes.

The disk holds:

- Zig's global and local caches (`ZIG_GLOBAL_CACHE_DIR`, `ZIG_LOCAL_CACHE_DIR`);
- the packages (`apps/sindri/zig-pkg` is a symlink to the disk);
- in the native builds, the Wasmtime C API (setup-sindri `wasmtime-dir`, symlinked into `/usr/local`).

The key comes from `zig-c-cache.mjs`, a pure function with tests. It is `sindri-zig-c-v1-<profile>-<platform>-<digest>`. The digest covers:

- the Zig pin;
- the runner's glibc or macOS version, because the launcher builds for the host;
- `build.zig` and `build.zig.zon` of `apps/sindri` and every path dependency (url dependencies are pinned by hash there);
- `apps/sindri/BUILD.kdl` (release flags), `wasmtime.version`, `zig_compile.roc`, `zig_test.roc`;
- the `./sindri` launcher.

Sindri's Zig sources are not in the key.

The disk commits with `commit: if-missing`, so a key is written by its first successful job and never again. It writes only from trusted runs:

- the per-hash and release builds on main (`reusable-native-build.yaml`, profile `release`, Linux x64 and arm64);
- the checks that `pipeline-release.yaml` dispatches on the release PR (`reusable-ci.yaml`, profile `checks`).

Pull request runs mount it with `commit: false`. The checks job mounts it only when setup-sindri says a check compiles Sindri, so no run commits an empty disk for a key.

Before the job ends, `finish.sh` deletes the Zig units' outputs (`o/` directories holding `sindri_zcu.o` or `test_zcu.o`) and their manifests (`h/` files listing package-relative `src/*.zig` sources). It keeps the C objects, translate-c output, compiler_rt and build runners. The manifests have to go as well: Zig otherwise takes the next build of the same source for a hit and fails on the missing output. On a restored disk, `finish.sh` also logs every cache output the job wrote.

A cached build is not byte-identical to an uncached one, and neither are two uncached builds at the same paths. On Linux the same 32 bytes differ: the digest of the generated `builtin.zig` path in DWARF. On darwin the Mach-O UUID and signature differ. The cache adds no other difference.

## Alternatives rejected

- `actions/cache` (Blacksmith serves it transparently; `useblacksmith/cache` is archived): every restore gives new inodes, so Zig 0.17.1 hits nothing. Only the package fetch would be saved.
- Rewriting the restored manifests' stat fields to match the new files: this reimplements Zig's manifest format, and it changes with Zig versions.
- A `build.zig` step that builds only the C libraries, saved before the Zig unit compiles: a sticky disk commits at job end anyway. Pruning also keeps compiler_rt, libunwind and the glibc stubs, which only appear when the executable compiles.
- Keeping the Zig unit outputs: with `if-missing` they would not accumulate, but they add two 30 to 45 MB units to every entry.
- Writing from pull requests: a PR could seed the disk that release builds then read.

## Consequences

- A new file that changes the C objects but sits outside the key files leaves the key unchanged, so the disk keeps outdated objects. Zig then misses and recompiles, so the cost is speed, not correctness. Add such a file to `EXTRA_KEY_FILES`.
- The checks job mounts the disk after setup-sindri, so the Wasmtime headers there are fresh and their translate-c reruns. The dispatched checks find a prebuilt Sindri, so the checks disk holds only the Debug test build's objects; a PR's own launcher compile still builds its C objects.
- The checkout path is part of Zig's hashes, so a disk only hits in the same workspace path. CI's path is fixed.
- darwin native builds get no disk; Blacksmith documents sticky disks only for its Linux runners.
- Sticky disks cost $0.50/GB/month and are evicted after 7 days unused. A pruned entry is about 250 MB.
- The owner turns on "Branch Protection for sticky disks" in the Blacksmith dashboard, so only default-branch runs can commit whatever the workflow says.
- Zig fetches the package sources only when a key is first written.
- Every per-hash job still compiles Sindri twice: the launcher's host build, then `:native`. That is a follow-up.

## Links

- #226; decisions [0004](0004-sindri-prebuilt-binaries.md), [0011](0011-sindri-libcurl-from-source.md)
- `.github/actions/zig-c-cache/`, `.github/workflows/reusable-native-build.yaml`, `.github/workflows/reusable-ci.yaml`
