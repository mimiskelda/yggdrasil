# 0108. Zig tests link curl's C libraries from a cached `zig_install` action

- Status: Accepted
- Date: 2026-12-01

## Context

Every executed `//libs/zig/curl:test` and `//apps/sindri:test` action compiled mbedtls, curl and nghttp2 again: about 15 s of curl's 21 s action on Linux arm64 (#513, found in [0102](0102-fixed-toolchain-mount-path.md)). Those objects go to the package's own `.zig-cache`, which [0098](0098-cached-zig-test-actions.md) does not put in the seed, because reusing it from another exec root had failed. The fix had to keep the actions hermetic and remotely cacheable, fit Draupnir's 95 MB upload limit, and leave the release build (`//apps/sindri:native`, the launcher's compile) unchanged.

0102 gave Linux actions a fixed toolchain path, so the first question was whether the local cache could now be seeded after all. It cannot, for a reason independent of paths. Measured with Zig 0.17.1 on darwin arm64, by building curl's tests and rebuilding from copies:

- The compiler's command lines are path-independent: the sources and `-I` directories are relative to the package (`zig-pkg/<hash>/...`), and with `ZIG_LOCAL_PKG_DIR` inside the global cache the manifests store them relative to the cache. Only `--global-cache-dir` is absolute, and a relative `ZIG_GLOBAL_CACHE_DIR` did not help either.
- Yet a byte-identical copy of the package and both caches, at the same path and with modification times preserved, still recompiled every C file. A hard-linked copy (same inodes) hit. Copying a single `.c` file recompiled exactly that file.
- The cause is in `std/Build/Cache.zig` (`Manifest.checkInputPath`): when an input file's size, inode or mtime differs from the manifest, Zig hashes the file into the manifest's digest field and compares it with the new input's digest, which is still zero. So a changed stat always misses, even with identical contents. Discovered files (headers) are compared correctly.
- Every action unpacks the `build.zig.zon` sources into `zig-pkg/` afresh (`zig build --fetch`), so their inodes never match a seeded manifest, whatever the toolchain path or the exec root. The global-cache seed hits only because its inputs are the toolchain's own files, whose stats are the same in every action of a checkout.

## Decision

- **A rule that installs once for its dependents, `zig_install`.** Its cached action runs `zig build <step> --summary all --prefix <name>` in the package directory, with `flags`, and declares `outs`, the files it installs under `<package>/<name>`. It provides `ZigPrefixInfo { option, prefix }`, and every dependent `zig_test`, `zig_cache` or `zig_install` action passes `-D<option>=<absolute prefix>`. Only the action does: the uncached re-run with `-- <args>` runs in the workspace, where Sindri does not materialize the prefix, so it builds without the option, as before. It shares `platform/Zig.roc` with `zig_test` and `zig_cache`: same environment, seed and attributes, and no run step.
- **`//libs/zig/curl:c-libs`** runs curl's new `c-libs` step, which installs `libmbedtls.a`, `libnghttp2.a` and `libcurl.a` (Debug) to `lib/`, with `-Dcpu=baseline`. It depends on `:zig-cache`, so it builds offline from the seed's tarballs.
- **`-Dcurl-prebuilt=<prefix>`** in curl's `build.zig` makes the `curl` module link those three archives instead of compiling them; the translated `curl.h` still comes from the pinned sources. Sindri's `build.zig` forwards its own `-Dcurl-prebuilt` to the dependency. `//libs/zig/curl:test` and `//apps/sindri:test` depend on `:c-libs`.
- **Release builds are untouched.** Without the option both `build.zig` files build the same graph with the same compiler arguments as before, so `//apps/sindri:native` and the launcher still produce the same binary and hit Zig's cache ([0036](0036-sindri-launcher-compiles-the-release-binary.md)).
- **Baseline CPU** because the archives are an action output the remote cache shares between machines of one OS and architecture, whose CPUs may differ. Zig's own cache, which keys on the CPU, never sees them.

### Measurements

Times are each action's `run_ms` from `--trace`, executed (its action-cache entry deleted), two runs each, before and after interleaved. "Before" is a checkout of the merge base (5f78ca24), "after" this change; each built its own seed. Other workers loaded the host throughout (darwin load average 8 to 18), so `//apps/sindri:test`, which is mostly its own test run, is noisy.

- **darwin arm64** (Apple silicon, no sandbox), in two worktrees on the host.
- **Linux arm64 under bwrap**: Ubuntu 24.04 in a privileged container (bubblewrap 0.9.0) in a colima VM with 4 CPUs and 8 GiB on that host, as for [0102](0102-fixed-toolchain-mount-path.md). Each checkout built its own Sindri with the launcher.

| Action | darwin before | darwin after | Linux before | Linux after |
| --- | --- | --- | --- | --- |
| `//libs/zig/curl:test` | 21.9 / 20.8 s | 8.0 / 10.8 s | 30.2 / 34.4 s | 6.4 / 6.8 s |
| `//apps/sindri:test` | 60.3 / 72.6 s | 62.4 / 63.0 s | 72.6 / 72.8 s | 50.8 / 64.7 s |
| `//libs/zig/curl:c-libs` (once per seed) | | 25.1 s | | 25.3 s |

The logs show the difference: before, `compile lib mbedtls`, `compile lib curl` and `compile lib nghttp2` run in every action; after, curl's test builds only `translate-c` and `compile test`. On Linux, `//apps/sindri:test` failed in both checkouts with the same three `http_blobs_test` crashes, which do not depend on this change; its time covers the full compile and test run all the same. On darwin some runs of `//apps/sindri:test` failed in `profile_e2e_test` and `test_e2e_test`; the same timing-sensitive engine tests also failed with curl compiled from source, outside Sindri (#506 is about such flakes).

## Alternatives rejected

- **Seed the package's local cache, or move it into the seed's global cache:** every C object still misses, as above, because the sources are new files in every action. Fixing that needs a Zig change (`checkInputPath` comparing against the stored digest), not a cache layout.
- **Ship the C sources in a toolchain,** whose files keep their inodes within a checkout: a hit would depend on the inode numbers of one machine's install, so a seed from the remote cache would still miss, and a toolchain is the wrong place for a package's sources.
- **Fix Zig's cache in the pinned toolchain:** a patched compiler is a fork to maintain; an upstream report is the right channel (follow-up).
- **Archive the libraries as a tarball** for the consumer to unpack: plain files as outputs are simpler and need no unpacking. Uncompressed they are 28 MB on darwin arm64 and 37.5 MB on Linux arm64 together, under Draupnir's limit.
- **Compile the C libraries as release builds:** smaller and faster to link, but the tests would no longer run curl and Mbed TLS with Debug's safety checks.
- **Native CPU for the archives:** a remote hit from a machine with more CPU features could fail with an illegal instruction.

## Consequences

- An executed Zig test that links curl no longer compiles C code. `:c-libs` reads only curl's `build.zig` and `build.zig.zon`, but it unpacks the seed, which curl's tests build, so any change to libs/zig/curl or the `zig` pin rebuilds it once (about as long as the C compile was), as it already rebuilt the seed.
- A package that links C libraries through `build.zig` and wants the same speed-up needs an install step and an option of its own; nothing is automatic.
- The seed still compiles the C libraries in its own action, as curl's tests do there. It is rebuilt rarely.
- `-Dcurl-prebuilt` trusts the archives: they must come from the same `build.zig` (the same macros, Mbed TLS's threading options included) for the same OS and ABI. Only `:c-libs` provides them.
- C frames in the tests' stack traces point at the exec root of the `:c-libs` action, which no longer exists.

## Links

- #513, #495; decisions [0098](0098-cached-zig-test-actions.md), [0102](0102-fixed-toolchain-mount-path.md), [0096](0096-prebuilt-zig-cc-runtime.md), [0036](0036-sindri-launcher-compiles-the-release-binary.md).
- `libs/roc/build-rules/zig_install.roc`, `libs/roc/build-rules/platform/Zig.roc`, `libs/zig/curl/build.zig`, `libs/zig/curl/BUILD.kdl`, `apps/sindri/build.zig`.
